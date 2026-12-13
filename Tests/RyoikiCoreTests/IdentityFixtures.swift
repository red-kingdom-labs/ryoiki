// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import RyoikiCore
import Testing

/// Keep fixture mutations out of any repository selected by inherited Git settings.
@discardableResult
func fixtureCommand(_ root: URL, _ command: String, _ arguments: String...) throws -> String {
    try runCommand("env", [
        "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE", "-u", "GIT_COMMON_DIR",
        "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1", "JJ_CONFIG=/dev/null",
        "JJ_USER=Tester", "JJ_EMAIL=test@example.invalid", command,
    ] + arguments, in: root)
}

func gitFixture(_ directory: URL) throws -> URL {
    let root = directory.appending(path: "Git checkout")
    try fixtureCommand(directory, "git", "init", "-q", root.path)
    try fixtureCommand(root, "git", "-c", "user.name=Tester", "-c", "user.email=test@example.invalid",
                       "commit", "-qm", "initial", "--allow-empty")
    return root
}

func jjFixture(_ directory: URL) throws -> URL {
    let root = directory.appending(path: "jj checkout")
    try fixtureCommand(directory, "jj", "git", "init", "--colocate", root.path)
    return root
}
