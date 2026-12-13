// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Treat only ENOENT as a missing entry. A dangling symlink still occupies a path.
func entryExists(_ path: String) throws -> Bool {
    var info = stat()
    if lstat(path, &info) == 0 {
        return true
    }
    if errno == ENOENT {
        return false
    }
    throw WorkspaceIdentityError.refused("Cannot inspect \(path). \(String(cString: strerror(errno)))")
}

struct WorkspaceLayout: Equatable {
    let directories: WorkspaceDirectories
    let marker: URL
    /// Transient evidence for one verification. Never use this as a durable ID.
    private let checkout: Data?

    init(_ workspace: Workspace, run: CommandRunner) throws {
        let root = workspace.root
        let metadata: URL
        let repository: URL
        let workingCopy: String?
        switch workspace.provider {
        case .jujutsu:
            metadata = root.appending(path: ".jj", directoryHint: .isDirectory)
            repository = try Self.jjRepository(metadata)
            let local = metadata.appending(path: "working_copy")
            workingCopy = try Self.directoryID(local)
            checkout = try Self.readBytes(local.appending(path: "checkout"))
        case .git:
            (metadata, repository) = try Self.gitDirectories(root, run: run)
            workingCopy = nil
            checkout = nil
        }

        directories = try WorkspaceDirectories(
            root: Self.directoryID(root), metadata: Self.directoryID(metadata),
            repository: Self.directoryID(repository), workingCopy: workingCopy,
        )
        guard directories.root == workspace.discoveredRootID else {
            throw WorkspaceIdentityError.refused("Checkout changed after discovery at \(root.path).")
        }
        marker = metadata.appending(path: "ryoiki-id", directoryHint: .notDirectory)
    }

    static func markerData(_ id: UUID) -> Data {
        Data("ryoiki-v1 \(id.uuidString)\n".utf8)
    }

    func readMarker() throws -> UUID? {
        guard try entryExists(marker.path) else { return nil }
        let text = try Self.readFile(marker)
        guard let value = text.split(separator: " ").last, let id = UUID(uuidString: String(value.dropLast())),
              Data(text.utf8) == Self.markerData(id)
        else {
            throw WorkspaceIdentityError.refused("Invalid marker at \(marker.path).")
        }
        return id
    }

    static func directoryID(_ url: URL, matching descriptor: Int32? = nil) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let volume = try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        else {
            throw WorkspaceIdentityError.refused("Cannot identify directory \(url.path).")
        }
        if let descriptor {
            var opened = stat()
            guard fstat(descriptor, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                throw WorkspaceIdentityError.refused("Directory moved while opening \(url.path).")
            }
        }
        return "\(volume):\(info.st_ino)"
    }

    private static func readBytes(_ url: URL) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkspaceIdentityError.refused("Cannot open \(url.path).") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= 16384,
              let bytes = try file.read(upToCount: 16385), bytes.count == info.st_size
        else {
            throw WorkspaceIdentityError.refused("Invalid metadata file \(url.path).")
        }
        return bytes
    }

    private static func readFile(_ url: URL) throws -> String {
        let bytes = try readBytes(url)
        guard !bytes.contains(0), let text = String(bytes: bytes, encoding: .utf8) else {
            throw WorkspaceIdentityError.refused("Invalid metadata file \(url.path).")
        }
        return text
    }

    private static func jjRepository(_ metadata: URL) throws -> URL {
        let repo = metadata.appending(path: "repo")
        var info = stat()
        if lstat(repo.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
            return repo
        }
        // Additional workspaces store a path relative to their local .jj.
        let path = try readFile(repo)
        guard let resolved = URL(filePath: path, relativeTo: metadata).physicalDirectory else {
            throw WorkspaceIdentityError.refused("Cannot resolve \(repo.path).")
        }
        return resolved
    }

    private static func gitDirectories(_ root: URL, run: CommandRunner) throws -> (URL, URL) {
        func gitDirectory(_ options: [String]) throws -> URL {
            let path = try run("git", ["rev-parse"] + options, root).removingLineEnding
            guard path.hasPrefix("/"), let directory = URL(filePath: path).physicalDirectory else {
                throw WorkspaceIdentityError.refused("Invalid Git directory at \(root.path).")
            }
            return directory
        }
        let local = try gitDirectory(["--absolute-git-dir"])
        let common = try gitDirectory(["--path-format=absolute", "--git-common-dir"])
        let list = try run("git", ["worktree", "list", "--porcelain", "-z"], root)
        let records = list.components(separatedBy: "\0\0").filter { !$0.isEmpty }
        let registered = records.filter {
            let fields = $0.components(separatedBy: "\0")
            return fields.first == "worktree \(root.path)" && !fields.contains("bare")
        }
        guard registered.count == 1 else {
            throw WorkspaceIdentityError.refused("Expected one Git registration for \(root.path).")
        }
        let dotGit = root.appending(path: ".git")
        let commonLink = local.appending(path: "commondir")
        if local.path == common.path {
            guard dotGit.path == local.path, try !entryExists(commonLink.path) else {
                throw WorkspaceIdentityError.refused("Unexpected Git directory \(local.path) for \(root.path).")
            }
        } else {
            let forward = try readFile(dotGit).removingLineEnding
            let back = try readFile(local.appending(path: "gitdir")).removingLineEnding
            let shared = try readFile(commonLink).removingLineEnding
            guard forward.hasPrefix("gitdir: "),
                  URL(filePath: shared, relativeTo: local).physicalDirectory?.path == common.path,
                  URL(filePath: String(forward.dropFirst(8)), relativeTo: root).physicalDirectory?.path == local.path,
                  URL(filePath: back, relativeTo: local).physicalDirectory?.path == dotGit.path
            else {
                throw WorkspaceIdentityError.refused("Stale Git link between \(root.path) and \(local.path).")
            }
        }
        return (local, common)
    }
}

private extension String {
    var removingLineEnding: String {
        hasSuffix("\n") ? String(dropLast()) : self
    }
}
