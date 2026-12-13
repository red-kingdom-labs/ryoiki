// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

@Test func `lookup cannot register and moves refresh the last verified path`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let workspace = try Workspace.discover(from: root)
        let state = directory.appending(path: "state")
        let registry = WorkspaceRegistry(directory: state)
        #expect(throws: WorkspaceIdentityError.self) { try registry.withWorkspace(workspace) { $0 } }
        #expect(try !entryExists(state.path))
        let first = try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
        #expect(try registry.withWorkspace(workspace) { $0 } == first)
        let moved = directory.appending(path: "moved")
        try FileManager.default.moveItem(at: root, to: moved)
        let current = try Workspace.discover(from: moved)
        #expect(try registry.withWorkspace(current) { $0 } == first)
        let replacement = try Workspace.discover(from: gitFixture(directory))
        #expect(throws: WorkspaceIdentityError.self) { try registry.withWorkspace(replacement) { $0 } }
        #expect(try !entryExists(root.appending(path: ".git/ryoiki-id").path))
        let second = try registry.withWorkspace(replacement, access: .registerIfNeeded) { $0 }
        #expect(first != second)
        #expect(try registry.withWorkspace(current) { $0 } == first)
        let claims = try registry.withStore(create: false) { try $0.claims() }
        #expect(claims.count == 2)
        #expect(claims.allSatisfy { !$0.pending })
    }
}

@Test func `saved jj evidence survives reopening the registry and sharing the target`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let extra = directory.appending(path: "extra")
        try fixtureCommand(root, "jj", "workspace", "add", extra.path)
        let state = directory.appending(path: "state")
        let registry = WorkspaceRegistry(directory: state)
        let workspace = try Workspace.discover(from: root)
        let sibling = try Workspace.discover(from: extra)
        let first = try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
        let second = try registry.withWorkspace(sibling, access: .registerIfNeeded) { $0 }
        #expect(first != second)
        try fixtureCommand(extra, "jj", "edit", "default@")
        let reopened = WorkspaceRegistry(directory: state)
        #expect(try reopened.withWorkspace(workspace) { $0 } == first)
        #expect(try reopened.withWorkspace(sibling) { $0 } == second)
    }
}

@Test func `registration cannot overwrite a marker or duplicate directory claims`() throws {
    try withDirectory { directory in
        let workspace = try Workspace.discover(from: gitFixture(directory))
        let registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
        let verification = try WorkspaceVerifier().verify(workspace, claims: [])
        let marker = try #require(verification.newMarker)
        let original = Data("unknown\n".utf8)
        try original.write(to: marker)
        #expect(throws: WorkspaceIdentityError.self) {
            try WorkspaceRegistry.install(verification.identity, at: marker)
        }
        #expect(try Data(contentsOf: marker) == original)
        let owner = verification.identity
        try registry.withStore(create: true) { store in
            try store.reserve(owner)
            let duplicate = WorkspaceIdentity(
                id: UUID(), directories: owner.directories, path: owner.path, name: nil, operation: nil,
            )
            #expect(throws: WorkspaceIdentityError.self) { try store.reserve(duplicate) }
            #expect(try store.claims().count == 1)
        }
    }
}

@Test(arguments: ["missing", "missing lock", "read-only", "corrupt", "future version"])
func `unavailable registries are never recreated`(_ damage: String) throws {
    try withDirectory { directory in
        let workspace = try Workspace.discover(from: gitFixture(directory))
        let state = directory.appending(path: "state")
        let registry = WorkspaceRegistry(directory: state)
        try registry.withStore(create: true) { _ in }
        let file = state.appending(path: "registry.sqlite3")
        switch damage {
        case "missing": try FileManager.default.removeItem(at: file)
        case "missing lock": try FileManager.default.removeItem(at: state.appending(path: "registration.lock"))
        case "read-only": try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        case "corrupt": try Data("invalid".utf8).write(to: file)
        default: try fixtureCommand(directory, "sqlite3", file.path, "PRAGMA user_version = 99")
        }
        #expect(throws: WorkspaceIdentityError.self) {
            try registry.withWorkspace(workspace, access: .registerIfNeeded) { _ in Issue.record("Selected an owner") }
        }
        #expect(try !entryExists(workspace.root.appending(path: ".git/ryoiki-id").path))
        if damage == "missing" {
            #expect(try !entryExists(file.path))
        }
    }
}

