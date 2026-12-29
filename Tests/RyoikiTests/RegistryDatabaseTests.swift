// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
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
    var persist: Int32 = persistWAL ? 1 : 0
    try #require(
      sqlite3_file_control(handle, "main", SQLITE_FCNTL_PERSIST_WAL, &persist) == SQLITE_OK)
    try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
  }

  private func snapshot() throws -> [String: Data] {
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.string)
    return try Dictionary(
      uniqueKeysWithValues: files.map { name in
        (name, try Data(contentsOf: URL(filePath: directory.appending(name).string)))
      })
  }

  private func staleWAL() throws -> Data {
    let copy = sandbox.appending("previous.sqlite3")
    try FileManager.default.copyItem(atPath: file.string, toPath: copy.string)
    var handle: OpaquePointer?
    try #require(sqlite3_open(copy.string, &handle) == SQLITE_OK)
    defer { sqlite3_close(handle) }
    let sql = """
      PRAGMA journal_mode = WAL;
      UPDATE environments SET active = 0;
      UPDATE environments SET active = 1;
      """
    try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    return try Data(contentsOf: URL(filePath: copy.string + "-wal"))
  }

  @Test func confirmedRetryKeepsLockThroughRuntimeWork() throws {
    struct Contended: Error {}
    let root = owner.lastVerifiedPath
    // Model the binding left by an interrupted first launch on a non-startup volume.
    try execute("UPDATE environments SET startup = 0")
    let original = try #require(try registry.record(id: owner.id))
    #expect(try registry.lookup(at: root) == .reconcile(original))
    #expect(throws: RegistryError.self) {
      try registry.withProvisionedEnvironment(at: root) { _ in
        Issue.record("Missing confirmation")
      }
    }

    let contender = EnvironmentRegistry(directory: directory) { throw Contended() }
    var checked = false
    func resolveLiveUse() throws {
      let before = try registry.record(id: original.id)
      #expect(before == original)
      #expect(throws: Contended.self) { try contender.provision(at: root) }
      checked = true
    }

    let result = try registry.withProvisionedEnvironment(
      at: root, confirming: original, resolveLiveUse: resolveLiveUse
    ) { current in
      #expect(checked)
      let after = try registry.record(id: original.id)
      #expect(after == current)
      #expect(throws: Contended.self) { try contender.provision(at: root) }
      return current
    }
    #expect(result == owner)
  }

  @Test(arguments: [false, true])
  func liveUseResolutionRequiresCurrentEvidenceBeforeAndAfter(reconciling: Bool) throws {
    let root = owner.lastVerifiedPath
    if reconciling { try execute("UPDATE environments SET startup = 0") }
    let original = try #require(try registry.record(id: owner.id))
    var calls = 0
    func resolveLiveUse() throws {
      calls += 1
      // A separate connection can write during this potentially slow check.
      try execute("UPDATE environments SET history = 1")
    }

    // The first attempt finds changed evidence after the check. The retry must
    // reject the stale record before touching any resources.
    for _ in 0..<2 {
      #expect(throws: RegistryError.self) {
        if reconciling {
          _ = try registry.reconcile(original, at: root, resolveLiveUse: resolveLiveUse)
        } else {
          try registry.detach(original, resolveLiveUse: resolveLiveUse)
        }
      }
    }
    #expect(calls == 1)
    let stored = try #require(try registry.record(id: owner.id))
    #expect(stored.active)
    #expect(stored.adverseHistory == .deletion)
    #expect(stored.onStartupDataVolume == original.onStartupDataVolume)
  }

  @Test func concurrentPublicationCannotBeMistakenForAnOrphanJournal() throws {
    // The first inspection sees an empty directory. Before the second one a
    // different writer publishes a complete database and opens a journal.
    var published = false
    let state = try RegistryDatabase.initialState(of: file) { path in
      defer { published = true }
      guard published else { return nil }
      return path == file ? 8192 : 512
    }
    #expect(state == .initialized)
  }

  @Test(arguments: ["-wal", "-shm"])
  func danglingSidecarsBlockOpeningTheRegistry(suffix: String) throws {
    let link = file.string + suffix
    let target = sandbox.appending("missing").string
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    let original = try Data(contentsOf: URL(filePath: file.string))

    #expect(throws: RegistryError.self) {
      try RegistryDatabase(directory: directory, access: .readOnly)
    }
    #expect(throws: RegistryError.self) { try registry.provision(at: owner.lastVerifiedPath) }
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == target)
    #expect(!FileManager.default.fileExists(atPath: target))
    #expect(try Data(contentsOf: URL(filePath: file.string)) == original)
  }

  @Test(arguments: [18, 19])
  func incompatibleReadOrWriteFormatBlocksOpeningBeforeAnyQuery(offset: Int) throws {
    let url = URL(filePath: file.string)
    var bytes = try Data(contentsOf: url)
    try #require(Array(bytes[18...19]) == [1, 1])
    bytes[offset] = 2
    try bytes.write(to: url)
    let original = try snapshot()
    for access in [RegistryDatabase.Access.readOnly, .write, .provision] {
      let error = try #require(throws: RegistryError.self) {
        try RegistryDatabase(directory: directory, access: access)
      }
      #expect(error.description.contains("Invalid registry header"))
    }
    #expect(try snapshot() == original)
  }

  @Test func staleWALCannotMaskRecordedDeletionInRollbackMode() throws {
    let wal = try staleWAL()
    try #require(!wal.isEmpty)
    try registry.recordAdverseHistory(.deletion, for: owner.id)
    #expect(try registry.lookup(at: owner.lastVerifiedPath) == .refuse(.adverseHistory(owner.id)))

    try wal.write(to: URL(filePath: file.string + "-wal"))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: file.string + "-wal")
    let before = try snapshot()
    #expect(throws: RegistryError.self) { try registry.lookup(at: owner.lastVerifiedPath) }
    #expect(try snapshot() == before)
    #expect(throws: RegistryError.self) { try registry.record(id: owner.id) }
    #expect(throws: RegistryError.self) { try registry.provision(at: owner.lastVerifiedPath) }
    #expect(throws: RegistryError.self) {
      try registry.recordAdverseHistory(.rollback, for: owner.id)
    }
    #expect(try snapshot() == before)
  }

  @Test(arguments: [false, true])
  func staleWALRestoredWhileWaitingBlocksMutation(byID: Bool) throws {
    let wal = try staleWAL()
    let sidecar = file.string + "-wal"
    let directory = self.directory
    let id = owner.id
    let lock = directory.appending("\(owner.identity.volumeID)-\(owner.identity.fileID).lock")
    let holder = try FileDescriptor.open(lock, .readWrite)
    defer { try? holder.close() }
    try #require(flock(holder.rawValue, LOCK_EX | LOCK_NB) == 0)

    let waiting = EnvironmentRegistry(directory: directory) {
      // The holder records deletion. A restored sidecar would hide that transaction.
      let db = try #require(try RegistryDatabase(directory: directory, access: .write))
      try db.transaction { try db.recordAdverseHistory(.deletion, id: id) }
      try wal.write(to: URL(filePath: sidecar))
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar)
      try #require(flock(holder.rawValue, LOCK_UN) == 0)
    }
    let failure = try #require(throws: RegistryError.self) {
      if byID {
        try waiting.recordAdverseHistory(.rollback, for: id)
      } else {
        try waiting.withProvisionedEnvironment(at: owner.lastVerifiedPath) { _ -> Void in
          Issue.record("Provisioning with stale ownership evidence")
        }
      }
    }
    #expect(failure.description.contains("Unexpected SQLite sidecar"))
    #expect(try Data(contentsOf: URL(filePath: sidecar)) == wal)
    try FileManager.default.removeItem(atPath: sidecar)
    #expect(try registry.record(id: id)?.adverseHistory == .deletion)
  }

  @Test func resolvingLockIdentityDoesNotExcludeReaders() throws {
    struct Contended: Error {}
    let reader = try #require(try RegistryDatabase(directory: directory, access: .readOnly))
    let waiting = EnvironmentRegistry(directory: directory) { throw Contended() }
    try registry.withProvisionedEnvironment(at: owner.lastVerifiedPath) { current in
      try reader.transaction {
        // A still-open reader must not prevent reaching the environment lock.
        let stored = try reader.record(id: current.id)
        #expect(stored == current)
        #expect(throws: Contended.self) {
          try waiting.recordAdverseHistory(.deletion, for: current.id)
        }
      }
    }
  }

  @Test func straySharedMemoryBlocksAccessBeforeSQLiteRuns() throws {
    try Data([1, 2, 3]).write(to: URL(filePath: file.string + "-shm"))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: file.string + "-shm")
    let before = try snapshot()
    #expect(throws: RegistryError.self) { try registry.lookup(at: owner.lastVerifiedPath) }
    #expect(throws: RegistryError.self) { try registry.provision(at: owner.lastVerifiedPath) }
    #expect(try snapshot() == before)
  }

  @Test func writersExcludeReadersBeforeFinalWorkspaceVerification() throws {
    let db = try #require(try RegistryDatabase(directory: directory, access: .write))
    var reader: OpaquePointer?
    try #require(sqlite3_open_v2(file.string, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(reader) }
    let query = "SELECT * FROM environments"
    try db.transaction {
      try db.detach(id: owner.id)
      #expect(sqlite3_exec(reader, query, nil, nil, nil) == SQLITE_BUSY)
    }
    #expect(sqlite3_exec(reader, query, nil, nil, nil) == SQLITE_OK)
  }

  @Test(arguments: [false, true])
  func bindingRechecksConfigurationAfterWaitingForAReader(reconciling: Bool) async throws {
    let path = sandbox.appending("next")
    let files = FileManager.default
    let store = registry
    let original = owner
    if reconciling {
      try files.moveItem(atPath: original.lastVerifiedPath.string, toPath: path.string)
    } else {
      try files.copyItem(atPath: original.lastVerifiedPath.string, toPath: path.string)
    }

    // One reader holds the lock. A second reader sees SQLITE_BUSY as soon as the
    // writer is waiting for exclusive access. This avoids timing the race with sleeps.
    var blocker: OpaquePointer?
    var observer: OpaquePointer?
    defer {
      sqlite3_close(observer)
      sqlite3_close(blocker)
    }
    try #require(sqlite3_open(file.string, &blocker) == SQLITE_OK)
    try #require(sqlite3_open(file.string, &observer) == SQLITE_OK)
    let query = "SELECT * FROM environments"
    try #require(sqlite3_exec(blocker, "BEGIN; " + query, nil, nil, nil) == SQLITE_OK)
    let writer = Task.detached {
      if reconciling { return try store.reconcile(original, at: path, resolveLiveUse: {}) }
      return try store.provision(at: path)
    }

    let deadline = ContinuousClock.now + .seconds(2)
    var result = SQLITE_OK
    repeat {
      await Task.yield()
      result = sqlite3_exec(observer, query, nil, nil, nil)
    } while result == SQLITE_OK && ContinuousClock.now < deadline
    try #require(result == SQLITE_BUSY)
    let config = path.appending("ryoiki.toml")
    try files.removeItem(atPath: config.string)
    if reconciling {
      try files.createSymbolicLink(atPath: config.string, withDestinationPath: file.string)
    }
    try #require(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
    let error = try await #require(throws: RegistryError.self) { try await writer.value }
    #expect(error.description.contains(config.string))
    #expect(try store.record(id: original.id) == original)
    #expect(try store.lookup(at: path) == (reconciling ? .reconcile(original) : .startFresh))
  }

  @Test func futureSchemaIsNeitherMigratedNorOverwritten() throws {
    try execute("PRAGMA user_version = 2")
    let original = try snapshot()
    #expect(throws: RegistryError.self) { try registry.lookup(at: owner.lastVerifiedPath) }
    #expect(throws: RegistryError.self) { try registry.provision(at: owner.lastVerifiedPath) }
    #expect(try snapshot() == original)
  }

  @Test(arguments: [false, true])
  func unexpectedWALHeaderBlocksAccessWithOrWithoutSidecars(persistWAL: Bool) throws {
    try execute("PRAGMA journal_mode = WAL; PRAGMA user_version = 1", persistWAL: persistWAL)
    let original = try snapshot()
    try #require((original["registry.sqlite3-wal"] != nil) == persistWAL)
    #expect(throws: RegistryError.self) { try registry.record(id: owner.id) }
    #expect(throws: RegistryError.self) { try registry.provision(at: owner.lastVerifiedPath) }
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
