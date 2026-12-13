// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

@testable import RyoikiCLI
import Testing

@Test func `help uses executable name`() {
    let help = Ryoiki.helpMessage()
    #expect(help.contains("USAGE: ryoiki"))
    #expect(help.contains("--version"))
    #expect(help.contains("status"))
}

@Test func `status parses as a subcommand without arguments`() throws {
    #expect(try Ryoiki.parseAsRoot(["status"]) is Status)
    #expect(throws: (any Error).self) {
        try Ryoiki.parseAsRoot(["status", "unexpected"])
    }
}

@Test func `no arguments show help`() throws {
    var command = try Ryoiki.parse([])
    do {
        try command.run()
        Issue.record("Expected the root command to display help")
    } catch {
        #expect(Ryoiki.exitCode(for: error).rawValue == 0)
        #expect(Ryoiki.message(for: error).contains("USAGE: ryoiki"))
    }
}

@Test func `unknown options are rejected`() {
    #expect(throws: (any Error).self) {
        try Ryoiki.parse(["--unknown-option"])
    }
}

@Test func `lifecycle commands accept no arguments`() throws {
    #expect(try Ryoiki.parseAsRoot(["up"]) is UpCommand)
    #expect(try Ryoiki.parseAsRoot(["stop"]) is StopCommand)
    for command in ["up", "stop"] {
        #expect(Ryoiki.helpMessage().contains(command))
        #expect(throws: (any Error).self) { try Ryoiki.parseAsRoot([command, "extra"]) }
        #expect(throws: (any Error).self) { try Ryoiki.parseAsRoot([command, "--force"]) }
    }
}

@Test func `exec captures everything after the first separator`() throws {
    for executable in ["tool", "--help", "--version", "--", "---", "--generate-completion-script", "-i"] {
        let arguments = [executable, "a b", "", "--", "-x", "--help", "a\nb", "$HOME", "*", "💡"]
        let parsed = try Ryoiki.parseAsRoot(["exec", "--"] + arguments)
        let command = try #require(parsed as? ExecCommand)
        #expect(command.command == arguments)
    }
}

@Test func `exec requires a separator and a nonempty executable`() {
    for arguments in [[], ["tool"], ["--"], ["--", ""], ["--", "", "arg"], ["extra", "--", "tool"]] {
        do {
            _ = try Ryoiki.parseAsRoot(["exec"] + arguments)
            Issue.record("Unexpectedly accepted \(arguments)")
        } catch {
            #expect(Ryoiki.exitCode(for: error).rawValue == 64)
        }
    }
}
