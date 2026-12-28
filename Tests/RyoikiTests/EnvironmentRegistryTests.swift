// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import System
import Testing

@testable import RyoikiCore

final class EnvironmentRegistryTests {
  private let sandbox: FilePath
  private let root: FilePath
  private let directory: FilePath
  private let registry: EnvironmentRegistry
  private var file: FilePath { directory.appending("registry.sqlite3") }
  private var moved: FilePath { sandbox.appending("moved") }
  private let files = FileManager.default

  init() throws {
    sandbox = try makeTemporaryDirectory()
    root = sandbox.appending("領域 project")
    directory = sandbox.appending("registry")
    registry = EnvironmentRegistry(directory: directory)
    try configure(root)
  }

  deinit {
    try? files.removeItem(atPath: sandbox.string)
  }

  private func configure(_ path: FilePath) throws {
    try files.createDirectory(atPath: path.string, withIntermediateDirectories: true)
    try "# project".write(
      toFile: path.appending("ryoiki.toml").string, atomically: false, encoding: .utf8)
  }

  private func databaseBytes() throws -> Data {
    try Data(contentsOf: URL(filePath: file.string))
  }

  @Test func onlyProvisioningCreatesPrivateStateAndReopeningPreservesIt() throws {
    #expect(try registry.lookup(at: root) == .startFresh)
    #expect(try registry.record(id: UUID()) == nil)
    #expect(!files.fileExists(atPath: directory.string))

    let owner = try registry.provision(at: root)
    #expect(owner.lastVerifiedPath == root)
    #expect(owner.active)
    #expect(owner.onStartupDataVolume)
    #expect(
      try files.attributesOfItem(atPath: directory.string)[.posixPermissions] as? Int == 0o700)
    #expect(try files.attributesOfItem(atPath: file.string)[.posixPermissions] as? Int == 0o600)

