// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

private func check(_ root: URL, _ owners: WorkspaceIdentity...) throws -> WorkspaceVerification {
    try WorkspaceVerifier().verify(Workspace.discover(from: root), claims: owners.map {
        WorkspaceClaim(identity: $0, pending: false)
    })
}

private func mark(_ root: URL, _ owner: WorkspaceIdentity? = nil) throws -> WorkspaceIdentity {
    let result = try owner.map { try check(root, $0) } ?? check(root)
    let url = try #require(result.newMarker)
    try WorkspaceLayout.markerData(result.identity.id).write(to: url, options: .withoutOverwriting)
    return result.identity
}

@Test func `git worktrees keep separate owners through moves and path reuse`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let blue = directory.appending(path: "blue")
        let green = directory.appending(path: "green")
        try fixtureCommand(root, "git", "worktree", "add", "--detach", blue.path, "HEAD")
        let primary = try mark(root)
        let linked = try mark(blue, primary)
        #expect(primary.id != linked.id)
        #expect(primary.directories.repository == linked.directories.repository)
        #expect(primary.directories.metadata != linked.directories.metadata)
        try fixtureCommand(root, "git", "checkout", "--detach")
        #expect(try check(root, linked, primary).identity == primary)
        try fixtureCommand(root, "git", "worktree", "move", blue.path, green.path)
        let moved = try check(green, linked, primary).identity
        #expect(moved.id == linked.id)
        #expect(moved.path == green.path)
        try fixtureCommand(root, "git", "worktree", "add", "--detach", blue.path, "HEAD")
        let replacement = try mark(blue, moved)
        #expect(replacement.id != linked.id)
        #expect(throws: WorkspaceIdentityError.self) { try check(green, linked) }
    }
}

@Test func `stale git registration and copied markers refuse attachment`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let linked = directory.appending(path: "linked")
        let moved = directory.appending(path: "moved")
        let files = FileManager.default
        try fixtureCommand(root, "git", "worktree", "add", "--detach", linked.path, "HEAD")
        let owner = try mark(linked)
        try files.moveItem(at: linked, to: moved)
        #expect(throws: WorkspaceIdentityError.self) { try check(moved, owner) }
        try fixtureCommand(root, "git", "worktree", "repair", moved.path)
        #expect(try check(moved, owner).identity.id == owner.id)
        let primary = try mark(root)
        let copy = directory.appending(path: "copy")
        try files.copyItem(at: root, to: copy)
        #expect(throws: WorkspaceIdentityError.self) { try check(copy, primary) }
        #expect(throws: WorkspaceIdentityError.self) { try check(copy) }
    }
}

@Test func `missing invalid and symlinked markers never start fresh`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let owner = try mark(root)
        let marker = root.appending(path: ".git/ryoiki-id")
        let saved = directory.appending(path: "saved")
        let files = FileManager.default
        try files.moveItem(at: marker, to: saved)
        #expect(throws: WorkspaceIdentityError.self) { try check(root, owner) }
        try Data("ryoiki-v2 \(owner.id)\n".utf8).write(to: marker)
        #expect(throws: WorkspaceIdentityError.self) { try check(root, owner) }
        try files.removeItem(at: marker)
        try files.createSymbolicLink(at: marker, withDestinationURL: saved)
        #expect(throws: WorkspaceIdentityError.self) { try check(root, owner) }
    }
}

@Test func `jj workspace keeps owner through new commits and rename but not replacement`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let blue = directory.appending(path: "blue")
        try fixtureCommand(root, "jj", "workspace", "add", "--name", "blue", blue.path)
        let owner = try mark(blue)
        try fixtureCommand(blue, "jj", "new")
        try fixtureCommand(blue, "jj", "workspace", "rename", "jade")
        let renamed = try check(blue, owner).identity
        #expect(renamed.name == "jade")
        #expect(renamed.id == owner.id)
        #expect(renamed.operation != owner.operation)
        try fixtureCommand(root, "jj", "workspace", "forget", "jade")
        try FileManager.default.moveItem(at: blue, to: directory.appending(path: "retired"))
        try fixtureCommand(root, "jj", "workspace", "add", "--name", "jade", blue.path)
        #expect(try mark(blue, renamed).id != renamed.id)
    }
}

