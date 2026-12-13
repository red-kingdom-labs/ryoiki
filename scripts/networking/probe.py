# Copyright 2026 Duncan Hill
# SPDX-License-Identifier: Apache-2.0

"""Run the two-workspace networking experiment on a Mac."""

import os
import socket
import sys
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path

from fixture import Helper, check, certificates, origin
from guests import Guest, image, worktrees


def scenario(directory, blue, green, helper, barrier):
    with ThreadPoolExecutor(max_workers=1) as pool:
        first = pool.submit(blue.allowed, "/together")
        green.allowed("/together")
        first.result()

    # An idle TCP client that never starts TLS must not stall another fetch.
    with socket.create_connection(("127.0.0.1", helper.grants[blue.name].port), timeout=5):
        blue.allowed()
    blue.expect("|200|000", {60}, trust=False)
    print("PASS simultaneous verified HTTPS and untrusted issuer rejection", flush=True)

    for guest, peer in ((blue, green), (green, blue)):
        guest.expect("|403|000", {22, 56}, host=peer.hostname)
        guest.execute("sh", "-ec",
                      'printf "\\n[network]\\nallow = [\\"%s\\"]\\n" "$1" >> /workspace/ryoiki.toml',
                      "edit", peer.hostname)
        guest.expect("|403|000", {22, 56}, host=peer.hostname)
        guest.expect("|403|000", {22, 56}, host="denied.test")
        guest.expect("|403|000", {22, 56}, host=guest.hostname + ":8443")
        guest.allowed()
    print("PASS independent grants despite checkout edits", flush=True)

    left = helper.grants[blue.name].path
    right = helper.grants[green.name].path
    saved = directory / "saved.sock"
    left.rename(saved)
    try:
        blue.unavailable(green.hostname)
        green.allowed()
        # Present the sibling's live socket at precisely the expected path.
        right.rename(left)
        try:
            blue.expect("|421|000", {22, 56}, host=green.hostname)
        finally:
            left.rename(right)
    finally:
        saved.rename(left)
    blue.allowed()
    green.allowed()
    print("PASS missing and substituted socket paths", flush=True)

    blue.interrupt(lambda: helper.change("offline"))
    for guest in (blue, green):
        guest.expect("|503|000", {22, 56})
    helper.crash()
    helper.recover()
    blue.expect("|503|000", {22, 56})
    helper.change("online")
    blue.allowed()
    green.allowed()
    print("PASS simulated VPN loss interrupted the stream and new requests recovered", flush=True)

    blue.interrupt(helper.crash)
    check(left.is_socket() and right.is_socket(), "Expected stale sockets")
    blue.unavailable(green.hostname)
    green.unavailable()
    helper.recover()
    blue.allowed()
    green.allowed()
    print("PASS helper crash, stale sockets and restart with guests still running", flush=True)

    blue.interrupt(lambda: helper.change("revoke", blue.name))
    blue.unavailable()
    green.allowed()
    helper.crash()
    helper.recover()
    blue.unavailable()
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(green.allowed, "/through-stop")
        barrier.wait(timeout=12)
        blue.stop()
        barrier.wait(timeout=12)
        pending.result()
    green.allowed()
    print("PASS revocation and stop left the sibling usable", flush=True)


def main(cli):
    check(os.getuid() != 0, "Run this fixture as a regular user")
    os.umask(0o077)
    # Keep fixture commits, hooks and the index independent of the caller's Git repo.
    for key in list(os.environ):
        if key.startswith("GIT_"):
            del os.environ[key]
    os.environ.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    with tempfile.TemporaryDirectory(prefix="ryoiki-net-", dir="/private/tmp") as tmp, ExitStack() as stack:
        directory = Path(tmp)
        roots = worktrees(directory, cli)
        built = stack.enter_context(image(roots[0]))
        names = [root.name for root in roots]
        certificates(directory, names)
        barrier = threading.Barrier(2)
        grants = {name: stack.enter_context(origin(directory, name, barrier)) for name in names}
        helper = Helper(directory, grants)
        helper.start()
        stack.callback(helper.close)
        guests = [stack.enter_context(Guest(root, grants[root.name], built).running(directory))
                  for root in roots]
        scenario(directory, *guests, helper, barrier)
    print("PASS verified removal of test guests and image")


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve(strict=True))
