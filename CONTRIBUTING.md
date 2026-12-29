# Contributing to Ryoiki

From a checkout of `main`, follow [Build and test](README.md#build-and-test)
to set up Xcode and mise, run the checks, and try the CLI. The CLI currently
supports `--help`, `--version`, [`status`](README.md#finding-the-workspace),
and [`validate`](README.md#project-configuration).
The other workspace commands in the README describe the proposed interface.

Create a branch for one change. For changes to workspace identity or
data ownership, [discuss the design](#architectural-decisions) early.

## Everyday commands

Run these from the repository root. [`mise.toml`](mise.toml) defines the tasks.

| Command | Action |
| --- | --- |
| `mise run build` | Build the debug CLI at `.build/debug/ryoiki`. |
| `mise run test` | Build and run tests without a VM or container service. |
| `mise run test:container` | Run the [live container smoke test](#live-container-smoke-test) on Apple silicon. |
| `mise run lint` | Check `Package.swift`, `Sources`, and `Tests` with `swift-format lint --strict`. |
| `mise run format` | Apply automatic Swift fixes in place. Review the diff and rerun the checks. |
| `mise run proofs` | Verify the [Lean registry proofs and decision fixtures](docs/decisions/workspace-identity.md#reproducing-the-checks). |
| `mise run ci:lint` | Check GitHub Actions workflows with Arbitre and their shell scripts with ShellCheck. |
| `mise run ci:run` | [Run CI locally](#running-ci-locally) on a trusted checkout. |
| `mise run check` | Lint Swift and workflows, verify proofs and fixtures, then build and test without editing source files. |

To reproduce a formatting failure in a clean checkout, remove the spaces
around `=` in [the version declaration](Sources/RyoikiCore/Ryoiki.swift).
`mise run lint` reports a `[Spacing]` error with the file and line number
and exits nonzero. Run `mise run format` to fix it, then `mise run check`
to confirm the checks pass.

When changing tool versions in `mise.toml`, run `mise lock` to refresh
download URLs and checksums in [`mise.lock`](mise.lock). Commit both files.
CI uses `mise install --locked`. SwiftPM builds and tests use the versions
in [`Package.resolved`](Package.resolved).

## Code and tests

Keep argument parsing and terminal output in [RyoikiCLI](Sources/RyoikiCLI)
and reusable behavior in [RyoikiCore](Sources/RyoikiCore). Use descriptive
names and separate distinct steps with blank lines. The [Swift format
configuration](.swift-format) uses two spaces and a 100-column line length.

When behavior changes, use Swift Testing to add or update tests in
[RyoikiTests](Tests/RyoikiTests). For a bug fix, show that the regression
test fails before the fix and passes afterward.

- Test core behavior by importing `RyoikiCore` directly.
- For CLI changes, follow [CLITests.swift](Tests/RyoikiTests/CLITests.swift)
  and run the built executable. Check the exit status, stdout, and stderr
  separately for both successful and invalid invocations.
- Keep tests that start a VM or need a running container service in
  [RyoikiVirtualizationTests](Tests/RyoikiVirtualizationTests). The standard
  test task skips that target locally and in CI.

For documentation changes, follow the instructions from a fresh checkout.
Check relative links and compare command examples with the CLI’s output.

### Live container smoke test

On an Apple silicon Mac running macOS 26 or later, install
[Apple’s `container`](https://github.com/apple/container/releases) and make
sure it’s on `PATH`. Use a client and server from 1.4.1 through the latest
1.x release. [Version 1.4.1](https://github.com/apple/container/releases/tag/1.4.1)
introduced the `system status` JSON fields the adapter checks. We tested 1.7.1.

Before [upgrading](https://github.com/apple/container/blob/1.7.1/README.md#upgrade-or-downgrade),
run `container system stop`. **This stops all running containers.** If you
already upgraded and the old server is still running, stop it before
starting the installed version.

```sh
container system start
mise run test:container
```

The task sets `RYOIKI_TEST_CONTAINER=1` for the test process. Plain
`swift test` skips the live test unless you set that variable. The test
may pull `docker.io/library/alpine:3.22` and leave it cached. It creates,
starts, stops and deletes one disposable container, then checks that it’s
gone. It leaves the service running.

If cleanup fails, check `container list --all --format json` locally.
Match both the name `ryoiki-<uuid>` and the `io.ryoiki.container-id` label
to the test’s lowercase UUID before removing anything. The inventory can
include environment variables, so avoid sharing the full output.

## Running CI locally

When editing the [CI workflow](.github/workflows/ci.yml), run
`mise run ci:lint` and exercise the workflow with the Xcode release
in [`.xcode-version`](.xcode-version).

> [!WARNING]
> Review the code and actions before running local CI. The task disables
> Arbitre’s sandbox because macOS blocks SwiftPM from starting its own
> sandbox inside it. Workflow steps run with your user permissions.

Use `mise run ci:run` to simulate a push or `mise run ci:run --event pull_request`
to simulate a pull request. Arbitre uses a copy of the working tree,
including uncommitted changes.

## Architectural decisions

Explain routine implementation choices in the pull request description.
For decisions that future changes will depend on, open a public GitHub
issue or draft pull request before implementation. For example, what
evidence should Ryoiki require before attaching existing data to a moved
workspace?

Copy the [decision template](docs/decisions/template.md) to a descriptive
filename such as `docs/decisions/workspace-identity.md`. Describe the
context, proposed decision, alternatives, and consequences. Link the
record from the pull request.

Review the record with the maintainer in the pull request. Update it as
the design changes so the merged record captures the agreed decision.
If a later decision replaces it, link the two records to preserve the history.

## Pull requests

Use descriptive, imperative commit subjects and pull request titles
such as `Explain how to run CI locally`. Open the pull request against
`main`. Explain what changed and why, link relevant public GitHub issues,
and update any affected examples.

Run `mise run check` before requesting review. In a **Verification**
section of the pull request description, list the commands you ran and
their results. Explain any checks you skipped. For example, a change to
option handling might include these results.

- `mise run check` passed, including the invalid-option test.
- `.build/debug/ryoiki --unknown-option` exited nonzero, wrote the option
  name and help hint to stderr, and left stdout empty.

Reviewers use the verification notes to reproduce the change and compare
the behavior with the tests and documentation. Address feedback on the
same branch, rerun the checks, and update the notes before requesting
another review.

Keep private ticket IDs and links out of repository files, commits, and
pull request titles and descriptions. If you use an internal tracker,
link to the public pull request from there.

## License and attribution

Ryoiki uses the [Apache License 2.0](LICENSE). Preserve existing notices
and attribution. Start new Ryoiki source files, including tests and scripts,
with the [short header](AGENTS.md#source-file-headers).

```swift
// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0
```

Use the file’s first publication year and the language’s comment syntax.
Keep any shebang or `// swift-tools-version:` directive first. Skip
generated files and third-party code.
