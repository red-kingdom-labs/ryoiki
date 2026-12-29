// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing

@testable import RyoikiCore

struct AppleContainerRuntimeTests {
  private typealias Output = AppleContainerCommand.Output
  private let id: UUID
  private var label: String { id.uuidString.lowercased() }
  private var name: String { "ryoiki-\(label)" }
  private let status = ["system", "status", "--format", "json"]
  private let list = ["list", "--all", "--format", "json"]

  init() throws {
    // Keep the uppercase-label cases deterministic.
    id = try #require(UUID(uuidString: "a8a33a2d-d6b1-4afd-9a46-84887b17894b"))
  }

  private func output(_ json: String, status: Int32 = 0, stderr: String = "") -> Output {
    Output(status: status, stdout: Data(json.utf8), stderr: stderr)
  }

  private func service(client: String = "1.7.1", server: String = "1.7.1") -> Output {
    output(
      """
      {"status":"running","client":{"version":"\(client)"},"server":{"version":"\(server)"}}
      """)
  }

  private var ready: Output { service() }

  private func entry(_ state: String, name: String? = nil, label: String? = nil) -> String {
    entry(state, name: name, labels: #""io.ryoiki.container-id":"\#(label ?? self.label)""#)
  }

  private func entry(_ state: String, name: String? = nil, labels: String) -> String {
    let name = name ?? self.name
    return """
      {"id":"\(name)","configuration":{"id":"\(name)","labels":{\(labels)}},
       "status":{"state":"\(state)"}}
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
    let unlabeled = entry("stopped", name: "unrelated", labels: "")
    #expect(container(inventory: output("[]")).inspect() == .missing)
    #expect(container(inventory: output("[\(other),\(unlabeled)]")).inspect() == .missing)
    let stopped = output("[\(other),\(entry("stopped"))]")
    #expect(container(inventory: stopped).inspect() == .stopped)
    #expect(container(inventory: output("[\(entry("running"))]")).inspect() == .running)
  }

  @Test func invalidOrAmbiguousInventoryNeverAuthorizesCreationOrDeletion() {
    let stopped = entry("stopped")
    let expected = #""io.ryoiki.container-id":"\#(label)""#
    let foreign = #""io.ryoiki.container-id":"foreign""#
    let escaped = #""io\u002eryoiki.container-id":"foreign""#
    let mismatched =
      #"{"id":"x","configuration":{"id":"y","labels":{}},"status":{"state":"stopped"}}"#
    let invalid = [
      "", "[", "{}", "[{}]", "[\(mismatched)]", "[\(stopped),{}]",
      "[\(entry("starting"))]", "[\(stopped),\(stopped)]",
      "[\(entry("running", name: "other"))]", "[\(entry("stopped", label: "foreign"))]",
      "[\(entry("stopped", name: name.uppercased(), label: "foreign"))]",
      "[\(entry("stopped", name: name.uppercased()))]",
      "[\(entry("stopped", label: label.uppercased()))]",
      "[\(entry("stopped", labels: ""))]",
      "[\(entry("stopped", name: "", labels: ""))]",
      "[\(stopped),\(entry("running", name: "other"))]",
      "[\(entry("stopped", labels: expected + "," + foreign))]",
      "[\(entry("stopped", name: "other", labels: foreign + "," + expected))]",
      "[\(entry("stopped", labels: expected + ", " + escaped))]",
      "[\(stopped.dropLast()), \"status\":{\"state\":\"running\"}}]",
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

  @Test func quotedPunctuationAndKeysInSeparateObjectsAreUnambiguous() {
    let labels = #""message":"\"key\": { \"key\": \"value\" }\\","key":"value""#
    let first = entry("stopped", name: "first", labels: labels)
    let second = entry("running", name: "second", labels: labels)
    let inventory = output("[\(first),\(second),\(entry("running"))]")
    #expect(container(inventory: inventory).inspect() == .running)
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

  private func rejectedService(_ response: Output) -> String {
    let runtime = AppleContainerRuntime { arguments in
      #expect(arguments == status)
      return response
    }
    let subject = LinuxContainer(id: id, runtime: runtime)
    guard case .indeterminate(let error) = subject.inspect() else {
      Issue.record("Trusted invalid service response")
      return ""
    }
    #expect(throws: error) { try subject.create(image: "alpine") }
    #expect(throws: error) { try subject.remove() }
    return error.description
  }

  @Test func unavailableOrAmbiguousServiceStopsBeforeListing() {
    let duplicateStatus = """
      {"status":"running","status":"stopped","client":{"version":"1.7.1"},
       "server":{"version":"1.7.1"}}
      """
    let duplicateVersion = """
      {"status":"running","client":{"version":"1.7.1","version":"2.0.0"},
       "server":{"version":"1.7.1"}}
      """
    let cases = [
      (output(#"{"status":"unregistered"}"#, status: 1), "container system start"),
      (output(#"{"status":"stopped"}"#), "container system start"),
      (output("", status: 1, stderr: "connection refused"), "container system start"),
      (output("invalid"), "1.4.1"),
      (output(duplicateStatus), "container system status"),
      (output(duplicateVersion), "container system status"),
      (output(#"{"status":"running","server":{"version":"1.7.1"}}"#), "client"),
      (output(#"{"status":"running","client":{"version":"1.7.1"}}"#), "server"),
    ]
    for (response, hint) in cases {
      let message = rejectedService(response)
      #expect(message.contains(hint))
      if !response.stderr.isEmpty { #expect(message.contains(response.stderr)) }
    }
  }

  @Test func legacyStatusReportsDetectedServerAndUpgradeSteps() {
    let message = rejectedService(output(#"{"status":"running","apiServerVersion":"1.3.1"}"#))
    #expect(message.contains("1.3.1"))
    #expect(message.contains("1.4.1"))
    #expect(message.contains("container system stop"))
    #expect(message.contains("Install"))
    #expect(message.contains("container system start"))
    #expect(message.contains("running containers"))
  }

  @Test(arguments: ["1.4.1", "1.5.0", "1.10.0"])
  func supportedVersionsCanInspect(version: String) {
    let runtime = AppleContainerRuntime { arguments in
      if arguments == status { return service(client: version, server: version) }
      #expect(arguments == list)
      return output("[]")
    }
    #expect(runtime.inspect(id) == .missing)
  }

  @Test(arguments: [
    "0.9.0", "1.3.1", "1.4.0", "2.0.0", "1.7", "1.7.1-rc.1", "1..1", "1.-0.1", "1.+7.1",
    "1.7.-0", "1.7.+1", "1.7.１",
  ])
  func invalidVersionsDistinguishUpgradeFromRestart(version: String) {
    let client = rejectedService(service(client: version))
    #expect(client.contains("Install"))
    let server = rejectedService(service(server: version))
    #expect(!server.contains("Install"))
    for message in [client, server] {
      #expect(message.contains(version))
      #expect(message.contains("1.4.1"))
      #expect(message.contains("container system stop"))
      #expect(message.contains("container system start"))
      #expect(message.contains("running containers"))
    }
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
