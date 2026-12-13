// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

private let digest = String(repeating: "a", count: 64)
private let image = """
{"id":"\(digest)","configuration":{"name":"localhost/ryoiki:local","descriptor":{"digest":"sha256:\(digest)"}},
 "variants":[{"config":{"config":{"Labels":{"org.ryoiki.token":"reserved"}}}}]}
"""
private let volume = """
{"id":"data","configuration":{"name":"data","format":"ext4","creationDate":"today",
 "source":"/host/data.img","labels":{"org.ryoiki.token":"reserved"}}}
"""
private let details = """
{"id":"local","configuration":{"id":"local","labels":{"org.ryoiki.token":"reserved"},
 "resources":{"cpus":2,"memoryInBytes":536870912},
 "image":{"reference":"localhost/ryoiki:local","descriptor":{"digest":"sha256:\(digest)"}},
 "useInit":true,"initProcess":{"executable":"/bin/sh","arguments":["-c","idle"],"workingDirectory":"/workspace"},
 "mounts":[{"type":{"volume":{"name":"data","format":"ext4"}},"source":"/host/data.img",
 "destination":"/data","options":[]},
 {"type":{"virtiofs":{}},"source":"/host/source","destination":"/workspace","options":[]}]},
 "status":{"state":"stopped"}}
"""

@Test func `adapter reads nested ownership fields and both mount types`() throws {
    try withDirectory { directory in
        let file = directory.appending(path: "data.img")
        try Data([1]).write(to: file)
        let runtime = AppleContainerRuntime { arguments, _ in
            let output: String
            switch arguments {
            case ["image", "list", "--format", "json"]: output = image
            case ["volume", "list", "--format", "json"]: output = volume
            case ["list", "--all", "--format", "json"], ["inspect", "local"]: output = details
            default: throw ContainerRuntimeError.invalidRequest("Unexpected arguments \(arguments)")
            }
            return ProcessResult(
                termination: .exit(0),
                stdout: Data("[\(output)]".replacing("/host/data.img", with: file.path).utf8),
            )
        }
        let snapshot = try #require(try runtime.container("local"))
        let artifact = try #require(try runtime.image("localhost/ryoiki:local"))
        let data = try #require(try runtime.volume("data"))
        #expect(artifact.token == "reserved" && data.token == "reserved" && snapshot.spec.token == "reserved")
        #expect(snapshot.digest == artifact.value && artifact.value == "sha256:\(digest)")
        #expect(snapshot.spec.mounts == [
            .init(source: "/host/source", destination: "/workspace"),
            .init(volume: "data", destination: "/data"),
        ])
        #expect(data.value.source == snapshot.backingPath)
        #expect(snapshot.spec.workdir == "/workspace" && snapshot.spec.useInit)
        #expect(snapshot.spec.cpus == 2 && snapshot.spec.memoryBytes == 536_870_912)
    }
}

@Test func `reject invalid and ambiguous image or volume inventories`() {
    let wrongID = image.replacing("sha256:", with: "sha256:1")
    for result in ["", "{}", "[{}]", "[\(wrongID)]", "[\(image),\(image)]", "[\(volume),\(volume)]"] {
        let runtime = AppleContainerRuntime { _, _ in
            ProcessResult(termination: .exit(0), stdout: Data(result.utf8))
        }
        #expect(throws: ContainerRuntimeError.self) { try runtime.image("other") }
        #expect(throws: ContainerRuntimeError.self) { try runtime.volume("other") }
    }
}

@Test func `targeted inspection never treats a missing or changed result as absence`() {
    let invalid = [
        "[]", "[\(details),\(details)]",
        "[\(details.replacing("stopped", with: "running"))]",
        "[\(details.replacing("virtiofs", with: "tmpfs"))]",
        "[\(details.replacing("/data\"", with: "/workspace\""))]",
        "[\(details.replacing("[]", with: "[\"ro\"]"))]",
    ]
    for result in invalid {
        let runtime = AppleContainerRuntime { arguments, _ in
            let text = arguments.first == "list" ? "[\(details)]" : result
            return ProcessResult(termination: .exit(0), stdout: Data(text.utf8))
        }
        #expect(throws: ContainerRuntimeError.self) { try runtime.container("local") }
    }
}

