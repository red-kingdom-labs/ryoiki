// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import RyoikiCore
import System
import Testing

final class WorkspaceDiscoveryTests {
  private let parent: FilePath
  private let child: FilePath
  private let subdirectory: FilePath

  private var childConfiguration: FilePath { child.appending("ryoiki.toml") }

  init() throws {
    parent = try makeTemporaryDirectory()
    child = parent.appending("nested project")
    subdirectory = child.appending("src")

    try FileManager.default.createDirectory(
      atPath: subdirectory.string, withIntermediateDirectories: true
    )
    try "".write(toFile: parent.appending("ryoiki.toml").string, atomically: false, encoding: .utf8)
  }

  deinit {
    try? FileManager.default.removeItem(atPath: parent.string)
  }

  @Test func nearestRootWinsWithoutParsingTheConfiguration() throws {
    #expect(try WorkspaceDiscovery.findRoot(from: parent) == parent)
    #expect(try WorkspaceDiscovery.findRoot(from: subdirectory) == parent)

    try "[unfinished".write(toFile: childConfiguration.string, atomically: false, encoding: .utf8)

    #expect(try WorkspaceDiscovery.findRoot(from: child) == child)
    #expect(try WorkspaceDiscovery.findRoot(from: subdirectory) == child)
  }

  @Test func registeredChildWithoutConfigurationBlocksItsParentThroughAnAlias() throws {
    let alias = parent.appending("alias")
    try FileManager.default.createSymbolicLink(
      atPath: alias.string, withDestinationPath: subdirectory.string
    )

    var lookups: [FilePath] = []
    #expect(throws: WorkspaceDiscoveryError.missingConfiguration(root: child)) {
      try WorkspaceDiscovery.findRoot(from: alias) { directory in
        lookups.append(directory)
        return directory == child
      }
    }
    #expect(lookups == [subdirectory, child])
  }

  @Test func failedLookupBlocksFallback() {
    enum LookupError: Error { case unavailable }

    #expect(throws: LookupError.unavailable) {
      try WorkspaceDiscovery.findRoot(from: subdirectory) { directory in
        if directory == child { throw LookupError.unavailable }
        return false
      }
    }
  }

  @Test(arguments: ["absent.toml", "../ryoiki.toml"])
  func configurationSymlinkBlocksFallback(destination: String) throws {
    try FileManager.default.createSymbolicLink(
      atPath: childConfiguration.string, withDestinationPath: destination
    )

    #expect(throws: WorkspaceDiscoveryError.notRegularFile(childConfiguration)) {
      try WorkspaceDiscovery.findRoot(from: subdirectory)
    }
  }

  @Test(.enabled(if: geteuid() != 0)) func unreadableConfigurationBlocksFallback() throws {
    try "".write(toFile: childConfiguration.string, atomically: false, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0], ofItemAtPath: childConfiguration.string)

    #expect(throws: WorkspaceDiscoveryError.inaccessible(childConfiguration, .permissionDenied)) {
      try WorkspaceDiscovery.findRoot(from: subdirectory)
    }
  }

  @Test(.enabled(if: geteuid() != 0)) func unsearchableDirectoryBlocksFallback() throws {
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: child.string)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.string)
    }

    #expect(throws: WorkspaceDiscoveryError.inaccessible(childConfiguration, .permissionDenied)) {
      try WorkspaceDiscovery.findRoot(from: child)
    }
  }

  @Test func missingStartDoesNotSelectAnExistingAncestor() {
    let missing = child.appending("absent")
    #expect(throws: WorkspaceDiscoveryError.inaccessible(missing, .noSuchFileOrDirectory)) {
      try WorkspaceDiscovery.findRoot(from: missing)
    }
  }

  @Test func diagnosticEscapesControlsInPathsAndKeepsPrintableUnicode() {
    let path = parent.appending("領域\n\u{1B}[2K")
    let error = WorkspaceDiscoveryError.missingConfiguration(root: path)
    #expect(error.description.contains(#"領域\n\u{1B}[2K"#))
  }
}
