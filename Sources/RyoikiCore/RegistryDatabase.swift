// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import SQLite3
import System

/// Each transaction uses a freshly validated connection and a consistent view of both indexes.
final class RegistryDatabase {
  // A writer may need to recover a rollback journal even for its preliminary read.
  // Only the transaction that changes the binding needs to exclude other readers.
  enum Access { case readOnly, readForUpdate, write, provision }
  enum InitialState { case missing, empty, initialized }

  private let database: OpaquePointer
  private let access: Access

  static func privateDirectory(_ directory: FilePath, create: Bool) throws -> FilePath? {
    if create {
      // Create the private leaf with its final permissions, even with concurrent callers.
      try FileManager.default.createDirectory(
        atPath: directory.removingLastComponent().string, withIntermediateDirectories: true)
      if directory.withPlatformString({ mkdir($0, 0o700) }) != 0, errno != EEXIST {
        throw Errno(rawValue: errno)
      }
    }

    guard try Self.privateItem(directory, type: S_IFDIR) != nil else { return nil }
    return try WorkspaceDiscovery.physicalPath(of: directory)
  }

  convenience init?(directory: FilePath, access: Access) throws {
    guard let parent = try Self.privateDirectory(directory, create: access == .provision)
    else { return nil }
    let file = parent.appending("registry.sqlite3")
    // SQLite may replay a stray WAL even when the main file still has a rollback header.
    try Self.rejectWAL(in: parent)

    let state = try Self.initialState(of: file) { path in
      try Self.privateItem(path, type: S_IFREG)?.st_size
    }
    guard state == .initialized || access == .provision else { return nil }
    if state == .missing {
      try Self.publishEmptyRegistry(in: parent, at: file)
      guard let published = try Self.privateItem(file, type: S_IFREG), published.st_size > 0 else {
        throw RegistryError("Cannot verify the initialized registry at \(file).")
      }
    }
    try self.init(file: file, access: access, empty: state == .empty)
  }

  static func initialState(of file: FilePath, sizeOf: (FilePath) throws -> off_t?) throws
    -> InitialState
  {
    // A concurrent provisioner publishes the main file before creating a journal.
    // Inspect the journal first so we cannot pair an absent file with a newer journal.
    let journal = file.removingLastComponent().appending("registry.sqlite3-journal")
    let hasJournal = try sizeOf(journal) != nil
    let size = try sizeOf(file)
    if let size, size > 0 { return .initialized }

    // A bare zero-byte file can remain after an interrupted older initializer.
    guard !hasJournal else {
      throw RegistryError("Cannot verify the incomplete registry at \(file).")
    }
    return size == nil ? .missing : .empty
  }

  private static func rejectWAL(in directory: FilePath) throws {
    for name in ["registry.sqlite3-wal", "registry.sqlite3-shm"] {
      let sidecar = directory.appending(name)
      if try privateItem(sidecar, type: S_IFREG) != nil {
        throw RegistryError("Unexpected SQLite sidecar at \(sidecar).")
      }
    }
  }

  // Publish a complete schema independently of the first binding. Another initializer
  // can win the rename, but neither writer can overwrite a registry already in use.
  private static func publishEmptyRegistry(in directory: FilePath, at file: FilePath) throws {
    let temporary = directory.appending("\(UUID()).sqlite3")
    let fd = temporary.withPlatformString { open($0, O_CREAT | O_EXCL | O_CLOEXEC, 0o600) }
    guard fd >= 0 else { throw Errno(rawValue: errno) }
    close(fd)
    defer { _ = temporary.withPlatformString { unlink($0) } }

    try RegistryDatabase(file: temporary, access: .provision, empty: true).transaction {}
    let result = temporary.withPlatformString { source in
      file.withPlatformString { renamex_np(source, $0, UInt32(RENAME_EXCL)) }
    }
    if result != 0, errno != EEXIST { throw Errno(rawValue: errno) }
  }

  private init(file: FilePath, access: Access, empty: Bool) throws {
    let flags = access == .readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
    var handle: OpaquePointer?
    let status = file.withPlatformString {
      sqlite3_open_v2($0, &handle, flags | SQLITE_OPEN_NOFOLLOW, nil)
    }
    guard status == SQLITE_OK, let handle else {
      sqlite3_close(handle)
      throw RegistryError("Cannot open the environment registry at \(file).")
    }
    if !empty, !Self.usesRollbackJournal(handle) {
      sqlite3_close(handle)
      throw RegistryError("Invalid registry header or unsupported journal mode at \(file).")
    }
    database = handle
    self.access = access
    sqlite3_busy_timeout(handle, 2000)
  }

