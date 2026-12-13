// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Synchronization
import Testing

private final class FakeRuntime: PreparationRuntime, Sendable {
    struct Storage: Sendable {
        var mutations: [String] = []
        var fault: String?
        var context: String?
        var file: String?
        var image: Labeled<String>?
        var volume: Labeled<VolumeIdentity>?
        var spec: ContainerSpec?
        var status = ContainerState.stopped
        var digest = "original"
        var backingPath = "/volumes/data.img"

        func check(_ operation: String) throws {
            if fault == operation {
                throw ContainerRuntimeError.unavailable(operation)
            }
        }
    }

    let storage = Mutex(Storage())
    var snapshot: Storage {
        storage.withLock { $0 }
    }

    func validate(_: ContainerSpec) {}

    func image(_: String) throws -> Labeled<String>? {
        let state = snapshot
        try state.check("image")
        return state.image
    }

    func volume(_: String) throws -> Labeled<VolumeIdentity>? {
        let state = snapshot
        try state.check("volume")
        return state.volume
    }

    func container(_: String) throws -> ObservedContainer? {
        let state = snapshot
        try state.check("container")
        guard let spec = state.spec else { return nil }
        return ObservedContainer(state: state.status, spec: spec, digest: state.digest, backingPath: state.backingPath)
    }

    func build(context: String, file: String, tag _: String, token: String) throws {
        try storage.withLock { state in
            try state.check("before build")
            state.mutations.append("build")
            state.context = context
            state.file = file
            state.image = Labeled(token: token, value: state.digest)
            if state.fault == "lost marker" {
                try FileManager.default.removeItem(atPath: context + "/.git/ryoiki-id")
            }
            if state.fault == "changed configuration" {
                try Data().write(to: URL(filePath: context + "/ryoiki.toml"))
            }
            try state.check("after build")
        }
    }

    func createVolume(_: String, token: String) throws {
        try storage.withLock { state in
            try state.check("before volume")
            state.mutations.append("volume")
            let identity = VolumeIdentity(source: state.backingPath, created: "today")
            state.volume = Labeled(token: token, value: identity)
            try state.check("after volume")
        }
    }

    func create(_ spec: ContainerSpec) throws {
        try storage.withLock { state in
            try state.check("before create")
            state.mutations.append("create")
            state.spec = spec
            if state.fault == "wrong mount" {
                state.backingPath = "/different.img"
            }
            try state.check("after create")
        }
    }
}

private struct Fixture {
    let workspace: Workspace
    let registry: WorkspaceRegistry
    let runtime = FakeRuntime()
    let environment: ProjectConfiguration.Environment

    init(_ directory: URL) throws {
        let root = try gitFixture(directory)
        let config = """
        [environment]
        containerfile = "dev/Containerfile"
        cpus = 2
        memory = "1GiB"
        """
        try Data(config.utf8).write(to: root.appending(path: "ryoiki.toml"))
        try FileManager.default.createDirectory(at: root.appending(path: "dev"), withIntermediateDirectories: false)
        try Data("FROM test".utf8).write(to: root.appending(path: "dev/Containerfile"))
        workspace = try Workspace.discover(from: root)
        registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
        environment = try ProjectConfiguration.load(for: workspace).environment
    }

    @discardableResult
    func prepare() throws -> ContainerState {
        try registry.withContainer(for: workspace, preparing: environment, using: runtime) { _, state in state }
    }

    func lookup() throws -> ContainerState {
        try registry.withContainer(for: workspace, using: runtime) { _, state in state }
    }
}

@Test func `preparation serializes racing callers and preserves running containers`() throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        let runtime = fixture.runtime
        let root = fixture.workspace.root
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            do {
                let registry = WorkspaceRegistry(directory: directory.appending(path: "state"))
                let workspace = try Workspace.discover(from: root)
                let environment = try ProjectConfiguration.load(for: workspace).environment
                let state = try registry
                    .withContainer(for: workspace, preparing: environment, using: runtime) { _, state in
                        state
                    }
                #expect(state == .stopped)
            } catch {
                Issue.record(error)
            }
        }
        let observed = runtime.snapshot
        let spec = try #require(observed.spec)
        #expect(observed.context == fixture.workspace.root.path)
        #expect(observed.file == fixture.workspace.root.path + "/dev/Containerfile")
        #expect(spec.memoryBytes == 1 << 30)
        #expect(spec.cpus == 2)
        #expect(spec.entrypoint == "/bin/sh" && spec.useInit)
        #expect(spec.workdir == "/workspace")
        #expect(spec.mounts == [
            .init(source: fixture.workspace.root.path, destination: "/workspace"),
            .init(volume: "\(spec.id)-data", destination: "/data"),
        ])
        #expect(spec.image == "localhost/ryoiki:\(spec.id)")
        #expect(spec.token == observed.image?.token && spec.token == observed.volume?.token)
        runtime.storage.withLock { $0.status = .running }
        try Data("changed".utf8).write(to: fixture.workspace.root.appending(path: "dev/Containerfile"))
        #expect(try fixture.prepare() == .running)
        #expect(try fixture.lookup() == .running)
        #expect(runtime.snapshot.mutations == ["build", "volume", "create"])
    }
}

