// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

@Test(.enabled(if: ProcessInfo.processInfo.environment["RYOIKI_CONTAINER_SMOKE"] == "1"))
func `apple container smoke`() throws {
    let runtime = AppleContainerRuntime()
    let id = "ryoiki-smoke-\(UUID().uuidString.lowercased())"
    print("Smoke test container: \(id)")
    try #require(runtime.inspect(id) == .missing)
    try withDirectory { directory in
        try Data("mounted\n".utf8).write(to: directory.appending(path: "example"))
        var spec = ContainerSpec(id: id, image: "alpine:3.23")
        spec.arguments = ["sleep", "120"]
        spec.cpus = 1
        spec.memoryBytes = 512 * 1024 * 1024
        spec.mounts = [.init(source: directory.path, destination: "/test: files")]
        try runtime.create(spec)
        // Register cleanup only after this test's create succeeded.
        defer {
            do {
                let deletion = try runContainer(["delete", "--force", id])
                try #require(deletion.termination == .exit(0), "\(deletion.diagnostic)")
                #expect(try runtime.inspect(id) == .missing)
            } catch {
                Issue.record("Failed to clean up \(id): \(error)")
            }
        }

        try #require(runtime.inspect(id) == .stopped)
        try runtime.start(id)
        try #require(runtime.inspect(id) == .running)
        try checkExec(runtime, id: id)
        try runtime.stop(id)
        try #require(runtime.inspect(id) == .stopped)
        try runtime.start(id)
        try #require(runtime.inspect(id) == .running)
        try runtime.stop(id)
        #expect(try runtime.inspect(id) == .stopped)
    }
}

private func checkExec(_ runtime: some ContainerRuntime, id: String) throws {
    let script = #"""
    cat "/test: files/example"
    read -r line
    printf '%s\n' "$line" "$@"
    printf 'diagnostic\n' >&2
    exit 37
    """#
    let command = ["sh", "-c", script, "example", "two words", "", "$HOME", "*", "--help"]
    let input = Pipe()
    let output = Pipe()
    let errors = Pipe()
    try input.fileHandleForWriting.write(contentsOf: Data("from stdin\n".utf8))
    try input.fileHandleForWriting.close()
    let streams = ProcessStreams(
        stdin: input.fileHandleForReading,
        stdout: output.fileHandleForWriting,
        stderr: errors.fileHandleForWriting,
    )
    let termination = try runtime.exec(command, in: id, streams: streams)
    try streams.stdout.close()
    try streams.stderr.close()
    #expect(termination == .exit(37))
    let result = output.fileHandleForReading.readDataToEndOfFile()
    let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
    #expect(String(bytes: result, encoding: .utf8) == "mounted\nfrom stdin\ntwo words\n\n$HOME\n*\n--help\n")
    #expect(String(bytes: diagnostic, encoding: .utf8) == "diagnostic\n")
}
