// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

func withDirectory(_ body: (URL) throws -> Void) throws {
    let files = FileManager.default
    let parent = try #require(files.temporaryDirectory.physicalDirectory)
    let root = parent.appending(path: "workspace \(UUID())")
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    try body(root)
}

@Test func `a closer Git worktree wins over an enclosing jj workspace`() throws {
    try withDirectory { root in
        let inner = root.appending(path: "inner")
        let nested = inner.appending(path: "one/two")
        try FileManager.default.createDirectory(at: root.appending(path: ".jj"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: inner.appending(path: ".git"))

        let workspace = try Workspace.discover(from: nested) { command, arguments, directory in
            #expect(command == "git")
            #expect(arguments == ["rev-parse", "--show-toplevel"])
            #expect(directory.path == inner.path)
            return "\(inner.path)\n"
        }
        #expect(workspace.root.path == inner.path)
        #expect(workspace.provider == .git)
    }
}

@Test func `colocated jj failures do not fall back to Git`() throws {
    try withDirectory { root in
        for marker in [".git", ".jj"] {
            try FileManager.default.createDirectory(
                at: root.appending(path: marker),
                withIntermediateDirectories: false,
            )
        }
        let failure = WorkspaceError.providerFailed("jj", "unavailable")
        #expect(throws: failure) {
            try Workspace.discover(from: root) { command, _, _ in
                #expect(command == "jj")
                throw failure
            }
        }
    }
}

@Test func `an inaccessible directory stops discovery before an outer checkout`() throws {
    try withDirectory { root in
        let files = FileManager.default
        let inner = root.appending(path: "private")
        try files.createDirectory(at: inner, withIntermediateDirectories: false)
        try Data().write(to: root.appending(path: ".git"))
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: inner.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inner.path) }

        do {
            _ = try Workspace.discover(from: inner) { _, _, _ in
                Issue.record("Unexpected provider invocation")
                return root.path
            }
            Issue.record("Expected an inspection error")
        } catch let WorkspaceError.cannotInspect(marker, _) {
            #expect(marker.deletingLastPathComponent().path == inner.path)
        }
    }
}

@Test func `git must confirm the candidate root`() throws {
    try withDirectory { root in
        for output in ["", "relative", root.deletingLastPathComponent().path] {
            #expect(throws: WorkspaceError.self) {
                try GitProvider().resolve(at: root) { _, _, _ in output }
            }
        }
    }
}

@Test func `jj matches a single physical root using structured metadata`() throws {
    try withDirectory { root in
        let alias = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let workspace = try JJProvider().resolve(at: root) { command, arguments, _ in
            #expect(command == "jj")
            #expect(arguments.contains("--ignore-working-copy"))
            if arguments.last == "root" {
                return alias.path + "\n"
            }
            #expect(arguments.contains("list"))
            #expect(arguments.contains("-T"))
            return """
            {"root":"/other","name":"default"}
            {"root":"\(root.path)","name":"feature"}
            """
        }
        #expect(workspace.provider == .jujutsu(name: "feature"))
    }
}

@Test func `jj rejects malformed missing and duplicate matches`() throws {
    try withDirectory { root in
        let match = #"{"root":"\#(root.path)","name":"default"}"#
        let other = #"{"root":"/other","name":"default"}"#
        for list in ["", other, "invalid", "\(match)\n\(match)", "\(match)\ninvalid"] {
            #expect(throws: WorkspaceError.self) {
                try JJProvider().resolve(at: root) { _, arguments, _ in
                    arguments.last == "root" ? root.path : list
                }
            }
        }
    }
}

@Test func `replacing the checkout during provider discovery fails`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let other = directory.appending(path: "other")
        try fixtureCommand(directory, "git", "init", "-q", other.path)
        let files = FileManager.default
        let retired = directory.appending(path: "retired")
        #expect(throws: WorkspaceError.self) {
            try Workspace.discover(from: root) { command, args, location in
                let result = try runCommand(command, args, in: location)
                try files.moveItem(at: root, to: retired)
                try files.moveItem(at: other, to: root)
                return result
            }
        }
        #expect(try entryExists(retired.path))
    }
}

@Test func `a nearer checkout appearing during discovery stops selection`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let nested = root.appending(path: "subdir")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        #expect(throws: WorkspaceError.self) {
            try Workspace.discover(from: nested) { command, args, location in
                let result = try runCommand(command, args, in: location)
                try fixtureCommand(nested, "git", "init", "-q")
                return result
            }
        }
        #expect(try Workspace.discover(from: nested).root.path == nested.path)
    }
}

@Test func `a nested caller must still belong to its discovered owner`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let nested = root.appending(path: "subdir")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let workspace = try Workspace.discover(from: nested)
        let registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
        let id = try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
        let outer = try Workspace.discover(from: root)
        #expect(try registry.withWorkspace(outer) { $0 } == id)
        try fixtureCommand(nested, "git", "init", "-q")
        #expect(throws: WorkspaceIdentityError.self) { try registry.withWorkspace(workspace) { $0 } }
        #expect(try registry.withWorkspace(outer) { $0 } == id)
    }
}
