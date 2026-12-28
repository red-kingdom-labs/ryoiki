// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import RyoikiCore
import System
import Testing

final class CLITests {
  @Test(arguments: [[], ["-h"], ["--help"]])
  func help(arguments: [String]) async throws {
    let result = try await run(arguments)

    #expect(result.status == 0)
    #expect(result.stdout.contains("USAGE: ryoiki"))
    #expect(result.stdout.contains("--help"))
    #expect(result.stdout.contains("--version"))
    #expect(result.stdout.contains("status"))
    #expect(result.stdout.contains("validate"))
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

  @Test func statusReportsThePhysicalRootWithoutCreatingState() async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let root = sandbox.appending("my project")
    let source = root.appending("src")
    let alias = sandbox.appending("alias")

    try FileManager.default.createDirectory(
      atPath: source.string, withIntermediateDirectories: true
    )
    try FileManager.default.createSymbolicLink(
      atPath: alias.string, withDestinationPath: source.string
    )

    let configuration = root.appending("ryoiki.toml")
    try "# project".write(toFile: configuration.string, atomically: false, encoding: .utf8)

    for directory in [root, source, alias] {
      let result = try await runInSandbox("status", from: directory, sandbox: sandbox)

      #expect(result.status == 0)
      #expect(result.stdout == "\(root)\n")
      #expect(result.stderr.isEmpty)
    }

    #expect(try String(contentsOfFile: configuration.string, encoding: .utf8) == "# project")
  }

  @Test func statusReportsAnUnconfiguredDirectory() async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let result = try await runInSandbox("status", from: sandbox, sandbox: sandbox)

    #expect(result.status != 0)
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.contains("No workspace found"))
    #expect(result.stderr.contains(sandbox.string))
    #expect(result.stderr.contains("ryoiki.toml"))
  }

  @Test func statusReportsAnInvalidChildInsteadOfSelectingTheParent() async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let configuration = sandbox.appending("ryoiki.toml")
    let child = sandbox.appending("child")
    let invalid = child.appending("ryoiki.toml")

    try "".write(toFile: configuration.string, atomically: false, encoding: .utf8)
    try FileManager.default.createDirectory(
      atPath: invalid.string, withIntermediateDirectories: true
    )

    let result = try await runInSandbox("status", from: child, sandbox: sandbox)

    #expect(result.status != 0)
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.contains(invalid.string))
    #expect(result.stderr.contains("regular file"))
  }

  @Test func validateChecksOnlyTheNearestConfigurationWithoutRunningProjectCode() async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let child = sandbox.appending("child")
    let source = child.appending("src")
    let containerfile = sandbox.appending("Containerfile")
    let configuration = sandbox.appending("ryoiki.toml")
    let contents = "[environment]\ncontainerfile = 'Containerfile'"

    try FileManager.default.createDirectory(
      atPath: source.string, withIntermediateDirectories: true
    )
    try contents.write(toFile: configuration.string, atomically: false, encoding: .utf8)
    try "#!/bin/sh\necho executed > ran".write(
      toFile: containerfile.string, atomically: false, encoding: .utf8
    )
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: containerfile.string
    )

    let valid = try await runInSandbox("validate", from: source, sandbox: sandbox)
    #expect(valid.status == 0)
    #expect(valid.stdout == "Valid configuration at \(sandbox).\n")
    #expect(valid.stderr.isEmpty)
    #expect(try String(contentsOfFile: configuration.string, encoding: .utf8) == contents)

    let childFile = child.appending("ryoiki.toml")
    try "\(contents)\ncpus = 0".write(toFile: childFile.string, atomically: false, encoding: .utf8)

    let invalid = try await runInSandbox("validate", from: source, sandbox: sandbox)
    #expect(invalid.status != 0)
    #expect(invalid.stdout.isEmpty)
    #expect(invalid.stderr.contains(childFile.string))
    #expect(invalid.stderr.contains("environment.cpus"))
  }

  private typealias CommandResult = (status: Int32, stdout: String, stderr: String)

  private func runInSandbox(
    _ command: String, from directory: FilePath, sandbox: FilePath
  ) async throws -> CommandResult {
    let before = try FileManager.default.subpathsOfDirectory(atPath: sandbox.string).sorted()

    let result = try await run(
      [command],
      in: directory,
      environment: [
        "HOME": sandbox.string,
        "CFFIXED_USER_HOME": sandbox.string,
        "TMPDIR": sandbox.string,
        "PATH": "",
        "PWD": directory.string,
      ]
    )

    let after = try FileManager.default.subpathsOfDirectory(atPath: sandbox.string).sorted()
    #expect(after == before)

    return result
  }

  private func run(
    _ arguments: [String],
    in directory: FilePath? = nil,
    environment overrides: [String: String] = [:]
  ) async throws -> CommandResult {
    let products = Bundle(for: CLITests.self).bundleURL.deletingLastPathComponent()

    let process = Process()
    process.executableURL = products.appendingPathComponent("ryoiki")
    process.arguments = arguments
    if let directory {
      process.currentDirectoryURL = URL(filePath: directory.string, directoryHint: .isDirectory)
    }

    var environment = ProcessInfo.processInfo.environment
    environment["COLUMNS"] = "80"
    environment.merge(overrides) { _, new in new }
    process.environment = environment

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()

    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    // Capture even a quick exit before starting the asynchronous pipe reads.
    let (exitStatus, continuation) = AsyncStream<Int32>.makeStream()
    process.terminationHandler = { task in
      continuation.yield(task.terminationStatus)
      continuation.finish()
    }
    try process.run()

    async let output = Self.read(stdoutPipe.fileHandleForReading)
    async let diagnostics = Self.read(stderrPipe.fileHandleForReading)
    let (stdout, stderr) = try await (output, diagnostics)

    var exit = exitStatus.makeAsyncIterator()
    let status = try #require(await exit.next())
    try #require(
      process.terminationReason == .exit,
      "ryoiki terminated by signal \(status)"
    )

    return (status, stdout, stderr)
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
