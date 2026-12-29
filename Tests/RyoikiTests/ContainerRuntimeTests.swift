// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import Testing

@testable import RyoikiCore

struct ContainerRuntimeTests {
  private final class FakeRuntime: ContainerRuntime {
    let identity = UUID()
    var state = ContainerState.missing
    var changes: [String] = []

    func inspect(_ id: UUID) -> ContainerState {
      #expect(id == identity)
      return state
    }

    func create(_ id: UUID, image: String, arguments: [String]) {
      #expect(id == identity)
      #expect(image == "alpine")
      #expect(arguments == ["sleep", "60"])
      changes.append("create")
      state = .stopped
    }

    func start(_ id: UUID) {
      #expect(id == identity)
      changes.append("start")
      state = .running
    }

    func stop(_ id: UUID) {
      #expect(id == identity)
      changes.append("stop")
      state = .stopped
    }

    func remove(_ id: UUID) {
      #expect(id == identity)
      changes.append("remove")
      state = .missing
    }
  }

  @Test func lifecycleRechecksStateAndAvoidsRedundantChanges() throws {
    let runtime = FakeRuntime()
    let container = LinuxContainer(id: runtime.identity, runtime: runtime)
    let missing = ContainerRuntimeError("Create container \(container.id) before starting it.")
    let existing = ContainerRuntimeError("Container \(container.id) already exists.")
    let running = ContainerRuntimeError("Stop container \(container.id) before removing it.")

    #expect(throws: missing) { try container.start() }
    try container.stop()
    try container.remove()
    try container.create(image: "alpine", arguments: ["sleep", "60"])
    #expect(throws: existing) { try container.create(image: "other") }

    try container.start()
    try container.start()
    #expect(throws: running) { try container.remove() }
    #expect(throws: existing) { try container.create(image: "other") }

    try container.stop()
    try container.stop()
    try container.remove()
    try container.remove()
    #expect(runtime.changes == ["create", "start", "stop", "remove"])
  }

  @Test func indeterminateInspectionBlocksEveryChangeEvenAfterSuccess() throws {
    let runtime = FakeRuntime()
    let container = LinuxContainer(id: runtime.identity, runtime: runtime)
    let failure = ContainerRuntimeError("Lost connection.")

    #expect(container.inspect() == .missing)
    runtime.state = .indeterminate(failure)
    #expect(throws: failure) { try container.create(image: "alpine") }
    #expect(throws: failure) { try container.start() }
    #expect(throws: failure) { try container.stop() }

    runtime.state = .stopped
    #expect(container.inspect() == .stopped)
    runtime.state = .indeterminate(failure)
    #expect(throws: failure) { try container.remove() }
    #expect(runtime.changes.isEmpty)
  }

  @Test func publicInitializerFindsCLIOnPathAndForwardsWarnings() async throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory.string) }
    let script = """
      #!/bin/sh
      # Copyright 2026 Red Kingdom Labs LLC
      # SPDX-License-Identifier: Apache-2.0
      case "$1" in
        system)
          echo '{"status":"running","client":{"version":"1.7.1"},"server":{"version":"1.7.1"}}'
          echo 'status warning' >&2 ;;
        list) echo '[]' ;;
        *) exit 1 ;;
      esac
      """
    try #require(
      FileManager.default.createFile(
        atPath: directory.appending("container").string, contents: Data(script.utf8),
        attributes: [.posixPermissions: 0o700]))

    // Isolate PATH from parallel tests and only expose the fake CLI.
    _ = try await #require(processExitsWith: .success) { [path = directory.string as String] in
      try #require(setenv("PATH", path, 1) == 0)
      var warnings: [String] = []
      let container = LinuxContainer(id: UUID()) { warnings.append($0) }
      try #require(container.inspect() == .missing)
      try #require(warnings == ["status warning"])
    }
  }
}
