// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

package enum ContainerState: Equatable {
    case missing, stopped, running
}

package struct ContainerSpec: Equatable {
    /// Only an explicitly named volume can use a relative source.
    package struct Mount: Equatable {
        let named: Bool
        package let source: String
        package let destination: String

        package init(source: String, destination: String) {
            named = false
            self.source = source
            self.destination = destination
        }

        init(volume: String, destination: String) {
            named = true
            source = volume
            self.destination = destination
        }
    }

    package let id: String
    package let image: String
    package var arguments: [String] = []
    package var mounts: [Mount] = []
    var token: String?
    var entrypoint: String?
    var workdir: String?
    var useInit = false
    package var cpus: Int?
    package var memoryBytes: UInt64?

    package init(id: String, image: String) {
        self.id = id
        self.image = image
    }
}

package protocol ContainerRuntime {
    /// Only a successful lookup can establish absence. Inspection never changes state.
    func inspect(_ id: String) throws -> ContainerState
    func create(_ spec: ContainerSpec) throws
    func start(_ id: String) throws

    /// Report the attached process's termination, including nonzero exits.
    func exec(_ command: [String], in id: String, streams: ProcessStreams) throws -> ProcessTermination

    func stop(_ id: String) throws
}

package enum ContainerRuntimeError: Error, Equatable, CustomStringConvertible {
    case invalidRequest(String)
    case unavailable(String)
    case failed(String, ProcessTermination, String)
    case invalidInspection(String, String)
    case unexpectedState(String, expected: ContainerState, observed: ContainerState)

    package var description: String {
        switch self {
        case let .invalidRequest(message):
            return message
        case let .unavailable(message):
            return "Cannot launch container. \(message)"
        case let .failed(operation, termination, diagnostic):
            let reason = switch termination {
            case let .exit(code): "exited with status \(code)"
            case let .signal(number): "terminated by signal \(number)"
            }
            return "container \(operation) \(reason)." + (diagnostic.isEmpty ? "" : " \(diagnostic)")
        case let .unexpectedState(id, expected, observed):
            return "Expected container \(id) to be \(expected), found \(observed)."
        case let .invalidInspection(message, diagnostic):
            return "Cannot inspect containers. \(message)" + (diagnostic.isEmpty ? "" : " \(diagnostic)")
        }
    }
}
