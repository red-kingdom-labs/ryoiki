// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Synchronization

final class FakeRuntime: LifecycleRuntime, Sendable {
    struct Storage: Sendable {
        var mutations: [String] = []
        var commands: [(id: String, arguments: [String])] = []
        var fault: String?
        var beforeStart: (@Sendable (FakeRuntime) throws -> Void)?
        var onInspection: (@Sendable (ContainerState) throws -> Void)?
        var context: String?
        var file: String?
        var image: Labeled<String>?
        var volume: Labeled<VolumeIdentity>?
        var spec: ContainerSpec?
        var status = ContainerState.stopped
        var digest = "original"
        var backingPath = "/volumes/data.img"
        var fileID = "file"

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
        try state.onInspection?(state.status)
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
            let identity = VolumeIdentity(source: state.backingPath, created: "today", fileID: state.fileID)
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

    func replaceWithExec(_ command: [String], in id: String) throws -> Never {
        storage.withLock { $0.commands.append((id, command)) }
        throw ContainerRuntimeError.unavailable("simulated handoff failure")
    }

    func start(_ id: String) throws {
        try snapshot.beforeStart?(self)
        try transition(id, "start", to: .running)
    }

    func stop(_ id: String) throws {
        try transition(id, "stop", to: .stopped)
    }

    private func transition(_ id: String, _ action: String, to status: ContainerState) throws {
        try storage.withLock { state in
            guard id == state.spec?.id else { throw ContainerRuntimeError.invalidRequest(id) }
            state.mutations.append(action)
            try state.check("before \(action)")
            if state.fault != "ignored" {
                state.status = status
            }
            switch state.fault {
            case "disappeared": state.spec = nil
            case "replaced": state.backingPath = "/different.img"
            case "uninspectable": state.fault = "container"
            default: break
            }
            try state.check("after \(action)")
        }
    }
}

struct PreparationFixture {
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

    var manager: EnvironmentManager {
        EnvironmentManager(registry: registry, runtime: runtime)
    }

    @discardableResult
    func prepare() throws -> ContainerState {
        try registry.withContainer(for: workspace, preparing: environment, using: runtime) { _, state, _ in state }
    }

    func lookup() throws -> ContainerState {
        try registry.withContainer(for: workspace, using: runtime) { _, state, _ in state }
    }
}
