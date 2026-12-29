// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import System
import Testing

@testable import RyoikiCore

final class AppleContainerCommandTests {
  private let directory: FilePath
  private var executable: String { directory.appending("container").string }

  init() throws {
    directory = try makeTemporaryDirectory()
    try FileManager.default.createSymbolicLink(atPath: executable, withDestinationPath: "/bin/sh")
  }

  deinit {
    try? FileManager.default.removeItem(atPath: directory.string)
  }

  @Test func missingAndRelativeExecutablesReportInstallationStep() {
    // Point at the temporary executable without changing the process-wide working directory.
    let depth = FilePath(FileManager.default.currentDirectoryPath).components.count
    let relative = String(repeating: "../", count: depth) + directory.string.dropFirst()
    #expect(FileManager.default.isExecutableFile(atPath: relative + "/container"))

    for path in ["", relative] {
      let runtime = AppleContainerRuntime(run: AppleContainerCommand(searchPath: path).run)
      guard case .indeterminate(let error) = runtime.inspect(UUID()) else {
        Issue.record("Expected missing executable")
        continue
      }
      #expect(error.description.contains("Install"))
      #expect(error.description.contains("PATH"))
    }
  }

  @Test func selectsFirstExecutableFileOnPathIncludingSymlinks() throws {
    let files = FileManager.default
    let folder = directory.appending("folder")
    let nonExecutable = directory.appending("nonExecutable")
    let fallback = directory.appending("fallback")
    try files.createDirectory(
      atPath: folder.appending("container").string, withIntermediateDirectories: true)
    try files.createDirectory(atPath: nonExecutable.string, withIntermediateDirectories: false)
    try #require(
      files.createFile(
        atPath: nonExecutable.appending("container").string, contents: Data(),
        attributes: [.posixPermissions: 0o644]))
    try files.createDirectory(atPath: fallback.string, withIntermediateDirectories: false)
    try files.createSymbolicLink(
      atPath: fallback.appending("container").string, withDestinationPath: "/usr/bin/false")

    let command = AppleContainerCommand(
      searchPath: "\(folder):\(nonExecutable):\(directory):\(fallback)")
    let result = try command.run(["-c", "printf found"])
    #expect(result.status == 0)
    #expect(result.stdout == Data("found".utf8))
  }

  @Test func reportsLaunchFailureIfExecutableDisappears() throws {
    let command = AppleContainerCommand(searchPath: directory.string)
    try FileManager.default.removeItem(atPath: executable)
    #expect {
      try command.run([])
    } throws: { error in
      guard let error = error as? ContainerRuntimeError else { return false }
      return error.description.contains("Cannot launch \(executable)")
    }
  }

  @Test func reportsSignalAndStderr() {
    let command = AppleContainerCommand(searchPath: directory.string)
    #expect(throws: ContainerRuntimeError("container received signal \(SIGKILL). interrupted")) {
      try command.run(["-c", "printf '  interrupted \\n' >&2; kill -KILL $$"])
    }
  }

  @Test func commandCannotReadCallerInput() async throws {
    // Give the caller real input even if the test runner itself has stdin closed.
    _ = try await #require(processExitsWith: .success) { [path = directory.string as String] in
      alarm(10)
      let input = Pipe()
      let bytes = Data("caller input\n".utf8)
      try input.fileHandleForWriting.write(contentsOf: bytes)
      try input.fileHandleForWriting.close()
      try #require(dup2(input.fileHandleForReading.fileDescriptor, STDIN_FILENO) == STDIN_FILENO)

      let result = try AppleContainerCommand(searchPath: path).run(["-c", "/bin/cat"])
      try #require(result.status == 0)
      try #require(result.stdout.isEmpty)
      try #require(try input.fileHandleForReading.readToEnd() == bytes)
    }
  }

  @Test func processDrainsBothStreamsAndKeepsTheExitStatus() throws {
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
}
