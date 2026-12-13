// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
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

@Test func `a stop waits for start while a sibling at the same revision makes progress`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        let sibling = directory.appending(path: "sibling", directoryHint: .isDirectory)
        try fixtureCommand(root, "git", "worktree", "add", "-q", "--detach", sibling.path, "HEAD")
        for file in ["ryoiki.toml", "dev"] {
            try FileManager.default.copyItem(at: root.appending(path: file), to: sibling.appending(path: file))
        }
        let runtime = fixture.runtime
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        runtime.storage.withLock { state in
            state.beforeStart = {
                started.signal()
                try #require(resume.wait(timeout: .now() + 15) == .success)
            }
        }
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            do {
                let registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
                let manager = EnvironmentManager(registry: registry, runtime: runtime)
                #expect(try manager.up(from: root) == .started(root))
            } catch { Issue.record(error) }
        }
        defer {
            resume.signal()
            group.wait()
        }
        try #require(started.wait(timeout: .now() + 15) == .success)
        DispatchQueue.global().async(group: group) {
            do {
                let registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
                let manager = EnvironmentManager(registry: registry, runtime: runtime)
                #expect(try manager.stop(from: root) == .stopped(root))
            } catch { Issue.record(error) }
        }
        let other = FakeRuntime()
        other.storage.withLock {
            $0.fileID = "sibling"
            $0.backingPath = "/volumes/sibling.img"
        }
        let manager = EnvironmentManager(registry: fixture.registry, runtime: other)
        #expect(try manager.up(from: sibling) == .started(sibling))
        #expect(other.snapshot.spec?.id != runtime.snapshot.spec?.id)
        resume.signal()
        group.wait()
        #expect(runtime.snapshot.mutations == ["build", "volume", "create", "start", "stop"])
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
            state.beforeStart = {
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