@Test func `shared JJ targets require saved evidence and reject swaps`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let blue = directory.appending(path: "blue")
        let red = directory.appending(path: "red")
        try fixtureCommand(root, "jj", "workspace", "add", "--name", "blue", blue.path)
        try fixtureCommand(root, "jj", "workspace", "add", "--name", "red", red.path)
        let owner = try mark(blue)
        try fixtureCommand(red, "jj", "edit", "blue@")
        #expect(throws: WorkspaceIdentityError.self) { try check(red, owner) }
        #expect(try check(blue, owner).identity == owner)
        let files = FileManager.default
        let spare = directory.appending(path: "spare")
        let workspace = try Workspace.discover(from: blue)
        let saved = try #require(owner.operation)
        var swapped = false
        let verifier = WorkspaceVerifier { command, arguments, location in
            let result = try runCommand(command, arguments, in: location)
            if arguments.contains("--at-op=\(saved)") {
                // The saved name is correct, but both workspaces still share
                // the same operation after a swap on disk.
                try files.moveItem(at: blue, to: spare)
                try files.moveItem(at: red, to: blue)
                try files.moveItem(at: spare, to: red)
                swapped = true
            }
            return result
        }
        #expect(throws: WorkspaceIdentityError.self) {
            try verifier.verify(workspace, claims: [WorkspaceClaim(identity: owner, pending: false)])
        }
        #expect(swapped)
        #expect(throws: WorkspaceIdentityError.self) { try check(red, owner) }
        #expect(throws: WorkspaceIdentityError.self) { try check(blue, owner) }
    }
}

@Test func `jj operation must stay stable and shared history must be conclusive`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let owner = try mark(root)
        let workspace = try Workspace.discover(from: root)
        let claims = [WorkspaceClaim(identity: owner, pending: false)]
        var reads = 0
        let racing = WorkspaceVerifier { command, args, directory in
            if args.contains("op") {
                reads += 1
                if reads > 1 {
                    return String(repeating: "a", count: 128)
                }
            }
            return try runCommand(command, args, in: directory)
        }
        #expect(throws: WorkspaceIdentityError.self) { try racing.verify(workspace, claims: claims) }
        let red = directory.appending(path: "red")
        try fixtureCommand(root, "jj", "workspace", "add", "--name", "red", red.path)
        try fixtureCommand(red, "jj", "edit", "default@")
        let saved = try #require(owner.operation)
        for answer in ["", "\"red\"\n", "\"red\"\n\"default\"\n"] {
            let ambiguous = WorkspaceVerifier { command, args, directory in
                if args.contains("--at-op=\(saved)") {
                    return answer
                }
                return try runCommand(command, args, in: directory)
            }
            #expect(throws: WorkspaceIdentityError.self) { try ambiguous.verify(workspace, claims: claims) }
        }
    }
}

@Test func `replaced local metadata or provider cannot claim a known root`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let owner = try mark(root)
        #expect(throws: WorkspaceIdentityError.self) { try check(root, owner, owner) }
        let files = FileManager.default
        let working = root.appending(path: ".jj/working_copy")
        let saved = directory.appending(path: "original")
        try files.moveItem(at: working, to: saved)
        try files.copyItem(at: saved, to: working)
        #expect(throws: WorkspaceIdentityError.self) { try check(root, owner) }
        try files.moveItem(at: root.appending(path: ".jj"), to: directory.appending(path: "retired"))
        #expect(try Workspace.discover(from: root).provider == .git)
        #expect(throws: WorkspaceIdentityError.self) { try check(root, owner) }
    }
}

