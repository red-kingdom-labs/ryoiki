// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

@Test func `a missing executable is a provider failure`() throws {
    let missing = "missing-\(UUID())"
    do {
        _ = try runCommand(missing, [], in: .currentDirectory())
        Issue.record("Expected command to fail")
    } catch let WorkspaceError.providerFailed(command, message) {
        #expect(command == missing)
        #expect(!message.isEmpty)
    }
}

@Test func `nonzero exit surfaces only the diagnostic`() {
    #expect(throws: WorkspaceError.providerFailed("sh", "broken checkout")) {
        try runCommand("sh", ["-c", "echo partial; echo 'broken checkout' >&2; exit 3"], in: .currentDirectory())
    }
}

@Test func `large diagnostics cannot block or contaminate successful output`() throws {
    let script = "head -c 262144 /dev/zero >&2; echo resolved"
    let result = try runCommand("sh", ["-c", script], in: .currentDirectory())
    #expect(result == "resolved\n")
}
