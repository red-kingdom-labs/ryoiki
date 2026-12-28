# Ryoiki

## Source file headers

Start each new Ryoiki source file, including tests and scripts, with the
[short Apache 2.0 header](https://www.apache.org/foundation/license-faq.html#apply).

```swift
// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0
```

Use the file’s first publication year and the language’s comment syntax.
Keep any shebang or `// swift-tools-version:` directive first.
Preserve existing copyright notices and attribution. Skip generated files
and third-party code.

## Readability

Group related statements together. Use blank lines to separate distinct
steps within a function when doing so makes the flow easier to follow.
Prefer descriptive names that make each step self-explanatory.

Respect the idioms and formatting conventions of the language in use.

## Pull requests and commits

Use descriptive, imperative pull request titles and commit subjects.
Explain what changed and why in the pull request description so readers
can understand the change without access to an internal tracker. Link to
public GitHub issues when relevant.

Keep internal ticket IDs and links out of pull request titles, descriptions,
and commit messages. Branch names may include ticket IDs for automation.
Link back to the pull request from the internal tracker.
