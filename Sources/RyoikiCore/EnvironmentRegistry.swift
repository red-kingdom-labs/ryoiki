// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import System

/// Private local ownership records. Only provisioning may create the registry or a new owner.
public struct EnvironmentRegistry: Sendable {
  private let directory: FilePath
  private let onLockContention: @Sendable () throws -> Void

  public init() {
    self.init(directory: FilePath(URL.applicationSupportDirectory.path).appending("Ryoiki"))
  }

  init(directory: FilePath, onLockContention: @escaping @Sendable () throws -> Void = {}) {
    self.directory = directory
    self.onLockContention = onLockContention
  }

  public func record(id: UUID) throws -> EnvironmentRecord? {
    guard let db = try RegistryDatabase(directory: directory, access: .readOnly) else { return nil }
    return try db.transaction { try db.record(id: id) }
  }

  public func lookup(at root: FilePath) throws -> RegistryDecision {
    guard let db = try RegistryDatabase(directory: directory, access: .readOnly) else {
      return .startFresh
    }
    let workspace = try OpenWorkspace(root)
    return try db.transaction {
      let decision = try decide(workspace, in: db)
      try workspace.verify()
      return decision
    }
  }

  /// An uncertain lookup must stop discovery before it reaches any configured ancestor.
  public func isRegistered(_ path: FilePath) throws -> Bool {
    switch try lookup(at: path) {
    case .startFresh: return false
    case .reuse, .reconcile: return true
    case .refuse(let reason): throw RegistryError("Cannot verify \(path). \(reason)")
    }
  }

  /// Register the workspace after configuration validation. The returned record is a snapshot.
  public func provision(at root: FilePath) throws -> EnvironmentRecord {
    try withBinding(
      at: root, confirming: nil, resolveLiveUse: {}, operation: { _, record in record })
  }

  /// Inspect and provision runtime resources inside the operation, after any earlier caller
  /// has finished. The binding is committed even if the operation throws. A retry must check
  /// what already exists. Do not recursively mutate the same environment from the operation.
  public func withProvisionedEnvironment<Result>(
    at root: FilePath, _ operation: (EnvironmentRecord) throws -> Result
  ) throws -> Result {
    try withBinding(
      at: root, confirming: nil, resolveLiveUse: {},
      operation: { workspace, record in try workspace.withVerifiedRoot { try operation(record) } })
  }

  /// Confirm the exact owner and destination, then provision without releasing the lock.
  /// Non-startup volumes require explicit confirmation on every reuse, including retries.
  public func withProvisionedEnvironment<Result>(
    at root: FilePath, confirming owner: EnvironmentRecord,
    resolveLiveUse: () throws -> Void, _ operation: (EnvironmentRecord) throws -> Result
  ) throws -> Result {
    try withBinding(at: root, confirming: owner, resolveLiveUse: resolveLiveUse) {
      workspace, record in
      try workspace.withVerifiedRoot { try operation(record) }
    }
  }

  /// Resolve live use under the lock. Throw to keep the confirmed binding unchanged.
  public func reconcile(
    _ owner: EnvironmentRecord, at root: FilePath, resolveLiveUse: () throws -> Void
  ) throws -> EnvironmentRecord {
    try withBinding(at: root, confirming: owner, resolveLiveUse: resolveLiveUse) { _, record in
      record
    }
  }

  private func withBinding<Result>(
    at root: FilePath, confirming owner: EnvironmentRecord?, resolveLiveUse: () throws -> Void,
    operation: (OpenWorkspace, EnvironmentRecord) throws -> Result
  ) throws -> Result {
    let workspace = try OpenWorkspace(root)
    let observation = workspace.observation
    guard observation.reliable else { throw RegistryRefusal.unreliableIdentity }
    try workspace.verifyConfiguration()

    func cannotConfirm(_ owner: EnvironmentRecord) -> RegistryError {
      RegistryError("Cannot confirm environment \(owner.id) at \(root). Check status again.")
    }

    if let owner {
      guard owner.identity == observation.identity, root == workspace.resolvedPath else {
        throw cannotConfirm(owner)
      }
    }

    let access: RegistryDatabase.Access = owner == nil ? .provision : .write
    guard let db = try RegistryDatabase(directory: directory, access: access) else {
      throw RegistryError("The environment registry is missing.")
    }

    func bind() throws -> EnvironmentRecord {
      let decision = try decide(workspace, in: db)
      let record: EnvironmentRecord
      if let owner {
        guard decision == .reconcile(owner) else { throw cannotConfirm(owner) }
        record = observation.binding(id: owner.id)
        try db.reconcile(record)
      } else if let existing = try decision.automaticOwner(at: observation.path) {
        record = existing
      } else {
        record = observation.binding(id: UUID())
        try db.insert(record)
      }

      try workspace.verifyConfiguration()
      try workspace.verify()
      return record
    }

    return try db.withEnvironmentLock(for: observation.identity, onContention: onLockContention) {
      if let owner {
        // Check before touching live resources, then repeat the decision in the write
        // transaction since both the filesystem and competing claims can change.
        try db.transaction {
          guard try decide(workspace, in: db) == .reconcile(owner) else {
            throw cannotConfirm(owner)
          }
          try workspace.verifyConfiguration()
          try workspace.verify()
        }
        try resolveLiveUse()
      }
      let record = try db.transaction(bind)
      return try operation(workspace, record)
    }
  }

