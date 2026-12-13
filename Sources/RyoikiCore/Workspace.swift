// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation

package struct Workspace: Equatable {
    package enum Provider: Equatable {
        case jujutsu(name: String)
        case git
    }

    package let root: URL
    package let provider: Provider
    /// Discovery remains usable on volumes without durable IDs. Environment
    /// operations require this evidence before they may trust the caller's root.
    let discoveredRootID: String?

    private(set) var start: URL
    private var startID: String?

    init(root: URL, provider: Provider) {
        self.root = root
        self.provider = provider
        discoveredRootID = try? WorkspaceLayout.directoryID(root)
        start = root
        startID = discoveredRootID
    }

    package static func == (lhs: Workspace, rhs: Workspace) -> Bool {
        lhs.root == rhs.root && lhs.provider == rhs.provider && lhs.discoveredRootID == rhs.discoveredRootID
    }

    package static func discover(from directory: URL) throws -> Workspace {
        try discover(from: directory, run: runCommand)
    }

    static func discover(from directory: URL, run: CommandRunner) throws -> Workspace {
        guard let start = directory.physicalDirectory else {
            throw WorkspaceError.cannotInspect(directory, "Cannot resolve the directory path.")
        }
        let startID = try? WorkspaceLayout.directoryID(start)
        let (root, provider) = try nearestMarker(from: start)
        let rootID = try? WorkspaceLayout.directoryID(root)
        var workspace = try provider.resolve(at: root, run: run)
        workspace.start = start
        workspace.startID = startID
        guard workspace.discoveredRootID == rootID, try workspace.isCurrentSelection() else {
            throw WorkspaceError.cannotInspect(root, "Working copy changed during discovery.")
        }
        return workspace
    }

    /// A nested checkout can appear without replacing either directory.
    /// Repeat the marker walk without launching another provider process.
    func isCurrentSelection() throws -> Bool {
        let (candidate, selected) = try Self.nearestMarker(from: start)
        let command = switch provider {
        case .jujutsu: "jj"
        case .git: "git"
        }
        return candidate == root && selected.command == command &&
            (try? WorkspaceLayout.directoryID(start)) == startID &&
            (try? WorkspaceLayout.directoryID(root)) == discoveredRootID
    }

    private static func nearestMarker(from start: URL) throws -> (URL, any WorkspaceProvider) {
        let providers: [any WorkspaceProvider] = [JJProvider(), GitProvider()]
        var root = start
        while true {
            // Search by directory first. jj wins only when the markers share a root.
            for provider in providers {
                let marker = root.appending(path: ".\(provider.command)")
                if try exists(marker) {
                    return (root, provider)
                }
            }
            guard root.path != "/" else { throw WorkspaceError.notFound }
            root.deleteLastPathComponent()
        }
    }

    private static func exists(_ marker: URL) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: marker.path)
            return true
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch {
            throw WorkspaceError.cannotInspect(marker, error.localizedDescription)
        }
    }
}

extension URL {
    /// Foundation's resolvingSymlinksInPath() strips /private on macOS.
    /// Keep the same physical roots as jj, Git and pwd -P.
    var physicalDirectory: URL? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    }
}

package enum WorkspaceError: Error, Equatable, CustomStringConvertible {
    case notFound
    case cannotInspect(URL, String)
    case providerFailed(String, String)

    package var description: String {
        switch self {
        case .notFound:
            "No jj workspace or Git worktree found."
        case let .cannotInspect(marker, reason):
            "Cannot inspect \(marker.path). \(reason)"
        case let .providerFailed(provider, reason):
            "\(provider) workspace discovery failed. \(reason)"
        }
    }
}
