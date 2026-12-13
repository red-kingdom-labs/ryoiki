// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
@testable import RyoikiCore
import Testing

private func temporaryState() throws -> URL {
    let parent = try #require(FileManager.default.temporaryDirectory.physicalDirectory)
    let directory = parent.appending(path: "registry \(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

@Test(arguments: [false, true])
func `process death leaves an unusable pending claim`(_ installMarker: Bool) async throws {
    let directory = try temporaryState()
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = try gitFixture(directory)
    let state = directory.appending(path: "state")
    await #expect(processExitsWith: .exitCode(17)) { [root = root as URL, state = state as URL, installMarker] in
        let workspace = try Workspace.discover(from: root)
        let result = try WorkspaceVerifier().verify(workspace, claims: [])
        try WorkspaceRegistry(directory: state).withStore(create: true) { store in
            try store.reserve(result.identity)
            if installMarker, let marker = result.newMarker {
                try WorkspaceRegistry.install(result.identity.id, at: marker)
            }
            _exit(17)
        }
    }
    let workspace = try Workspace.discover(from: root)
    let registry = WorkspaceRegistry(directory: state)
    #expect(throws: WorkspaceIdentityError.self) {
        try registry.withWorkspace(workspace, access: .registerIfNeeded) { _ in Issue.record("Adopted pending owner") }
    }
    let claims = try registry.withStore(create: false) { try $0.claims() }
    #expect(claims.count == 1)
    #expect(claims.first?.pending == true)
    #expect(try entryExists(root.appending(path: ".git/ryoiki-id").path) == installMarker)
}

private struct Race: Codable, Sendable {
    let directory: URL
    let root: URL
    let sibling: URL
    let state: URL
    static let count = 4

    func run(index: Int) throws {
        alarm(20)
        let registry = WorkspaceRegistry(directory: state)
        let workspace = try Workspace.discover(from: root)
        try Data().write(to: directory.appending(path: "ready-\(index)"))
        for peer in 0 ..< Self.count {
            while try !entryExists(directory.appending(path: "ready-\(peer)").path) {
                usleep(10000)
            }
        }
        try registry.withWorkspace(workspace, access: .registerIfNeeded) { id in
            // A second simultaneous entrant would fail this exclusive write.
            let occupied = directory.appending(path: "occupied")
            try Data().write(to: occupied, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: occupied) }
            let other = try Workspace.discover(from: sibling)
            try registry.withWorkspace(other, access: .registerIfNeeded) { siblingID in
                guard id != siblingID else { _exit(2) }
            }
            try Data(id.uuidString.utf8).write(to: directory.appending(path: "result-\(index)"))
        }
    }
}

@Test func `racing processes share one owner and serialize only their workspace`() async throws {
    let directory = try temporaryState()
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = try gitFixture(directory)
    let sibling = directory.appending(path: "sibling")
    try fixtureCommand(root, "git", "worktree", "add", "--detach", sibling.path, "HEAD")
    let state = directory.appending(path: "state")
    let race = Race(directory: directory, root: root, sibling: sibling, state: state)
    await withTaskGroup(of: Void.self) { group in
        for index in 0 ..< Race.count {
            group.addTask {
                await #expect(processExitsWith: .success) { [race = race as Race, index = index as Int] in
                    do {
                        try race.run(index: index)
                    } catch {
                        let result = race.directory.appending(path: "result-\(index)")
                        try Data(String(describing: error).utf8).write(to: result)
                        _exit(1)
                    }
                }
            }
        }
    }
    let ids = try (0 ..< Race.count).map { index in
        let output = try String(contentsOf: directory.appending(path: "result-\(index)"), encoding: .utf8)
        return try #require(UUID(uuidString: output), "Process \(index) returned \(output)")
    }
    #expect(Set(ids).count == 1)
    let claims = try WorkspaceRegistry(directory: state).withStore(create: false) { try $0.claims() }
    #expect(claims.count == 2)
    #expect(claims.allSatisfy { !$0.pending })
}
