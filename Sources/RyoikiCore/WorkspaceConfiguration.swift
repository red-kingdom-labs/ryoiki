// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import System
import TOMLDecoder

/// The validated build context and environment settings of a single workspace.
public struct WorkspaceConfiguration: Equatable, Sendable {
  /// The physical workspace root, also used as the build context.
  public let root: FilePath
  /// The absolute path of the regular file after resolving symlinks.
  public let containerfile: FilePath
  public let cpus: UInt32?
  public let memoryMiB: UInt32?

  /// Selects a root once, then validates only that workspace without running project code.
  public static func load(
    from directory: FilePath = ".",
    isRegistered: (FilePath) throws -> Bool = { _ in false }
  ) throws -> Self {
    let root = try WorkspaceDiscovery.findRoot(from: directory, isRegistered: isRegistered)
    let file = root.appending(WorkspaceDiscovery.configurationName)
    let document = try readDocument(at: file)

    if let key = document.keys.first(where: { $0 != "environment" }) {
      throw WorkspaceConfigurationError(file: file, key: key, message: "Unknown key.")
    }
    guard let environment = try? document.table(forKey: "environment") else {
      throw WorkspaceConfigurationError(
        file: file, key: "environment", message: "Expected an [environment] table."
      )
    }

    let allowedKeys = ["containerfile", "cpus", "memory"]
    if let key = environment.keys.first(where: { !allowedKeys.contains($0) }) {
      throw WorkspaceConfigurationError(
        file: file, key: "environment.\(key)", message: "Unknown key."
      )
    }

    let cpus = try parseCPUs(in: environment, at: file)
    let memoryMiB = try parseMemory(in: environment, at: file)
    let containerfile = try resolveContainerfile(in: environment, at: file)

    return Self(root: root, containerfile: containerfile, cpus: cpus, memoryMiB: memoryMiB)
  }

  private static func parseCPUs(in environment: TOMLTable, at file: FilePath) throws -> UInt32? {
    guard environment.contains(key: "cpus") else { return nil }
    guard let value = try? environment.integer(forKey: "cpus"),
      let limit = UInt32(exactly: value), limit > 0
    else {
      throw WorkspaceConfigurationError(
        file: file, key: "environment.cpus",
        message: "Expected an integer from 1 through \(UInt32.max)."
      )
    }
    return limit
  }

  private static func stringValue(
    for key: String, in environment: TOMLTable, at file: FilePath, formatHint: String
  ) throws -> String {
    do {
      return try environment.string(forKey: key)
    } catch {
      // TOMLDecoder reports arrays and tables as missing when read as scalars.
      // Keep the parser's diagnostic for a malformed string, such as a bad escape.
      let wrongType =
        error.description.contains("Type mismatch")
        || (try? environment.array(forKey: key)) != nil
        || (try? environment.table(forKey: key)) != nil
      throw WorkspaceConfigurationError(
        file: file, key: "environment.\(key)", message: wrongType ? formatHint : error.description
      )
    }
  }

  private static func parseMemory(in environment: TOMLTable, at file: FilePath) throws -> UInt32? {
    guard environment.contains(key: "memory") else { return nil }

    func invalid(_ message: String) -> WorkspaceConfigurationError {
      WorkspaceConfigurationError(file: file, key: "environment.memory", message: message)
    }

    let formatHint =
      "Expected a string containing a positive integer and a binary unit "
      + "(M, Mi, MiB, G, Gi, GiB, T, Ti, or TiB), such as '512MiB' or '2GiB'."
    let raw = try stringValue(for: "memory", in: environment, at: file, formatHint: formatHint)

    let digits = raw.prefix { $0.isASCII && $0.isNumber }
    let unit = raw.dropFirst(digits.count)
    guard !digits.isEmpty else {
      throw invalid(formatHint)
    }

    let multiplierMiB: UInt32
    switch unit.lowercased() {
    case "m", "mi", "mib":
      multiplierMiB = 1
    case "g", "gi", "gib":
      multiplierMiB = 1024
    case "t", "ti", "tib":
      multiplierMiB = 1024 * 1024
    case "mb", "gb", "tb":
      let binaryUnit = "\(unit.prefix(1).uppercased())iB"
      throw invalid("Decimal unit '\(unit)' is unsupported. Use '\(binaryUnit)'.")
    default:
      throw invalid(formatHint)
    }

    guard let amount = UInt32(digits), amount > 0 else {
      throw invalid("Memory must be between 1MiB and \(UInt32.max)MiB.")
    }

    let (totalMiB, overflow) = amount.multipliedReportingOverflow(by: multiplierMiB)
    guard !overflow else {
      throw invalid("Memory must be between 1MiB and \(UInt32.max)MiB.")
    }

    return totalMiB
  }

