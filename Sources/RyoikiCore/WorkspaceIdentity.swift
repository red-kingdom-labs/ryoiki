// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation

package enum WorkspaceIdentityError: Error, CustomStringConvertible {
    case unregistered(String)
    case refused(String)

    package var description: String {
        switch self {
        case let .unregistered(path): "No registered workspace at \(path)."
        case let .refused(reason): "Cannot verify workspace ownership. \(reason)"
        }
    }
}

/// Only the local directories are exclusive. Siblings share a repository.
struct WorkspaceDirectories: Codable, Equatable {
    let root: String
    let metadata: String
    let repository: String
    let workingCopy: String?

    func overlaps(_ other: Self) -> Bool {
        root == other.root || metadata == other.metadata ||
            (workingCopy != nil && workingCopy == other.workingCopy)
    }
}

struct WorkspaceIdentity: Codable, Equatable {
    let id: UUID
    let directories: WorkspaceDirectories
    let path: String
    let name: String?
    let operation: String?

    var description: String {
        "\(id) at \(path) (\(name ?? "Git"))"
    }
}

struct WorkspaceClaim {
    let identity: WorkspaceIdentity
    let pending: Bool
}

struct WorkspaceVerification {
    let identity: WorkspaceIdentity
    /// Only a verified fresh checkout may receive a marker.
    let newMarker: URL?
}

struct WorkspaceVerifier {
    var run: CommandRunner = runCommand

    func verify(_ workspace: Workspace, claims: [WorkspaceClaim]) throws -> WorkspaceVerification {
        let root = workspace.root
        let before = try operation(for: workspace)
        guard try Workspace.discover(from: root, run: run) == workspace else {
            throw WorkspaceIdentityError.refused("Workspace changed at \(root.path).")
        }

        let layout = try WorkspaceLayout(workspace, run: run)
        let marker = try layout.readMarker()
        let matches = claims.filter {
            $0.identity.id == marker || $0.identity.directories.overlaps(layout.directories)
        }
        let owner = try existingOwner(workspace, layout, marker, matches)
        let operation = try verifiedOperation(workspace, before, owner)
        // A directory swap does not change the shared jj operation. Recheck
        // local evidence after the last subprocess has returned.
        if before != nil {
            let current = try WorkspaceLayout(workspace, run: run)
            guard current == layout, try current.readMarker() == marker else {
                throw WorkspaceIdentityError.refused("Workspace changed during verification at \(root.path).")
            }
        } else if try entryExists(root.appending(path: ".jj").path) {
            // A checkout can become colocated during Git's layout queries
            // without any change to its root or Git directory.
            throw WorkspaceIdentityError.refused("Workspace provider changed at \(root.path).")
        }
        if let owner {
            try verifyMove(of: owner, to: workspace)
        }
        let identity = WorkspaceIdentity(
            id: owner?.id ?? UUID(), directories: layout.directories, path: root.path,
            name: workspace.jjName, operation: operation,
        )
        return WorkspaceVerification(identity: identity, newMarker: owner == nil ? layout.marker : nil)
    }

    private func existingOwner(
        _ workspace: Workspace, _ layout: WorkspaceLayout, _ marker: UUID?, _ matches: [WorkspaceClaim],
    ) throws -> WorkspaceIdentity? {
        if matches.isEmpty, marker == nil {
            return nil
        }
        let path = workspace.root.path
        let name = workspace.jjName
        guard matches.count == 1, let claim = matches.first, !claim.pending,
              claim.identity.id == marker, claim.identity.directories == layout.directories,
              (claim.identity.name == nil) == (name == nil)
        else {
            let owners = matches.map(\.identity.description).joined(separator: ", ")
            throw WorkspaceIdentityError.refused(
                "Conflicting or incomplete registration at \(path) (\(name ?? "Git")). " +
                    "Marker \(marker?.uuidString ?? "missing"). Claims [\(owners)].",
            )
        }
        return claim.identity
    }

    /// Check vacancy after all provider queries, just before accepting the move.
    private func verifyMove(of owner: WorkspaceIdentity, to workspace: Workspace) throws {
        let path = workspace.root.path
        let name = workspace.jjName
        if owner.path != path {
            guard owner.name == name, try !entryExists(owner.path) else {
                throw WorkspaceIdentityError.refused(
                    "Cannot confirm move of \(owner.description) to \(path) (\(name ?? "Git")).",
                )
            }
        }
    }

    private func operation(for workspace: Workspace) throws -> String? {
        guard workspace.jjName != nil else { return nil }
        let result = try run("jj", [
            "--ignore-working-copy", "--at-op=@", "--no-pager", "--color", "never",
            "op", "log", "-n", "1", "-G", "-T", "self.id()",
        ], workspace.root)
        guard result.wholeMatch(of: /[a-f0-9]{128}/) != nil else {
            throw WorkspaceIdentityError.refused("Invalid jj operation at \(workspace.root.path).")
        }
        return result
    }

    private func verifiedOperation(
        _ workspace: Workspace, _ before: String?, _ owner: WorkspaceIdentity?,
    ) throws -> String? {
        guard let name = workspace.jjName, let before else { return nil }
        let root = workspace.root
        let candidates = try names(at: "@", root: root)
        let saved: String
        if candidates == [name] {
            saved = before
        } else {
            // The root alone can identify the wrong sibling after a directory swap.
            guard candidates.count > 1, candidates.contains(name), Set(candidates).count == candidates.count,
                  let owner, owner.name == name, let previous = owner.operation,
                  previous.wholeMatch(of: /[a-f0-9]{128}/) != nil,
                  try names(at: previous, root: root) == [name]
            else {
                throw WorkspaceIdentityError.refused(
                    "Ambiguous jj workspace \(name) at \(root.path). No unique saved pairing.",
                )
            }
            saved = previous
        }
        guard try operation(for: workspace) == before else {
            throw WorkspaceIdentityError.refused("The jj operation changed at \(root.path).")
        }
        return saved
    }

    private func names(at operation: String, root: URL) throws -> [String] {
        let result = try run("jj", [
            "--ignore-working-copy", "--at-op=\(operation)", "--no-pager", "--color", "never",
            "workspace", "list", "-T", #"if(self.target().current_working_copy(), json(self.name()) ++ "\n")"#,
        ], root)
        return try result.split(separator: "\n").map { line in
            guard let name = try? JSONDecoder().decode(String.self, from: Data(line.utf8)), !name.isEmpty else {
                throw WorkspaceIdentityError.refused("Invalid jj workspace name at \(root.path).")
            }
            return name
        }
    }
}

private extension Workspace {
    var jjName: String? {
        if case let .jujutsu(name) = provider {
            return name
        }
        return nil
    }
}
