// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import ArgumentParser

@main
struct Ryoiki: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ryoiki",
        abstract: "Isolated development environments for jj workspaces and Git worktrees on macOS.",
        discussion: "Ryoiki is in development. Environment management is not available yet.",
        version: "0.1.0-dev",
        subcommands: [Status.self],
    )
}
