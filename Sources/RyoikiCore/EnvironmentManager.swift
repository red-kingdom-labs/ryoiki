// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation

protocol LifecycleRuntime: PreparationRuntime {
    func start(_ id: String) throws
    func stop(_ id: String) throws
    func replaceWithExec(_ command: [String], in id: String) throws -> Never
}

extension AppleContainerRuntime: LifecycleRuntime {}

package enum EnvironmentOutcome: Equatable {
    case started(URL)
    case alreadyRunning(URL)
    case stopped(URL)
    case alreadyStopped(URL)
    case absent(URL)
}

package struct EnvironmentManager {
    private let registry: WorkspaceRegistry
    private let runtime: any LifecycleRuntime

    package init() {
        self.init(registry: WorkspaceRegistry(), runtime: AppleContainerRuntime())
    }

    init(registry: WorkspaceRegistry, runtime: any LifecycleRuntime) {
        self.registry = registry
        self.runtime = runtime
    }

    package func up(from directory: URL) throws -> EnvironmentOutcome {
        let workspace = try Workspace.discover(from: directory)
        let environment = try ProjectConfiguration.load(for: workspace).environment
        return try registry
            .withContainer(for: workspace, preparing: environment, using: runtime) { id, state, inspect in
                switch state {
                case .running:
                    return .alreadyRunning(workspace.root)
                case .stopped:
                    try runtime.start(id)
                    try confirm(id, expected: .running, observed: inspect())
                    return .started(workspace.root)
                case .missing:
                    throw ContainerRuntimeError.unexpectedState(id, expected: .stopped, observed: state)
                }
            }
    }

    package func stop(from directory: URL) throws -> EnvironmentOutcome {
        let workspace = try Workspace.discover(from: directory)
        _ = try ProjectConfiguration.load(for: workspace)
        do {
            // Lookup verifies the recorded resources without applying new CPU or
            // memory settings, so a valid config edit cannot strand a running guest.
            return try registry.withContainer(for: workspace, using: runtime) { id, state, inspect in
                // The caller may have waited for a concurrent up to finish.
                _ = try ProjectConfiguration.load(for: workspace)
                switch state {
                case .missing:
                    return .absent(workspace.root)
                case .stopped:
                    return .alreadyStopped(workspace.root)
                case .running:
                    try runtime.stop(id)
                    try confirm(id, expected: .stopped, observed: inspect())
                    return .stopped(workspace.root)
                }
            }
        } catch WorkspaceIdentityError.unregistered {
            // The registry distinguishes a fresh checkout from missing or
            // conflicting evidence for an existing owner.
            return .absent(workspace.root)
        }
    }

    package func exec(_ command: [String], from directory: URL) throws -> Never {
        let workspace = try Workspace.discover(from: directory)
        _ = try ProjectConfiguration.load(for: workspace)
        do {
            return try registry.withContainer(for: workspace, using: runtime) { id, state, _ -> Never in
                // The workspace lock may have been held by a slow startup.
                _ = try ProjectConfiguration.load(for: workspace)
                switch state {
                case .running:
                    try runtime.replaceWithExec(command, in: id)
                case .missing:
                    throw ExecError.missing(workspace.root)
                case .stopped:
                    throw ExecError.stopped(workspace.root)
                }
            }
        } catch WorkspaceIdentityError.unregistered {
            throw ExecError.unregistered(workspace.root)
        }
    }

    private func confirm(_ id: String, expected: ContainerState, observed: ContainerState) throws {
        guard observed == expected else {
            throw ContainerRuntimeError.unexpectedState(id, expected: expected, observed: observed)
        }
    }
}

enum ExecError: Error, Equatable, CustomStringConvertible {
    case unregistered(URL)
    case missing(URL)
    case stopped(URL)

    var description: String {
        let reason = switch self {
        case let .unregistered(root): "No environment registered for \(root.path)."
        case let .missing(root): "No container for \(root.path)."
        case let .stopped(root): "Container stopped for \(root.path)."
        }
        return reason + " Run 'ryoiki up' first."
    }
}
