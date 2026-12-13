# Copyright 2026 Duncan Hill
# SPDX-License-Identifier: Apache-2.0

"""Local HTTPS origins, client identities and control of the temporary helper."""

import http.server
import multiprocessing
import os
import ssl
import stat
import subprocess
import threading
from contextlib import contextmanager

from helper import Grant, serve


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def certificates(directory, names):
    def openssl(*args):
        result = subprocess.run(["openssl", *args], cwd=directory, capture_output=True, timeout=30)
        check(result.returncode == 0, result.stderr.decode())

    (directory / "ca.conf").write_text(
        "[req]\ndistinguished_name=dn\nx509_extensions=ca\n[dn]\n[ca]\n"
        "basicConstraints=critical,CA:true\nkeyUsage=critical,keyCertSign,cRLSign\n"
    )
    openssl("req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "1",
            "-keyout", "ca.key", "-out", "ca.crt", "-subj", "/CN=Disposable test CA",
            "-config", "ca.conf")

    def issue(name, extensions):
        (directory / "extensions").write_text("basicConstraints=CA:FALSE\n" + extensions + "\n")
        openssl("req", "-nodes", "-newkey", "rsa:2048", "-subj", f"/CN={name}",
                "-keyout", name + ".key", "-out", "request")
        openssl("x509", "-req", "-days", "1", "-in", "request", "-CA", "ca.crt",
                "-CAkey", "ca.key", "-CAcreateserial", "-extfile", "extensions",
                "-out", name + ".crt")

    issue("proxy", "extendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1")
    for name in names:
        issue(name, "extendedKeyUsage=clientAuth")
        issue(name + "-origin", "extendedKeyUsage=serverAuth\nsubjectAltName=DNS:" + name + ".test")


@contextmanager
def origin(directory, name, barrier):
    class Package(http.server.BaseHTTPRequestHandler):
        timeout = 15

        def log_message(self, *args):
            pass

        def handle(self):
            try:
                self.connection.do_handshake()
            except OSError:
                # The idle client and the untrusted-issuer probe both abort TLS.
                return
            super().handle()

        def do_GET(self):
            if self.path == "/together":
                # Neither response can complete unless both clients are inside GET.
                barrier.wait(timeout=12)
            elif self.path == "/through-stop":
                # Tell the controller the request is live. Withhold the reply
                # until the controller has verified the sibling is stopped.
                barrier.wait(timeout=12)
                barrier.wait(timeout=12)
            body = name.encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.path == "/hold":
                self.wfile.write(body[:1])
                # Wait for the helper to interrupt this incomplete response.
                self.connection.recv(1)
            else:
                self.wfile.write(body)

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(directory / (name + "-origin.crt"), directory / (name + "-origin.key"))
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Package) as server:
        # Perform TLS in the worker with the handler timeout.
        # A silent client must not block accept() or shutdown().
        server.socket = context.wrap_socket(server.socket, server_side=True,
                                            do_handshake_on_connect=False)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            pem = (directory / (name + ".crt")).read_text()
            yield Grant(directory / (name + ".sock"), ssl.PEM_cert_to_DER_cert(pem),
                        name + ".test", server.server_port)
        finally:
            server.shutdown()
            thread.join()


class Helper:
    def __init__(self, directory, grants):
        self.directory = directory
        self.grants = grants.copy()
        self.online = True
        self.owned = {}

    def start(self):
        context = multiprocessing.get_context("spawn")
        self.control, child = context.Pipe()
        self.process = context.Process(target=serve, args=(child, self.grants, self.directory, self.online))
        self.process.start()
        child.close()
        try:
            self.expect("ready")
            for grant in self.grants.values():
                info = grant.path.lstat()
                check(stat.S_ISSOCK(info.st_mode) and info.st_uid == os.getuid()
                      and info.st_mode & 0o077 == 0, "Unexpected socket ownership or permissions")
                self.owned[grant.path] = info
        except BaseException:
            self.crash()
            raise

    def expect(self, reply):
        check(self.control.poll(10) and self.control.recv() == reply, "Helper failed: " + reply)

    def change(self, operation, name=None):
        # Persist decisions in the controller across a helper restart.
        if operation == "revoke":
            del self.grants[name]
        else:
            self.online = operation == "online"
        self.control.send((operation, name))
        self.expect(operation)

    def crash(self):
        if self.process.is_alive():
            self.process.kill()
        self.process.join(timeout=5)
        check(self.process.exitcode is not None, "Helper still running")
        self.control.close()

    def unlink(self, path):
        check(os.path.samestat(self.owned[path], path.lstat()), "Substituted socket")
        path.unlink()
        del self.owned[path]

    def recover(self):
        check(not self.process.is_alive(), "Refusing to replace a running helper")
        for path in list(self.owned):
            self.unlink(path)
        self.start()

    def close(self):
        if self.process.is_alive():
            self.control.send(("shutdown", None))
            self.process.join(timeout=5)
            if self.process.is_alive():
                self.crash()
        self.control.close()
        for path in list(self.owned):
            self.unlink(path)
