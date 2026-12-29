// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum ContainerState: Equatable, Sendable {
  case missing
  case stopped
  case running
  case indeterminate(ContainerRuntimeError)
}

public struct ContainerRuntimeError: Error, Equatable, CustomStringConvertible {
  public let description: String

  init(_ message: String) {
    description = escapedDiagnostic(message)
  }
}

protocol ContainerRuntime {
  func inspect(_ id: UUID) -> ContainerState
  func create(_ id: UUID, image: String, arguments: [String]) throws
  func start(_ id: UUID) throws
  func stop(_ id: UUID) throws
  func remove(_ id: UUID) throws
}

/// One caller-selected resource. The caller is responsible for serializing operations
/// on this identity and deciding which workspace, if any, may use it.
public struct LinuxContainer {
  public let id: UUID
  private let runtime: any ContainerRuntime

  /// Failed operations include stderr in their errors. Successful commands may also
  /// emit warnings, which the caller can display without mixing them into stdout.
  public init(id: UUID, onDiagnostic: @escaping (String) -> Void = { _ in }) {
    self.init(id: id, runtime: AppleContainerRuntime(onDiagnostic: onDiagnostic))
  }

  init(id: UUID, runtime: any ContainerRuntime) {
    self.id = id
    self.runtime = runtime
  }

  public func inspect() -> ContainerState {
    runtime.inspect(id)
  }

  public func create(image: String, arguments: [String] = []) throws {
    switch inspect() {
    case .missing: try runtime.create(id, image: image, arguments: arguments)
    case .stopped, .running: throw ContainerRuntimeError("Container \(id) already exists.")
    case .indeterminate(let error): throw error
    }
  }

  public func start() throws {
    switch inspect() {
    case .missing: throw ContainerRuntimeError("Create container \(id) before starting it.")
    case .stopped: try runtime.start(id)
    case .running: return
    case .indeterminate(let error): throw error
    }
  }

  public func stop() throws {
    switch inspect() {
    case .missing, .stopped: return
    case .running: try runtime.stop(id)
    case .indeterminate(let error): throw error
    }
  }

  /// Require a separate stop and a fresh inspection before deleting a running container.
  public func remove() throws {
    switch inspect() {
    case .missing: return
    case .stopped: try runtime.remove(id)
    case .running: throw ContainerRuntimeError("Stop container \(id) before removing it.")
    case .indeterminate(let error): throw error
    }
  }
}
