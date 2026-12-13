// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
@testable import RyoikiCore
import Testing

private let stubArguments = ["a b", "", "---", "--help", "--", "$HOME", "*", "a\nb", "'quoted'", ";exit 99"]

/// The adapter replaces the invoking process, so exercise it only in an exit
/// test with an isolated PATH. The stub never evaluates the guest arguments.
private func handOff(_ directory: URL, command: [String]) throws -> Never {
    guard setenv("PATH", directory.path, 1) == 0,
          ProcessInfo.processInfo.environment["PATH"] == directory.path
    else { _exit(90) }
    try AppleContainerRuntime().replaceWithExec(command, in: "test-guest")
}

@Test func `exec preserves PID literal argv binary streams and termination`() async throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appending(path: "stub \(UUID())")
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let stub = directory.appending(path: "container")
    let script = #"""
    #!/bin/sh
    test "$1" = exec && test "$2" = --interactive && test "$3" = -- && test "$4" = test-guest || exit 91
    shift 4
    case "$1" in
        signal) kill -TERM "$$"; exit 92 ;;
        missing) exit 127 ;;
    esac
    test "$1" = "$$" || exit 93
    shift
    printf '%s\000' "$@" >"$PATH/argv"
    /bin/cat
    printf '\376\000' >&2
    exit 37
    """#
    try Data(script.utf8).write(to: stub)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

    let result = await #expect(
        processExitsWith: .exitCode(37),
        observing: [\.standardOutputContent, \.standardErrorContent],
    ) { [directory = directory as URL] in
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data([0, 255, 10]))
        try input.fileHandleForWriting.close()
        guard dup2(input.fileHandleForReading.fileDescriptor, STDIN_FILENO) == STDIN_FILENO else { _exit(94) }
        try handOff(directory, command: [String(getpid())] + stubArguments)
    }
    #expect(result?.standardOutputContent == [0, 255, 10])
    #expect(result?.standardErrorContent == [254, 0])
    let observed = try Data(contentsOf: directory.appending(path: "argv"))
    #expect(observed == Data(stubArguments.flatMap { $0.utf8 + [0] }))

    await #expect(processExitsWith: .exitCode(127)) { [directory = directory as URL] in
        try handOff(directory, command: ["missing"])
    }
    await #expect(processExitsWith: .signal(SIGTERM)) { [directory = directory as URL] in
        // The exit test can start on a worker with SIGTERM blocked. Set
        // up the normal foreground caller here, before process replacement.
        var signals = sigset_t()
        sigemptyset(&signals)
        sigaddset(&signals, SIGTERM)
        signal(SIGTERM, SIG_DFL)
        guard pthread_sigmask(SIG_UNBLOCK, &signals, nil) == 0 else { _exit(95) }
        try handOff(directory, command: ["signal"])
    }
}

@Test func `exec distinguishes a host launch failure from an exit code`() async throws {
    await #expect(processExitsWith: .exitCode(42)) {
        do {
            try handOff(URL(filePath: "/missing-\(UUID())"), command: ["true"])
        } catch ContainerRuntimeError.unavailable {
            _exit(42)
        }
    }
}

@Test func `exec reports an invalid host executable without a shell fallback`() async throws {
    await #expect(processExitsWith: .exitCode(42)) {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: "invalid-\(UUID())")
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let stub = directory.appending(path: "container")
        try Data("exit 91\n".utf8).write(to: stub)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        do {
            try handOff(directory, command: ["true"])
        } catch ContainerRuntimeError.unavailable {
            try files.removeItem(at: directory)
            _exit(42)
        }
    }
}
