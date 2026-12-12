// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

private let minimal = """
[environment]
containerfile = "Containerfile"
"""

private func load(_ source: String, in root: URL) throws -> ProjectConfiguration {
    try Data(source.utf8).write(to: root.appending(path: "ryoiki.toml"))
    return try ProjectConfiguration.load(for: Workspace(root: root, provider: .git))
}

private func readmeExample(containing text: String) throws -> String {
    let tests = URL(filePath: #filePath).deletingLastPathComponent()
    let readme = try String(contentsOf: tests.appending(path: "../../README.md"), encoding: .utf8)
    let blocks = readme.matches(of: /(?s)```toml\n(.*?)\n```/)
    let example = try #require(blocks.first { $0.1.contains(text) })
    return String(example.1)
}

@Test func `the README example loads only from the discovered workspace root`() throws {
    try withDirectory { root in
        let nested = root.appending(path: "one/two")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: ".git"))
        try Data(minimal.utf8).write(to: nested.appending(path: "ryoiki.toml"))

        func discover(_ directory: URL) throws -> Workspace {
            try Workspace.discover(from: directory) { _, _, candidate in
                #expect(candidate.path == root.path)
                return root.path
            }
        }

        let file = root.appending(path: "ryoiki.toml")
        let inner = try discover(nested)
        #expect(throws: ConfigurationError(file: file, problem: .missing)) {
            try ProjectConfiguration.load(for: inner)
        }

        try Data(readmeExample(containing: "[services.postgres]").utf8).write(to: file)
        let config = try ProjectConfiguration.load(for: discover(root))
        #expect(try ProjectConfiguration.load(for: inner) == config)
        #expect(config.environment == .init(containerfile: "Containerfile", cpus: 4, memoryBytes: 4 << 30))
        #expect(config.hooks == [.prepare: ["mix deps.get"], .setup: ["mix ecto.create"], .start: ["mix ecto.migrate"]])
        #expect(config.services == [
            "postgres": .init(
                command: "./scripts/start-postgres",
                phase: .infrastructure,
                ready: .init(probe: .command("pg_isready -h 127.0.0.1"), timeout: .seconds(30)),
            ),
            "web": .init(
                command: "mix phx.server",
                phase: .app,
                ready: .init(probe: .tcp(4000), timeout: .seconds(60)),
            ),
        ])
        #expect(config.tasks == ["test": .init(command: "mix test"), "precommit": .init(command: "mix precommit")])

        let ordered = try load("\(minimal)\n[hooks]\nstart = ['second', 'first', 'second']", in: root)
        #expect(ordered.hooks[.start] == ["second", "first", "second"])
        #expect(try ProjectConfiguration.load(for: inner) == ordered)
    }
}

@Test func `a minimal environment has no implicit resource limits or commands`() throws {
    try withDirectory { root in
        let config = try load(readmeExample(containing: "dev/Containerfile"), in: root)
        #expect(config.environment == .init(containerfile: "dev/Containerfile", cpus: nil, memoryBytes: nil))
        #expect(config.hooks.isEmpty)
        #expect(config.services.isEmpty)
        #expect(config.tasks.isEmpty)
    }
}

@Test func `commands retain arguments whitespace and hook order without running`() throws {
    try withDirectory { root in
        let sentinel = root.appending(path: "unexpected").path
        let command = "  touch \"\(sentinel)\"  "
        let source = """
        \(minimal)
        cpus = 1
        memory = "512MiB"
        [hooks]
        prepare = ['\(command)', 'mix test --only "two words"', 'echo $HOME']
        ready = ['echo ready']
        before_stop = ['echo stop']
        before_destroy = ['echo destroy']
        [services.db]
        command = '\(command)'
        phase = "infrastructure"
        ready = { command = '\(command)', timeout = "1s" }
        [tasks]
        test = '\(command)'
        """
        let config = try load(source, in: root)
        #expect(config.environment.memoryBytes == 512 << 20)
        #expect(config.hooks[.prepare] == [command, #"mix test --only "two words""#, "echo $HOME"])
        #expect(config.hooks[.ready] == ["echo ready"])
        #expect(config.hooks[.beforeStop] == ["echo stop"])
        #expect(config.hooks[.beforeDestroy] == ["echo destroy"])
        #expect(config.services["db"]?.phase == .infrastructure)
        #expect(config.services["db"]?.command == command)
        #expect(config.services["db"]?.ready.probe == .command(command))
        #expect(config.tasks["test"]?.command == command)
        #expect(throws: ConfigurationError.self) {
            try load(source + "\nbad = ''", in: root)
        }
        #expect(!FileManager.default.fileExists(atPath: sentinel))
    }
}

@Test func `a directory in place of the file is a read error`() throws {
    try withDirectory { root in
        let file = root.appending(path: "ryoiki.toml", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let error = try #require(throws: ConfigurationError.self) {
            try ProjectConfiguration.load(for: Workspace(root: root, provider: .git))
        }
        guard case .unreadable = error.problem else {
            Issue.record("Expected a read failure, got \(error)")
            return
        }
        #expect(error.description.contains(file.path))
    }
}

@Test(arguments: [
    ("[environment", "Line 1"),
    ("bad = unquoted", "Line 1"),
    ("key = 1\nkey = 2", "Line 2"),
    (#"unknown = "\q""#, "Illegal escape character 'q'"),
])
func `malformed TOML retains the file and parser diagnostic`(_ source: String, diagnostic: String) throws {
    try withDirectory { root in
        let error = try #require(throws: ConfigurationError.self) {
            try load(source, in: root)
        }
        guard case let .malformed(reason) = error.problem else {
            Issue.record("Expected a TOML error, got \(error)")
            return
        }
        #expect(error.description.contains(root.appending(path: "ryoiki.toml").path))
        #expect(reason.contains(diagnostic))
    }
}

