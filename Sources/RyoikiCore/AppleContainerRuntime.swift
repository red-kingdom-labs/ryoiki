// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

package struct AppleContainerRuntime: ContainerRuntime {
    typealias Runner = (_ arguments: [String], _ streams: ProcessStreams?) throws -> ProcessResult

    private let run: Runner

    package init() {
        run = runContainer
    }

    init(run: @escaping Runner) {
        self.run = run
    }

    package func inspect(_ id: String) throws -> ContainerState {
        // A failed targeted inspect cannot establish absence. Include stopped containers
        // and require a complete, unambiguous inventory before returning .missing.
        let result = try capture("list", ["--all", "--format", "json"], id: id)
        guard let entries = try? JSONDecoder().decode([ContainerEntry].self, from: result.stdout) else {
            throw ContainerRuntimeError.invalidInspection("Malformed container list.", result.diagnostic)
        }

        var seen = Set<String>()
        var state = ContainerState.missing
        for entry in entries {
            let key = entry.configuration.id
            guard Self.validID(key), entry.id == nil || entry.id == key, seen.insert(key).inserted else {
                throw ContainerRuntimeError.invalidInspection("Invalid or ambiguous container IDs.", result.diagnostic)
            }
            guard key == id else { continue }
            switch entry.status.state {
            case .running: state = .running
            case .stopped: state = .stopped
            case .stopping, .unknown:
                throw ContainerRuntimeError.invalidInspection(
                    "Container \(id) has state \(entry.status.state.rawValue).", result.diagnostic,
                )
            }
        }
        return state
    }

    func validate(_ spec: ContainerSpec) throws {
        _ = try createArguments(spec)
    }

    package func create(_ spec: ContainerSpec) throws {
        try capture("create", createArguments(spec), id: spec.id)
    }

    private func createArguments(_ spec: ContainerSpec) throws -> [String] {
        guard !spec.image.isEmpty, !spec.image.hasPrefix("-") else {
            throw ContainerRuntimeError.invalidRequest("Expected an image reference.")
        }
        var arguments = ["--name", spec.id]
        if let cpus = spec.cpus {
            guard cpus > 0 else {
                throw ContainerRuntimeError.invalidRequest("Expected a positive CPU count.")
            }
            arguments += ["--cpus", String(cpus)]
        }
        if let bytes = spec.memoryBytes {
            guard bytes > 0, bytes.isMultiple(of: 1024 * 1024) else {
                throw ContainerRuntimeError.invalidRequest("Expected a positive whole number of MiB.")
            }
            arguments += ["--memory", String(bytes)]
        }
        if let token = spec.token {
            arguments += ["--label", "\(Self.tokenLabel)=\(token)"]
        }
        if spec.useInit {
            arguments += ["--init"]
        }
        if let entrypoint = spec.entrypoint {
            arguments += ["--entrypoint", entrypoint]
        }
        if let workdir = spec.workdir {
            arguments += ["--workdir", workdir]
        }
        for mount in spec.mounts {
            arguments += try mountArguments(mount)
        }
        return arguments + [spec.image] + spec.arguments
    }

    private func mountArguments(_ mount: ContainerSpec.Mount) throws -> [String] {
        if mount.named {
            guard Self.validID(mount.source), mount.destination.hasPrefix("/"),
                  !mount.destination.contains(","), !mount.destination.contains("=")
            else {
                throw ContainerRuntimeError.invalidRequest("Invalid named volume or target.")
            }
            return ["--mount", "type=volume,source=\(mount.source),target=\(mount.destination)"]
        }
        let paths = [mount.source, mount.destination]
        guard paths.allSatisfy({ $0.hasPrefix("/") }) else {
            throw ContainerRuntimeError.invalidRequest("Mount paths must be absolute.")
        }

        // Both CLI syntaxes have unescaped separators within a single argument.
        if !paths.contains(where: { $0.contains(":") }) {
            return ["--volume", "\(mount.source):\(mount.destination)"]
        }
        guard !paths.contains(where: { $0.contains(",") || $0.contains("=") }) else {
            throw ContainerRuntimeError.invalidRequest("Cannot encode mount paths combining ':' with ',' or '='.")
        }
        return ["--mount", "type=bind,source=\(mount.source),target=\(mount.destination)"]
    }

    package func start(_ id: String) throws {
        try capture("start", [id], id: id)
    }

    package func exec(_ command: [String], in id: String, streams: ProcessStreams) throws -> ProcessTermination {
        try invoke(execArguments(command, in: id), id: id, streams: streams).termination
    }

    /// Replace the CLI in place. The same PID and standard descriptors continue
    /// into container exec. The workspace's O_CLOEXEC lock closes at handoff.
    func replaceWithExec(_ command: [String], in id: String) throws -> Never {
        let arguments = try execArguments(command, in: id)
        try validateInvocation(arguments, id: id)
        do {
            let executable = try containerExecutable()
            try replaceProcess(executable, arguments: arguments)
        } catch {
            throw ContainerRuntimeError.unavailable(error.localizedDescription)
        }
    }

    private func execArguments(_ command: [String], in id: String) throws -> [String] {
        guard let executable = command.first, !executable.isEmpty else {
            throw ContainerRuntimeError.invalidRequest("Expected a command to execute.")
        }
        // End host option parsing before the ID. After the ID, even "--"
        // belongs to the guest command and must be passed through.
        return ["exec", "--interactive", "--", id] + command
    }

    package func stop(_ id: String) throws {
        try capture("stop", [id], id: id)
    }

    /// An option-like ID could otherwise change the operation, e.g. stop --all.
    static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.-]*/) != nil
    }

    @discardableResult
    func capture(_ operation: String, _ arguments: [String], id: String) throws -> ProcessResult {
        let result = try invoke([operation] + arguments, id: id, streams: nil)
        guard result.termination == .exit(0) else {
            throw ContainerRuntimeError.failed(operation, result.termination, result.diagnostic)
        }
        return result
    }

    private func validateInvocation(_ arguments: [String], id: String) throws {
        guard Self.validID(id), !arguments.contains(where: { $0.utf8.contains(0) }) else {
            throw ContainerRuntimeError.invalidRequest("Invalid container ID or NUL in arguments.")
        }
    }

    private func invoke(_ arguments: [String], id: String, streams: ProcessStreams?) throws -> ProcessResult {
        try validateInvocation(arguments, id: id)
        do {
            return try run(arguments, streams)
        } catch {
            throw ContainerRuntimeError.unavailable(error.localizedDescription)
        }
    }
}

