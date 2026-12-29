// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import System

/// Private local ownership records. Only provisioning may create the registry or a new owner.
public struct EnvironmentRegistry: Sendable {
  private let directory: FilePath

  public init() {
    directory = FilePath(URL.applicationSupportDirectory.path).appending("Ryoiki")
  }

  init(directory: FilePath) {
    self.directory = directory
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

  /// Called by explicit provisioning after configuration validation.
  public func provision(at root: FilePath) throws -> EnvironmentRecord {
    try bind(at: root, confirming: nil)
  }

  /// Confirm the exact record and destination shown to the user after resolving live use.
  public func reconcile(_ owner: EnvironmentRecord, at root: FilePath) throws -> EnvironmentRecord {
    try bind(at: root, confirming: owner)
  }

  private func bind(at root: FilePath, confirming owner: EnvironmentRecord?) throws
    -> EnvironmentRecord
  {
    let workspace = try OpenWorkspace(root)
    let observation = workspace.observation
    guard observation.reliable else { throw RegistryRefusal.unreliableIdentity }
    try workspace.verifyConfiguration()

    let access: RegistryDatabase.Access = owner == nil ? .provision : .write
    guard let db = try RegistryDatabase(directory: directory, access: access) else {
      throw RegistryError("The environment registry is missing.")
    }

    return try db.transaction {
      let decision = try decide(workspace, in: db)
      let record: EnvironmentRecord
      if let owner {
        guard decision == .reconcile(owner), root == workspace.resolvedPath else {
          throw RegistryError(
            "Cannot confirm environment \(owner.id) at \(root). Check status again.")
        }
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
  }

  /// The caller must first resolve any live use. Detachment preserves the last known evidence.
  public func detach(_ owner: EnvironmentRecord) throws {
    try update(owner.id) { db, current in
      guard current == owner, current.active else {
        throw RegistryError("Environment \(owner.id) is no longer bound as expected.")
      }
      try db.detach(id: owner.id)
    }
  }

  /// Losing sight of a directory is insufficient evidence of deletion.
  public func recordAdverseHistory(_ history: EnvironmentRecord.AdverseHistory, for id: UUID) throws
  {
    try update(id) { db, _ in try db.recordAdverseHistory(history, id: id) }
  }

  private func update(
    _ id: UUID, body: (RegistryDatabase, EnvironmentRecord) throws -> Void
  ) throws {
    guard let db = try RegistryDatabase(directory: directory, access: .write) else {
      throw RegistryError("The environment registry is missing.")
    }
    try db.transaction {
      guard let record = try db.record(id: id) else {
        throw RegistryError("Unknown environment \(id).")
      }
      try body(db, record)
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
