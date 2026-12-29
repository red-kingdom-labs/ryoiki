// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing

@testable import RyoikiCore

struct AppleContainerRuntimeTests {
  private typealias Output = AppleContainerCommand.Output
  private let id = UUID()
  private var label: String { id.uuidString.lowercased() }
  private var name: String { "ryoiki-\(label)" }
  private let status = ["system", "status", "--format", "json"]
  private let list = ["list", "--all", "--format", "json"]

  private func output(_ json: String, status: Int32 = 0, stderr: String = "") -> Output {
    Output(status: status, stdout: Data(json.utf8), stderr: stderr)
  }

  private var ready: Output {
    output(
      """
      {"status":"running","client":{"version":"1.7.1"},"server":{"version":"1.7.1"}}
      """)
  }

  private func entry(_ state: String, name: String? = nil, label: String? = nil) -> String {
    let name = name ?? self.name
    return """
      {"id":"\(name)","configuration":{"id":"\(name)",
       "labels":{"io.ryoiki.container-id":"\(label ?? self.label)"}},"status":{"state":"\(state)"}}
      """
  }

  private func container(inventory: Output) -> LinuxContainer {
    let runtime = AppleContainerRuntime { arguments in
      if arguments == status { return ready }
      #expect(arguments == list)
      return inventory
    }
    return LinuxContainer(id: id, runtime: runtime)
  }

  @Test func inspectsOnlyTheExactIdentityIncludingStoppedContainers() {
    let other = entry("running", name: "\(name)-other", label: "unrelated")
    #expect(container(inventory: output("[]")).inspect() == .missing)
    #expect(container(inventory: output("[\(other)]")).inspect() == .missing)
    let stopped = output("[\(other),\(entry("stopped"))]")
    #expect(container(inventory: stopped).inspect() == .stopped)
    #expect(container(inventory: output("[\(entry("running"))]")).inspect() == .running)
  }

  @Test func invalidOrAmbiguousInventoryNeverAuthorizesCreationOrDeletion() {
    let stopped = entry("stopped")
    let mismatched =
      #"{"id":"x","configuration":{"id":"y","labels":{}},"status":{"state":"stopped"}}"#
    let invalid = [
      "", "[", "{}", "[{}]", "[\(mismatched)]", "[\(stopped),{}]",
      "[\(entry("starting"))]", "[\(stopped),\(stopped)]",
      "[\(entry("running", name: "other"))]", "[\(entry("stopped", label: "foreign"))]",
      "[\(entry("stopped", name: name.uppercased(), label: "foreign"))]",
      "[\(stopped),\(entry("running", name: "other"))]",
    ]

    for json in invalid {
      let subject = container(inventory: output(json))
      guard case .indeterminate(let error) = subject.inspect() else {
        Issue.record("Accepted invalid inventory \(json)")
        continue
      }
      #expect(throws: error) { try subject.create(image: "alpine") }
      #expect(throws: error) { try subject.remove() }
    }
  }