    let original = try databaseBytes()
    let reopened = EnvironmentRegistry(directory: directory)
    #expect(try reopened.record(id: owner.id) == owner)
    #expect(try reopened.lookup(at: root) == .reuse(owner))
    #expect(try reopened.provision(at: root) == owner)
    #expect(try databaseBytes() == original)
    #expect(try files.contentsOfDirectory(atPath: directory.string) == ["registry.sqlite3"])
    #expect(try files.subpathsOfDirectory(atPath: root.string) == ["ryoiki.toml"])
  }

  @Test func symlinkAndInPlaceEditsKeepTheOwnerButCopiesStartFresh() throws {
    let alias = sandbox.appending("alias")
    try files.createSymbolicLink(atPath: alias.string, withDestinationPath: root.string)
    let owner = try registry.provision(at: alias)
    try files.removeItem(atPath: root.appending("ryoiki.toml").string)
    try "changed".write(
      toFile: root.appending("ryoiki.toml").string, atomically: false, encoding: .utf8)

    #expect(owner.lastVerifiedPath == root)
    #expect(try registry.lookup(at: alias) == .reuse(owner))
    #expect(try registry.provision(at: root) == owner)
    try files.copyItem(atPath: root.string, toPath: moved.string)
    #expect(try registry.lookup(at: moved) == .startFresh)
    #expect(try registry.provision(at: moved).id != owner.id)
  }

  @Test func moveRequiresExplicitReconciliationAndStaleConfirmationFails() throws {
    let owner = try registry.provision(at: root)
    let original = try databaseBytes()
    try files.moveItem(atPath: root.string, toPath: moved.string)
    #expect(try registry.lookup(at: moved) == .reconcile(owner))
    #expect(throws: RegistryError.self) { try registry.provision(at: moved) }
    #expect(try databaseBytes() == original)

    let confirmed = try registry.reconcile(owner, at: moved)
    #expect(confirmed.id == owner.id)
    #expect(confirmed.lastVerifiedPath == moved)
    #expect(try registry.lookup(at: moved) == .reuse(confirmed))
    #expect(throws: RegistryError.self) { try registry.detach(owner) }
    #expect(throws: RegistryError.self) { try registry.reconcile(owner, at: moved) }
    #expect(try registry.record(id: owner.id) == confirmed)
  }

  @Test func replacementWaitsForDetachAndNeverInheritsData() throws {
    let owner = try registry.provision(at: root)
    try files.moveItem(atPath: root.string, toPath: moved.string)
    try configure(root)

    let original = try databaseBytes()
    #expect(try registry.lookup(at: root) == .refuse(.claimedPath(owner.id)))
    #expect(throws: RegistryError.self) { try registry.provision(at: root) }
    #expect(throws: RegistryError.self) { try registry.reconcile(owner, at: root) }
    #expect(try registry.lookup(at: moved) == .reconcile(owner))
    #expect(try databaseBytes() == original)

    try registry.detach(owner)
    let detached = try #require(try registry.record(id: owner.id))
    #expect(!detached.active)
    #expect(detached.lastVerifiedPath == root)
    #expect(try registry.lookup(at: root) == .startFresh)
    let replacement = try registry.provision(at: root)
    #expect(replacement.id != owner.id)
    #expect(try registry.lookup(at: moved) == .reconcile(detached))
    #expect(try registry.reconcile(detached, at: moved).id == owner.id)
    #expect(try registry.lookup(at: root) == .reuse(replacement))
  }

  @Test func swapBlocksBothPaths() throws {
    try configure(moved)
    let first = try registry.provision(at: root)
    _ = try registry.provision(at: moved)
    let original = try databaseBytes()
    try #require(renamex_np(root.string, moved.string, UInt32(RENAME_SWAP)) == 0)
    #expect(try registry.lookup(at: root) == .refuse(.conflictingOwners))
    #expect(try registry.lookup(at: moved) == .refuse(.conflictingOwners))
    #expect(throws: RegistryError.self) { try registry.reconcile(first, at: moved) }
    #expect(throws: RegistryError.self) { try registry.provision(at: root) }
    #expect(try databaseBytes() == original)
  }

  @Test(arguments: ["moved", "dangling"])
  func uncertainFormerLocationPreventsReconciliation(target: String) throws {
    let owner = try registry.provision(at: root)
    let original = try databaseBytes()
    try files.moveItem(atPath: root.string, toPath: moved.string)
    try files.createSymbolicLink(atPath: root.string, withDestinationPath: target)
    #expect(try registry.lookup(at: moved) == .refuse(.unverifiedFormerLocation(owner.id)))
    #expect(throws: RegistryError.self) { try registry.reconcile(owner, at: moved) }
    #expect(try databaseBytes() == original)
  }

  @Test func observedDeletionBlocksAnIdenticalPairEvenWhenDetachedOrMoved() throws {
    let owner = try registry.provision(at: root)
    try registry.recordAdverseHistory(.deletion, for: owner.id)
    #expect(try registry.lookup(at: root) == .refuse(.adverseHistory(owner.id)))
    let flagged = try #require(try registry.record(id: owner.id))
    try registry.detach(flagged)
    try registry.recordAdverseHistory([.rollback, .idReuse], for: owner.id)

    try files.moveItem(atPath: root.string, toPath: moved.string)
    let detached = try #require(try registry.record(id: owner.id))
    #expect(detached.adverseHistory == [.deletion, .rollback, .idReuse])
    let original = try databaseBytes()
    #expect(try registry.lookup(at: moved) == .refuse(.adverseHistory(owner.id)))
    #expect(throws: RegistryError.self) { try registry.reconcile(detached, at: moved) }
    #expect(throws: RegistryError.self) { try registry.provision(at: moved) }
    #expect(try databaseBytes() == original)
  }

  @Test func changedDirectoryAbortsTransactionAndRollsBackPendingWrites() throws {
    let owner = try registry.provision(at: root)
    let pinned = try OpenWorkspace(root)
    let db = try #require(try RegistryDatabase(directory: directory, access: .write))
    #expect(throws: RegistryError.self) {
      try db.transaction {
        try db.detach(id: owner.id)
        try self.files.moveItem(atPath: self.root.string, toPath: self.moved.string)
        try self.configure(self.root)
        try pinned.verify()
      }
    }
    #expect(try registry.record(id: owner.id) == owner)
    #expect(try registry.lookup(at: root) == .refuse(.claimedPath(owner.id)))
  }

  @Test func shortWriteSequencesPreserveIdentityAndHistoryAcrossReopens() throws {
    enum Operation: CaseIterable { case provision, detach, reconcile, recordDeletion }

    // Exercise every three-step sequence, including retries and attempts to clear history.
    let operations = Operation.allCases
    let sequences = operations.flatMap { first in
      operations.flatMap { second in operations.map { [first, second, $0] } }
    }

    for (index, sequence) in sequences.enumerated() {
      let path = sandbox.appending("trace-\(index)")
      try configure(path)
      let initial = try registry.provision(at: path)
      var active = true
      var deleted = false
      for operation in sequence {
        let current = try #require(try registry.record(id: initial.id))
        switch operation {
        case .provision:
          if active && !deleted {
            #expect(try registry.provision(at: path) == initial)
          } else {
            #expect(throws: RegistryError.self) { try registry.provision(at: path) }
          }
        case .detach:
          if active {
            try registry.detach(current)
            active = false
          } else {
            #expect(throws: RegistryError.self) { try registry.detach(current) }
          }
        case .reconcile:
          if !active && !deleted {
            #expect(try registry.reconcile(current, at: path) == initial)
            active = true
          } else {
            #expect(throws: RegistryError.self) { try registry.reconcile(current, at: path) }
          }
        case .recordDeletion:
          try registry.recordAdverseHistory(.deletion, for: initial.id)
          deleted = true
        }

        let stored = try #require(try registry.record(id: initial.id))
        #expect(stored.identity == initial.identity)
        #expect(stored.lastVerifiedPath == path)
        #expect(stored.active == active)
        #expect(stored.adverseHistory.contains(.deletion) == deleted)
        let expected: RegistryDecision =
          deleted
          ? .refuse(.adverseHistory(initial.id)) : active ? .reuse(initial) : .reconcile(stored)
        #expect(try registry.lookup(at: path) == expected, "Sequence \(sequence)")
      }
    }
  }
}
