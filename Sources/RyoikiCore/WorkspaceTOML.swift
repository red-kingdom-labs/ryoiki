// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import System
import TOMLDecoder

enum WorkspaceTOML {
  static func parse(_ data: Data, at file: FilePath) throws -> TOMLTable {
    try checkNesting(in: data, at: file)
    do {
      return try TOMLTable(source: data)
    } catch {
      let message = "Invalid TOML. \(describe(error, in: data))"
      throw WorkspaceConfigurationError(file: file, key: nil, message: message)
    }
  }

  // TOMLDecoder descends recursively into arrays, inline tables and dotted keys.
  // Bound that work before parsing even a value that the schema will reject.
  private static func checkNesting(in data: Data, at file: FilePath) throws {
    let maximumDepth = 64
    var input = data
    var line = 1
    var depth = 0
    var containers: [Int] = []

    while let byte = input.popFirst() {
      switch Unicode.Scalar(byte) {
      case "#":
        input = input.drop(while: { $0 != UInt8(ascii: "\n") })
      case "'", "\"":
        skipString(quotedBy: byte, in: &input, line: &line)
      case "[", "{":
        depth += 1
        containers.append(depth)
      case ".":
        depth += 1
      case "]", "}":
        _ = containers.popLast()
        depth = containers.last ?? 0
      case ",":
        depth = containers.last ?? 0
      case "\n":
        line += 1
        if containers.isEmpty { depth = 0 }
      default:
        continue
      }

      if depth > maximumDepth {
        throw WorkspaceConfigurationError(
          file: file, key: nil,
          message: "Invalid TOML. (Line \(line)) Maximum nesting depth is \(maximumDepth)."
        )
      }
    }
  }

  private static func skipString(quotedBy quote: UInt8, in input: inout Data, line: inout Int) {
    let multiline = input.starts(with: [quote, quote])
    if multiline { input.removeFirst(2) }

    while let byte = input.popFirst() {
      if byte == UInt8(ascii: "\n") {
        line += 1
      } else if quote == UInt8(ascii: "\""), byte == UInt8(ascii: "\\"),
        !multiline || input.first == quote
      {
        // In multiline basic strings TOMLDecoder checks the byte immediately
        // before a possible closing triple, even after a run of backslashes.
        if input.popFirst() == UInt8(ascii: "\n") { line += 1 }
      } else if byte == quote {
        guard multiline else { return }
        if input.starts(with: [quote, quote]) {
          // Up to two quotes may immediately precede the closing triple.
          input = input.drop(while: { $0 == quote })
          return
        }
      }
    }
  }

  private static func describe(_ error: TOMLError, in data: Data) -> String {
    let message = error.description
    guard !message.hasPrefix("(Line ") else { return message }

    // TOMLDecoder omits the line for bad UTF-8 and escapes in quoted keys.
    func reproducesError(_ prefix: Data) -> Bool {
      do {
        _ = try TOMLTable(source: prefix)
        return false
      } catch {
        return error.description == message
      }
    }

    // A key is decoded only after its value has been scanned. Close any unfinished
    // multiline value so the search can locate the key on its opening line.
    let newlines = data.indices.filter { data[$0] == 0x0A }
    var lower = 0
    var upper = newlines.count
    while lower < upper {
      let middle = (lower + upper) / 2
      let prefix = data[...newlines[middle]]
      if reproducesError(prefix)
        || reproducesError(prefix + Data("\"\"\"".utf8))
        || reproducesError(prefix + Data("'''".utf8))
      {
        upper = middle
      } else {
        lower = middle + 1
      }
    }
    return "(Line \(lower + 1)) \(message)"
  }
}