@Test func `replacing only checkout bytes during jj verification must fail`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let other = directory.appending(path: "other")
        try fixtureCommand(root, "jj", "workspace", "add", other.path)
        let owner = try mark(root)
        let saved = try #require(owner.operation)
        try fixtureCommand(other, "jj", "edit", "default@")
        let workspace = try Workspace.discover(from: root)
        let checkout = ".jj/working_copy/checkout"
        var replaced = false
        let verifier = WorkspaceVerifier { command, arguments, location in
            let result = try runCommand(command, arguments, in: location)
            if arguments.contains("--at-op=\(saved)") {
                let bytes = try Data(contentsOf: other.appending(path: checkout))
                let file = try FileHandle(forWritingTo: root.appending(path: checkout))
                defer { try? file.close() }
                try file.truncate(atOffset: 0)
                try file.write(contentsOf: bytes)
                replaced = true
            }
            return result
        }
        #expect(throws: WorkspaceIdentityError.self) {
            try verifier.verify(workspace, claims: [WorkspaceClaim(identity: owner, pending: false)])
        }
        #expect(replaced)
    }
}

@Test func `restoring jj metadata during Git inspection invalidates the owner`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let metadata = root.appending(path: ".jj")
        let saved = directory.appending(path: "saved")
        let files = FileManager.default
        try files.moveItem(at: metadata, to: saved)
        let owner = try mark(root)
        let workspace = try Workspace.discover(from: root)
        #expect(workspace.provider == .git)
        let verifier = WorkspaceVerifier { command, arguments, location in
            let result = try runCommand(command, arguments, in: location)
            if arguments.starts(with: ["worktree", "list"]) {
                try files.moveItem(at: saved, to: metadata)
            }
            return result
        }
        #expect(throws: WorkspaceIdentityError.self) {
            try verifier.verify(workspace, claims: [WorkspaceClaim(identity: owner, pending: false)])
        }
        #expect(try Workspace.discover(from: root).provider == .jujutsu(name: "default"))
    }
}

@Test func `reoccupying the old path during move verification blocks reuse`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let owner = try mark(root)
        let moved = directory.appending(path: "moved")
        let files = FileManager.default
        try files.moveItem(at: root, to: moved)
        let workspace = try Workspace.discover(from: moved)
        #expect(try check(moved, owner).identity.id == owner.id)
        var reads = 0
        let verifier = WorkspaceVerifier { command, arguments, location in
            let result = try runCommand(command, arguments, in: location)
            if arguments.contains("op") {
                reads += 1
                if reads == 2 {
                    try files.createDirectory(at: root, withIntermediateDirectories: false)
                }
            }
            return result
        }
        #expect(throws: WorkspaceIdentityError.self) {
            try verifier.verify(workspace, claims: [WorkspaceClaim(identity: owner, pending: false)])
        }
        #expect(reads == 2)
    }
}

@Test func `changing Git common directory during inspection blocks reuse`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let linked = directory.appending(path: "linked")
        try fixtureCommand(root, "git", "worktree", "add", "--detach", linked.path, "HEAD")
        let owner = try mark(linked)
        let workspace = try Workspace.discover(from: linked)
        let layout = try WorkspaceLayout(workspace, run: runCommand)
        let pointer = layout.marker.deletingLastPathComponent().appending(path: "commondir")
        let other = directory.appending(path: "other")
        try fixtureCommand(directory, "git", "init", "-q", other.path)
        let changed = Data("\(other.path)/.git\n".utf8)
        let verifier = WorkspaceVerifier { command, arguments, location in
            let result = try runCommand(command, arguments, in: location)
            if arguments.starts(with: ["worktree", "list"]) {
                try changed.write(to: pointer)
            }
            return result
        }
        #expect(throws: WorkspaceIdentityError.self) {
            try verifier.verify(workspace, claims: [WorkspaceClaim(identity: owner, pending: false)])
        }
        #expect(try Data(contentsOf: pointer) == changed)
    }
}
