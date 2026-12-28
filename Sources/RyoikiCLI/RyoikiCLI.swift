// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import RyoikiCore

@main
struct RyoikiCLI: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "ryoiki",
    abstract: "Manage isolated Linux development environments for macOS workspaces.",
    version: Ryoiki.version
  )
}
