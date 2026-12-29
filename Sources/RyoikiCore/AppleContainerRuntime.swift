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
        guard let match = version.wholeMatch(of: #/1\.([0-9]+)\.([0-9]+)/#),
          let minor = UInt(match.1), let patch = UInt(match.2)
        else { return false }
        return (minor, patch) >= (4, 1)
      }
    }

    let status: String
    let client: Component?
    let server: Component?

    // Older clients report only the server version, at the top level.
    let apiServerVersion: String?
  }

  private func checkService() throws {
    let output = try run(["system", "status", "--format", "json"])
    let requirement = "1.4.1 or later in the 1.x series"

    guard let service = output.decode(Service.self) else {
      throw output.failure(
        "Cannot verify 'container system status' (exit \(output.status)). "
          + "Check for Apple's container \(requirement) and run 'container system start'.")
    }
    guard output.status == 0, service.status == "running" else {
      throw output.failure(
        "'container system status' reported \(service.status) (exit \(output.status)). "
          + "Run 'container system start'.")
    }

    let stop = "Run 'container system stop' (this stops all running containers)."
    let server = service.server?.version ?? service.apiServerVersion ?? "unknown"
    guard service.client?.supported == true else {
      let client = service.client?.version ?? "unknown"
      throw output.failure(
        "Incompatible container client \(client) (server \(server)). \(stop) "
          + "Install Apple's container \(requirement), then run 'container system start'.")
    }
    guard service.server?.supported == true else {
      throw output.failure(
        "Incompatible container server \(server). Expected \(requirement). \(stop) "
          + "Then run 'container system start' to load the installed server.")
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
    guard let entries = output.decode([Entry].self),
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

extension AppleContainerCommand.Output {
  /// JSONDecoder silently picks one value for repeated keys. Check the UTF-8 wire
  /// format first so conflicting identities or service versions cannot disappear.
  fileprivate func decode<Value: Decodable>(_ type: Value.Type) -> Value? {
    // Reject raw NULs so Foundation cannot interpret the bytes as UTF-16 or UTF-32.
    guard !stdout.contains(0), hasUniqueKeys() else { return nil }
    return try? JSONDecoder().decode(type, from: stdout)
  }

  private func hasUniqueKeys() -> Bool {
    let decoder = JSONDecoder()
    var objects: [Set<String>] = []
    var lastString: Range<Data.Index>?
    var input = stdout

    // Only a colon outside a string identifies a key. Leave syntax validation
    // and unescaping (including Unicode escapes in keys) to Foundation.
    while let byte = input.popFirst() {
      switch Unicode.Scalar(byte) {
      case "{":
        objects.append([])
      case "}":
        guard objects.popLast() != nil else { return false }
      case "\"":
        let start = input.startIndex - 1
        while let next = input.popFirst() {
          if next == UInt8(ascii: "\\") {
            _ = input.popFirst()
          } else if next == UInt8(ascii: "\"") {
            break
          }
        }
        lastString = start..<input.startIndex
      case ":":
        guard !objects.isEmpty, let lastString,
          let key = try? decoder.decode(String.self, from: stdout[lastString]),
          objects[objects.count - 1].insert(key).inserted
        else { return false }
      default:
        continue
      }
    }
    return objects.isEmpty
  }
}