  @Test func reportsWarningsWithoutEchoingInventory() throws {
    var warnings: [String] = []
    let runtime = AppleContainerRuntime(
      run: { arguments in
        if arguments == status { return ready }
        if arguments == list { return output("[]", stderr: "list\nwarning") }
        return output(name, stderr: "create warning")
      },
      onDiagnostic: { warnings.append($0) })
    try LinuxContainer(id: id, runtime: runtime).create(image: "alpine")
    #expect(warnings == [#"list\nwarning"#, "create warning"])

    let malformed = output(#"[{"env":"SECRET"}]"#, stderr: "incomplete inventory")
    guard case .indeterminate(let error) = container(inventory: malformed).inspect() else {
      Issue.record("Trusted malformed inventory")
      return
    }
    #expect(error.description.contains("incomplete inventory"))
    #expect(!error.description.contains("SECRET"))
  }

  @Test func failedListOverridesValidJSONAndKeepsDiagnostics() {
    for json in ["[]", "[\(entry("stopped"))]"] {
      let subject = container(inventory: output(json, status: 7, stderr: "lost\n\u{1B}[2Kservice"))
      guard case .indeterminate(let error) = subject.inspect() else {
        Issue.record("Trusted failed list")
        continue
      }
      #expect(error.description.contains("status 7"))
      #expect(error.description.contains(#"lost\n\u{1B}[2Kservice"#))
      #expect(throws: error) { try subject.create(image: "alpine") }
      #expect(throws: error) { try subject.remove() }
    }
  }

  @Test func unavailableOrIncompatibleServiceStopsBeforeListing() {
    let incompatible = """
      {"status":"running","client":{"version":"1.7.1"},"server":{"version":"2.0.0"}}
      """
    let cases = [
      (output(#"{"status":"unregistered"}"#, status: 1), "container system start"),
      (output(#"{"status":"stopped"}"#), "container system start"),
      (output("", status: 1, stderr: "connection refused"), "container system start"),
      (output("invalid"), "Install"),
      (output(incompatible), "2.0.0"),
    ]
    for (response, hint) in cases {
      let runtime = AppleContainerRuntime { arguments in
        #expect(arguments == status)
        return response
      }
      guard case .indeterminate(let error) = runtime.inspect(id) else {
        Issue.record("Trusted unavailable service")
        continue
      }
      #expect(error.description.contains(hint))
      if !response.stderr.isEmpty { #expect(error.description.contains(response.stderr)) }
    }
  }

  @Test func missingExecutableReportsInstallationStep() {
    let runtime = AppleContainerRuntime(run: AppleContainerCommand(searchPath: "").run)
    guard case .indeterminate(let error) = runtime.inspect(id) else {
      Issue.record("Expected missing executable")
      return
    }
    #expect(error.description.contains("Install"))
    #expect(error.description.contains("PATH"))
  }

  @Test func processDrainsBothStreamsAndKeepsTheExitStatus() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory.string) }
    try FileManager.default.createSymbolicLink(
      atPath: directory.appending("container").string, withDestinationPath: "/bin/sh")

    let command = AppleContainerCommand(searchPath: directory.string)
    let result = try command.run([
      "-c",
      """
      /usr/bin/head -c 262144 /dev/zero >&2
      /usr/bin/head -c 262144 /dev/zero
      printf '%s' "$1" >&2
      exit 17
      """, "container", "literal $(pwd)",
    ])
    #expect(result.status == 17)
    #expect(result.stdout == Data(count: 262144))
    #expect(result.stderr.utf8.count == 262144 + "literal $(pwd)".utf8.count)
    #expect(result.stderr.hasSuffix("literal $(pwd)"))
  }

  @Test func mutationsUseExactArgumentsAndPropagateFailures() {
    var commands: [[String]] = []
    var inventory = output("[]")
    let runtime = AppleContainerRuntime { arguments in
      commands.append(arguments)
      if arguments == status { return ready }
      if arguments == list { return inventory }
      return output("", status: 9, stderr: "runtime failure")
    }
    let subject = LinuxContainer(id: id, runtime: runtime)

    let arguments = ["echo", "a b", "--all", "$(pwd)"]
    let create = [
      "create", "--name", name, "--label", "io.ryoiki.container-id=\(label)", "--", "image",
    ]
    #expect(throws: ContainerRuntimeError("container create exited with status 9. runtime failure"))
    {
      try subject.create(image: "image", arguments: arguments)
    }
    inventory = output("[\(entry("stopped"))]")
    #expect(throws: ContainerRuntimeError.self) { try subject.start() }
    inventory = output("[\(entry("running"))]")
    #expect(throws: ContainerRuntimeError.self) { try subject.stop() }
    inventory = output("[\(entry("stopped"))]")
    #expect(throws: ContainerRuntimeError.self) { try subject.remove() }

    #expect(
      commands == [
        status, list, create + arguments,
        status, list, ["start", name],
        status, list, ["stop", name],
        status, list, ["delete", name],
      ])
  }
}
