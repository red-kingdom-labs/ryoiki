// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

package struct WorkspaceRegistry {
    package enum Access {
        case existing
        /// Reserved for explicit environment startup.
        case registerIfNeeded
    }

    private let directory: URL
    private let verifier = WorkspaceVerifier()

    package init() {
        self.init(directory: URL.applicationSupportDirectory.appending(path: "Ryoiki"))
    }

    init(directory: URL) {
        self.directory = directory
    }

    /// The caller must discover the workspace and validate configuration first.
    /// Only the UUID lock spans the caller's work. Never wait for that lock while
    /// holding the registration lock or an open database transaction.
    package func withWorkspace<Result>(
        _ workspace: Workspace, access: Access = .existing, _ body: (UUID) throws -> Result,
    ) throws -> Result {
        if access == .existing, try !entryExists(directory.path) {
            _ = try verifier.verify(workspace, claims: [])
            throw WorkspaceIdentityError.unregistered(workspace.root.path)
        }
        let id = try withStore(create: access == .registerIfNeeded) { store in
            let claims = try store.claims()
            let result = try verifier.verify(workspace, claims: claims)
            if let marker = result.newMarker {
                guard access == .registerIfNeeded else {
                    throw WorkspaceIdentityError.unregistered(workspace.root.path)
                }
                try register(result.identity, workspace, marker, store, claims)
            }
            return result.identity.id
        }

        return try withLock("\(id.uuidString).lock", create: false) { _ in
            try withStore(create: false) { store in
                let claims = try store.claims()
                let result = try verifier.verify(workspace, claims: claims)
                guard result.newMarker == nil, result.identity.id == id else {
                    throw WorkspaceIdentityError
                        .refused("Owner changed while waiting for \(id) at \(workspace.root.path).")
                }
                if !claims.contains(where: { $0.identity == result.identity }) {
                    try store.save(result.identity, activating: false)
                }
            }
            return try body(id)
        }
    }

    /// A checkout rooted at the home directory could otherwise expose the
    /// registry to both the build context and the read-write guest mount.
    func verifySource(_ root: URL) throws {
        guard let state = directory.physicalDirectory,
              try !Self.isAncestor(state, of: root), try !Self.isAncestor(root, of: state)
        else {
            throw WorkspaceIdentityError.refused("Source at \(root.path) overlaps the private registry.")
        }
    }

    /// A directory on the Data volume can have two distinct realpath spellings.
    /// Compare live directory identities all the way up each physical path.
    private static func isAncestor(_ ancestor: URL, of descendant: URL) throws -> Bool {
        func identity(_ url: URL) throws -> (dev_t, ino_t) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw WorkspaceIdentityError.refused("Cannot identify directory at \(url.path).")
            }
            return (info.st_dev, info.st_ino)
        }
        let target = try identity(ancestor)
        var current = descendant
        while true {
            if try identity(current) == target {
                return true
            }
            if current.path == "/" {
                return false
            }
            current.deleteLastPathComponent()
        }
    }

    private func register(
        _ identity: WorkspaceIdentity, _ workspace: Workspace, _ marker: URL,
        _ store: WorkspaceStore, _ claims: [WorkspaceClaim],
    ) throws {
        try store.reserve(identity)
        try Self.install(identity, at: marker)
        // Active owners must always have an existing lock. Recreating a lost
        // lock could let another caller enter while the original is held.
        let lock = directory.appending(path: "\(identity.id.uuidString).lock")
        try Data().write(to: lock, options: .withoutOverwriting)
        // Only this invocation can attest to having installed this marker.
        let candidate = WorkspaceClaim(identity: identity, pending: false)
        let result = try verifier.verify(workspace, claims: claims + [candidate])
        guard result.newMarker == nil, result.identity == identity else {
            throw WorkspaceIdentityError.refused("Workspace changed during registration of \(identity.description).")
        }
        try store.save(identity, activating: true)
    }

    /// Keep both writes relative to the same directory even if the checkout moves.
    static func install(_ owner: WorkspaceIdentity, at marker: URL) throws {
        let parent = marker.deletingLastPathComponent()
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            throw WorkspaceIdentityError.refused("Cannot open marker directory \(parent.path).")
        }
        defer { close(directory) }
        guard try WorkspaceLayout.directoryID(parent, matching: directory) == owner.directories.metadata else {
            throw WorkspaceIdentityError.refused("Marker directory changed for \(owner.description).")
        }

        let temporary = ".ryoiki-\(UUID())"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw WorkspaceIdentityError.refused("Cannot prepare marker for \(owner.description).")
        }
        do {
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try file.write(contentsOf: WorkspaceLayout.markerData(owner.id))
            try file.close()
            guard renameatx_np(directory, temporary, directory, marker.lastPathComponent, UInt32(RENAME_EXCL)) == 0
            else {
                throw WorkspaceIdentityError.refused("Cannot install marker \(marker.path) for \(owner.id).")
            }
        } catch {
            unlinkat(directory, temporary, 0)
            throw error
        }
    }

    func withStore<Result>(create: Bool, _ body: (WorkspaceStore) throws -> Result) throws -> Result {
        // Set permissions in mkdir itself. A concurrent opener must never see
        // a directory waiting for a separate chmod to make it private.
        if create, mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw WorkspaceIdentityError.refused("Cannot create registry directory at \(directory.path).")
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else {
            throw WorkspaceIdentityError.refused("Expected a private registry directory at \(directory.path).")
        }
        let file = directory.appending(path: "registry.sqlite3")
        let canInitialize = try create && !entryExists(file.path)
        return try withLock("registration.lock", create: canInitialize) { firstUse in
            // Never silently replace a lost database or initialize a pre-existing file.
            guard try entryExists(file.path) != firstUse else {
                throw WorkspaceIdentityError.refused("Incomplete registry at \(directory.path).")
            }
            return try body(WorkspaceStore(file: file, create: firstUse))
        }
    }

    private func withLock<Result>(
        _ name: String, create: Bool, _ body: (Bool) throws -> Result,
    ) throws -> Result {
        let file = directory.appending(path: name)
        let flags = O_RDWR | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW
        let initial = try create ? publishLockedFile(at: file, flags: flags) : nil
        let descriptor = initial ?? open(file.path, flags)
        guard descriptor >= 0 else {
            throw WorkspaceIdentityError.refused("Cannot lock \(file.path). \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid()
        else {
            throw WorkspaceIdentityError.refused("Invalid lock file \(file.path).")
        }
        return try body(initial != nil)
    }

    /// Publish a lock we already hold. Otherwise a competing opener could
    /// acquire the new file before its creator initializes the registry.
    private func publishLockedFile(at file: URL, flags: Int32) throws -> Int32? {
        let temporary = directory.appending(path: ".lock-\(UUID())")
        let descriptor = open(temporary.path, flags | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            throw WorkspaceIdentityError.refused("Cannot prepare lock \(file.path).")
        }
        if renamex_np(temporary.path, file.path, UInt32(RENAME_EXCL)) == 0 {
            return descriptor
        }
        let error = errno
        close(descriptor)
        unlink(temporary.path)
        guard error == EEXIST else {
            throw WorkspaceIdentityError.refused("Cannot install lock \(file.path).")
        }
        return nil
    }
}
