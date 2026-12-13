// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation

struct VolumeIdentity: Equatable {
    let source: String
    let created: String
    let fileID: String
}

struct Labeled<Value: Sendable>: Sendable {
    let token: String?
    let value: Value
}

struct ObservedContainer {
    let state: ContainerState
    let spec: ContainerSpec
    let digest: String
    let backingPath: String
}

/// Preparation cannot start, stop or delete resources. A nil result requires
/// an unambiguous, successful inventory, even on a retry after a timeout.
protocol PreparationRuntime {
    /// Check whether the runtime can express the request before reserving any resources.
    func validate(_ spec: ContainerSpec) throws
    func image(_ tag: String) throws -> Labeled<String>?
    func build(context: String, file: String, tag: String, token: String) throws
    func volume(_ name: String) throws -> Labeled<VolumeIdentity>?
    func createVolume(_ name: String, token: String) throws
    func container(_ id: String) throws -> ObservedContainer?
    func create(_ spec: ContainerSpec) throws
}

struct EnvironmentResources: Equatable {
    let owner: UUID
    let token: UUID
    let source: String
    var buildFile: String?
    var rejected = false
    var digest: String?
    var volume: VolumeIdentity?

    /// Stable names let a missing record reveal a collision. They never
    /// establish ownership without the independently reserved random label.
    var id: String {
        "ryoiki-\(owner.uuidString.lowercased())"
    }

    var tag: String {
        "localhost/ryoiki:\(id)"
    }

    var volumeName: String {
        "\(id)-data"
    }

    var label: String {
        token.uuidString
    }

    func specification(_ environment: ProjectConfiguration.Environment?) -> ContainerSpec {
        var spec = ContainerSpec(id: id, image: tag)
        spec.cpus = environment?.cpus
        spec.memoryBytes = environment?.memoryBytes
        spec.token = label
        spec.useInit = true
        spec.workdir = "/workspace"
        spec.entrypoint = "/bin/sh"
        spec.arguments = ["-c", #"trap "exit 0" TERM INT; while :; do sleep 3600 & wait $! || exit $?; done"#]
        spec.mounts = [
            .init(source: source, destination: "/workspace"),
            .init(volume: volumeName, destination: "/data"),
        ]
        return spec
    }

    func verify(_ container: ObservedContainer, environment: ProjectConfiguration.Environment?) throws {
        var expected = specification(environment)
        // The runtime fills in unspecified limits.
        expected.cpus = expected.cpus ?? container.spec.cpus
        expected.memoryBytes = expected.memoryBytes ?? container.spec.memoryBytes
        guard container.state != .missing, container.spec.id == id, container.spec.token == label else {
            throw WorkspaceIdentityError.refused("Unexpected container or owner for \(id).")
        }
        guard container.digest == digest, container.spec.image == tag else {
            throw WorkspaceIdentityError.refused("Container \(id) does not use the recorded image \(tag).")
        }
        guard container.backingPath == volume?.source, container.spec.mounts == expected.mounts else {
            throw WorkspaceIdentityError.refused("Expected \(source) and \(volumeName) mounted in \(id).")
        }
        guard container.spec == expected else {
            throw WorkspaceIdentityError.refused("Unexpected process, working directory or limits for \(id).")
        }
    }
}
