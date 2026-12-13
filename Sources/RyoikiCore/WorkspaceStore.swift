// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

/// Access only while holding the registration lock. Each reservation and each
/// activation is a separate committed statement, on opposite sides of a file write.
final class WorkspaceStore {
    private let database: OpaquePointer

    init(file: URL, create: Bool) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | (create ? SQLITE_OPEN_CREATE : 0)
        let result = sqlite3_open_v2(file.path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle, sqlite3_db_readonly(handle, "main") == 0 else {
            sqlite3_close(handle)
            throw WorkspaceIdentityError.refused("Cannot open registry at \(file.path).")
        }
        database = handle
        if create {
            try initialize()
        }
        let version = try statement("PRAGMA user_version") { query in
            guard sqlite3_step(query) == SQLITE_ROW else { throw failure() }
            return sqlite3_column_int(query, 0)
        }
        switch version {
        case 1: try migrateResources()
        case 2: break
        default: throw WorkspaceIdentityError.refused("Unsupported registry version at \(file.path).")
        }
    }

    deinit {
        sqlite3_close(database)
    }

    private func initialize() throws {
        let sql = """
        BEGIN IMMEDIATE;
        CREATE TABLE owners (
            id TEXT PRIMARY KEY,
            root TEXT UNIQUE NOT NULL,
            metadata TEXT UNIQUE NOT NULL,
            repository TEXT NOT NULL,
            working_copy TEXT UNIQUE,
            path TEXT NOT NULL,
            name TEXT,
            operation TEXT,
            pending INTEGER NOT NULL CHECK (pending IN (0, 1)),
            CHECK ((name IS NULL) = (working_copy IS NULL) AND (name IS NULL) = (operation IS NULL))
        ) STRICT;
        PRAGMA user_version = 1;
        COMMIT;
        """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    /// Keep every claim, including pending registrations. Never repair a
    /// conflicting table or publish a partially upgraded schema.
    private func migrateResources() throws {
        let sql = """
        BEGIN IMMEDIATE;
        CREATE TABLE resources (
            owner TEXT PRIMARY KEY REFERENCES owners(id),
            token TEXT UNIQUE NOT NULL,
            source TEXT NOT NULL,
            build_file TEXT NOT NULL,
            rejected INTEGER NOT NULL DEFAULT 0 CHECK (rejected IN (0, 1)),
            digest TEXT,
            volume_path TEXT UNIQUE,
            volume_created TEXT,
            volume_file_id TEXT UNIQUE,
            CHECK (rejected = 0 OR digest IS NULL),
            CHECK ((volume_path IS NULL) = (volume_created IS NULL)),
            CHECK ((volume_path IS NULL) = (volume_file_id IS NULL)),
            CHECK (volume_path IS NULL OR digest IS NOT NULL)
        ) STRICT;
        PRAGMA user_version = 2;
        COMMIT;
        """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            let error = failure()
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    func resources(for owner: UUID) throws -> EnvironmentResources? {
        let sql = """
        SELECT token, source, digest, volume_path, volume_created, build_file, rejected, volume_file_id
        FROM resources WHERE owner = ?
        """
        return try statement(sql) { query in
            try bind([owner.uuidString], to: query)
            switch sqlite3_step(query) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                let row = RegistryRow(query: query)
                guard let token = try UUID(uuidString: row.text(0)) else {
                    throw WorkspaceIdentityError.refused("Invalid resource token for \(owner).")
                }
                var record = try EnvironmentResources(owner: owner, token: token, source: row.text(1))
                record.buildFile = try row.text(5)
                record.rejected = sqlite3_column_int(query, 6) != 0
                record.digest = try row.optional(2)
                if let path = try row.optional(3) {
                    record.volume = try VolumeIdentity(source: path, created: row.text(4), fileID: row.text(7))
                }
                return record
            default: throw failure()
            }
        }
    }

    func reserve(_ resources: EnvironmentResources) throws {
        try write("""
        INSERT INTO resources (owner, token, source, build_file)
        SELECT id, ?, ?, ? FROM owners WHERE id = ? AND pending = 0
        """, [resources.token.uuidString, resources.source, resources.buildFile, resources.owner.uuidString])
    }

    func rejectBuild(_ resources: EnvironmentResources) throws {
        try write("UPDATE resources SET rejected = 1 WHERE owner = ? AND token = ? AND digest IS NULL", [
            resources.owner.uuidString, resources.token.uuidString,
        ])
    }

    /// Commit each observation before the next runtime operation. A retry
    /// must never overwrite a previously recorded image or data volume.
    func recordImage(_ digest: String, for resources: EnvironmentResources) throws {
        try write("UPDATE resources SET digest = ? WHERE owner = ? AND token = ? AND digest IS NULL", [
            digest, resources.owner.uuidString, resources.token.uuidString,
        ])
    }

    func recordVolume(_ volume: VolumeIdentity, for resources: EnvironmentResources) throws {
        try write("""
        UPDATE resources SET volume_path = ?, volume_created = ?, volume_file_id = ?
        WHERE owner = ? AND token = ? AND volume_path IS NULL AND digest = ?
        """, [
            volume.source, volume.created, volume.fileID,
            resources.owner.uuidString, resources.token.uuidString, resources.digest,
        ])
    }

    func claims() throws -> [WorkspaceClaim] {
        let sql = "SELECT id, root, metadata, repository, working_copy, path, name, operation, pending FROM owners"
        return try statement(sql) { query in
            var owners: [WorkspaceClaim] = []
            while true {
                switch sqlite3_step(query) {
                case SQLITE_ROW:
                    try owners.append(Self.claim(query))
                case SQLITE_DONE:
                    return owners
                default:
                    throw failure()
                }
            }
        }
    }

    func reserve(_ owner: WorkspaceIdentity) throws {
        let ids = owner.directories
        try write("INSERT INTO owners VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)", [
            owner.id.uuidString, ids.root, ids.metadata, ids.repository, ids.workingCopy,
            owner.path, owner.name, owner.operation,
        ])
    }

    /// A normal lookup cannot complete an interrupted registration.
    func save(_ owner: WorkspaceIdentity, activating: Bool) throws {
        let sql = "UPDATE owners SET path = ?, name = ?, operation = ?, pending = 0 WHERE id = ? AND pending = ?"
        try write(sql, [owner.path, owner.name, owner.operation, owner.id.uuidString, activating ? "1" : "0"])
    }

    private static func claim(_ query: OpaquePointer) throws -> WorkspaceClaim {
        let row = RegistryRow(query: query)
        let invalid = WorkspaceIdentityError.refused("Invalid workspace registry entry.")
        let path = try row.text(5)
        guard let id = try UUID(uuidString: row.text(0)), path.hasPrefix("/") else { throw invalid }
        let directories = try WorkspaceDirectories(
            root: row.text(1), metadata: row.text(2), repository: row.text(3), workingCopy: row.optional(4),
        )
        let owner = try WorkspaceIdentity(
            id: id, directories: directories, path: path, name: row.optional(6), operation: row.optional(7),
        )
        return WorkspaceClaim(identity: owner, pending: sqlite3_column_int(query, 8) != 0)
    }

    private func write(_ sql: String, _ values: [String?]) throws {
        try statement(sql) { query in
            try bind(values, to: query)
            guard sqlite3_step(query) == SQLITE_DONE, sqlite3_changes(database) == 1 else { throw failure() }
        }
    }

    private func bind(_ values: [String?], to query: OpaquePointer) throws {
        // SQLite must copy each Swift string before the call returns.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            guard value?.utf8.contains(0) != true else {
                throw WorkspaceIdentityError.refused("Invalid NUL in registry value.")
            }
            guard sqlite3_bind_text(query, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                throw failure()
            }
        }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &query, nil) == SQLITE_OK, let query else { throw failure() }
        defer { sqlite3_finalize(query) }
        return try body(query)
    }

    private func failure() -> WorkspaceIdentityError {
        .refused("Registry error. \(String(cString: sqlite3_errmsg(database)))")
    }
}

private struct RegistryRow {
    let query: OpaquePointer

    func text(_ index: Int32) throws -> String {
        let invalid = WorkspaceIdentityError.refused("Invalid workspace registry entry.")

        guard let bytes = sqlite3_column_text(query, index) else { throw invalid }
        let buffer = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(query, index)))
        guard !buffer.isEmpty, !buffer.contains(0),
              let string = String(validating: buffer, as: UTF8.self) else { throw invalid }
        return string
    }

    func optional(_ index: Int32) throws -> String? {
        try sqlite3_column_type(query, index) == SQLITE_NULL ? nil : text(index)
    }
}
