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
        do {
            let workspace = try Workspace.discover(from: .currentDirectory())
            print("Root: \(workspace.root.path)")
            switch workspace.provider {
            case let .jujutsu(name):
                print("Provider: jj")
                print("Workspace: \(name)")
            case .git:
                print("Provider: git")
            }
        } catch let error as WorkspaceError {
            throw StatusError(error: error)
        }
    }
}

private struct StatusError: Error, CustomStringConvertible {
    let error: WorkspaceError

    var description: String {
        switch error {
        case .notFound:
            "No jj workspace or Git worktree found."
        case let .cannotInspect(marker, reason):
            "Cannot inspect \(marker.path). \(reason)"
        case let .providerFailed(provider, reason):
            "\(provider) workspace discovery failed. \(reason)"
        }
    }
}
