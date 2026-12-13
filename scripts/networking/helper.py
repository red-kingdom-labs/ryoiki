# Copyright 2026 Duncan Hill
# SPDX-License-Identifier: Apache-2.0

"""One temporary Mac helper. Only the fixture controller can change grants."""

import asyncio
import socket
import ssl
import sys
from contextlib import suppress
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Grant:
    path: Path
    client: bytes
    hostname: str
    port: int


async def copy_stream(reader, writer):
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()


class Listener:
    def __init__(self, grant, online):
        self.grant = grant
        self.online = online
        self.revoked = False
        self.connections = set()

    async def bind(self, context):
        # Bind explicitly so an occupied path fails. The controller checks
        # identity before unlinking, even on versions with automatic cleanup.
        options = {"cleanup_socket": False} if sys.version_info >= (3, 13) else {}
        with socket.socket(socket.AF_UNIX) as sock:
            sock.bind(str(self.grant.path))
            self.server = await asyncio.start_unix_server(
                self.accept, sock=sock.dup(), ssl=context, ssl_handshake_timeout=5,
                limit=8192, **options,
            )

    async def change(self, operation):
        if operation in ("shutdown", "revoke"):
            self.revoked = True
            self.server.close()
        elif operation in ("offline", "online"):
            self.online = operation == "online"
            if self.online:
                return
        else:
            raise ValueError(operation)

        # Cancellation is asynchronous. Wait for accept() to unwind both
        # relay directions before the controller can observe the acknowledgement.
        pending = tuple(self.connections)
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)

    async def accept(self, reader, writer):
        task = asyncio.current_task()
        self.connections.add(task)
        try:
            await asyncio.wait_for(self.serve(reader, writer), timeout=30)
        except (OSError, asyncio.TimeoutError, asyncio.IncompleteReadError,
                asyncio.LimitOverrunError):
            # A failed handshake, a partial request or a closed peer ends this connection.
            pass
        finally:
            self.connections.remove(task)
            writer.close()

    async def serve(self, reader, writer):
        request = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=5)
        target = f"CONNECT {self.grant.hostname}:443 HTTP/1.1".encode()
        peer = writer.get_extra_info("ssl_object").getpeercert(binary_form=True)
        if peer != self.grant.client:
            writer.write(b"HTTP/1.1 421 Misdirected Request\r\n\r\n")
            await writer.drain()
            return
        if self.revoked or request.split(b"\r\n", 1)[0] != target:
            writer.write(b"HTTP/1.1 403 Forbidden\r\n\r\n")
            await writer.drain()
            return
        if not self.online:
            writer.write(b"HTTP/1.1 503 Unavailable\r\n\r\n")
            await writer.drain()
            return

        # Only the host's fixed mapping is dialed. Never forward a supplied address.
        upstream, remote = await asyncio.open_connection("127.0.0.1", self.grant.port)
        pipes = []
        try:
            writer.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
            await writer.drain()
            pipes = [asyncio.create_task(copy_stream(reader, remote)),
                     asyncio.create_task(copy_stream(upstream, writer))]
            await asyncio.wait(pipes, return_when=asyncio.FIRST_COMPLETED)
        finally:
            remote.close()
            for pipe in pipes:
                pipe.cancel()
            await asyncio.gather(*pipes, return_exceptions=True)


async def run(control, grants, directory, online):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(directory / "proxy.crt", directory / "proxy.key")
    context.load_verify_locations(directory / "ca.crt")
    context.verify_mode = ssl.CERT_REQUIRED
    listeners = {name: Listener(grant, online) for name, grant in grants.items()}
    for listener in listeners.values():
        await listener.bind(context)
    control.send("ready")

    loop = asyncio.get_running_loop()
    while True:
        operation, name = await loop.run_in_executor(None, control.recv)
        affected = [listeners[name]] if operation == "revoke" else listeners.values()
        await asyncio.gather(*(listener.change(operation) for listener in affected))
        if operation == "shutdown":
            return
        control.send(operation)


def serve(control, grants, directory, online):
    with control, suppress(EOFError):
        asyncio.run(run(control, grants, directory, online))
