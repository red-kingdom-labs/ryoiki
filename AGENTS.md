# Ryoiki

## Version control

Prefer Jujutsu (`jj`) for version control in this repository, including
`jj status`, `jj diff`, and `jj log`. Use Git directly when the user requests
it or when `jj` doesn’t support the operation.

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