private struct ContainerEntry: Decodable {
    struct Configuration: Decodable {
        let id: String
    }

    enum State: String, Decodable {
        case running, stopped, stopping, unknown
    }

    struct Status: Decodable {
        let state: State
    }

    let id: String?
    let configuration: Configuration
    let status: Status
}

extension ProcessResult {
    var diagnostic: String {
        // Repair malformed bytes so the rest of a CLI failure remains readable.
        // swiftlint:disable:next optional_data_string_conversion
        String(decoding: stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Launch directly so a missing CLI is distinct from a guest command exiting 127.
private func containerExecutable() throws -> URL {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    let executable = path.split(separator: ":").lazy.map {
        URL(filePath: String($0)).appending(path: "container")
    }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    guard let executable else {
        throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "No executable 'container' on PATH."])
    }
    return executable
}

func runContainer(_ arguments: [String], streams: ProcessStreams? = nil) throws -> ProcessResult {
    let process = Process()
    process.executableURL = try containerExecutable()
    process.arguments = arguments
    return try runProcess(process, streams: streams)
}

/// execv takes a null-terminated array of stable C strings. It returns
/// only on failure and never tries to interpret the command as a shell script.
private func replaceProcess(_ executable: URL, arguments: [String]) throws -> Never {
    var argv: [UnsafeMutablePointer<CChar>?] = []
    defer { argv.forEach { free($0) } }
    for argument in [executable.path] + arguments {
        guard let copy = strdup(argument) else { throw POSIXError(.ENOMEM) }
        argv.append(copy)
    }
    argv.append(nil)
    execv(executable.path, &argv)
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
