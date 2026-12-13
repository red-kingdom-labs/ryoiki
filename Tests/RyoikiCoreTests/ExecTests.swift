// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
@testable import RyoikiCore
import Testing

private let command = ["tool", "two words", "", "a\nb", "--", "--help", "$HOME", "*", ";"]

@Test func `exec diagnoses fresh missing and stopped environments without starting anything`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        let manager = fixture.manager
        #expect(throws: ExecError.unregistered(root)) { try manager.exec(command, from: root) }
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "state").path))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: ".git/ryoiki-id").path))

        try fixture.prepare()
        #expect(throws: ExecError.stopped(root)) { try manager.exec(command, from: root) }
        fixture.runtime.storage.withLock { $0.spec = nil }
        #expect(throws: ExecError.missing(root)) { try manager.exec(command, from: root) }
        #expect(fixture.runtime.snapshot.commands.isEmpty)
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create"])
    }
}

@Test func `exec targets the running owner once even after a valid limits edit`() throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        _ = try fixture.manager.up(from: root)
        let target = try #require(fixture.runtime.snapshot.spec?.id)
        let config = """
        [environment]
        containerfile = "dev/Containerfile"
        cpus = 4
        memory = "2GiB"
        """
        try Data(config.utf8).write(to: root.appending(path: "ryoiki.toml"))
        #expect(throws: ContainerRuntimeError.unavailable("simulated handoff failure")) {
            try fixture.manager.exec(command, from: root.appending(path: "dev"))
        }
        let snapshot = fixture.runtime.snapshot
        #expect(snapshot.commands.count == 1)
        #expect(snapshot.commands.first?.id == target)
        #expect(snapshot.commands.first?.arguments == command)
        #expect(snapshot.mutations == ["build", "volume", "create", "start"])
        #expect(try fixture.manager.stop(from: root) == .stopped(root))
    }
}

@Test(arguments: ["token", "mount", "volume", "image", "marker", "inspection", "configuration"])
func `exec refuses conflicting evidence and failed checks`(fault: String) throws {
    try withDirectory { directory in
        let fixture = try PreparationFixture(directory)
        let root = fixture.workspace.root
        _ = try fixture.manager.up(from: root)
        try fixture.runtime.storage.withLock { state in
            switch fault {
            case "token": state.spec?.token = "foreign"
            case "mount": state.spec?.mounts.removeLast()
            case "volume": state.volume = nil
            case "image": state.digest = "replaced"
            case "marker": try FileManager.default.removeItem(at: root.appending(path: ".git/ryoiki-id"))
            case "configuration":
                state.onInspection = { _ in try Data().write(to: root.appending(path: "ryoiki.toml")) }
            default: state.fault = "container"
            }
        }
        let manager = fixture.manager
        if fault == "configuration" {
            #expect(throws: ConfigurationError.self) { try manager.exec(command, from: root) }
        } else if fault == "inspection" {
            #expect(throws: ContainerRuntimeError.unavailable("container")) { try manager.exec(command, from: root) }
        } else {
            #expect(throws: WorkspaceIdentityError.self) { try manager.exec(command, from: root) }
        }
        #expect(fixture.runtime.snapshot.commands.isEmpty)
        #expect(fixture.runtime.snapshot.mutations == ["build", "volume", "create", "start"])
    }
}
