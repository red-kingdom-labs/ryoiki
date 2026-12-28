// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import RyoikiCore
import System
import Testing

final class WorkspaceConfigurationTests {
  private let sandbox: FilePath
  private let root: FilePath
  private let source: FilePath
  private var file: FilePath { root.appending("ryoiki.toml") }
  private var containerfile: FilePath { root.appending("Containerfile") }
  private let minimal = """
    [environment]
    containerfile = "Containerfile"
    """

  init() throws {
    sandbox = try makeTemporaryDirectory()
    root = sandbox.appending("project")
    source = root.appending("src")
    try FileManager.default.createDirectory(
      atPath: source.string, withIntermediateDirectories: true
    )
    try "".write(toFile: containerfile.string, atomically: false, encoding: .utf8)
    try configure(minimal)
  }

  deinit {
    try? FileManager.default.removeItem(atPath: sandbox.string)
  }

  private func configure(_ contents: String) throws {
    try contents.write(toFile: file.string, atomically: false, encoding: .utf8)
  }

  private func expectInvalid(_ key: String, from directory: FilePath? = nil) throws {
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try WorkspaceConfiguration.load(from: directory ?? root)
    }
    #expect(error.file == file)
    #expect(error.key == key)
    #expect(error.description.contains(file.string))
    #expect(error.description.contains(key))
  }

  @Test func minimalWorkspaceLoadsIdenticallyFromAnySubdirectoryOrAlias() throws {
    let alias = sandbox.appending("alias")
    try FileManager.default.createSymbolicLink(
      atPath: alias.string, withDestinationPath: source.string
    )

    let configuration = try WorkspaceConfiguration.load(from: root)
    #expect(configuration.root == root)
    #expect(configuration.containerfile == containerfile)
    #expect(configuration.cpus == nil)
    #expect(configuration.memoryMiB == nil)
    #expect(try WorkspaceConfiguration.load(from: source) == configuration)
    #expect(try WorkspaceConfiguration.load(from: alias) == configuration)
  }

  @Test(arguments: [
    ("cpus = 1", 1 as UInt32?, nil as UInt32?),
    ("memory = '1024M'", nil, 1024),
    ("memory = '512mi'", nil, 512),
    ("memory = '2048MiB'", nil, 2048),
    ("memory = '2g'", nil, 2048),
    ("memory = '4Gi'", nil, 4096),
    ("cpus = 4\nmemory = '8GiB'", 4, 8192),
    ("memory = '1TiB'", nil, 1_048_576),
    ("memory = '2t'", nil, 2_097_152),
    ("memory = '1Ti'", nil, 1_048_576),
    ("cpus = 4294967295\nmemory = '4294967295MiB'", UInt32.max, UInt32.max),
    ("memory = '4194303GiB'", nil, 4_294_966_272),
    ("memory = '4095TiB'", nil, 4_293_918_720),
  ])
  func optionalLimitsAndNestedContainerfile(
    settings: String, cpus: UInt32?, memory: UInt32?
  ) throws {
    let nested = source.appending("Containerfile dev")
    try FileManager.default.moveItem(atPath: containerfile.string, toPath: nested.string)
    try configure(
      """
      [environment]
      containerfile = './src/Containerfile dev' # relative to the root
      \(settings)
      """)

    let configuration = try WorkspaceConfiguration.load(from: source)
    #expect(configuration.root == root)
    #expect(configuration.containerfile == nested)
    #expect(configuration.cpus == cpus)
    #expect(configuration.memoryMiB == memory)
  }

  @Test(arguments: [
    ("", "environment"),
    ("environment = false", "environment"),
    ("[[environment]]", "environment"),
    ("[environment]", "environment.containerfile"),
    ("[environment]\ncontainerfile = 42", "environment.containerfile"),
    ("[environment]\ncontainerfile = ['Containerfile']", "environment.containerfile"),
    ("[environment]\ncontainerfile = ''", "environment.containerfile"),
    ("[environment]\ncontainerfile = \"Containerfile\\u0000x\"", "environment.containerfile"),
    ("[environment]\ncontanerfile = 'Containerfile'", "environment.contanerfile"),
    ("[environment]\ncontainerfile = 'Containerfile'\ncpu = 2", "environment.cpu"),
    ("[environment]\ncontainerfile = 'Containerfile'\nmemory_mib = 2048", "environment.memory_mib"),
    ("environment.containerfile = 'Containerfile'\n[services.web]", "services"),
    ("[environment.resources]", "environment.resources"),
  ])
  func rejectsMissingUnknownAndMistypedSettings(contents: String, key: String) throws {
    try configure(contents)
    try expectInvalid(key)
  }

  @Test(arguments: ["0", "-1", "1.5", "true", "'2'", "[2]", "4_294_967_296", "9223372036854775808"])
  func rejectsInvalidCPUsBeforeCheckingTheContainerfile(value: String) throws {
    try FileManager.default.removeItem(atPath: containerfile.string)
    try configure("\(minimal)\ncpus = \(value)")
    try expectInvalid("environment.cpus")
  }

  @Test(arguments: [
    "0", "-1", "1.5", "true",
    "''", "'GiB'", "'2048'", "'0MiB'", "'0GiB'", "'-2GiB'", "'+2GiB'",
    "'1.5GiB'", "'2 GiB'", "' 2GiB'", "'2GiB '",
    "'512B'", "'1024K'", "'1024Ki'", "'1024KiB'", "'1PiB'",
    "'4294967296MiB'", "'4194304GiB'", "'4096TiB'", "'99999999999999999999MiB'",
  ])
  func rejectsInvalidMemoryBeforeCheckingTheContainerfile(value: String) throws {
    try FileManager.default.removeItem(atPath: containerfile.string)
    try configure("\(minimal)\nmemory = \(value)")
    try expectInvalid("environment.memory")
  }

  @Test(arguments: ["2048", "['2GiB']", "{}"])
  func nonStringMemoryExplainsTheExpectedFormat(value: String) throws {
    try FileManager.default.removeItem(atPath: containerfile.string)
    try configure("\(minimal)\nmemory = \(value)")
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try WorkspaceConfiguration.load(from: root)
    }
    #expect(error.file == file)
    #expect(error.key == "environment.memory")
    #expect(error.message.contains("2GiB"))
  }

  @Test(arguments: [
    ("512MB", "MiB"),
    ("2GB", "GiB"),
    ("2gb", "GiB"),
    ("1TB", "TiB"),
  ])
  func rejectsDecimalMemoryUnitsWithABinaryHint(value: String, suggestion: String) throws {
    try configure("\(minimal)\nmemory = '\(value)'")
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try WorkspaceConfiguration.load(from: root)
    }
    #expect(error.file == file)
    #expect(error.key == "environment.memory")
    #expect(error.description.contains(suggestion))
  }

  @Test func invalidMemoryEscapeIdentifiesTheKeyAndTheProblem() throws {
    try configure("\(minimal)\nmemory = \"2\\qGiB\"")
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try WorkspaceConfiguration.load(from: source)
    }
    #expect(error.key == "environment.memory")
    #expect(error.description.contains("escape"))
  }

  @Test(arguments: [
    Data("[unfinished".utf8),
    Data("containerfile = 'duplicate'".utf8),
    Data("cpus = ".utf8),
    Data(#""\q" = 1"#.utf8),
    Data([0xFF]),
  ])
  func malformedTOMLIdentifiesTheFileAndLine(line: Data) throws {
    let contents = Data("\(minimal)\n".utf8) + line + Data("\n# End\n".utf8)
    try contents.write(to: URL(filePath: file.string))
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try WorkspaceConfiguration.load(from: source)
    }
    #expect(error.description.contains(file.string))
    #expect(error.description.contains("Line 3"))
  }

  @Test func invalidStringEscapeIdentifiesTheKeyAndTheProblem() throws {
    try configure(#"environment.containerfile = "dev\q""#)
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try WorkspaceConfiguration.load(from: source)
    }
    #expect(error.key == "environment.containerfile")
    #expect(error.description.contains("escape"))
  }

  @Test(arguments: [
    "../Containerfile", "src/../../Containerfile", "src/../Containerfile", "missing", "src",
    "Containerfile/",
  ])
  func rejectsTraversalAndInvalidFiles(path: String) throws {
    try "".write(
      toFile: sandbox.appending("Containerfile").string, atomically: false, encoding: .utf8
    )
    try configure("[environment]\ncontainerfile = '\(path)'")
    try expectInvalid("environment.containerfile", from: source)
  }

  @Test func rejectsAbsolutePathsEvenInsideTheRoot() throws {
    try configure("[environment]\ncontainerfile = '\(containerfile)'")
    try expectInvalid("environment.containerfile")
  }

  @Test func resolvesSymlinksWithinTheRoot() throws {
    let link = source.appending("build")
    try FileManager.default.createSymbolicLink(
      atPath: link.string, withDestinationPath: "../Containerfile"
    )
    try configure("[environment]\ncontainerfile = 'src/build'")
    #expect(try WorkspaceConfiguration.load(from: source).containerfile == containerfile)
  }

  @Test(arguments: ["link", "dir/Containerfile", "broken"])
  func rejectsDanglingLinksAndEscapesToASiblingWithTheSamePrefix(path: String) throws {
    let sibling = sandbox.appending("project-other")
    let outside = sibling.appending("Containerfile")
    try FileManager.default.createDirectory(
      atPath: sibling.string, withIntermediateDirectories: false
    )
    try "".write(toFile: outside.string, atomically: false, encoding: .utf8)
    for (name, target) in [
      ("link", outside.string), ("dir", sibling.string), ("broken", "missing"),
    ] {
      try FileManager.default.createSymbolicLink(
        atPath: root.appending(name).string, withDestinationPath: target
      )
    }

    try configure("[environment]\ncontainerfile = '\(path)'")
    try expectInvalid("environment.containerfile")
  }

  @Test(.enabled(if: geteuid() != 0)) func rejectsUnreadableContainerfile() throws {
    try FileManager.default.setAttributes(
      [.posixPermissions: 0], ofItemAtPath: containerfile.string
    )
    try expectInvalid("environment.containerfile")
  }

  @Test func registeredChildWithoutConfigurationBlocksTheParent() {
    #expect(throws: WorkspaceDiscoveryError.missingConfiguration(root: source)) {
      try WorkspaceConfiguration.load(from: source) { $0 == source }
    }
  }
}
