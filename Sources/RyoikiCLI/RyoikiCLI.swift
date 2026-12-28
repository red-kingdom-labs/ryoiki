// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import RyoikiCore

@main
struct RyoikiCLI: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "ryoiki",
    abstract: "Manage isolated Linux development environments for macOS workspaces.",
    version: Ryoiki.version,
    subcommands: [Status.self, Validate.self]
  )
}

struct Status: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Show the physical root of the current workspace."
  )

  func run() throws {
    print(try WorkspaceDiscovery.findRoot())
  }
}

struct Validate: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Check the current workspace configuration and Containerfile path."
  )

  func run() throws {
    let workspace = try WorkspaceConfiguration.load()
    print("Valid configuration at \(workspace.root).")
  }
}
