// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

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

  @Test func skipsDirectoriesAndFollowsExecutableSymlinks() throws {
    let earlier = directory.appending("earlier")
    try FileManager.default.createDirectory(
      atPath: earlier.appending("container").string, withIntermediateDirectories: true)
    let command = AppleContainerCommand(searchPath: "\(earlier):\(directory)")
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
      try command.run(["-c", "printf interrupted >&2; kill -KILL $$"])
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
