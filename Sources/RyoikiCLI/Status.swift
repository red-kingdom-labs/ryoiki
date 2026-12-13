// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import Foundation
import RyoikiCore

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show the current jj workspace or Git worktree.",
    )

    func run() throws {
        let workspace = try Workspace.discover(from: .currentDirectory())
        print("Root: \(workspace.root.path)")
        switch workspace.provider {
        case let .jujutsu(name):
            print("Provider: jj")
            print("Workspace: \(name)")
        case .git:
            print("Provider: git")
        }
    }
}
