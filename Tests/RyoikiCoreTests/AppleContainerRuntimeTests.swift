// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

private let running = #"""
{"id":"blue","configuration":{"id":"blue","mounts":[]},"status":{"state":"running","networks":[]}}
"""#
private let stopped = #"{"configuration":{"id":"blue-2"},"status":{"state":"stopped"}}"#
private let listArguments = ["list", "--all", "--format", "json"]

@Test func `only absence from a successful all-container listing means missing`() throws {
    let runtime = AppleContainerRuntime { arguments, streams in
        #expect(arguments == listArguments)
        #expect(streams == nil)
        return ProcessResult(termination: .exit(0), stdout: Data("[\(stopped),\(running)]".utf8))
    }
    #expect(try runtime.inspect("blue") == .running)
    #expect(try runtime.inspect("blue-2") == .stopped)
    #expect(try runtime.inspect("Blue") == .missing)
    #expect(try runtime.inspect("blu") == .missing)

    let empty = AppleContainerRuntime { _, _ in
        ProcessResult(termination: .exit(0), stdout: Data("[]\n".utf8))
    }
    #expect(try empty.inspect("blue") == .missing)
}

@Test func `malformed incomplete and ambiguous inventories cannot establish absence`() {
    let invalid = [
        "", "not JSON", "{}", "null", "[{}]", "[\(running),{}]", "[\(running),\(running)]",
        #"[{"configuration":{"id":"other"}}]"#,
        #"[{"configuration":{"id":""},"status":{"state":"running"}}]"#,
        #"[{"id":"blue","configuration":{"id":"other"},"status":{"state":"stopped"}}]"#,
        #"[{"configuration":{"id":"blue"},"status":{"state":"unknown"}}]"#,
        #"[{"configuration":{"id":"blue"},"status":{"state":"stopping"}}]"#,
        #"[{"configuration":{"id":"blue"},"status":{"state":"paused"}}]"#,
    ]
    for fixture in invalid {
        var calls = [[String]]()
        let runtime = AppleContainerRuntime { arguments, _ in
            calls.append(arguments)
            return ProcessResult(termination: .exit(0), stdout: Data(fixture.utf8), stderr: Data("warning\n".utf8))
        }
        do {
            _ = try runtime.inspect("blue")
            Issue.record("Accepted invalid inventory \(fixture)")
        } catch let ContainerRuntimeError.invalidInspection(_, diagnostic) {
            #expect(diagnostic == "warning")
        } catch {
            Issue.record(error)
        }
        #expect(calls == [listArguments])
    }
}

@Test func `inspection failures preserve the cause even with plausible output`() {
    for termination in [ProcessTermination.exit(1), .exit(127), .signal(SIGTERM)] {
        var calls = [[String]]()
        let runtime = AppleContainerRuntime { arguments, _ in
            calls.append(arguments)
            return ProcessResult(
                termination: termination,
                stdout: Data("[]".utf8),
                stderr: Data("service not found\n".utf8),
            )
        }
        let failure = ContainerRuntimeError.failed("list", termination, "service not found")
        #expect(throws: failure) { try runtime.inspect("blue") }
        #expect(calls == [listArguments])
    }
}

@Test func `a malformed byte in stderr preserves readable diagnostics and exit status`() {
    let runtime = AppleContainerRuntime { _, _ in
        var diagnostic = Data("service unavailable\n".utf8)
        diagnostic.append(0xFF)
        return ProcessResult(termination: .exit(9), stderr: diagnostic)
    }
    let failure = ContainerRuntimeError.failed("list", .exit(9), "service unavailable\n\u{FFFD}")
    #expect(throws: failure) { try runtime.inspect("blue") }
}

@Test func `a missing CLI is a launch error even for exec`() {
    let failure = CocoaError(.fileNoSuchFile)
    let runtime = AppleContainerRuntime { _, _ in throw failure }
    let error = ContainerRuntimeError.unavailable(failure.localizedDescription)
    #expect(throws: error) { try runtime.inspect("blue") }
    #expect(throws: error) { try runtime.exec(["true"], in: "blue", streams: .init()) }
}

@Test func `creation and control operations pass only the specified arguments`() throws {
    var calls = [[String]]()
    let runtime = AppleContainerRuntime { arguments, streams in
        calls.append(arguments)
        #expect(streams == nil)
        return ProcessResult(termination: .exit(0))
    }
    var spec = ContainerSpec(id: "blue", image: "example:1")
    try runtime.create(spec)
    spec.arguments = ["example", "--port", "two words", "", "$(echo *)", "'quoted'"]
    spec.cpus = 2
    spec.memoryBytes = 512 * 1024 * 1024
    spec.mounts = [
        .init(source: "/work/a, b=$HOME", destination: "/my project"),
        .init(source: "/data/blue", destination: "/data"),
        .init(source: "/work/a:b", destination: "/a b"),
    ]
    try runtime.create(spec)
    try runtime.start("blue")
    try runtime.stop("blue")
    #expect(calls == [
        ["create", "--name", "blue", "example:1"],
        [
            "create", "--name", "blue", "--cpus", "2", "--memory", "536870912",
            "--volume", "/work/a, b=$HOME:/my project", "--volume", "/data/blue:/data",
            "--mount", "type=bind,source=/work/a:b,target=/a b",
            "example:1", "example", "--port", "two words", "", "$(echo *)", "'quoted'",
        ],
        ["start", "blue"],
        ["stop", "blue"],
    ])
}

@Test func `exec forwards streams and literal argv and returns the observed termination`() throws {
    let streams = ProcessStreams()
    let command = ["tool", "-i", "---", "--", "", "a b", "a\nb", "*", "$HOME", "a;b", "'\""]
    for termination in [ProcessTermination.exit(0), .exit(37), .exit(127), .signal(SIGINT)] {
        let runtime = AppleContainerRuntime { arguments, attached in
            #expect(arguments == ["exec", "--interactive", "--", "blue"] + command)
            #expect(attached?.stdin === streams.stdin)
            #expect(attached?.stdout === streams.stdout)
            #expect(attached?.stderr === streams.stderr)
            return ProcessResult(termination: termination)
        }
        #expect(try runtime.exec(command, in: "blue", streams: streams) == termination)
    }
}

@Test func `failed control operations propagate diagnostics without retries`() {
    var calls = [[String]]()
    let runtime = AppleContainerRuntime { arguments, _ in
        calls.append(arguments)
        return ProcessResult(termination: .exit(7), stderr: Data("service unavailable\n".utf8))
    }
    func failure(_ operation: String) -> ContainerRuntimeError {
        .failed(operation, .exit(7), "service unavailable")
    }
    #expect(throws: failure("create")) { try runtime.create(.init(id: "blue", image: "example")) }
    #expect(throws: failure("start")) { try runtime.start("blue") }
    #expect(throws: failure("stop")) { try runtime.stop("blue") }
    #expect(calls.count == 3)
    #expect(failure("start").description.contains("status 7"))
    #expect(failure("start").description.contains("service unavailable"))
}

@Test func `unsafe operands and unrepresentable inputs never reach the CLI`() {
    let runtime = AppleContainerRuntime { _, _ in
        Issue.record("Unexpected CLI invocation")
        return ProcessResult(termination: .exit(0))
    }
    #expect(throws: ContainerRuntimeError.self) { try runtime.inspect("") }
    #expect(throws: ContainerRuntimeError.self) { try runtime.stop("--all") }
    #expect(throws: ContainerRuntimeError.self) { try runtime.start("a\0b") }
    #expect(throws: ContainerRuntimeError.self) { try runtime.exec([], in: "blue", streams: .init()) }
    #expect(throws: ContainerRuntimeError.self) {
        try runtime.exec(["echo", "a\0b"], in: "blue", streams: .init())
    }
    #expect(throws: ContainerRuntimeError.self) {
        try runtime.create(.init(id: "blue", image: "--help"))
    }
    var spec = ContainerSpec(id: "blue", image: "example")
    spec.mounts = [.init(source: "/a:b", destination: "/data,readonly")]
    #expect(throws: ContainerRuntimeError.self) { try runtime.create(spec) }
    spec.mounts = [.init(source: "relative", destination: "/data")]
    #expect(throws: ContainerRuntimeError.self) { try runtime.create(spec) }
    spec.mounts = []
    spec.cpus = 0
    #expect(throws: ContainerRuntimeError.self) { try runtime.create(spec) }
    spec.cpus = nil
    spec.memoryBytes = 1234
    #expect(throws: ContainerRuntimeError.self) { try runtime.create(spec) }
}
