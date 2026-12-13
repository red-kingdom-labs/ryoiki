// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
import System
import TOMLDecoder

package extension ProjectConfiguration {
    /// Load only after discovery. Commands that just identify a workspace need no configuration.
    static func load(for workspace: Workspace) throws -> ProjectConfiguration {
        let file = workspace.root.appending(path: "ryoiki.toml", directoryHint: .notDirectory)
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            throw ConfigurationError(file: file, problem: .missing)
        } catch {
            throw ConfigurationError(file: file, problem: .unreadable(error.localizedDescription))
        }

        let document: TOMLTable
        let values: [String: Any]
        do {
            // TOMLTable parses values lazily. Materialize them before checking the project schema.
            document = try TOMLTable(source: data)
            values = try Dictionary(document)
        } catch {
            throw ConfigurationError(file: file, problem: .malformed(error.description))
        }

        let root = Table(file: file, path: "", values: values)
        try root.checkKeys(["environment", "hooks", "services", "tasks"])
        try root.checkDistinctNames(in: document)
        return try ProjectConfiguration(
            environment: root.table("environment").environment(),
            hooks: root.table("hooks", optional: true).hooks(),
            services: root.table("services", optional: true).services(),
            tasks: root.table("tasks", optional: true).tasks(),
        )
    }
}

private struct Table {
    let file: URL
    let path: String
    let values: [String: Any]

    func field(_ key: String) -> String {
        let name = key.wholeMatch(of: /[a-zA-Z0-9_-]+/) == nil ? key.debugDescription : key
        return path.isEmpty ? name : "\(path).\(name)"
    }

    func invalid(_ field: String, _ reason: String) -> ConfigurationError {
        ConfigurationError(file: file, problem: .invalid(field: field, reason: reason))
    }

    func checkKeys(_ allowed: Set<String>) throws {
        if let key = values.keys.filter({ !allowed.contains($0) }).min() {
            throw invalid(field(key), "Unknown field.")
        }
    }

    /// TOML can distinguish spellings that Swift String keys consider equal. Inspect
    /// the original names so dictionary conversion cannot silently hide a definition.
    func checkDistinctNames(in document: TOMLTable) throws {
        for section in ["services", "tasks"] {
            guard let table = try? document.table(forKey: section) else { continue }
            var seen = Set<String>()
            for name in table.keys where !seen.insert(name).inserted {
                throw invalid(
                    "\(section).\(name.debugDescription)",
                    "Names must be unique after Unicode normalization.",
                )
            }
        }
    }

    func table(_ key: String, optional: Bool = false) throws -> Table {
        if optional, values[key] == nil {
            return Table(file: file, path: field(key), values: [:])
        }
        guard let nested = values[key] as? [String: Any] else {
            throw invalid(field(key), "Expected a table.")
        }
        return Table(file: file, path: field(key), values: nested)
    }

    func string(_ key: String) throws -> String {
        try nonblank(values[key], at: field(key))
    }

    func nonblank(_ value: Any?, at field: String) throws -> String {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw invalid(field, "Expected a nonblank string.")
        }
        return text
    }

    func environment() throws -> ProjectConfiguration.Environment {
        try checkKeys(["containerfile", "cpus", "memory"])
        let containerfile = try string("containerfile")
        guard isWorkspaceRelative(containerfile) else {
            throw invalid(field("containerfile"), "Expected a file path relative to the workspace root.")
        }
        var cpus: Int?
        if let value = values["cpus"] {
            guard let count = value as? Int64, count > 0 else {
                throw invalid(field("cpus"), "Expected a positive integer.")
            }
            cpus = Int(count)
        }
        return try ProjectConfiguration.Environment(
            containerfile: containerfile,
            cpus: cpus,
            memoryBytes: values["memory"].map(memoryBytes),
        )
    }

    private func isWorkspaceRelative(_ path: String) -> Bool {
        guard !path.utf8.contains(0), !path.hasSuffix("/") else { return false }
        let file = FilePath(path)
        return file.isRelative && file.lastComponent?.kind == .regular && !file.lexicallyNormalized().starts(with: "..")
    }

    private func memoryBytes(_ value: Any) throws -> UInt64 {
        guard let text = value as? String, let match = text.wholeMatch(of: /([0-9]+)(MiB|GiB)/),
              let amount = UInt64(match.1), amount > 0
        else {
            throw invalid(field("memory"), "Expected a positive whole number of MiB or GiB, such as \"512MiB\".")
        }
        let unit: UInt64 = match.2 == "MiB" ? 1 << 20 : 1 << 30
        let (bytes, overflow) = amount.multipliedReportingOverflow(by: unit)
        guard !overflow else { throw invalid(field("memory"), "Size exceeds the supported byte count.") }
        return bytes
    }

    func hooks() throws -> [ProjectConfiguration.Hook: [String]] {
        var hooks: [ProjectConfiguration.Hook: [String]] = [:]
        for key in values.keys.sorted() {
            guard let hook = ProjectConfiguration.Hook(rawValue: key) else {
                throw invalid(field(key), "Unknown hook.")
            }
            guard let commands = values[key] as? [Any] else {
                throw invalid(field(key), "Expected an array of commands.")
            }
            hooks[hook] = try commands.enumerated().map { index, command in
                try nonblank(command, at: "\(field(key))[\(index)]")
            }
        }
        return hooks
    }

    func tasks() throws -> [String: ProjectConfiguration.Task] {
        var tasks: [String: ProjectConfiguration.Task] = [:]
        for key in values.keys.sorted() {
            tasks[key] = try ProjectConfiguration.Task(command: string(key))
        }
        return tasks
    }

    func services() throws -> [String: ProjectConfiguration.Service] {
        var services: [String: ProjectConfiguration.Service] = [:]
        for key in values.keys.sorted() {
            services[key] = try table(key).service()
        }
        return services
    }

    private func service() throws -> ProjectConfiguration.Service {
        try checkKeys(["command", "phase", "ready"])
        var phase = ProjectConfiguration.ServicePhase.infrastructure
        if let value = values["phase"] {
            guard let name = value as? String, let parsed = ProjectConfiguration.ServicePhase(rawValue: name) else {
                throw invalid(field("phase"), "Expected \"infrastructure\" or \"app\".")
            }
            phase = parsed
        }
        return try ProjectConfiguration.Service(
            command: string("command"),
            phase: phase,
            ready: table("ready").readiness(),
        )
    }

    private func readiness() throws -> ProjectConfiguration.Readiness {
        try checkKeys(["command", "tcp", "timeout"])
        let probe: ProjectConfiguration.ReadinessProbe
        switch (values["command"], values["tcp"]) {
        case (.some, nil):
            probe = try .command(string("command"))
        case let (nil, .some(value)):
            guard let number = value as? Int64, let port = UInt16(exactly: number), port > 0 else {
                throw invalid(field("tcp"), "Expected an integer port from 1 to 65535.")
            }
            probe = .tcp(port)
        default:
            throw invalid(path, "Specify exactly one of command or tcp.")
        }
        guard let text = values["timeout"] as? String, let match = text.wholeMatch(of: /([0-9]+)s/),
              let seconds = Int64(match.1), seconds > 0
        else {
            throw invalid(field("timeout"), "Expected positive whole seconds, such as \"30s\".")
        }
        return ProjectConfiguration.Readiness(probe: probe, timeout: .seconds(seconds))
    }
}
