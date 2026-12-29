// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import Synchronization

/// Resolve once so checks and mutations use the same executable. Never search the workspace
/// implicitly through an empty or relative PATH entry.
struct AppleContainerCommand {
  struct Output {
    let status: Int32
    let stdout: Data
    let stderr: String

    func failure(_ message: String) -> ContainerRuntimeError {
      ContainerRuntimeError(stderr.isEmpty ? message : "\(message) \(stderr)")
    }
  }

  private let executable: URL?

  init(searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "") {
    executable = searchPath.split(separator: ":")
      .filter { $0.hasPrefix("/") }
      .map { URL(filePath: String($0)).appending(path: "container") }
      .first { candidate in
        // stat follows executable symlinks. A searchable directory also passes X_OK.
        var info = stat()
        return stat(candidate.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
          && access(candidate.path, X_OK) == 0
      }
  }

  func run(_ arguments: [String]) throws -> Output {
    guard let executable else {
      throw ContainerRuntimeError(
        "Cannot find Apple's container CLI. Install it from "
          + "https://github.com/apple/container/releases and add it to PATH.")
    }

    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    do {
      try process.run()
    } catch {
      throw ContainerRuntimeError(
        "Cannot launch \(executable.path). Check the container installation. \(error)")
    }

    // A large inventory or a verbose pull can fill either pipe before the child exits.
    let diagnostics = Mutex<Result<Data, Error>>(.success(Data()))
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      let result = Self.read(stderr.fileHandleForReading)
      diagnostics.withLock { $0 = result }
      finished.signal()
    }
    let output = Self.read(stdout.fileHandleForReading)
    finished.wait()
    process.waitUntilExit()

    let data = try diagnostics.withLock { try $0.get() }
    let message = String(decoding: data, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationReason == .exit else {
      throw ContainerRuntimeError(
        "container received signal \(process.terminationStatus). \(message)")
    }
    return Output(status: process.terminationStatus, stdout: try output.get(), stderr: message)
  }

  private static func read(_ handle: FileHandle) -> Result<Data, Error> {
    defer { try? handle.close() }
    return Result { try handle.readToEnd() ?? Data() }
  }
}
