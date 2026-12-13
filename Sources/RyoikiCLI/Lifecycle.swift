// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import Foundation
import RyoikiCore

struct UpCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "up",
        abstract: "Start or resume this workspace's container.",
        discussion: """
        Requires a valid ryoiki.toml at the workspace root. On first use this builds the project's \
        Containerfile with the working copy as context. Only run in trusted projects. \
        Success means the container is running. Hooks and services are not started.
        """,
    )

    func run() throws {
        try print(EnvironmentManager().up(from: .currentDirectory()).message)
    }
}

struct StopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Stop this workspace's container and keep its data.",
        discussion: """
        Requires a valid ryoiki.toml at the workspace root. Succeeds if the container is \
        already stopped or absent. Does not run shutdown hooks.
        """,
    )

    func run() throws {
        try print(EnvironmentManager().stop(from: .currentDirectory()).message)
    }
}

private extension EnvironmentOutcome {
    var message: String {
        switch self {
        case let .started(root): "Container running for \(root.path)"
        case let .alreadyRunning(root): "Container already running for \(root.path)"
        case let .stopped(root): "Container stopped for \(root.path)"
        case let .alreadyStopped(root): "Container already stopped for \(root.path)"
        case let .absent(root): "No container for \(root.path)"
        }
    }
}
