# Two workspaces, one networking helper

Can two guests use a single Mac process to fetch different private packages
without sharing access? Run this opt-in experiment from a trusted checkout.
It needs an Apple silicon Mac on macOS 26 or later, the [development
tools](../README.md#developing-ryoiki), Git, Python 3.9 or later, OpenSSL
and a running Apple container service and builder. The first build needs
network access for Alpine 3.23, curl and socat.

```sh
container system status
container builder status
mise run test:network
```

The task builds Ryoiki, creates two disposable Git worktrees at one commit
and checks both with `ryoiki status`. The [fixture](../scripts/networking/probe.py)
then uses Apple's CLI directly. It creates two guests with `--network none`,
each with its own checkout and a single host socket. No VPN, root privileges,
system trust changes or host routing changes are needed.

```text
Blue guest   curl → localhost:18181 → blue.sock  ┐                 ┌→ blue.test
                                                 ├→ one Mac helper ┤
Green guest  curl → localhost:18181 → green.sock ┘                 └→ green.test
```

Both guests use the same loopback port. Socat relays bytes to the mounted
socket. Curl authenticates the HTTPS proxy and presents a temporary client
certificate. The [helper](../scripts/networking/helper.py) checks the exact
certificate for that listener and accepts only a CONNECT request for its
assigned hostname on port 443. It connects to a fixed loopback origin.
Curl verifies the origin certificate inside that tunnel.

The test controller generates one-day certificates outside the worktrees
and passes only each guest's identity and the public test CA via stdin.
The host decides the grants. Anyone able to use a guest's identity and
socket can exercise that grant. The experiment assumes a trusted Mac user
and isolates workloads at the workspace level.

## What a passing run demonstrates

| Probe | Required result |
| --- | --- |
| Concurrent fetches | Both origins wait for the other request before replying. Each guest reads its own payload. A stalled TLS handshake leaves the origin available. An untrusted issuer fails TLS verification. |
| Grant boundaries | The helper returns 403 for a sibling destination, another name or a different port. Editing the mounted configuration cannot grant access. |
| Socket substitution | Removing a socket breaks that path. Moving the sibling's live socket into its place gives 421 for the wrong client identity even when the requested host matches that listener. |
| Simulated VPN loss | The test controller switches the helper offline. Requests get 503 even after helper restart. Restoring access permits new requests. |
| Helper crash | A killed process leaves stale sockets. Both guests fail until the controller checks the socket identities, removes the stale entries and restarts the helper. Neither guest restarts. |
| Revocation and stop | Revoking blue closes its listener and survives helper restart. A green request spans the verified stop of blue and a fresh request still works. |

For VPN loss, helper crash and revocation, the test waits until curl receives
the first byte of a response with a known length. It requires an incomplete
transfer or receive error. Before acknowledging revocation or a simulated
outage, the helper waits for both directions of each affected relay to
stop. Bytes already sent may still arrive. New requests may recover.
The helper never replays an interrupted request.

Expect seven `PASS` lines, ending with verified guest and image removal.
The fixture checks container labels, image identity and exact mounts
before deletion. It leaves the service, builder and build cache alone.
If interrupted, use the printed guest IDs and image tag to inspect only
this run's resources. Verify the `org.ryoiki.network-test` labels and
mounts before manual cleanup. Treat leftover test directories and
containers as sensitive until removed.

## Limits and next decision

The simulated outage is a change in helper state. The test does not measure
VPN detection, actual private DNS, AWS Client VPN policy or arbitrary TCP
and UDP traffic. The temporary Python process and explicit curl options
exercise a design candidate. Applications still need proxy support.

Ryoiki's [runtime](../Sources/RyoikiCore/AppleContainerPreparation.swift)
currently verifies a working copy and a persistent data volume. This
fixture uses a different mount set and does not call `ryoiki up`, `exec`
or `stop` for these guests. The test controller explicitly revokes the
grant before stopping a guest. Detecting external stops, preserving
revocation across controller loss and supporting existing containers
remain open. Image pulls and build steps have their own network path.

For a production trial, consider one unprivileged helper per user, running
only while authorized workspaces need it. Bind each socket and expiring
identity to the verified workspace owner. Require consent on the Mac outside
the checkout. On restart, verify live ownership and policy before restoring
any grant. Keep the existing mount checks strict and account for the socket
as a separate resource.
