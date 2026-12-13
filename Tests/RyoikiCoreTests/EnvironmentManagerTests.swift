// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
@testable import RyoikiCore
import Synchronization
import Testing

@Test func `racing up calls start once and subsequent calls resume the same container`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        let runtime = fixture.runtime
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            do {
                let registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
                let manager = EnvironmentManager(registry: registry, runtime: runtime)
                let result = try manager.up(from: root.appending(path: "dev"))
                #expect(result == .started(root) || result == .alreadyRunning(root))
            } catch {
                Issue.record(error)
            }
        }
        let spec = try #require(runtime.snapshot.spec)
        let manager = fixture.manager
        #expect(try manager.up(from: root) == .alreadyRunning(root))
        #expect(try manager.stop(from: root.appending(path: "dev")) == .stopped(root))
        #expect(try manager.stop(from: root) == .alreadyStopped(root))
        #expect(try manager.up(from: root) == .started(root))
        runtime.storage.withLock { $0.status = .stopped }
        #expect(try manager.up(from: root) == .started(root))
        #expect(runtime.snapshot.spec == spec)
        #expect(runtime.snapshot.mutations == ["build", "volume", "create", "start", "stop", "start", "start"])
    }
}

/// Probe the owner's file through an independent descriptor while the
/// runtime is inspecting the guest. Only lock contention counts as success.
private func expectLocked(_ file: URL) throws {
    let descriptor = open(file.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    let result = flock(descriptor, LOCK_EX | LOCK_NB)
    let code = errno
    #expect(result == -1 && code == EWOULDBLOCK)
}

@Test func `start and stop retain the owner lock through final inspection`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        try fixture.prepare()
        let owner = try fixture.registry.withWorkspace(fixture.workspace) { $0 }
        let lock = directory.appending(path: "state/\(owner.uuidString).lock")
        let observed = Mutex<[ContainerState]>([])
        fixture.runtime.storage.withLock { state in
            state.onInspection = { status in
                try expectLocked(lock)
                observed.withLock { $0.append(status) }
            }
        }

        let root = fixture.workspace.root
        #expect(try fixture.manager.up(from: root) == .started(root))
        #expect(observed.withLock { $0.last } == .running)
        #expect(try fixture.manager.stop(from: root) == .stopped(root))
        #expect(observed.withLock { $0.last } == .stopped)
        // Both commands must also release the lock for the next caller.
        let current = try fixture.registry.withWorkspace(fixture.workspace) { $0 }
        #expect(current == owner)
    }
}

@Test func `a stop waits for start while a sibling at the same revision makes progress`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        let sibling = directory.appending(path: "sibling", directoryHint: .isDirectory)
        try fixtureCommand(root, "git", "worktree", "add", "-q", "--detach", sibling.path, "HEAD")
        for file in ["ryoiki.toml", "dev"] {
            try FileManager.default.copyItem(at: root.appending(path: file), to: sibling.appending(path: file))
        }
        let other = FakeRuntime()
        other.storage.withLock {
            $0.fileID = "sibling"
            $0.backingPath = "/volumes/sibling.img"
        }
        let group = DispatchGroup()
        let storage = directory.appending(path: "state")
        fixture.runtime.storage.withLock { state in
            state.beforeStart = { runtime in
                // The first start is in progress. No deadlines or assumptions
                // about how quickly a runner can reach this point are needed.
                DispatchQueue.global().async(group: group) {
                    do {
                        let registry = WorkspaceRegistry(directory: storage)
                        let manager = EnvironmentManager(registry: registry, runtime: runtime)
                        #expect(try manager.stop(from: root) == .stopped(root))
                    } catch { Issue.record(error) }
                }
                let registry = WorkspaceRegistry(directory: storage)
                let manager = EnvironmentManager(registry: registry, runtime: other)
                let outcome = try manager.up(from: sibling)
                #expect(outcome == .started(sibling))
                #expect(other.snapshot.spec?.id != runtime.snapshot.spec?.id)
            }
        }
        let result = Result { try fixture.manager.up(from: root) }
        group.wait()
        #expect(try result.get() == .started(root))
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create", "start", "stop"])
        #expect(other.snapshot.status == .running)
    }
}

@Test func `stop never provisions and up reconstructs only a confirmed missing container`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        let manager = fixture.manager
        let runtime = fixture.runtime
        runtime.storage.withLock { $0.fault = "container" }
        #expect(try manager.stop(from: root) == .absent(root))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "state").path))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: ".git/ryoiki-id").path))
        runtime.storage.withLock { $0.fault = nil }
        try fixture.registry.withWorkspace(fixture.workspace, access: .registerIfNeeded) { _ in }
        #expect(try manager.stop(from: root) == .absent(root))
        #expect(runtime.snapshot.mutations.isEmpty)
        _ = try manager.up(from: root)
        let spec = try #require(runtime.snapshot.spec)
        runtime.storage.withLock {
            $0.spec = nil
            $0.status = .stopped
        }
        #expect(try manager.stop(from: root) == .absent(root))
        #expect(runtime.snapshot.mutations == ["build", "volume", "create", "start"])
        #expect(try manager.up(from: root) == .started(root))
        #expect(runtime.snapshot.spec == spec)
        #expect(runtime.snapshot.mutations == ["build", "volume", "create", "start", "create", "start"])
    }
}

