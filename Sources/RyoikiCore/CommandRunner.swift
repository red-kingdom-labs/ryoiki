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

    let result: ProcessResult
    do {
        result = try runProcess(process)
    } catch {
        throw WorkspaceError.providerFailed(command, error.localizedDescription)
    }

    guard result.termination == .exit(0) else {
        let message = (String(bytes: result.stderr, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = "Command failed with status \(process.terminationStatus)."
        throw WorkspaceError.providerFailed(command, message.isEmpty ? fallback : message)
    }
    guard let text = String(bytes: result.stdout, encoding: .utf8) else {
        throw WorkspaceError.providerFailed(command, "Invalid UTF-8 output.")
    }
    return text
}

package enum ProcessTermination: Equatable {
    case exit(Int32)
    case signal(Int32)
}

package struct ProcessStreams {
    package let stdin: FileHandle
    package let stdout: FileHandle
    package let stderr: FileHandle

    package init(
        stdin: FileHandle = .standardInput,
        stdout: FileHandle = .standardOutput,
        stderr: FileHandle = .standardError,
    ) {
        self.stdin = stdin
        self.stdout = stdout
        self.stderr = stderr
    }
}

struct ProcessResult {
    let termination: ProcessTermination
    var stdout = Data()
    var stderr = Data()
}

func runProcess(_ process: Process, streams: ProcessStreams? = nil) throws -> ProcessResult {
    if let streams {
        process.standardInput = streams.stdin
        process.standardOutput = streams.stdout
        process.standardError = streams.stderr
        try process.run()
        return ProcessResult(termination: waitForTermination(process))
    }

    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    let diagnostics = Pipe()
    process.standardOutput = output
    process.standardError = diagnostics
    try process.run()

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
    return ProcessResult(termination: waitForTermination(process), stdout: data, stderr: errors.withLock { $0 })
}

private func waitForTermination(_ process: Process) -> ProcessTermination {
    process.waitUntilExit()
    let status = process.terminationStatus
    return process.terminationReason == .exit ? .exit(status) : .signal(status)
}