@Test(arguments: ["before build", "after build", "before volume", "after volume", "before create", "after create"])
func `interrupted preparation retries without duplicates`(_ point: String) throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        fixture.runtime.storage.withLock { $0.fault = point }
        #expect(throws: ContainerRuntimeError.self) { try fixture.prepare() }
        fixture.runtime.storage.withLock { $0.fault = nil }
        let before = fixture.runtime.snapshot.mutations
        let state = try fixture.lookup()
        #expect(state == (point == "after create" ? .stopped : .missing))
        #expect(fixture.runtime.snapshot.mutations == before)
        #expect(try fixture.prepare() == .stopped)
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create"])
    }
}

@Test(arguments: ["container", "image", "volume", "foreign image", "foreign volume"])
func `unavailable inventory or occupied names prevent first use`(_ failure: String) throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        fixture.runtime.storage.withLock { state in
            state.fault = failure
            if failure == "foreign image" {
                state.image = Labeled(token: nil, value: "foreign")
            }
            if failure == "foreign volume" {
                state.volume = Labeled(token: "foreign", value: .init(source: "/other", created: "today"))
            }
        }
        #expect(throws: (any Error).self) { try fixture.prepare() }
        #expect(fixture.runtime.snapshot.mutations.isEmpty)
    }
}

@Test(arguments: ["lost marker", "changed configuration", "wrong mount"])
func `revalidate after building and creating`(_ failure: String) throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        fixture.runtime.storage.withLock { $0.fault = failure }
        #expect(throws: (any Error).self) { try fixture.prepare() }
        let expected = failure == "wrong mount" ? ["build", "volume", "create"] : ["build"]
        #expect(fixture.runtime.snapshot.mutations == expected)
    }
}

@Test(arguments: [
    "image lost", "image changed", "volume lost", "volume changed", "foreign token",
    "bind", "volume", "digest", "backing path", "process",
])
func `never replace or return a conflicting resource`(_ change: String) throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        try fixture.prepare()
        fixture.runtime.storage.withLock { state in
            switch change {
            case "image lost": state.image = nil
            case "image changed": state.image = Labeled(token: state.spec?.token, value: "new")
            case "volume lost":
                state.volume = nil
                state.spec = nil
            case "volume changed":
                state.volume = Labeled(
                    token: state.spec?.token,
                    value: .init(source: state.backingPath, created: "new"),
                )
            case "foreign token": state.spec?.token = "other"
            case "bind": state.spec?.mounts[0] = .init(source: "/other", destination: "/workspace")
            case "volume": state.spec?.mounts[1] = .init(volume: "other", destination: "/data")
            case "digest": state.digest = "other"
            case "backing path": state.backingPath = "/other"
            default: state.spec?.arguments = []
            }
        }
        #expect(throws: (any Error).self) { try fixture.prepare() }
        #expect(throws: (any Error).self) { try fixture.lookup() }
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create"])
    }
}

@Test func `verified moves do not rewrite the original mount`() throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        try fixture.prepare()
        let destination = directory.appending(path: "moved")
        try FileManager.default.moveItem(at: fixture.workspace.root, to: destination)
        let moved = try Workspace.discover(from: destination)
        let registry = fixture.registry
        _ = try registry.withWorkspace(moved) { $0 }
        #expect(throws: WorkspaceIdentityError.self) {
            try registry.withContainer(for: moved, preparing: fixture.environment, using: fixture.runtime) { _, _ in
                Issue.record("Returned an old mount")
            }
        }
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create"])
    }
}