  deinit {
    sqlite3_close(database)
  }

  // Even a read-only connection can write WAL shared memory on its first query. Check both
  // SQLite format bytes through the VFS before querying. Closing a separate descriptor for
  // this file could release another connection's process-wide POSIX locks.
  private static func usesRollbackJournal(_ database: OpaquePointer) -> Bool {
    var file: UnsafeMutablePointer<sqlite3_file>?
    var versions: UInt16 = 0
    guard sqlite3_file_control(database, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK,
      let file, let read = file.pointee.pMethods?.pointee.xRead,
      read(file, &versions, 2, 18) == SQLITE_OK
    else { return false }
    return versions == 0x0101
  }

  static func privateItem(_ path: FilePath, type: mode_t) throws -> stat? {
    var info = stat()
    guard path.withPlatformString({ lstat($0, &info) }) == 0 else {
      if errno == ENOENT { return nil }
      throw RegistryError("Cannot inspect the environment registry at \(path).")
    }
    guard info.st_mode & S_IFMT == type, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
      type != S_IFREG || info.st_nlink == 1
    else {
      throw RegistryError("Expected a private, user-owned registry at \(path).")
    }
    return info
  }

  func transaction<T>(_ body: () throws -> T) throws -> T {
    // Wait for rollback-journal readers here, before checking the filesystem.
    // A deferred upgrade at COMMIT could block after the final verification.
    switch access {
    case .readOnly, .readForUpdate: try execute("BEGIN")
    case .write, .provision: try execute("BEGIN EXCLUSIVE")
    }
    do {
      let version = try scalar("PRAGMA user_version")
      if version == 0, access == .provision, try scalar("SELECT count(*) FROM sqlite_schema") == 0 {
        try execute(Self.schema)
        try execute("CREATE UNIQUE INDEX active_paths ON environments(path) WHERE active = 1")
        try execute("PRAGMA user_version = 1")
      } else if version != 1 {
        throw RegistryError("Unsupported environment registry version \(version).")
      }

      let result = try body()
      try execute("COMMIT")
      return result
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  // Keep detached and adverse history addressable by identity even after releasing a path.
  // SQLite integers are signed. Encode the full unsigned file ID as eight big-endian bytes.
  private static let schema = """
    CREATE TABLE environments (
      id BLOB PRIMARY KEY CHECK(length(id) = 16),
      volume BLOB NOT NULL CHECK(length(volume) = 16),
      file_id BLOB NOT NULL CHECK(length(file_id) = 8),
      path BLOB NOT NULL CHECK(length(path) > 0),
      startup INTEGER NOT NULL CHECK(startup IN (0, 1)),
      active INTEGER NOT NULL CHECK(active IN (0, 1)),
      history INTEGER NOT NULL CHECK(history BETWEEN 0 AND 7),
      UNIQUE(volume, file_id)
    ) STRICT
    """

  func record(id: UUID) throws -> EnvironmentRecord? {
    let records = try select("id = ?", [.bytes(id.uuid)])
    guard records.count <= 1 else { throw RegistryRefusal.conflictingOwners }
    return records.first
  }

  // A replacement volume can occupy a reserved name. Resolve active path claims
  // against the current filesystem even when their recorded volume is different.
  func candidates(_ observation: WorkspaceObservation) throws -> [EnvironmentRecord] {
    let identity = observation.identity
    return try select(
      "(volume = ? AND file_id = ?) OR active = 1",
      [.bytes(identity.volumeID.uuid), .bytes(identity.fileID.bigEndian)])
  }

  func insert(_ record: EnvironmentRecord) throws {
    try changeOne(
      "INSERT INTO environments (id, volume, file_id, path, startup, active, history) "
        + "VALUES (?, ?, ?, ?, ?, 1, 0)",
      [
        .bytes(record.id.uuid), .bytes(record.identity.volumeID.uuid),
        .bytes(record.identity.fileID.bigEndian), .path(record.lastVerifiedPath),
        .integer(record.onStartupDataVolume ? 1 : 0),
      ])
  }

  func reconcile(_ record: EnvironmentRecord) throws {
    try changeOne(
      "UPDATE environments SET path = ?, startup = ?, active = 1 WHERE id = ? AND history = 0",
      [
        .path(record.lastVerifiedPath), .integer(record.onStartupDataVolume ? 1 : 0),
        .bytes(record.id.uuid),
      ])
  }

  func detach(id: UUID) throws {
    try changeOne("UPDATE environments SET active = 0 WHERE id = ?", [.bytes(id.uuid)])
  }

  func recordAdverseHistory(_ history: EnvironmentRecord.AdverseHistory, id: UUID) throws {
    try changeOne(
      "UPDATE environments SET history = history | ? WHERE id = ?",
      [.integer(history.rawValue), .bytes(id.uuid)])
  }

  private func changeOne(_ sql: String, _ arguments: [Argument]) throws {
    try execute(sql, arguments)
    guard sqlite3_changes(database) == 1 else {
      throw RegistryError("Expected to update exactly one environment record.")
    }
  }

  private func select(_ predicate: String, _ arguments: [Argument]) throws -> [EnvironmentRecord] {
    let sql = """
      SELECT id, volume, file_id, path, startup, active, history FROM environments
      WHERE \(predicate)
      """
    var records: [EnvironmentRecord] = []
    try execute(sql, arguments) { row in
      func bytes<T>(_ index: Int32, as: T.Type) throws -> T {
        guard sqlite3_column_bytes(row, index) == MemoryLayout<T>.size,
          let data = sqlite3_column_blob(row, index)
        else { throw RegistryError("Invalid environment identifier in registry.") }
        return data.loadUnaligned(as: T.self)
      }

      let id = UUID(uuid: try bytes(0, as: uuid_t.self))
      let volume = UUID(uuid: try bytes(1, as: uuid_t.self))
      let file = UInt64(bigEndian: try bytes(2, as: UInt64.self))
      let length = Int(sqlite3_column_bytes(row, 3))
      guard let name = sqlite3_column_blob(row, 3) else {
        throw RegistryError("Missing workspace path in registry.")
      }
      let buffer = UnsafeRawBufferPointer(start: name, count: length)
      guard !buffer.contains(0) else { throw RegistryError("Invalid registry path.") }
      let path = FilePath(platformString: buffer.map { CChar(bitPattern: $0) } + [0])
      guard path.isAbsolute, path.length == length,
        (0...1).contains(sqlite3_column_int(row, 4)),
        (0...1).contains(sqlite3_column_int(row, 5)),
        (0...7).contains(sqlite3_column_int(row, 6))
      else { throw RegistryError("Invalid workspace record in registry.") }

      records.append(
        EnvironmentRecord(
          id: id, identity: WorkspaceIdentity(volumeID: volume, fileID: file),
          lastVerifiedPath: path, onStartupDataVolume: sqlite3_column_int(row, 4) == 1,
          active: sqlite3_column_int(row, 5) == 1,
          adverseHistory: .init(rawValue: sqlite3_column_int(row, 6))))
    }
    return records
  }

  private enum Argument {
    case blob(Data)
    case integer(Int32)

    static func bytes<T>(_ value: T) -> Self {
      .blob(withUnsafeBytes(of: value) { Data($0) })
    }

    static func path(_ path: FilePath) -> Self {
      .blob(path.withPlatformString { Data(bytes: $0, count: path.length) })
    }
  }

  private func scalar(_ sql: String) throws -> Int32 {
    var value: Int32?
    try execute(sql) { value = sqlite3_column_int($0, 0) }
    guard let value else { throw failure }
    return value
  }

  private var failure: RegistryError {
    RegistryError("Environment registry error (\(String(cString: sqlite3_errmsg(database)))).")
  }

  private func execute(
    _ sql: String, _ arguments: [Argument] = [], row: (OpaquePointer) throws -> Void = { _ in }
  ) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement
    else { throw failure }
    defer { sqlite3_finalize(statement) }

    for (offset, argument) in arguments.enumerated() {
      let index = Int32(offset + 1)
      let status =
        switch argument {
        case .integer(let value):
          sqlite3_bind_int(statement, index, value)
        case .blob(let data):
          data.withUnsafeBytes { bytes in
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            return sqlite3_bind_blob(
              statement, index, bytes.baseAddress, Int32(bytes.count), transient)
          }
        }
      guard status == SQLITE_OK else { throw failure }
    }

    while true {
      switch sqlite3_step(statement) {
      case SQLITE_ROW: try row(statement)
      case SQLITE_DONE: return
      default: throw failure
      }
    }
  }
}
