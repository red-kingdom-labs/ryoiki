// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

private let lifecycleCLI = ProcessInfo.processInfo.environment["RYOIKI_LIFECYCLE_CLI"]

@Test(.enabled(if: lifecycleCLI != nil))
func `apple container lifecycle smoke`() throws {
    let binary = try URL(filePath: #require(lifecycleCLI))
    try withDirectory { directory in
        let first = try preparationProject(directory)
        let second = directory.appending(path: "linked")
        try fixtureCommand(first, "git", "add", "dev/Containerfile", "stamp", "ryoiki.toml")
        try fixtureCommand(first, "git", "-c", "user.name=Tester", "-c", "user.email=test@example.invalid",
                           "commit", "-qm", "shared image inputs")
        try fixtureCommand(first, "git", "worktree", "add", "-q", "--detach", second.path, "HEAD")
        let revision = try fixtureCommand(first, "git", "rev-parse", "HEAD")
        try #require(try fixtureCommand(second, "git", "rev-parse", "HEAD") == revision)

        let cli = try SmokeCLI(binary: binary)
        defer { cli.cleanUp() }
        try cli.run("stop", first, "No container")
        try cli.run("up", first, "Container running")
        try cli.run("up", second, "Container running")
        let left = try cli.runningID(first)
        let right = try cli.runningID(second)
        try #require(left != right)
        try cli.writeAndServe("left", in: left)
        try cli.writeAndServe("right", in: right)
        try cli.run("up", first, "Container already running")
        try cli.check("left", in: left, root: first)
        try cli.check("right", in: right, root: second)

        try cli.run("stop", first, "Container stopped")
        try cli.run("stop", first, "Container already stopped")
        try cli.check("right", in: right, root: second)
        try cli.run("up", first, "Container running")
        try #require(try cli.runningID(first) == left)
        try cli.check("left", in: left, root: first, resume: true)

        try cli.runtime.stop(left)
        try cli.check("right", in: right, root: second)
        try cli.run("up", first, "Container running")
        try #require(try cli.runningID(first) == left)
        try cli.check("left", in: left, root: first, resume: true)
        try cli.run("stop", first, "Container stopped")
        try cli.check("right", in: right, root: second)
        try cli.run("stop", second, "Container stopped")
    }
}

private struct SmokeCLI {
    let binary: URL
    let home: URL
    let registry: WorkspaceRegistry
    let runtime = AppleContainerRuntime()

    init(binary: URL) throws {
        self.binary = binary
        // Use a physical path beside the local build for SQLite's NOFOLLOW mode.
        home = binary.deletingLastPathComponent().appending(path: "smoke-\(UUID())")
        let support = home.appending(path: "Library/Application Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        registry = WorkspaceRegistry(directory: support.appending(path: "Ryoiki"))
    }

    func run(_ command: String, _ root: URL, _ outcome: String) throws {
        let process = Process()
        process.executableURL = binary
        process.arguments = [command]
        process.currentDirectoryURL = root.appending(path: "dev")
        var settings = ProcessInfo.processInfo.environment
        settings["CFFIXED_USER_HOME"] = home.path
        settings["HOME"] = home.path
        process.environment = settings
        let result = try runProcess(process)
        try #require(result.termination == .exit(0), "\(result.diagnostic)")
        #expect(result.stderr.isEmpty)
        #expect(String(data: result.stdout, encoding: .utf8) == "\(outcome) for \(root.path)\n")
    }

    func runningID(_ root: URL) throws -> String {
        let workspace = try Workspace.discover(from: root)
        return try registry.withContainer(for: workspace, using: runtime) { id, state, _ in
            try #require(state == .running)
            print("Lifecycle fixture \(id) at \(root.path)")
            return id
        }
    }

    private var listener: String {
        """
        nc -ll -s 127.0.0.1 -p 8080 -e cat /data/value </dev/null >/tmp/listener.log 2>&1 &
        pid=$!
        for attempt in 1 2 3 4 5; do
            kill -0 "$pid" || { cat /tmp/listener.log; exit 1; }
            if test "$(nc -w 1 127.0.0.1 8080)" = "$1"; then break; fi
            sleep 0.1
        done
        """
    }

    func writeAndServe(_ value: String, in id: String) throws {
        try guest("""
        printf %s "$1" > /workspace/edit
        printf %s "$1" > /data/value
        \(listener)
        """, value, id)
    }

    func check(_ value: String, in id: String, root: URL, resume: Bool = false) throws {
        #expect(try String(contentsOf: root.appending(path: "edit"), encoding: .utf8) == value)
        try guest("""
        test "$(cat /workspace/edit)" = "$1"
        test "$(cat /data/value)" = "$1"
        \(resume ? listener : "")
        test "$(nc -w 3 127.0.0.1 8080)" = "$1"
        """, value, id)
    }

    private func guest(_ script: String, _ value: String, _ id: String) throws {
        let command = ["sh", "-ec", script, "probe", value]
        let result = try runtime.exec(command, in: id, streams: .init(stdin: .nullDevice))
        try #require(result == .exit(0))
    }

    func cleanUp() {
        do {
            let owners = try registry.withStore(create: false) { try $0.claims().map(\.identity.id) }
            let cleaned = owners.map { cleanFixture($0, registry: registry, runtime: runtime) }
            if cleaned.contains(false) {
                Issue.record("Preserved the test registry at \(home.path).")
                return
            }
            try FileManager.default.removeItem(at: home)
        } catch {
            Issue.record("Check the test registry at \(home.path). \(error)")
        }
    }
}