  /// Resolve live use under the lock. Throw to preserve the active path claim.
  public func detach(_ owner: EnvironmentRecord, resolveLiveUse: () throws -> Void) throws {
    guard let db = try RegistryDatabase(directory: directory, access: .write) else {
      throw RegistryError("The environment registry is missing.")
    }

    func verifyOwner() throws {
      guard owner.active, try db.record(id: owner.id) == owner else {
        throw RegistryError("Environment \(owner.id) is no longer bound as expected.")
      }
    }

    try db.withEnvironmentLock(for: owner.identity, onContention: onLockContention) {
      try db.transaction(verifyOwner)
      try resolveLiveUse()
      try db.transaction {
        try verifyOwner()
        try db.detach(id: owner.id)
      }
    }
  }

  /// Losing sight of a directory is insufficient evidence of deletion.
  public func recordAdverseHistory(_ history: EnvironmentRecord.AdverseHistory, for id: UUID) throws
  {
    guard let db = try RegistryDatabase(directory: directory, access: .write) else {
      throw RegistryError("The environment registry is missing.")
    }

    // Resolve the immutable lock key, then release SQLite before waiting. Only the
    // record fetched under the lock can authorize the change.
    guard let identity = try db.transaction({ try db.record(id: id)?.identity }) else {
      throw RegistryError("Unknown environment \(id).")
    }
    try db.withEnvironmentLock(for: identity, onContention: onLockContention) {
      try db.transaction {
        guard try db.record(id: id)?.identity == identity else {
          throw RegistryError("Environment \(id) is no longer bound as expected.")
        }
        try db.recordAdverseHistory(history, id: id)
      }
    }
  }

  private func decide(_ workspace: OpenWorkspace, in db: RegistryDatabase) throws
    -> RegistryDecision
  {
    let observation = workspace.observation
    let records = try db.candidates(observation)
    let aliases = try alternatePaths(in: records, for: workspace)
    return try RegistryPolicy.decide(
      records: records, observation: observation, alternatePaths: aliases
    ) { owner in
      try formerLocationClear(for: owner, workspace: workspace, in: db)
    }
  }

  private func alternatePaths(
    in records: [EnvironmentRecord], for workspace: OpenWorkspace
  ) throws -> Set<FilePath> {
    let observation = workspace.observation
    guard observation.reliable else { return [] }
    var aliases: Set<FilePath> = []
    for record in records where record.active && record.identity != observation.identity {
      let path = record.lastVerifiedPath
      if path != observation.path, try workspace.isAlternateSpelling(path) { aliases.insert(path) }
    }
    return aliases
  }

  private func formerLocationClear(
    for owner: EnvironmentRecord, workspace: OpenWorkspace, in db: RegistryDatabase
  ) throws -> Bool {
    // The matching pair at the destination establishes that its volume is mounted.
    // Never record deletion from this check.
    switch try workspace.occupant(at: owner.lastVerifiedPath) {
    case .absent, .regularFile, .sameDirectory:
      return true
    case .unverifiable:
      return false
    case .directory(let occupant):
      let current = occupant.observation
      guard current.reliable, current.identity != owner.identity else { return false }

      let records = try db.candidates(current).filter { $0.id != owner.id && $0.active }
      let aliases = try alternatePaths(in: records, for: occupant)
      let clear = RegistryPolicy.allowsFormerLocationOccupant(
        current, replacing: owner, records: records, alternatePaths: aliases)
      try occupant.verify()
      return clear
    }
  }
}