private func expectInvalid(_ source: String, field: String) throws {
    try withDirectory { root in
        let error = try #require(throws: ConfigurationError.self) {
            try load(source, in: root)
        }
        guard case let .invalid(actual, reason) = error.problem else {
            Issue.record("Expected invalid \(field), got \(error)")
            return
        }
        #expect(actual == field)
        #expect(!reason.isEmpty)
        #expect(error.description.contains(root.appending(path: "ryoiki.toml").path))
        #expect(error.description.contains(field))
    }
}

@Test func `canonically equivalent task names cannot hide a blank command`() throws {
    let tasks = """
    \(minimal)
    [tasks]
    "\u{e9}" = ""
    "e\u{301}" = "echo second"
    """
    try expectInvalid(tasks, field: "tasks.\"é\"")
}

@Test func `canonically equivalent service names cannot overwrite another service`() throws {
    let services = """
    \(minimal)
    [services."\u{e9}"]
    command = "first"
    ready = { tcp = 80, timeout = '1s' }
    [services."e\u{301}"]
    command = "second"
    ready = { tcp = 81, timeout = '1s' }
    """
    try expectInvalid(services, field: "services.\"é\"")
}

@Test func `the invalid README example identifies the port`() throws {
    try expectInvalid(readmeExample(containing: "tcp = 0"), field: "services.web.ready.tcp")
}

@Test(arguments: [
    ("", "environment"),
    ("environment = 1", "environment"),
    ("[environment]", "environment.containerfile"),
    ("[environment]\ncontainerfile = '  '", "environment.containerfile"),
    ("[environment]\ncontainerfile = '/tmp/File'", "environment.containerfile"),
    ("[environment]\ncontainerfile = 'dir/../../File'", "environment.containerfile"),
    ("[environment]\ncontainerfile = 'dir/.'", "environment.containerfile"),
    ("[environment]\ncontainerfile = 'dir/'", "environment.containerfile"),
    ("[environment]\ncontainerfile = \"file\\u0000name\"", "environment.containerfile"),
    ("[unknown]", "unknown"),
    ("tasks = []\n\(minimal)", "tasks"),
    ("hooks = false\n\(minimal)", "hooks"),
    ("services = 'db'\n\(minimal)", "services"),
    ("\(minimal)\nram = 1", "environment.ram"),
    ("\(minimal)\n[hooks]\nlaunch = []", "hooks.launch"),
    ("\(minimal)\n[hooks]\nsetup = 'cmd'", "hooks.setup"),
    ("\(minimal)\n[hooks]\nstart = ['first', ' ']", "hooks.start[1]"),
    ("\(minimal)\n[hooks]\nready = [42]", "hooks.ready[0]"),
    ("\(minimal)\n[tasks]\ntest = []", "tasks.test"),
    ("\(minimal)\n[tasks]\n'build.all' = ''", #"tasks."build.all""#),
    ("\(minimal)\n[services.web]", "services.web.command"),
    ("\(minimal)\n[services.web]\ncommand = ''", "services.web.command"),
])
func `invalid schema fields have precise paths`(_ source: String, field: String) throws {
    try expectInvalid(source, field: field)
}

@Test(arguments: ["0", "-1", "1.5", "true", "'2'"])
func `CPUs must be positive integers`(_ value: String) throws {
    try expectInvalid("\(minimal)\ncpus = \(value)", field: "environment.cpus")
}

@Test(arguments: ["512", "'0MiB'", "'-1GiB'", "'1.5GiB'", "'4GB'", "'4 GiB'", "'17179869184GiB'", "'+2MiB'"])
func `memory must fit in bytes and use whole binary units`(_ value: String) throws {
    try expectInvalid("\(minimal)\nmemory = \(value)", field: "environment.memory")
}

private let service = """
\(minimal)
[services.web]
command = "serve"
"""

@Test(arguments: [
    ("phase = 'other'", "phase"),
    ("phase = 1", "phase"),
    ("typo = 1", "typo"),
    ("", "ready"),
    ("ready = false", "ready"),
    ("ready = { timeout = '1s' }", "ready"),
    ("ready = { command = 'ping', tcp = 1, timeout = '1s' }", "ready"),
    ("ready = { command = ' ', timeout = '1s' }", "ready.command"),
    ("ready = { http = 1, timeout = '1s' }", "ready.http"),
    ("ready = { tcp = 0, timeout = '1s' }", "ready.tcp"),
    ("ready = { tcp = 65536, timeout = '1s' }", "ready.tcp"),
    ("ready = { tcp = '4000', timeout = '1s' }", "ready.tcp"),
    ("ready = { tcp = 80 }", "ready.timeout"),
])
func `a service requires a known phase and one valid readiness probe`(_ fields: String, field: String) throws {
    try expectInvalid("\(service)\n\(fields)", field: "services.web.\(field)")
}

@Test(arguments: ["1", "'0s'", "'-1s'", "'1.2s'", "'10'", "'30ms'", "'9223372036854775808s'"])
func `readiness requires a positive whole second timeout`(_ value: String) throws {
    try expectInvalid("\(service)\nready = { tcp = 80, timeout = \(value) }", field: "services.web.ready.timeout")
}

@Test(arguments: [UInt16(1), UInt16.max])
func `both port boundaries are valid`(_ port: UInt16) throws {
    try withDirectory { root in
        let config = try load("\(service)\nready = { tcp = \(port), timeout = '1s' }", in: root)
        #expect(config.services["web"]?.ready.probe == .tcp(port))
    }
}