  private static func readDocument(at file: FilePath) throws -> TOMLTable {
    let data: Data
    do {
      let descriptor = try FileDescriptor.open(file, .readOnly, options: [.noFollow, .nonBlocking])
      data = try descriptor.closeAfter {
        try FileHandle(fileDescriptor: descriptor.rawValue).readToEnd() ?? Data()
      }
    } catch {
      throw WorkspaceConfigurationError(
        file: file, key: nil, message: "Cannot read file (\(error))."
      )
    }

    do {
      return try TOMLTable(source: data)
    } catch {
      let message = "Invalid TOML. \(describe(error, in: data))"
      throw WorkspaceConfigurationError(file: file, key: nil, message: message)
    }
  }

  private static func describe(_ error: TOMLError, in data: Data) -> String {
    let message = error.description
    guard !message.hasPrefix("(Line ") else { return message }

    // TOMLDecoder omits the line for bad UTF-8 and escapes in quoted keys.
    // Find the first line that reproduces the error, preserving multiline context.
    let newlines = data.indices.filter { data[$0] == 0x0A }
    var lower = 0
    var upper = newlines.count
    while lower < upper {
      let middle = (lower + upper) / 2
      do {
        _ = try TOMLTable(source: data[...newlines[middle]])
      } catch {
        if error.description == message {
          upper = middle
          continue
        }
      }
      lower = middle + 1
    }
    return "(Line \(lower + 1)) \(message)"
  }

  private static func resolveContainerfile(
    in environment: TOMLTable, at file: FilePath
  ) throws -> FilePath {
    func invalid(_ message: String) -> WorkspaceConfigurationError {
      WorkspaceConfigurationError(file: file, key: "environment.containerfile", message: message)
    }

    guard environment.contains(key: "containerfile") else {
      throw invalid("Missing required path.")
    }

    let value = try stringValue(
      for: "containerfile", in: environment, at: file, formatHint: "Expected a path string."
    )

    guard !value.isEmpty, !value.utf8.contains(0), !value.hasSuffix("/") else {
      throw invalid("Expected a nonempty path naming a file.")
    }

    let relative = FilePath(value)
    guard !relative.isAbsolute, !relative.components.contains("..") else {
      throw invalid("Expected a workspace-relative path without '..' components.")
    }

    let root = file.removingLastComponent()
    do {
      let resolved = try WorkspaceDiscovery.physicalPath(of: root.pushing(relative))
      guard resolved.starts(with: root) else {
        throw invalid("'\(value)' resolves outside the workspace.")
      }
      guard try WorkspaceDiscovery.hasReadableRegularFile(at: resolved) else {
        throw invalid("No file found at \(resolved).")
      }
      return resolved
    } catch let error as WorkspaceDiscoveryError {
      throw invalid(error.description)
    }
  }
}

public struct WorkspaceConfigurationError: Error, Equatable, CustomStringConvertible {
  public let file: FilePath
  public let key: String?
  public let message: String

  public var description: String {
    let location = key.map { "\(file): \($0)" } ?? file.string
    return "\(location): \(message)"
  }
}
