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
        try statement("PRAGMA user_version") { query in
            guard sqlite3_step(query) == SQLITE_ROW, sqlite3_column_int(query, 0) == 1 else {
                throw WorkspaceIdentityError.refused("Unsupported registry version at \(file.path).")
            }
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
        let invalid = WorkspaceIdentityError.refused("Invalid workspace registry entry.")
        func text(_ index: Int32) throws -> String {
            guard let bytes = sqlite3_column_text(query, index) else { throw invalid }
            let buffer = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(query, index)))
            guard !buffer.isEmpty, !buffer.contains(0),
                  let string = String(validating: buffer, as: UTF8.self) else { throw invalid }
            return string
        }
        func optional(_ index: Int32) throws -> String? {
            try sqlite3_column_type(query, index) == SQLITE_NULL ? nil : text(index)
        }
        let path = try text(5)
        guard let id = try UUID(uuidString: text(0)), path.hasPrefix("/") else { throw invalid }
        let directories = try WorkspaceDirectories(
            root: text(1), metadata: text(2), repository: text(3), workingCopy: optional(4),
        )
        let owner = try WorkspaceIdentity(
            id: id, directories: directories, path: path, name: optional(6), operation: optional(7),
        )
        return WorkspaceClaim(identity: owner, pending: sqlite3_column_int(query, 8) != 0)
    }

    private func write(_ sql: String, _ values: [String?]) throws {
        try statement(sql) { query in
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
            guard sqlite3_step(query) == SQLITE_DONE, sqlite3_changes(database) == 1 else { throw failure() }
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
