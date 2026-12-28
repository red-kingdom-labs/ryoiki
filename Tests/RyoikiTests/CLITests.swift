// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import RyoikiCore
import Testing

final class CLITests {
  @Test(arguments: [[], ["-h"], ["--help"]])
  func help(arguments: [String]) async throws {
    let result = try await run(arguments)

    #expect(result.status == 0)
    #expect(result.stdout.contains("USAGE: ryoiki"))
    #expect(result.stdout.contains("--help"))
    #expect(result.stdout.contains("--version"))
    #expect(result.stderr.isEmpty)
  }

  @Test func version() async throws {
    let result = try await run(["--version"])

    #expect(result.status == 0)
    #expect(!Ryoiki.version.isEmpty)
    #expect(result.stdout == "\(Ryoiki.version)\n")
    #expect(result.stderr.isEmpty)
  }

  @Test(arguments: ["unknown-command", "--unknown-option"])
  func invalidUsage(argument: String) async throws {
    let result = try await run([argument])

    #expect(result.status != 0)
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.contains(argument))
    #expect(result.stderr.contains("ryoiki --help"))
  }

  private func run(_ arguments: [String]) async throws -> (
    status: Int32, stdout: String, stderr: String
  ) {
    let products = Bundle(for: CLITests.self).bundleURL.deletingLastPathComponent()

    let process = Process()
    process.executableURL = products.appendingPathComponent("ryoiki")
    process.arguments = arguments

    var environment = ProcessInfo.processInfo.environment
    environment["COLUMNS"] = "80"
    process.environment = environment

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()

    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    try process.run()

    async let output = Self.read(stdoutPipe.fileHandleForReading)
    async let diagnostics = Self.read(stderrPipe.fileHandleForReading)
    let (stdout, stderr) = try await (output, diagnostics)

    process.waitUntilExit()

    try #require(
      process.terminationReason == .exit,
      "ryoiki terminated by signal \(process.terminationStatus)"
    )

    return (process.terminationStatus, stdout, stderr)
  }

  private static func read(_ handle: FileHandle) async throws -> String {
    // Keep blocking pipe reads off Swift's cooperative thread pool.
    let data: Data = try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(with: Result { try handle.readToEnd() ?? Data() })
      }
    }
    return String(decoding: data, as: UTF8.self)
  }
}