@Test func `both commands require valid configuration but only up enforces requested limits`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        let manager = fixture.manager
        let config = root.appending(path: "ryoiki.toml")
        _ = try manager.up(from: root)
        try Data("[broken".utf8).write(to: config)
        #expect(throws: ConfigurationError.self) { try manager.up(from: root) }
        #expect(throws: ConfigurationError.self) { try manager.stop(from: root) }
        let edited = """
        [environment]
        containerfile = "dev/Containerfile"
        cpus = 4
        memory = "2GiB"
        """
        try Data(edited.utf8).write(to: config)
        #expect(throws: WorkspaceIdentityError.self) { try manager.up(from: root) }
        #expect(try manager.stop(from: root) == .stopped(root))
        #expect(throws: WorkspaceIdentityError.self) { try manager.up(from: root) }
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create", "start", "stop"])
    }
}

@Test(arguments: ["missing data", "mount", "owner", "marker", "inspection"])
func `ambiguous ownership or failed inspection blocks both commands`(fault: String) throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        _ = try fixture.manager.up(from: root)
        try fixture.runtime.storage.withLock { state in
            switch fault {
            case "missing data": state.volume = nil
            case "mount": state.spec?.mounts.removeLast()
            case "owner": state.spec?.token = "foreign"
            case "marker": try FileManager.default.removeItem(at: root.appending(path: ".git/ryoiki-id"))
            default: state.fault = "container"
            }
        }
        #expect(throws: (any Error).self) { try fixture.manager.stop(from: root) }
        #expect(throws: (any Error).self) { try fixture.manager.up(from: root) }
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create", "start"])
    }
}

@Test func `lost ownership during start cannot turn into a successful up or an absent stop`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        fixture.runtime.storage.withLock { state in
            state.beforeStart = { _ in
                try FileManager.default.removeItem(at: root.appending(path: ".git/ryoiki-id"))
            }
        }
        #expect(throws: WorkspaceIdentityError.self) { try fixture.manager.up(from: root) }
        #expect(fixture.runtime.snapshot.status == .running)
        #expect(throws: WorkspaceIdentityError.self) { try fixture.manager.stop(from: root) }
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create", "start"])
    }
}

@Test(arguments: ["start", "stop"], ["before", "after"])
func `command errors propagate and the next invocation observes the actual effect`(
    action: String, timing: String,
) throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        let manager = fixture.manager
        let runtime = fixture.runtime
        if action == "stop" {
            _ = try manager.up(from: root)
        }
        let fault = "\(timing) \(action)"
        runtime.storage.withLock { $0.fault = fault }
        let run = action == "start" ? manager.up : manager.stop
        #expect(throws: ContainerRuntimeError.unavailable(fault)) { try run(root) }
        #expect(runtime.snapshot.mutations.count { $0 == action } == 1)
        runtime.storage.withLock { $0.fault = nil }
        _ = try run(root)
        #expect(runtime.snapshot.mutations.count { $0 == action } == (timing == "before" ? 2 : 1))
        #expect(try fixture.lookup() == (action == "start" ? .running : .stopped))
    }
}

@Test(arguments: ["start", "stop"], ["ignored", "disappeared", "replaced", "uninspectable"])
func `success requires a fresh observation of the same resources and expected state`(
    action: String, fault: String,
) throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        let manager = fixture.manager
        let runtime = fixture.runtime
        try fixture.prepare()
        if action == "stop" {
            _ = try manager.up(from: root)
        }
        let previous = runtime.snapshot.mutations
        runtime.storage.withLock { $0.fault = fault }
        let run = action == "start" ? manager.up : manager.stop
        if fault == "replaced" {
            #expect(throws: WorkspaceIdentityError.self) { try run(root) }
        } else if fault == "uninspectable" {
            #expect(throws: ContainerRuntimeError.unavailable("container")) { try run(root) }
        } else {
            let id = try #require(runtime.snapshot.spec?.id)
            let target: ContainerState = action == "start" ? .running : .stopped
            let actual: ContainerState = fault == "ignored" ? runtime.snapshot.status : .missing
            #expect(throws: ContainerRuntimeError.unexpectedState(id, expected: target, observed: actual)) {
                try run(root)
            }
        }
        #expect(runtime.snapshot.mutations == previous + [action])
    }
}
