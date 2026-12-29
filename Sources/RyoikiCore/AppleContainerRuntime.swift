// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation

struct AppleContainerRuntime: ContainerRuntime {
  private static let identityLabel = "io.ryoiki.container-id"
  private let run: ([String]) throws -> AppleContainerCommand.Output
  private let onDiagnostic: (String) -> Void

  init(
    run: @escaping ([String]) throws -> AppleContainerCommand.Output = AppleContainerCommand().run,
    onDiagnostic: @escaping (String) -> Void = { _ in }
  ) {
    self.run = run
    self.onDiagnostic = onDiagnostic
  }

  func inspect(_ id: UUID) -> ContainerState {
    do {
      try checkService()
      let inventory = try checkedOutput(["list", "--all", "--format", "json"])
      let state = try state(of: id, in: inventory)
      reportDiagnostics(in: inventory)
      return state
    } catch let error as ContainerRuntimeError {
      return .indeterminate(error)
    } catch {
      return .indeterminate(ContainerRuntimeError("Cannot inspect container \(id). \(error)"))
    }
  }

  func create(_ id: UUID, image: String, arguments: [String]) throws {
    let label = "\(Self.identityLabel)=\(id.uuidString.lowercased())"
    try execute(["create", "--name", name(id), "--label", label, "--", image] + arguments)
  }

  func start(_ id: UUID) throws {
    try execute(["start", name(id)])
  }

  func stop(_ id: UUID) throws {
    try execute(["stop", name(id)])
  }

  func remove(_ id: UUID) throws {
    try execute(["delete", name(id)])
  }

  private func name(_ id: UUID) -> String {
    "ryoiki-\(id.uuidString.lowercased())"
  }

  private struct Service: Decodable {
    struct Component: Decodable {
      let version: String

      var supported: Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0] == "1" && parts.allSatisfy { UInt($0) != nil }
      }
    }

    let status: String
    let client: Component?
    let server: Component?
  }

  private func checkService() throws {
    let output = try run(["system", "status", "--format", "json"])
    let service = try? JSONDecoder().decode(Service.self, from: output.stdout)
    let update = "Install Apple's container 1.x and run 'container system start'."
    guard output.status == 0, let service, service.status == "running" else {
      let status = service?.status ?? "unknown"
      let hint = service == nil ? update : "Run 'container system start'."
      throw output.failure("container system status: \(status) (exit \(output.status)). \(hint)")
    }

    guard let client = service.client, let server = service.server,
      client.supported, server.supported
    else {
      let client = service.client?.version ?? "unknown"
      let server = service.server?.version ?? "unknown"
      throw output.failure("Incompatible container client \(client) or server \(server). \(update)")
    }
    reportDiagnostics(in: output)
  }

  private struct Entry: Decodable {
    struct Configuration: Decodable {
      let id: String
      let labels: [String: String]
    }

    struct Status: Decodable {
      let state: String
    }

    let id: String
    let configuration: Configuration
    let status: Status
  }

  private func state(of id: UUID, in output: AppleContainerCommand.Output) throws -> ContainerState
  {
    // Inventory can contain environment secrets. Never echo the JSON in diagnostics.
    guard let entries = try? JSONDecoder().decode([Entry].self, from: output.stdout),
      entries.allSatisfy({ !$0.id.isEmpty && $0.id == $0.configuration.id })
    else {
      throw output.failure(
        "Invalid container inventory. Check 'container list --all --format json'.")
    }

    let expectedName = name(id)
    let expectedLabel = id.uuidString.lowercased()
    let matches = entries.filter {
      $0.id.lowercased() == expectedName
        || $0.configuration.labels[Self.identityLabel]?.lowercased() == expectedLabel
    }
    guard let entry = matches.first else { return .missing }
    guard matches.count == 1, entry.id == expectedName,
      entry.configuration.labels[Self.identityLabel] == expectedLabel
    else {
      throw output.failure("Cannot establish a unique identity for \(expectedName).")
    }

    switch entry.status.state {
    case "running": return .running
    case "stopped": return .stopped
    default:
      throw output.failure("Unknown state '\(entry.status.state)' for \(expectedName).")
    }
  }

  private func execute(_ arguments: [String]) throws {
    try reportDiagnostics(in: checkedOutput(arguments))
  }

  private func reportDiagnostics(in output: AppleContainerCommand.Output) {
    if !output.stderr.isEmpty { onDiagnostic(escapedDiagnostic(output.stderr)) }
  }

  private func checkedOutput(_ arguments: [String]) throws -> AppleContainerCommand.Output {
    let output = try run(arguments)
    guard output.status == 0 else {
      throw output.failure("container \(arguments[0]) exited with status \(output.status).")
    }
    return output
  }
}
