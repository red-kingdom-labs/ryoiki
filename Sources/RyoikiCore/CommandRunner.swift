// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Synchronization

typealias CommandRunner = (_ command: String, _ arguments: [String], _ directory: URL) throws -> String

func runCommand(_ command: String, _ arguments: [String], in directory: URL) throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = [command] + arguments
    process.currentDirectoryURL = directory
    process.standardInput = FileHandle.nullDevice

    let output = Pipe()
    let diagnostics = Pipe()
    process.standardOutput = output
    process.standardError = diagnostics
    do {
        try process.run()
    } catch {
        throw WorkspaceError.providerFailed(command, error.localizedDescription)
    }

    // The caller can be blocking a Swift task while reading stdout. Drain stderr
    // on a dedicated thread so a saturated worker pool cannot stall both pipes.
    let errors = Mutex(Data())
    let finished = DispatchSemaphore(value: 0)
    let errorHandle = diagnostics.fileHandleForReading
    Thread.detachNewThread {
        let data = errorHandle.readDataToEndOfFile()
        errors.withLock { $0 = data }
        finished.signal()
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    finished.wait()
    process.waitUntilExit()

    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        let message = errors.withLock { String(bytes: $0, encoding: .utf8) ?? "" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = "Command failed with status \(process.terminationStatus)."
        throw WorkspaceError.providerFailed(command, message.isEmpty ? fallback : message)
    }
    guard let text = String(bytes: data, encoding: .utf8) else {
        throw WorkspaceError.providerFailed(command, "Invalid UTF-8 output.")
    }
    return text
}
