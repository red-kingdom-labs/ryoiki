// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

extension AppleContainerRuntime: PreparationRuntime {
    static let tokenLabel = "org.ryoiki.token"

    func build(context: String, file: String, tag: String, token: String) throws {
        try capture("build", [
            "--file", file, "--tag", tag, "--label", "\(Self.tokenLabel)=\(token)", context,
        ], id: "build")
    }

    func createVolume(_ name: String, token: String) throws {
        try capture("volume", ["create", "--label", "\(Self.tokenLabel)=\(token)", name], id: name)
    }

    func image(_ tag: String) throws -> Labeled<String>? {
        let result = try capture("image", ["list", "--format", "json"], id: "image")
        let entries = try decode([ImageEntry].self, result)
        var seen = Set<String>()
        var image: Labeled<String>?
        for entry in entries {
            let name = entry.configuration.name
            let digest = entry.configuration.descriptor.digest
            guard !name.isEmpty, !name.contains(where: \.isWhitespace), seen.insert(name).inserted,
                  digest.wholeMatch(of: /sha256:[0-9a-f]{64}/) != nil,
                  entry.id == String(digest.dropFirst(7))
            else {
                throw invalid("Invalid or ambiguous image inventory.", result)
            }
            guard name == tag else { continue }
            guard let variants = entry.variants, variants.count == 1
            else {
                throw invalid("Cannot verify local image \(tag).", result)
            }
            let token = variants[0].config?.config?.labels?[Self.tokenLabel]
            image = Labeled(token: token, value: digest)
        }
        return image
    }

    func volume(_ name: String) throws -> Labeled<VolumeIdentity>? {
        let result = try capture("volume", ["list", "--format", "json"], id: name)
        let entries = try decode([VolumeEntry].self, result)
        var seen = Set<String>()
        var volume: Labeled<VolumeIdentity>?
        for entry in entries {
            let config = entry.configuration
            guard entry.id == config.name, Self.validID(entry.id), seen.insert(entry.id).inserted else {
                throw invalid("Invalid or ambiguous volume inventory.", result)
            }
            guard entry.id == name else { continue }
            guard config.format == "ext4", config.source.hasPrefix("/"), !config.creationDate.isEmpty else {
                throw invalid("Cannot verify data volume \(name).", result)
            }
            let fileID = try backingFileID(config.source, result: result)
            let identity = VolumeIdentity(source: config.source, created: config.creationDate, fileID: fileID)
            volume = Labeled(token: config.labels[Self.tokenLabel], value: identity)
        }
        return volume
    }

    /// The volume service can still list metadata after its backing file is lost.
    /// Keep the file identity across invocations, including external stops.
    private func backingFileID(_ path: String, result: ProcessResult) throws -> String {
        var info = stat()
        let file = URL(filePath: path)
        guard !path.utf8.contains(0), lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size > 0,
              let volume = try? file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        else {
            throw invalid("Cannot verify volume backing file at \(path).", result)
        }
        return "\(volume):\(info.st_ino)"
    }

    func container(_ id: String) throws -> ObservedContainer? {
        let state = try inspect(id)
        guard state != .missing else { return nil }
        // Decode the selected container only. Unrelated containers may have
        // other mount types and process configurations.
        let result = try capture("inspect", [id], id: id)
        let entries = try decode([ContainerDetails].self, result)
        guard entries.count == 1, let entry = entries.first,
              entry.id == id, entry.configuration.id == id,
              entry.status.state == (state == .running ? "running" : "stopped")
        else {
            throw invalid("Container \(id) changed during inspection.", result)
        }
        let config = entry.configuration
        let mounts = config.mounts
        guard mounts.count == 2, mounts.allSatisfy(\.options.isEmpty),
              let bind = mounts.first(where: { $0.destination == "/workspace" }),
              let data = mounts.first(where: { $0.destination == "/data" }),
              case .virtiofs = bind.type, case let .volume(name, "ext4") = data.type
        else {
            throw invalid("Unexpected source or data mounts for \(id).", result)
        }
        var spec = ContainerSpec(id: id, image: config.image.reference)
        spec.mounts = [
            .init(source: bind.source, destination: bind.destination),
            .init(volume: name, destination: data.destination),
        ]
        spec.token = config.labels[Self.tokenLabel]
        spec.cpus = config.resources.cpus
        spec.memoryBytes = config.resources.memoryInBytes
        spec.entrypoint = config.initProcess.executable
        spec.arguments = config.initProcess.arguments
        spec.workdir = config.initProcess.workingDirectory
        spec.useInit = config.useInit
        return ObservedContainer(state: state, spec: spec, digest: config.image.descriptor.digest,
                                 backingPath: data.source)
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ result: ProcessResult) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: result.stdout)
        } catch {
            throw invalid("Malformed resource inventory for \(type).", result)
        }
    }

    private func invalid(_ reason: String, _ result: ProcessResult) -> ContainerRuntimeError {
        .invalidInspection(reason, result.diagnostic)
    }
}

private struct Descriptor: Decodable {
    let digest: String
}

private struct ImageConfig: Decodable {
    let config: ImageMetadata?
}

private struct ImageMetadata: Decodable {
    enum CodingKeys: String, CodingKey { case labels = "Labels" }
    let labels: [String: String]?
}

private struct ImageEntry: Decodable {
    struct Configuration: Decodable {
        let name: String
        let descriptor: Descriptor
    }

    struct Variant: Decodable {
        let config: ImageConfig?
    }

    let id: String
    let configuration: Configuration
    let variants: [Variant]?
}

private struct VolumeEntry: Decodable {
    struct Configuration: Decodable {
        let name: String
        let source: String
        let creationDate: String
        let labels: [String: String]
        let format: String
    }

    let id: String
    let configuration: Configuration
}

private enum MountKind: Decodable {
    case virtiofs
    case volume(name: String, format: String)
}

private struct ContainerDetails: Decodable {
    struct Image: Decodable {
        let reference: String
        let descriptor: Descriptor
    }

    struct Resources: Decodable {
        let cpus: Int
        let memoryInBytes: UInt64
    }

    struct GuestProcess: Decodable {
        let executable: String
        let arguments: [String]
        let workingDirectory: String
    }

    struct Mount: Decodable {
        let source: String
        let destination: String
        let type: MountKind
        let options: [String]
    }

    struct Configuration: Decodable {
        let id: String
        let labels: [String: String]
        let mounts: [Mount]
        let resources: Resources
        let image: Image
        let useInit: Bool
        let initProcess: GuestProcess
    }

    struct Status: Decodable {
        let state: String
    }

    let id: String
    let configuration: Configuration
    let status: Status
}