@Test(arguments: ["outside", "inside", "missing", "directory"])
func `only regular Containerfiles resolving inside the workspace are built`(_ kind: String) throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        let files = FileManager.default
        let root = fixture.workspace.root
        let path = root.appending(path: "dev/Containerfile")
        try files.removeItem(at: path)
        let target = (kind == "inside" ? root : directory).appending(path: "actual")
        if kind == "directory" {
            try files.createDirectory(at: path, withIntermediateDirectories: false)
        } else {
            if kind != "missing" {
                try Data().write(to: target)
            }
            try files.createSymbolicLink(at: path, withDestinationURL: target)
        }
        if kind == "inside" {
            try fixture.prepare()
            #expect(fixture.runtime.snapshot.file == target.path)
        } else {
            #expect(throws: WorkspaceIdentityError.self) { try fixture.prepare() }
            #expect(fixture.runtime.snapshot.mutations.isEmpty)
            let owner = try fixture.registry.withWorkspace(fixture.workspace) { $0 }
            let saved = try fixture.registry.withStore(create: false) { try $0.resources(for: owner) }
            #expect(saved == nil)
        }
    }
}

@Test func `no build or bind mount can expose the registry`() throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        let registry = WorkspaceRegistry(directory: fixture.workspace.root.appending(path: "private"))
        #expect(throws: WorkspaceIdentityError.self) {
            try registry.withContainer(
                for: fixture.workspace, preparing: fixture.environment, using: fixture.runtime,
            ) { _, _ in Issue.record("Exposed registry") }
        }
        #expect(fixture.runtime.snapshot.mutations.isEmpty)
    }
}

@Test func `only a verified missing container can be recreated with existing data`() throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        try fixture.prepare()
        let original = fixture.runtime.snapshot
        fixture.runtime.storage.withLock { $0.spec = nil }
        #expect(try fixture.lookup() == .missing)
        #expect(try fixture.prepare() == .stopped)
        let final = fixture.runtime.snapshot
        #expect(final.mutations == ["build", "volume", "create", "create"])
        #expect(final.spec == original.spec)
        #expect(final.volume?.value == original.volume?.value)
    }
}

@Test func `failed inspection never recreates a missing container`() throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        try fixture.prepare()
        fixture.runtime.storage.withLock {
            $0.spec = nil
            $0.fault = "container"
        }
        #expect(throws: ContainerRuntimeError.self) { try fixture.prepare() }
        #expect(throws: ContainerRuntimeError.self) { try fixture.lookup() }
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create"])
    }
}

@Test func `reject unencodable mount paths before reserving or building`() throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        let root = directory.appending(path: "checkout:a,b")
        try FileManager.default.moveItem(at: fixture.workspace.root, to: root)
        let workspace = try Workspace.discover(from: root)
        let registry = fixture.registry
        let owner = try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
        var calls = [[String]]()
        let runtime = AppleContainerRuntime { arguments, _ in
            calls.append(arguments)
            return ProcessResult(termination: .exit(0), stdout: Data("[]".utf8))
        }
        let failure = ContainerRuntimeError.invalidRequest("Cannot encode mount paths combining ':' with ',' or '='.")
        #expect(throws: failure) {
            try registry.withContainer(for: workspace, preparing: fixture.environment, using: runtime) { _, _ in
                Issue.record("Accepted an invalid mount")
            }
        }
        let saved = try registry.withStore(create: false) { try $0.resources(for: owner) }
        #expect(saved == nil)
        #expect(calls.isEmpty)
    }
}

@Test func `a rejected build stays rejected after the workspace is restored`() throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        let config = fixture.workspace.root.appending(path: "ryoiki.toml")
        let original = try Data(contentsOf: config)
        fixture.runtime.storage.withLock { $0.fault = "changed configuration" }
        #expect(throws: ConfigurationError.self) { try fixture.prepare() }
        try original.write(to: config)
        fixture.runtime.storage.withLock { $0.fault = nil }
        #expect(throws: WorkspaceIdentityError.self) { try fixture.prepare() }
        #expect(fixture.runtime.snapshot.mutations == ["build"])
    }
}

@Test(arguments: [true, false])
func `pending images cannot bypass Containerfile checks on retry`(_ escapes: Bool) throws {
    try withDirectory { directory in
        let fixture = try Fixture(directory)
        fixture.runtime.storage.withLock { $0.fault = "after build" }
        #expect(throws: ContainerRuntimeError.self) { try fixture.prepare() }
        let file = fixture.workspace.root.appending(path: "dev/Containerfile")
        let target = (escapes ? directory : fixture.workspace.root).appending(path: "other")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        fixture.runtime.storage.withLock { $0.fault = nil }
        #expect(throws: WorkspaceIdentityError.self) { try fixture.prepare() }
        #expect(fixture.runtime.snapshot.mutations == ["build"])
    }
}
