# Ryoiki

## Version control

Prefer Jujutsu (`jj`) for version control in this repository, including
`jj status`, `jj diff`, and `jj log`. Use Git directly when the user requests
it or when `jj` doesn’t support the operation.

## Supervised development

For work tracked in Linear, use the issue and its latest comments as the
source of truth. Check existing work and linked pull requests before
starting. Leave completed issues alone unless the maintainer reopens them.

1. Read the [README](README.md) and [architecture](docs/architecture.md).
   Record the scope, exclusions and verification plan in Linear. Get the
   maintainer’s approval before implementation and for architectural decisions.
   An issue status alone grants no approval.
2. Fetch `main@origin` and create a dedicated jj workspace on the Mac, or
   resume the one recorded for this issue. Keep unrelated changes intact.
   Run the checks below and `mise run test:integration`. Record results and
   the tested commit in Linear.
3. Get explicit approval to publish a draft PR and request independent
   review. Push only the intended bookmark with `jj git push` and verify
   that the remote head matches the tested commit. If authentication fails,
   stop and report it. Never recreate commits through a hosting API.
4. Open or update the draft against `main`. Have a fresh agent review the
   diff and tests independently. Resolve findings and repeat verification
   and review whenever the head changes.
5. Wait for the GitHub Actions `check` job to pass and for explicit human
   merge approval in chat for the reviewed head. Recheck the head before
   merging. Never enable auto-merge or bypass branch protections.
6. Verify the merge on remote `main` and its CI results before marking the
   issue Done. Clean up only the workspaces and bookmarks created for the
   task once their work is safely merged.

Keep private issue identifiers, links and discussion out of public branch
names, commits, files and PRs. Write a public summary of the technical
change. Link to the PR from Linear and record decisions, review findings
and any remaining work there.

## Development

See [Architecture](docs/architecture.md) for the design decisions and open
questions about workspace and container management.

Use `mise install --locked` to install the pinned development tools. The Swift
compiler and macOS SDK come from Xcode.

Run `mise run check` before committing. It checks formatting, runs SwiftLint,
and executes the unit tests. Use `mise run format` to apply formatting and
`mise run test:integration` to check the built CLI.

## Source file headers

Use the [short Apache 2.0 header](https://www.apache.org/foundation/license-faq.html#apply)
for new Ryoiki source files, including tests and scripts.

```swift
// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0
```

- Use the file’s first publication year and the language’s comment syntax.
- Keep any shebang or `// swift-tools-version:` directive first.
- Preserve existing copyright notices and attribution. Only change the named
  owner when explicitly instructed.
- Skip generated files and third-party code.
