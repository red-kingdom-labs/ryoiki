# Ryoiki

## Version control

Prefer Jujutsu (`jj`) for version control in this repository, including
`jj status`, `jj diff`, and `jj log`. Use Git directly when the user requests
it or when `jj` doesn’t support the operation.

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
