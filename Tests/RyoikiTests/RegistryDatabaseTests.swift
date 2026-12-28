// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3
import System
import Testing

@testable import RyoikiCore

final class RegistryDatabaseTests {
  private let sandbox: FilePath
  private let directory: FilePath
  private let file: FilePath
  private let registry: EnvironmentRegistry
  private let owner: EnvironmentRecord

  init() throws {
    sandbox = try makeTemporaryDirectory()
    directory = sandbox.appending("registry")
    file = directory.appending("registry.sqlite3")
    registry = EnvironmentRegistry(directory: directory)
    let root = sandbox.appending("root")
    try FileManager.default.createDirectory(atPath: root.string, withIntermediateDirectories: false)
    try "".write(toFile: root.appending("ryoiki.toml").string, atomically: false, encoding: .utf8)
    owner = try registry.provision(at: root)
  }

  deinit {
    try? FileManager.default.removeItem(atPath: sandbox.string)
  }

  private func execute(_ sql: String, persistWAL: Bool = false) throws {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    try #require(sqlite3_open(file.string, &handle) == SQLITE_OK)
    if persistWAL {
      var persist: Int32 = 1
      try #require(
        sqlite3_file_control(handle, "main", SQLITE_FCNTL_PERSIST_WAL, &persist) == SQLITE_OK)
    }
    try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
  }

  private func snapshot() throws -> [String: Data] {
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.string)
    return try Dictionary(
      uniqueKeysWithValues: files.map { name in
        (name, try Data(contentsOf: URL(filePath: directory.appending(name).string)))
      })
  }

  @Test func futureSchemaIsNeitherMigratedNorOverwritten() throws {
    try execute("PRAGMA user_version = 2")
    let original = try snapshot()
    #expect(throws: RegistryError.self) { try registry.lookup(at: owner.lastVerifiedPath) }
    #expect(throws: RegistryError.self) { try registry.provision(at: owner.lastVerifiedPath) }
    #expect(try snapshot() == original)
  }

  @Test func readOnlyLookupDoesNotModifySharedMemoryForUnexpectedWALRegistry() throws {
    try execute("PRAGMA journal_mode = WAL; PRAGMA user_version = 1", persistWAL: true)
    let original = try snapshot()
    #expect(throws: RegistryError.self) { try registry.record(id: owner.id) }
    #expect(try snapshot() == original)
  }

  @Test func unsafePermissionsAndSymlinkedFileBlockLookup() throws {
    let files = FileManager.default
    try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.string)
    #expect(throws: RegistryError.self) { try registry.record(id: owner.id) }
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.string)
    let other = directory.appending("other")
    try files.moveItem(atPath: file.string, toPath: other.string)
    try files.createSymbolicLink(atPath: file.string, withDestinationPath: other.string)
    #expect(throws: RegistryError.self) { try registry.record(id: owner.id) }
    #expect(throws: RegistryError.self) { try registry.provision(at: owner.lastVerifiedPath) }
  }

  @Test func unsignedIDsAndExactPathBytesRoundTrip() throws {
    let db = try #require(try RegistryDatabase(directory: directory, access: .write))
    let volume = owner.identity.volumeID
    let records = ["/a/é", "/a/e\u{301}", "/A/é"].enumerated().map { offset, path in
      WorkspaceObservation(
        identity: WorkspaceIdentity(volumeID: volume, fileID: UInt64.max - UInt64(offset)),
        path: FilePath(path), onStartupDataVolume: false, reliable: true
      ).binding(id: UUID())
    }
    try db.transaction {
      for record in records { try db.insert(record) }
    }
    for record in records { #expect(try registry.record(id: record.id) == record) }
  }

  @Test func uniquenessViolationsRollBackTheEntireTransaction() throws {
    let db = try #require(try RegistryDatabase(directory: directory, access: .write))
    let other = WorkspaceIdentity(volumeID: UUID(), fileID: owner.identity.fileID)
    let original = try snapshot()
    for (identity, path) in [
      (owner.identity, FilePath("/elsewhere")), (other, owner.lastVerifiedPath),
    ] {
      let duplicate = WorkspaceObservation(
        identity: identity, path: path, onStartupDataVolume: false, reliable: true
      ).binding(id: UUID())

      #expect(throws: RegistryError.self) {
        try db.transaction {
          try db.recordAdverseHistory(.deletion, id: self.owner.id)
          try db.insert(duplicate)
        }
      }
      #expect(try registry.record(id: owner.id) == owner)
      #expect(try snapshot() == original)
    }
  }
}
