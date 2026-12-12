// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation

protocol WorkspaceProvider {
    var command: String { get }
    func resolve(at root: URL, run: CommandRunner) throws -> Workspace
}

extension WorkspaceProvider {
    func checkRoot(_ output: String, expected root: URL) throws {
        // Remove only the command's line ending. Spaces can be part of the path.
        let path = output.hasSuffix("\n") ? String(output.dropLast()) : output
        guard path.hasPrefix("/"), URL(filePath: path).physicalDirectory?.path == root.path else {
            throw WorkspaceError.providerFailed(command, "Expected workspace root \(root.path).")
        }
    }
}

struct GitProvider: WorkspaceProvider {
    let command = "git"

    func resolve(at root: URL, run: CommandRunner) throws -> Workspace {
        let output = try run(command, ["rev-parse", "--show-toplevel"], root)
        try checkRoot(output, expected: root)
        return Workspace(root: root, provider: .git)
    }
}

struct JJProvider: WorkspaceProvider {
    let command = "jj"
    /// Reading one operation also avoids merging concurrent operations during discovery.
    private let options = ["--ignore-working-copy", "--at-op=@", "--no-pager", "--color", "never", "workspace"]

    private struct Entry: Decodable {
        let root: String
        let name: String
    }

    func resolve(at root: URL, run: CommandRunner) throws -> Workspace {
        let output = try run(command, options + ["root"], root)
        try checkRoot(output, expected: root)

        // Ask jj for current candidates before reading potentially stale sibling roots.
        // Explicit methods avoid user template aliases. A shared commit still needs a root match.
        let entryTemplate = #""{\"root\":" ++ self.root().escape_json() ++ ",\"name\":" ++ json(self.name()) ++ "}\n""#
        let template = "if(self.target().current_working_copy(), \(entryTemplate))"
        let list = try run(command, options + ["list", "-T", template], root)
        let decoder = JSONDecoder()
        var names: [String] = []
        for line in list.split(separator: "\n") {
            guard let entry = try? decoder.decode(Entry.self, from: Data(line.utf8)),
                  entry.root.hasPrefix("/"), !entry.name.isEmpty
            else {
                throw WorkspaceError.providerFailed(command, "Invalid workspace list output.")
            }
            if URL(filePath: entry.root).physicalDirectory?.path == root.path {
                names.append(entry.name)
            }
        }
        guard names.count == 1, let name = names.first else {
            throw WorkspaceError.providerFailed(
                command,
                "Expected one workspace for \(root.path), found \(names.count).",
            )
        }
        return Workspace(root: root, provider: .jujutsu(name: name))
    }
}
