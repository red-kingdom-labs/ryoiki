// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import System
import Testing

@testable import RyoikiCore

final class CLITests {
  @Test func pathsCannotForgeEnvironmentOutput() async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }
    let id = UUID()
    let root = sandbox.appending("project\nEnvironment \(id)\u{1B}[2K")
    try FileManager.default.createDirectory(atPath: root.string, withIntermediateDirectories: false)
    try "[environment]\ncontainerfile = 'Containerfile'".write(
      toFile: root.appending("ryoiki.toml").string, atomically: false, encoding: .utf8)
    try "".write(toFile: root.appending("Containerfile").string, atomically: false, encoding: .utf8)
    for command in ["status", "validate"] {
      let result = try await runInSandbox(command, from: root, sandbox: sandbox)
      #expect(result.status == 0)
      #expect(result.stdout.split(separator: "\n").count == 1)
      #expect(result.stdout.contains("project\\nEnvironment \(id)\\u{1B}[2K"))
      #expect(result.stderr.isEmpty)
    }
  }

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

  @Test func registeredStatusAndMissingChildConfigurationAreReadOnly() async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let parent = sandbox.appending("project")
    let child = parent.appending("nested")
    let source = child.appending("src")
    let directory = sandbox.appending("Library/Application Support/Ryoiki")
    let database = URL(filePath: directory.appending("registry.sqlite3").string)
    try FileManager.default.createDirectory(
      atPath: source.string, withIntermediateDirectories: true)
    for path in [parent, child] {
      try "# project".write(
        toFile: path.appending("ryoiki.toml").string, atomically: false, encoding: .utf8)
    }
    let registry = EnvironmentRegistry(directory: directory)
    let owner = try registry.provision(at: child)
    let original = try Data(contentsOf: database)

    let result = try await runInSandbox("status", from: source, sandbox: sandbox)
    #expect(result.status == 0)
    #expect(result.stdout == "\(child)\nEnvironment \(owner.id)\n")
    #expect(result.stderr.isEmpty)

    try FileManager.default.removeItem(atPath: child.appending("ryoiki.toml").string)
    for command in ["status", "validate"] {
      let failed = try await runInSandbox(command, from: source, sandbox: sandbox)
      #expect(failed.status != 0)
      #expect(failed.stdout.isEmpty)
      #expect(failed.stderr.contains("\(child) is missing ryoiki.toml"))
    }
    #expect(try Data(contentsOf: database) == original)
  }

  @Test func statusReportsBothPathsForMovesAndRefusesReplacements() async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }
    let root = sandbox.appending("project")
    let moved = sandbox.appending("moved")
    let registry = EnvironmentRegistry(
      directory: sandbox.appending("Library/Application Support/Ryoiki"))
    try FileManager.default.createDirectory(atPath: root.string, withIntermediateDirectories: false)
    try "".write(toFile: root.appending("ryoiki.toml").string, atomically: false, encoding: .utf8)
    let owner = try registry.provision(at: root)
    try FileManager.default.moveItem(atPath: root.string, toPath: moved.string)
    try FileManager.default.copyItem(atPath: moved.string, toPath: root.string)

    let move = try await runInSandbox("status", from: moved, sandbox: sandbox)
    #expect(move.status != 0)
    #expect(move.stdout.isEmpty)
    #expect(move.stderr.contains(owner.id.uuidString))
    #expect(move.stderr.contains("requires reconciliation"))
    #expect(move.stderr.contains(root.string))
    #expect(move.stderr.contains(moved.string))

    let replacement = try await runInSandbox("status", from: root, sandbox: sandbox)
    #expect(replacement.status != 0)
    #expect(replacement.stdout.isEmpty)
    #expect(replacement.stderr.contains(owner.id.uuidString))
    #expect(replacement.stderr.contains("still owns this path"))
    #expect(try registry.record(id: owner.id) == owner)
  }

  @Test(arguments: ["status", "validate"])
  func reportsAnUnconfiguredDirectory(command: String) async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let result = try await runInSandbox(command, from: sandbox, sandbox: sandbox)

    #expect(result.status != 0)
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.contains("No workspace found"))
    #expect(result.stderr.contains(sandbox.string))
    #expect(result.stderr.contains("ryoiki.toml"))
  }

  @Test(arguments: ["status", "validate"])
  func reportsAnInvalidChildInsteadOfSelectingTheParent(command: String) async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let configuration = sandbox.appending("ryoiki.toml")
    let child = sandbox.appending("child")
    let invalid = child.appending("ryoiki.toml")

    try "".write(toFile: configuration.string, atomically: false, encoding: .utf8)
    try FileManager.default.createDirectory(
      atPath: invalid.string, withIntermediateDirectories: true
    )

    let result = try await runInSandbox(command, from: child, sandbox: sandbox)

    #expect(result.status != 0)
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.contains(invalid.string))
    #expect(result.stderr.contains("regular file"))
  }

  @Test func validateHelp() async throws {
    let result = try await run(["validate", "--help"])
    #expect(result.status == 0)
    #expect(result.stdout.contains("USAGE: ryoiki validate"))
    #expect(result.stderr.isEmpty)
  }

  @Test func validateChecksOnlyTheNearestConfigurationWithoutRunningProjectCode() async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let child = sandbox.appending("child")
    let source = child.appending("src")
    let alias = sandbox.appending("alias")
    let containerfile = sandbox.appending("Containerfile")
    let configuration = sandbox.appending("ryoiki.toml")
    let contents = "[environment]\ncontainerfile = 'Containerfile'"
    let script = "#!/bin/sh\necho executed > ran"

    try FileManager.default.createDirectory(
      atPath: source.string, withIntermediateDirectories: true
    )
    try FileManager.default.createSymbolicLink(
      atPath: alias.string, withDestinationPath: source.string
    )
    try contents.write(toFile: configuration.string, atomically: false, encoding: .utf8)
    try script.write(toFile: containerfile.string, atomically: false, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: containerfile.string
    )

    for directory in [source, alias] {
      let valid = try await runInSandbox("validate", from: directory, sandbox: sandbox)
      #expect(valid.status == 0)
      #expect(valid.stdout == "Valid configuration at \(sandbox).\n")
      #expect(valid.stderr.isEmpty)
      #expect(try Data(contentsOf: URL(filePath: configuration.string)) == Data(contents.utf8))
      #expect(try Data(contentsOf: URL(filePath: containerfile.string)) == Data(script.utf8))
    }

    let childFile = child.appending("ryoiki.toml")
    try "\(contents)\ncpus = 0".write(toFile: childFile.string, atomically: false, encoding: .utf8)

    let invalid = try await runInSandbox("validate", from: source, sandbox: sandbox)
    #expect(invalid.status != 0)
    #expect(invalid.stdout.isEmpty)
    #expect(invalid.stderr.contains(childFile.string))
    #expect(invalid.stderr.contains("environment.cpus"))
  }

  @Test(arguments: [
    ("x = ", "[", "]", 2),
    ("x = ", "{ x = ", "}", 2),
    ("", "x.", "", 2),
    ("x = ", "[\n# next level\n", "]", 130),
    ("x = ", "{ a.b.c = [", "]}", 2),
  ])
  func excessiveNestingReportsAnErrorWithoutCrashing(
    prefix: String, opening: String, closing: String, line: Int
  ) async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let file = sandbox.appending("ryoiki.toml")
    let leaf = closing.isEmpty ? "x = 1" : "1"
    let input =
      "# project\n" + prefix + String(repeating: opening, count: 128)
      + leaf + String(repeating: closing, count: 128)
    try input.write(toFile: file.string, atomically: false, encoding: .utf8)

    let result = try await runInSandbox("validate", from: sandbox, sandbox: sandbox)
    #expect(result.status != 0)
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.contains(file.string))
    #expect(result.stderr.contains("(Line \(line))"))
    #expect(result.stderr.contains("nesting"))
  }

  @Test(arguments: [
    (#""bad\u001B[2K\rkey\n" = 1"#, #"bad\u{1B}[2K\rkey\n"#),
    (#"environment.containerfile = "bad\u001B[2K\rfile\n""#, #"bad\u{1B}[2K\rfile\n"#),
    (#""bad\u009B2K\u2028key" = 1"#, #"bad\u{009B}2K\u{2028}key"#),
    (#""bad\u2029\u202Ekey" = 1"#, #"bad\u{2029}\u{202E}key"#),
  ])
  func diagnosticsKeepUntrustedTextOnOneLine(contents: String, escaped: String) async throws {
    let sandbox = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: sandbox.string) }

    let file = sandbox.appending("ryoiki.toml")
    try contents.write(toFile: file.string, atomically: false, encoding: .utf8)

    let result = try await runInSandbox("validate", from: sandbox, sandbox: sandbox)
    #expect(result.status != 0)
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.contains(file.string))
    #expect(result.stderr.contains(escaped))
    #expect(result.stderr.hasSuffix("\n"))
    let diagnostic = result.stderr.dropLast()
    #expect(diagnostic.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil)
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