@Test func `unsafe registry paths refuse registration`() throws {
    try withDirectory { directory in
        let workspace = try Workspace.discover(from: gitFixture(directory))
        let state = directory.appending(path: "state")
        let link = directory.appending(path: "link")
        let files = FileManager.default
        try files.createDirectory(at: state, withIntermediateDirectories: false)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: state.path)
        try files.createSymbolicLink(at: link, withDestinationURL: state)
        for path in [state, link] {
            let registry = WorkspaceRegistry(directory: path)
            #expect(throws: WorkspaceIdentityError.self) {
                try registry.withWorkspace(workspace, access: .registerIfNeeded) { _ in Issue.record("Selected owner") }
            }
        }
        #expect(try files.contentsOfDirectory(atPath: state.path).isEmpty)
    }
}

@Test func `shared jj target rejects a restored sibling checkout file`() throws {
    try withDirectory { directory in
        let root = try jjFixture(directory)
        let extra = directory.appending(path: "extra")
        try fixtureCommand(root, "jj", "workspace", "add", extra.path)
        let registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
        let workspace = try Workspace.discover(from: root)
        let id = try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
        try fixtureCommand(extra, "jj", "edit", "default@")
        #expect(try registry.withWorkspace(workspace) { $0 } == id)
        let checkout = ".jj/working_copy/checkout"
        try Data(contentsOf: extra.appending(path: checkout)).write(to: root.appending(path: checkout))
        #expect(try Workspace.discover(from: root) == workspace)
        #expect(throws: WorkspaceIdentityError.self) { try registry.withWorkspace(workspace) { $0 } }
    }
}

@Test func `a missing owner lock cannot be recreated during an operation`() throws {
    try withDirectory { directory in
        let workspace = try Workspace.discover(from: gitFixture(directory))
        let state = directory.appending(path: "state")
        let registry = WorkspaceRegistry(directory: state)
        try registry.withWorkspace(workspace, access: .registerIfNeeded) { id in
            let lock = state.appending(path: "\(id.uuidString).lock")
            try FileManager.default.removeItem(at: lock)
            #expect(throws: WorkspaceIdentityError.self) {
                try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
            }
            #expect(try !entryExists(lock.path))
        }
    }
}

@Test func `stale discovery must not select the replacement at the same path`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let files = FileManager.default
        let sibling = directory.appending(path: "another")
        try files.createDirectory(at: sibling, withIntermediateDirectories: false)
        let other = try gitFixture(sibling)
        let registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
        let first = try Workspace.discover(from: root)
        let second = try Workspace.discover(from: other)
        let id = try registry.withWorkspace(second, access: .registerIfNeeded) { $0 }
        try files.moveItem(at: root, to: directory.appending(path: "retired"))
        try files.moveItem(at: other, to: root)
        #expect(throws: WorkspaceIdentityError.self) { try registry.withWorkspace(first) { $0 } }
        let current = try Workspace.discover(from: root)
        #expect(try registry.withWorkspace(current) { $0 } == id)
    }
}

@Test func `registration never installs its marker in a replacement directory`() throws {
    try withDirectory { directory in
        let root = try gitFixture(directory)
        let workspace = try Workspace.discover(from: root)
        let result = try WorkspaceVerifier().verify(workspace, claims: [])
        let marker = try #require(result.newMarker)
        let files = FileManager.default
        try files.moveItem(at: root, to: directory.appending(path: "retired"))
        _ = try gitFixture(directory)
        #expect(throws: WorkspaceIdentityError.self) {
            try WorkspaceRegistry.install(result.identity, at: marker)
        }
        #expect(try !entryExists(marker.path))
    }
}
