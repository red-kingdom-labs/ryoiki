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

  private func loadConfiguration(from directory: FilePath) throws -> WorkspaceConfiguration {
    try WorkspaceConfiguration.load(from: directory, isRegistered: { _ in false })
  }

  deinit {
    try? FileManager.default.removeItem(atPath: sandbox.string)
  }

  private func configure(_ contents: String) throws {
    try contents.write(toFile: file.string, atomically: false, encoding: .utf8)
  }

  private func expectInvalid(
    _ key: String, from directory: FilePath? = nil, mentioning detail: String? = nil
  ) throws {
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try loadConfiguration(from: directory ?? root)
    }
    #expect(error.file == file)
    #expect(error.key == key)
    #expect(!error.message.isEmpty)
    #expect(error.description == "\(file): \(key): \(error.message)")
    if let detail {
      #expect(error.message.contains(detail))
    }
  }

  @Test func minimalWorkspaceLoadsIdenticallyFromAnySubdirectoryOrAlias() throws {
    let alias = sandbox.appending("alias")
    try FileManager.default.createSymbolicLink(
      atPath: alias.string, withDestinationPath: source.string
    )

    let configuration = try loadConfiguration(from: root)
    #expect(configuration.root == root)
    #expect(configuration.containerfile == containerfile)
    #expect(configuration.cpus == nil)
    #expect(configuration.memoryMiB == nil)
    #expect(try loadConfiguration(from: source) == configuration)
    #expect(try loadConfiguration(from: alias) == configuration)
  }

  @Test func registeredWorkspaceWithConfigurationLoadsFromSubdirectory() throws {
    var lookups: [FilePath] = []
    let configuration = try WorkspaceConfiguration.load(from: source) { directory in
      lookups.append(directory)
      return directory == root
    }

    #expect(configuration.root == root)
    #expect(lookups == [source])
  }

  @Test func invalidChildConfigurationBlocksValidParent() throws {
    let childFile = source.appending("ryoiki.toml")
    try "\(minimal)\ncpus = 0".write(toFile: childFile.string, atomically: false, encoding: .utf8)
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try loadConfiguration(from: source)
    }
    #expect(error.file == childFile)
    #expect(error.key == "environment.cpus")
  }

  @Test(arguments: [
    ("cpus = 1", 1 as UInt32?, nil as UInt32?),
    ("memory = '1MiB'", nil, 1),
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

    let configuration = try loadConfiguration(from: source)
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
    ("[environment]\ncontainerfile = \"Containerfile\\u0000x\"", "environment.containerfile"),
    ("[environment]\ncontanerfile = 'Containerfile'", "environment.contanerfile"),
    ("[environment]\ncontainerfile = 'Containerfile'\ncpu = 2", "environment.cpu"),
    ("[environment]\ncontainerfile = 'Containerfile'\nmemory_mib = 2048", "environment.memory_mib"),
    ("environment.containerfile = 'Containerfile'\n[services.web]", "services"),
    ("environment.containerfile = 'Containerfile'\n[hooks]\nstart = ['echo hi']", "hooks"),
    ("[environment.resources]", "environment.resources"),
  ])
  func rejectsMissingUnknownAndMistypedSettings(contents: String, key: String) throws {
    try configure(contents)
    try expectInvalid(key)
  }

  @Test(arguments: ["42", "['Containerfile']", "{}"])
  func containerfileRequiresAString(value: String) throws {
    try configure("environment.containerfile = \(value)")
    try expectInvalid("environment.containerfile", mentioning: "path string")
  }

  @Test func emptyContainerfilePathReportsTheMissingName() throws {
    try configure("environment.containerfile = ''")
    try expectInvalid("environment.containerfile", mentioning: "nonempty")
  }

  @Test(arguments: ["0", "-1", "1.5", "true", "'2'", "[2]", "4_294_967_296", "9223372036854775808"])
  func rejectsInvalidCPUsBeforeCheckingTheContainerfile(value: String) throws {
    try FileManager.default.removeItem(atPath: containerfile.string)
    try configure("\(minimal)\ncpus = \(value)")
    try expectInvalid("environment.cpus", mentioning: "1 through \(UInt32.max)")
  }

  @Test(arguments: [
    "0", "-1", "1.5", "true",
    "'2048'", "'0MiB'", "'0GiB'", "'-2GiB'", "'+2GiB'",
    "'1.5GiB'", "'2 GiB'", "' 2GiB'", "'2GiB '",
    "'512B'", "'1024K'", "'1024Ki'", "'1024KiB'", "'1PiB'",
    "'4294967296MiB'", "'4194304GiB'", "'4096TiB'", "'99999999999999999999MiB'",
  ])
  func rejectsInvalidMemoryBeforeCheckingTheContainerfile(value: String) throws {
    try FileManager.default.removeItem(atPath: containerfile.string)
    try configure("\(minimal)\nmemory = \(value)")
    try expectInvalid("environment.memory")
  }

  @Test(arguments: ["2048", "['2GiB']", "{}", "''", "'GiB'", "'٢GiB'", "'２MB'"])
  func malformedMemoryExplainsTheExpectedFormat(value: String) throws {
    try FileManager.default.removeItem(atPath: containerfile.string)
    try configure("\(minimal)\nmemory = \(value)")
    try expectInvalid("environment.memory", mentioning: "2GiB")
  }

  @Test(arguments: [
    ("MB", "MiB"),
    ("GB", "GiB"),
    ("gb", "GiB"),
    ("TB", "TiB"),
  ])
  func rejectsDecimalMemoryUnitsWithABinaryHint(unit: String, suggestion: String) throws {
    try configure("\(minimal)\nmemory = '2\(unit)'")
    try expectInvalid(
      "environment.memory",
      mentioning: "Decimal unit '\(unit)' is unsupported. Use '\(suggestion)'."
    )
  }

  @Test func invalidMemoryEscapeIdentifiesTheKeyAndTheProblem() throws {
    try configure("\(minimal)\nmemory = \"2\\qGiB\"")
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try loadConfiguration(from: source)
    }
    #expect(error.key == "environment.memory")
    #expect(error.description.contains("escape"))
  }

  @Test(arguments: [
    ("[unfinished", 3),
    ("containerfile = 'duplicate'", 3),
    ("cpus = ", 3),
    (#""\q" = 1"#, 3),
    ("\"\\q\" = \"\"\"\nfirst\nsecond\n\"\"\"", 3),
    ("\"\\q\" = '''\nfirst\nsecond\n'''", 3),
    ("# comment\n\"\\q\" = \"\"\"\r\ntext\r\n\"\"\"", 4),
  ])
  func malformedTOMLIdentifiesTheFileAndLine(contents: String, line: Int) throws {
    try configure("\(minimal)\n\(contents)\n# End\n")
    try expectSyntaxError(on: line)
  }

  @Test(arguments: [
    ("[environment]\ncontainerfile = \"\"\"\n", "\n\"\"\"\n"),
    ("[environment]\n# comment\n", ""),
    ("[environment]\n# comment\n", "\n# End\n"),
  ])
  func invalidUTF8ReportsTheExactLine(prefix: String, suffix: String) throws {
    let contents = Data(prefix.utf8) + Data([0xFF]) + Data(suffix.utf8)
    try contents.write(to: URL(filePath: file.string))
    try expectSyntaxError(on: 3)
  }

  private func expectSyntaxError(on line: Int, mentioning detail: String? = nil) throws {
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try loadConfiguration(from: source)
    }
    #expect(error.file == file)
    #expect(error.key == nil)
    #expect(error.description.contains(file.string))
    #expect(error.description.contains("(Line \(line))"))
    #expect(error.description.ranges(of: "(Line ").count == 1)
    if let detail {
      #expect(error.message.contains(detail))
    }
  }

  @Test func invalidStringEscapeIdentifiesTheKeyAndTheProblem() throws {
    try configure(#"environment.containerfile = "dev\q""#)
    let error = try #require(throws: WorkspaceConfigurationError.self) {
      try loadConfiguration(from: source)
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

  @Test func doubleDotsWithinAFilenameAreAllowed() throws {
    let target = root.appending("Containerfile..dev")
    try FileManager.default.moveItem(atPath: containerfile.string, toPath: target.string)
    try configure("environment.containerfile = 'Containerfile..dev'")
    #expect(try loadConfiguration(from: source).containerfile == target)
  }

  @Test(arguments: ["'", "\"", "'''", "\"\"\""])
  func nestingIgnoresQuotedPathsAndComments(delimiter: String) throws {
    let punctuation = String(repeating: "[{.", count: 32)
    let name = "Containerfile\"\(punctuation)"
    let encoded = delimiter == "\"" ? name.replacingOccurrences(of: "\"", with: "\\\"") : name
    let newline = delimiter.count == 3 ? "\n" : ""
    let target = root.appending(name)
    try FileManager.default.moveItem(atPath: containerfile.string, toPath: target.string)
    try configure(
      "# \(punctuation)\n[environment]\ncontainerfile = \(delimiter)\(newline)\(encoded)\(delimiter)"
    )

    #expect(try loadConfiguration(from: source).containerfile == target)
  }

  @Test(arguments: [
    (0..<65).map { "extra.k\($0) = []" }.joined(separator: "\n"),
    (0..<65).map { "extra.k\($0) = 1" }.joined(separator: "\n"),
    "extra = { " + (0..<65).map { "k\($0).v = 1" }.joined(separator: ", ") + " }",
  ])
  func shallowSiblingKeysReachSchemaValidation(contents: String) throws {
    try configure(contents)
    try expectInvalid("extra", mentioning: "Unknown key")
  }

  @Test(arguments: ["\"\"\"\"", "''''", "\"\"\"\"\"", "'''''"])
  func nestingAfterMultilineStringWithTrailingQuotes(closing: String) throws {
    let opening = closing.prefix(3)
    let nested = String(repeating: "[", count: 65) + "1" + String(repeating: "]", count: 65)
    try configure("label = \(opening)\ntext\nmore text\(closing)\narray = \(nested)")
    try expectSyntaxError(on: 4, mentioning: "nesting")
  }

  @Test func nestingCountsDottedKeysAcrossInlineTables() throws {
    // Each level adds one dotted key and one inline table.
    let opening = "a.b = { "
    func document(levels: Int) -> String {
      String(repeating: opening, count: levels) + "x = 1" + String(repeating: " }", count: levels)
    }

    try configure(document(levels: 32))
    try expectInvalid("a", mentioning: "Unknown key")

    try configure("# first line\n" + document(levels: 33))
    try expectSyntaxError(on: 2, mentioning: "nesting")
  }

  @Test func resolvesSymlinksWithinTheRoot() throws {
    let link = source.appending("build")
    try FileManager.default.createSymbolicLink(
      atPath: link.string, withDestinationPath: "../Containerfile"
    )
    try configure("[environment]\ncontainerfile = 'src/build'")
    #expect(try loadConfiguration(from: source).containerfile == containerfile)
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
    try expectInvalid(
      "environment.containerfile",
      mentioning: path == "broken" ? "Cannot access" : "outside the workspace"
    )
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
