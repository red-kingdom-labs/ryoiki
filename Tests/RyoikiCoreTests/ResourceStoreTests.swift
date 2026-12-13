// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

@Test(arguments: [false, true])
func `migration retains active and pending owners and rolls back on conflict`(_ conflict: Bool) throws {
    try withDirectory { directory in
        let state = directory.appending(path: "state")
        let registry = WorkspaceRegistry(directory: state)
        let workspace = try Workspace.discover(from: gitFixture(directory))
        let owner = try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
        let pending = try Workspace.discover(from: jjFixture(directory))
        let claims = try registry.withStore(create: false) { store in
            try store.reserve(WorkspaceVerifier().verify(pending, claims: store.claims()).identity)
            return try store.claims()
        }
        let file = state.appending(path: "registry.sqlite3")
        func sql(_ text: String) throws -> String {
            try fixtureCommand(directory, "sqlite3", file.path, text).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Version one has the same owners table, without any resource records.
        _ = try sql((conflict ? "" : "DROP TABLE resources; ") + "PRAGMA user_version = 1")
        if conflict {
            #expect(throws: WorkspaceIdentityError.self) { try registry.withStore(create: false) { _ in } }
            #expect(try sql("PRAGMA user_version") == "1")
            #expect(try sql("SELECT count(*) FROM owners") == "2")
            return
        }
        try registry.withStore(create: false) { store in
            let migrated = try store.claims()
            #expect(migrated.count == 2)
            for claim in claims {
                #expect(migrated.contains { $0.identity == claim.identity && $0.pending == claim.pending })
            }
            #expect(try store.resources(for: owner) == nil)
            let resources = EnvironmentResources(
                owner: owner, token: UUID(), source: workspace.root.path, buildFile: "/project/Containerfile",
            )
            try store.reserve(resources)
            #expect(throws: WorkspaceIdentityError.self) { try store.reserve(resources) }
            let candidate = claims.first(where: \.pending)
            let inactive = try #require(candidate)
            let invalid = EnvironmentResources(
                owner: inactive.identity.id, token: UUID(), source: pending.root.path,
                buildFile: "/other/Containerfile",
            )
            #expect(throws: WorkspaceIdentityError.self) { try store.reserve(invalid) }
            try store.recordImage("first", for: resources)
            #expect(throws: WorkspaceIdentityError.self) { try store.recordImage("other", for: resources) }
        }
        #expect(try sql("PRAGMA user_version") == "2")
        #expect(try registry.withWorkspace(workspace) { $0 } == owner)
        let record = try registry.withStore(create: false) { try $0.resources(for: owner) }
        #expect(record?.digest == "first")
    }
}

@Test func `an alternate data volume path cannot expose the private registry`() throws {
    try withDirectory { directory in
        let root = directory.appending(path: "outer")
        let state = root.appending(path: "state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        // On the startup disk macOS gives the same directory two physical paths.
        let alias = URL(filePath: "/System/Volumes/Data" + root.path)
        guard let alternate = alias.physicalDirectory, alternate.path != root.path else { return }
        try #require(try WorkspaceLayout.directoryID(alternate) == WorkspaceLayout.directoryID(root))
        let registry = WorkspaceRegistry(directory: state)
        #expect(throws: WorkspaceIdentityError.self) { try registry.verifySource(alternate) }
        let outer = WorkspaceRegistry(directory: alternate)
        #expect(throws: WorkspaceIdentityError.self) { try outer.verifySource(state) }
    }
}
