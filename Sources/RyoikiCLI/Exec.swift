// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import Foundation
import RyoikiCore

struct ExecCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "exec",
        abstract: "Run a command in this workspace's running container.",
        usage: "ryoiki exec -- <command> [<args> ...]",
        discussion: """
        Requires a valid root ryoiki.toml and a running container. Use 'ryoiki up' first.
        Commands start in /workspace with stdin, stdout and stderr attached and no TTY.
        Pass the executable and its arguments after --. For shell syntax, invoke sh -c explicitly.
        """,
    )

    @Argument(parsing: .postTerminator, help: "Executable and literal arguments inside the container.")
    var command: [String] = []

    func validate() throws {
        guard let executable = command.first, !executable.isEmpty else {
            throw ValidationError("Expected a command after '--'.")
        }
    }

    func run() throws {
        try EnvironmentManager().exec(command, from: .currentDirectory())
    }
}
