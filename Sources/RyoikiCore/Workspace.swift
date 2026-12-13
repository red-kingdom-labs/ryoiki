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

    init(root: URL, provider: Provider) {
        self.root = root
        self.provider = provider
        discoveredRootID = try? WorkspaceLayout.directoryID(root)
    }

    package static func discover(from directory: URL) throws -> Workspace {
        try discover(from: directory, run: runCommand)
    }

    static func discover(from directory: URL, run: CommandRunner) throws -> Workspace {
        let providers: [any WorkspaceProvider] = [JJProvider(), GitProvider()]
        guard var root = directory.physicalDirectory else {
            throw WorkspaceError.cannotInspect(directory, "Cannot resolve the directory path.")
        }
        let start = root
        let startID = try? WorkspaceLayout.directoryID(start)
        while true {
            let rootID = try? WorkspaceLayout.directoryID(root)
            // Search by directory first. jj wins only when the markers share a root.
            for provider in providers {
                let marker = root.appending(path: ".\(provider.command)")
                guard try exists(marker) else { continue }
                let workspace = try provider.resolve(at: root, run: run)
                // Provider output identifies a path. The caller and checkout
                // must still occupy the directories where discovery started.
                guard workspace.discoveredRootID == rootID,
                      (try? WorkspaceLayout.directoryID(start)) == startID
                else {
                    throw WorkspaceError.cannotInspect(root, "Working copy changed during discovery.")
                }
                return workspace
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

package enum WorkspaceError: Error, Equatable {
    case notFound
    case cannotInspect(URL, String)
    case providerFailed(String, String)
}
