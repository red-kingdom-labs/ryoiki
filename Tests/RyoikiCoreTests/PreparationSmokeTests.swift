// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

@Test(.enabled(if: ProcessInfo.processInfo.environment["RYOIKI_PREPARATION_SMOKE"] == "1"))
func `apple container preparation smoke`() throws {
    try withDirectory { directory in
        let root = try preparationProject(directory)
        let workspace = try Workspace.discover(from: root)
        let environment = try ProjectConfiguration.load(for: workspace).environment
        let registry = WorkspaceRegistry(directory: directory.appending(path: "registry"))
        let runtime = AppleContainerRuntime()
        let owner = try registry.withWorkspace(workspace, access: .registerIfNeeded) { $0 }
        print("Preparation fixture owner \(owner)")
        defer { cleanFixture(owner, registry: registry, runtime: runtime) }

        let id = try registry.withContainer(for: workspace, preparing: environment, using: runtime) { id, state, _ in
            try #require(state == .stopped)
            return id
        }
        try runtime.start(id)
        try registry.withContainer(for: workspace, preparing: environment, using: runtime) { current, state, _ in
            try #require(current == id && state == .running)
            let command = """
            set -e
            test "$PWD" = /workspace
            test "$(cat /stamp)" = context
            printf live > edited
            printf saved > /data/marker
            """
            try #require(try runtime.exec(["sh", "-c", command], in: id, streams: .init()) == .exit(0))
        }
        #expect(try String(contentsOf: root.appending(path: "edited"), encoding: .utf8) == "live")
        try runtime.stop(id)
        try Data("changed".utf8).write(to: root.appending(path: "edited"))
        try registry.withContainer(for: workspace, using: runtime) { current, state, _ in
            try #require(current == id && state == .stopped)
        }
        try runtime.start(id)
        let check = #"test "$(cat /data/marker)" = saved && test "$(cat /workspace/edited)" = changed"#
        #expect(try runtime.exec(["sh", "-c", check], in: id, streams: .init()) == .exit(0))
        try runtime.stop(id)
    }
}

@discardableResult
func cleanFixture(_ owner: UUID, registry: WorkspaceRegistry, runtime: AppleContainerRuntime) -> Bool {
    do {
        guard let record = try registry.withStore(create: false, { try $0.resources(for: owner) }) else { return true }
        try removePreparationFixture(record, using: runtime) { arguments in
            let result = try runContainer(arguments)
            try #require(result.termination == .exit(0), "\(result.diagnostic)")
        }
        return true
    } catch {
        Issue.record("Failed to clean up preparation fixture \(owner). \(error)")
        return false
    }
}

func removePreparationFixture(
    _ record: EnvironmentResources, using runtime: AppleContainerRuntime,
    remove: ([String]) throws -> Void,
) throws {
    /// Check every recorded identity before the first deletion. Inspect again
    /// after detaching the container before removing the volume and image.
    func verifiedVolume() throws -> Bool {
        let volume = try runtime.volume(record.volumeName)
        guard volume?.value == record.volume, volume == nil || volume?.token == record.label else {
            throw WorkspaceIdentityError.refused("Fixture volume changed for \(record.id).")
        }
        return volume != nil
    }
    func verifiedImage() throws -> Bool {
        let image = try runtime.image(record.tag)
        guard image?.value == record.digest, image == nil || image?.token == record.label else {
            throw WorkspaceIdentityError.refused("Fixture image changed for \(record.id).")
        }
        return image != nil
    }
    _ = try verifiedVolume()
    _ = try verifiedImage()
    if let container = try runtime.container(record.id) {
        try record.verify(container, environment: nil)
        try remove(["delete", "--force", record.id])
        try #require(try runtime.inspect(record.id) == .missing)
    }
    if try verifiedVolume() {
        try remove(["volume", "delete", record.volumeName])
        try #require(try runtime.volume(record.volumeName) == nil)
    }
    if try verifiedImage() {
        try remove(["image", "delete", record.tag])
        try #require(try runtime.image(record.tag) == nil)
    }
}

func preparationProject(_ directory: URL) throws -> URL {
    let root = try gitFixture(directory)
    try FileManager.default.createDirectory(at: root.appending(path: "dev"), withIntermediateDirectories: false)
    let file = root.appending(path: "dev/Containerfile")
    let template = """
    FROM alpine:3.23
    COPY stamp /stamp
    ENTRYPOINT ["false"]
    CMD ["false"]
    """
    try Data(template.utf8).write(to: file)
    try Data("context".utf8).write(to: root.appending(path: "stamp"))
    let configuration = """
    [environment]
    containerfile = "dev/Containerfile"
    cpus = 1
    memory = "512MiB"
    """
    try Data(configuration.utf8).write(to: root.appending(path: "ryoiki.toml"))
    return root
}
