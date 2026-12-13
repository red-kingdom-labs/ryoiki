// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
@testable import RyoikiCore
import Testing

extension SmokeCLI {
    func checkExec(in root: URL) throws {
        try checkOptionBoundary(in: root)
        try checkStreams(in: root)
        try checkSignal(SIGINT, name: "INT", in: root)
        try checkSignal(SIGTERM, name: "TERM", in: root)
    }

    func expectUnavailable(in root: URL, reason: String) throws {
        let result = try runProcess(process(["exec", "--", "true"], in: root))
        #expect(result.termination == .exit(1))
        #expect(result.stdout.isEmpty)
        #expect(result.diagnostic.contains(reason))
        #expect(result.diagnostic.contains("ryoiki up"))
    }

    private func checkOptionBoundary(in root: URL) throws {
        // Even an executable named like a host option must reach the guest.
        let install = #"""
        printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$@"' 'exit 127' > /usr/local/bin/--help
        chmod +x /usr/local/bin/--help
        """#
        let setup = try runProcess(process(["exec", "--", "sh", "-ec", install], in: root))
        try #require(setup.termination == .exit(0), "\(setup.diagnostic)")
        let arguments = ["exec", "--", "--help", "--generate-completion-script", "zsh"]
        let result = try runProcess(process(arguments, in: root))
        #expect(result.termination == .exit(127), "\(result.diagnostic)")
        #expect(result.stdout == Data("--generate-completion-script\nzsh\n".utf8))
        #expect(result.stderr.isEmpty)
    }

    private func checkStreams(in root: URL) throws {
        let script = #"""
        test "$PWD" = /workspace
        cat
        printf '%s\000' "$@"
        printf '\376\000' >&2
        exit 37
        """#
        let arguments = [
            "a b",
            "",
            "---",
            "---text",
            "--help",
            "-t",
            "--version",
            "--",
            "a\nb",
            "$HOME",
            "*",
            "'quoted'",
        ]
        let cli = process(["exec", "--", "sh", "-ec", script, "probe"] + arguments, in: root)
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        let bytes = Data([0, 255, 10])
        try input.fileHandleForWriting.write(contentsOf: bytes)
        try input.fileHandleForWriting.close()
        let streams = ProcessStreams(
            stdin: input.fileHandleForReading, stdout: output.fileHandleForWriting, stderr: errors.fileHandleForWriting,
        )
        let result = try runProcess(cli, streams: streams)
        try streams.stdout.close()
        try streams.stderr.close()
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        #expect(result.termination == .exit(37), "\(result.termination)")
        #expect(stdout == bytes + Data(arguments.flatMap { $0.utf8 + [0] }))
        #expect(stderr == Data([254, 0]))
    }

    /// A host exit status alone cannot prove the signal reached the guest.
    private func checkSignal(_ signal: Int32, name: String, in root: URL) throws {
        let process = try startProbe(name, in: root)
        try #require(kill(process.processIdentifier, signal) == 0)
        process.waitUntilExit()
        let marker = root.appending(path: "received-\(name)")
        #expect(try String(contentsOf: marker, encoding: .utf8) == name)
        #expect(process.terminationReason == .exit && process.terminationStatus == 42)
    }

    func stopDuringExec(in root: URL) throws {
        let first = try startProbe("stop", in: root)
        // A leaked owner lock would block this second command until the
        // guest's bounded wait expires, then the first process would be gone.
        let second = try runProcess(process(["exec", "--", "pwd"], in: root))
        #expect(second.termination == .exit(0), "\(second.diagnostic)")
        #expect(second.stdout == Data("/workspace\n".utf8))
        try #require(first.isRunning)
        try run("stop", root, "Container stopped")
        first.waitUntilExit()
        #expect(first.terminationStatus != 99)
        try expectUnavailable(in: root, reason: "Container stopped")
    }

    private func startProbe(_ name: String, in root: URL) throws -> Process {
        let script = #"""
        if test "$1" != stop; then
            trap 'printf %s "$1" > "received-$1"; exit 42' "$1"
        fi
        printf ready > "ready-$1"
        for i in $(seq 1 300); do sleep 0.1; done
        exit 99
        """#
        let probe = process(["exec", "--", "sh", "-c", script, "probe", name], in: root)
        probe.standardInput = FileHandle.nullDevice
        try probe.run()
        let marker = root.appending(path: "ready-\(name)")
        let deadline = ContinuousClock.now + .seconds(30)
        while probe.isRunning, ContinuousClock.now < deadline {
            if (try? Data(contentsOf: marker)) == Data("ready".utf8) {
                return probe
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if probe.isRunning {
            probe.terminate()
        }
        throw ContainerRuntimeError.unavailable("Guest did not become ready for \(name).")
    }
}
