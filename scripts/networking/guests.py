# Copyright 2026 Duncan Hill
# SPDX-License-Identifier: Apache-2.0

"""Own only this run's image, worktrees and network-disabled Apple guests."""

import json
import os
import select
import subprocess
import uuid
from contextlib import contextmanager

from fixture import check

LABEL = "org.ryoiki.network-test"


def run(*args, cwd=None, data=None, timeout=40):
    return subprocess.run(args, cwd=cwd, input=data, stdout=subprocess.PIPE, check=True,
                          timeout=timeout).stdout.decode().strip()


def worktrees(directory, cli):
    left, right = directory / "blue", directory / "green"
    run("git", "init", "-q", "-b", "main", left)
    (left / "ryoiki.toml").write_text('[environment]\ncontainerfile = "Containerfile"\n')
    (left / "Containerfile").write_text("FROM alpine:3.23\nRUN apk add --no-cache curl socat\n")
    run("git", "add", "Containerfile", "ryoiki.toml", cwd=left)
    run("git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
        "commit", "-qm", "Network test", cwd=left)
    run("git", "worktree", "add", "-q", "--detach", right, "HEAD", cwd=left)
    revision = run("git", "rev-parse", "HEAD", cwd=left)
    for root in (left, right):
        check(run("git", "rev-parse", "HEAD", cwd=root) == revision, "Revision mismatch")
        status = run(cli, "status", cwd=root)
        check(status == f"Root: {root}\nProvider: git", f"Unexpected workspace: {status}")
    return left, right


@contextmanager
def image(root):
    tag = "localhost/ryoiki-network:" + uuid.uuid4().hex
    token = uuid.uuid4().hex
    print("Test image", tag, flush=True)

    def inventory():
        images = json.loads(run("container", "image", "list", "--format", "json"))
        return [item for item in images if item["configuration"]["name"] == tag]

    def identity():
        entry, = inventory()
        variant, = entry["variants"]
        check(variant["config"]["config"]["Labels"][LABEL] == token, "Unexpected image owner")
        return entry["configuration"]["descriptor"]["digest"]

    check(not inventory(), "Test image already exists")
    run("container", "build", "--file", root / "Containerfile", "--tag", tag,
        "--label", f"{LABEL}={token}", root, timeout=240)
    digest = identity()
    try:
        yield tag, digest
    finally:
        check(identity() == digest, "Test image changed")
        run("container", "image", "delete", tag)
        check(not inventory(), "Test image still present")


class Guest:
    def __init__(self, root, grant, image):
        self.name = root.name
        self.hostname = grant.hostname
        self.id = "ryoiki-network-" + self.name + "-" + uuid.uuid4().hex
        self.token = uuid.uuid4().hex
        self.tag, self.digest = image
        self.mounts = {"/workspace": str(root), "/run/proxy.sock": str(grant.path)}

    def verify(self):
        entry, = json.loads(run("container", "inspect", self.id))
        cfg = entry["configuration"]
        mounts = cfg["mounts"]
        check(entry["id"] == cfg["id"] == self.id and cfg["labels"][LABEL] == self.token
              and cfg["image"]["descriptor"]["digest"] == self.digest
              and cfg["image"]["reference"] == self.tag
              and len(mounts) == len(self.mounts)
              and all("virtiofs" in m["type"] and not m["options"] for m in mounts)
              and {m["destination"]: m["source"] for m in mounts} == self.mounts
              and not cfg["networks"] and not cfg["publishedPorts"] and not cfg["publishedSockets"],
              "Unexpected container or mount: " + self.id)

    def execute(self, *args, data=b""):
        return run("container", "exec", "--interactive", "--", self.id, *args, data=data)

    @contextmanager
    def running(self, directory):
        print("Test guest", self.id, flush=True)
        volumes = []
        for dst, src in self.mounts.items():
            volumes.extend(["--volume", f"{src}:{dst}"])
        run("container", "create", "--name", self.id, "--label", f"{LABEL}={self.token}",
            "--network", "none", "--cpus", "1", "--memory", "256MiB", *volumes, self.tag,
            "socat", "TCP4-LISTEN:18181,bind=127.0.0.1,reuseaddr,fork",
            "UNIX-CONNECT:/run/proxy.sock")
        try:
            self.verify()
            run("container", "start", self.id)
            self.verify()
            self.execute("sh", "-ec", 'test -S /run/proxy.sock && test -z "$(ip route)"')
            # Provision test identities through stdin, outside the writable checkout.
            key = (directory / (self.name + ".key")).read_bytes()
            cert = (directory / (self.name + ".crt")).read_bytes()
            self.execute("sh", "-ec", "umask 077; cat > /run/client.pem", data=cert + key)
            self.execute("sh", "-ec", "cat > /run/ca.crt", data=(directory / "ca.crt").read_bytes())
            yield self
        finally:
            self.verify()
            run("container", "delete", "--force", self.id)
            entries = json.loads(run("container", "list", "--all", "--format", "json"))
            check(all(e["configuration"]["id"] != self.id for e in entries), "Guest still present")

    def stop(self):
        self.verify()
        run("container", "stop", self.id)
        entry, = json.loads(run("container", "inspect", self.id))
        check(entry["status"]["state"] == "stopped", "Guest did not stop")

    def curl(self, path="/", host=None, trust=True):
        return [
            "container", "exec", "--", self.id, "curl", "-q", "--no-buffer", "-fsS",
            "--max-time", "18", "--connect-timeout", "5",
            "--proxy", "https://127.0.0.1:18181", "--noproxy", "",
            "--proxy-cacert", "/run/ca.crt", "--proxy-cert", "/run/client.pem",
            *(["--cacert", "/run/ca.crt"] if trust else []),
            "--write-out", "|%{http_connect}|%{http_code}", f"https://{host or self.hostname}{path}",
        ]

    def expect(self, response, codes, **args):
        result = subprocess.run(self.curl(**args), capture_output=True, text=True, timeout=30)
        check(result.stdout == response and result.returncode in codes,
              f"{self.name} expected {response!r} and exit {codes}, received "
              f"{result.stdout!r} and exit {result.returncode}: {result.stderr}")

    def allowed(self, path="/"):
        self.expect(self.name + "|200|200", {0}, path=path)

    def unavailable(self, host=None):
        # No CONNECT or origin status. A failed Apple CLI invocation cannot pass.
        self.expect("|000|000", {7, 35, 56}, host=host)

    def interrupt(self, action):
        # Wait for actual receipt in the guest before cutting the connection.
        with subprocess.Popen(self.curl(path="/hold"), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as client:
            try:
                check(select.select([client.stdout], [], [], 12)[0], "No HTTPS response")
                first = os.read(client.stdout.fileno(), 1)
                check(first == self.name[0].encode(), f"Expected partial payload, got {first!r}")
                action()
                rest, errors = client.communicate(timeout=10)
            finally:
                if client.poll() is None:
                    client.kill()
            check(rest == b"|200|200" and client.returncode in {18, 56},
                  f"Expected interrupted HTTPS, received {rest!r} ({client.returncode}) {errors!r}")