@Test func `build and create use literal arguments and explicit labeled volumes`() throws {
    var calls = [[String]]()
    let runtime = AppleContainerRuntime { arguments, _ in
        calls.append(arguments)
        return ProcessResult(termination: .exit(0))
    }
    let root = "/work/source with $ and spaces"
    let file = root + "/dev/Containerfile"
    try runtime.build(context: root, file: file, tag: "local", token: "owner")
    try runtime.createVolume("data", token: "owner")
    var spec = ContainerSpec(id: "one", image: "local")
    spec.useInit = true
    spec.entrypoint = "/bin/sh"
    spec.arguments = ["-c", "idle"]
    spec.workdir = "/workspace"
    spec.token = "owner"
    spec.mounts = [.init(volume: "data", destination: "/data")]
    try runtime.create(spec)
    spec.mounts = [.init(volume: "other,target=/elsewhere", destination: "/data")]
    #expect(throws: ContainerRuntimeError.self) { try runtime.create(spec) }
    #expect(calls == [
        ["build", "--file", file, "--tag", "local", "--label", "org.ryoiki.token=owner", root],
        ["volume", "create", "--label", "org.ryoiki.token=owner", "data"],
        [
            "create", "--name", "one", "--label", "org.ryoiki.token=owner", "--init", "--entrypoint", "/bin/sh",
            "--workdir", "/workspace", "--mount", "type=volume,source=data,target=/data", "local", "-c", "idle",
        ],
    ])
}

@Test func `unchanged volume metadata cannot hide a missing or linked backing file`() throws {
    try withDirectory { directory in
        let files = FileManager.default
        let file = directory.appending(path: "data.img")
        let saved = directory.appending(path: "saved.img")
        let inventory = "[\(volume)]".replacing("/host/data.img", with: file.path)
        let runtime = AppleContainerRuntime { _, _ in
            ProcessResult(termination: .exit(0), stdout: Data(inventory.utf8))
        }
        try Data([1]).write(to: file)
        let initial = try #require(try runtime.volume("data"))
        try files.moveItem(at: file, to: saved)
        #expect(throws: ContainerRuntimeError.self) { try runtime.volume("data") }
        try files.createSymbolicLink(at: file, withDestinationURL: saved)
        #expect(throws: ContainerRuntimeError.self) { try runtime.volume("data") }
        try files.removeItem(at: file)
        try Data([2]).write(to: file)
        let replacement = try #require(try runtime.volume("data"))
        #expect(replacement.value != initial.value)
    }
}

@Test func `reject unencodable mount paths before reserving or building`() throws {
    try withDirectory { directory in
        let root = directory.appending(path: "checkout:a,b")
        try FileManager.default.moveItem(at: gitFixture(directory), to: root)
        let workspace = try Workspace.discover(from: root)
        let registry = WorkspaceRegistry(directory: directory.appending(path: "registry"))
        let environment = ProjectConfiguration.Environment(containerfile: "Containerfile", cpus: nil, memoryBytes: nil)
        let owner = try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
        var calls = [[String]]()
        let runtime = AppleContainerRuntime { arguments, _ in
            calls.append(arguments)
            return ProcessResult(termination: .exit(0), stdout: Data("[]".utf8))
        }
        let failure = ContainerRuntimeError.invalidRequest("Cannot encode mount paths combining ':' with ',' or '='.")
        #expect(throws: failure) {
            try registry.withContainer(for: workspace, preparing: environment, using: runtime) { _, _, _ in
                Issue.record("Accepted an invalid mount")
            }
        }
        let saved = try registry.withStore(create: false) { try $0.resources(for: owner) }
        #expect(saved == nil)
        #expect(calls.isEmpty)
    }
}

@Test(arguments: [true, false])
func `fixture cleanup refuses replacement resources with matching labels`(_ replaceVolume: Bool) throws {
    try withDirectory { directory in
        let file = directory.appending(path: "data.img")
        try Data([1]).write(to: file)
        var record = EnvironmentResources(owner: UUID(), token: UUID(), source: directory.path)
        let volumeEntry = volume.replacing("\"data\"", with: "\"\(record.volumeName)\"")
            .replacing("/host/data.img", with: file.path).replacing("reserved", with: record.label)
        let imageEntry = image.replacing("localhost/ryoiki:local", with: record.tag)
            .replacing("reserved", with: record.label)
        let runtime = AppleContainerRuntime { arguments, _ in
            let output = switch arguments.first {
            case "volume": "[\(volumeEntry)]"
            case "image": "[\(imageEntry)]"
            default: "[]"
            }
            return ProcessResult(termination: .exit(0), stdout: Data(output.utf8))
        }
        let initial = try #require(try runtime.volume(record.volumeName))
        let artifact = try #require(try runtime.image(record.tag))
        try #require(initial.token == record.label && artifact.token == record.label)
        record.volume = initial.value
        record.digest = artifact.value
        if replaceVolume {
            try FileManager.default.moveItem(at: file, to: directory.appending(path: "saved"))
            try Data([2]).write(to: file)
        } else {
            record.digest = "different"
        }
        var calls = [[String]]()
        #expect(throws: WorkspaceIdentityError.self) {
            try removePreparationFixture(record, using: runtime) { calls.append($0) }
        }
        #expect(calls.isEmpty)
    }
}
