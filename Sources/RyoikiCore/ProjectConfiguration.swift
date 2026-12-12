// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation

package struct ProjectConfiguration: Equatable {
    package struct Environment: Equatable {
        package let containerfile: String
        package let cpus: Int?
        package let memoryBytes: UInt64?
    }

    package enum Hook: String {
        case prepare, setup, start, ready
        case beforeStop = "before_stop"
        case beforeDestroy = "before_destroy"
    }

    package enum ServicePhase: String {
        case infrastructure, app
    }

    package struct Service: Equatable {
        package let command: String
        package let phase: ServicePhase
        package let ready: Readiness
    }

    package enum ReadinessProbe: Equatable {
        case command(String)
        case tcp(UInt16)
    }

    package struct Readiness: Equatable {
        package let probe: ReadinessProbe
        package let timeout: Duration
    }

    package struct Task: Equatable {
        package let command: String
    }

    package let environment: Environment
    package let hooks: [Hook: [String]]
    package let services: [String: Service]
    package let tasks: [String: Task]
}

package struct ConfigurationError: Error, Equatable, CustomStringConvertible {
    package enum Problem: Equatable {
        case missing
        case unreadable(String)
        case malformed(String)
        case invalid(field: String, reason: String)
    }

    package let file: URL
    package let problem: Problem

    package var description: String {
        switch problem {
        case .missing:
            "Missing required configuration file \(file.path)."
        case let .unreadable(reason):
            "Cannot read \(file.path). \(reason)"
        case let .malformed(reason):
            "Malformed TOML in \(file.path). \(reason)"
        case let .invalid(field, reason):
            "Invalid \(field) in \(file.path). \(reason)"
        }
    }
}
