// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import System

public struct WorkspaceIdentity: Equatable, Sendable {
  public let volumeID: UUID
  public let fileID: UInt64
}

public struct EnvironmentRecord: Equatable, Sendable {
  public let id: UUID
  public let identity: WorkspaceIdentity
  public let lastVerifiedPath: FilePath
  public let onStartupDataVolume: Bool
  public let active: Bool
  public let adverseHistory: AdverseHistory

  public struct AdverseHistory: OptionSet, Sendable {
    public let rawValue: Int32
    public init(rawValue: Int32) { self.rawValue = rawValue }

    public static let deletion = Self(rawValue: 1)
    public static let rollback = Self(rawValue: 2)
    public static let idReuse = Self(rawValue: 4)
  }
}

struct WorkspaceObservation: Equatable {
  let identity: WorkspaceIdentity
  let path: FilePath
  let onStartupDataVolume: Bool
  let reliable: Bool

  func binding(id: UUID) -> EnvironmentRecord {
    EnvironmentRecord(
      id: id, identity: identity, lastVerifiedPath: path,
      onStartupDataVolume: onStartupDataVolume, active: true, adverseHistory: [])
  }
}

public enum RegistryDecision: Equatable, Sendable {
  case startFresh
  case reuse(EnvironmentRecord)
  case reconcile(EnvironmentRecord)
  case refuse(RegistryRefusal)

  /// Returns an owner only when it is safe to select one without confirmation.
  public func automaticOwner(at path: FilePath) throws -> EnvironmentRecord? {
    switch self {
    case .startFresh: return nil
    case .reuse(let owner): return owner
    case .reconcile(let owner):
      throw RegistryError(
        "Environment \(owner.id) requires reconciliation. Last verified at "
          + "\(owner.lastVerifiedPath), now at \(path).")
    case .refuse(let reason):
      throw RegistryError("Cannot attach an environment at \(path). \(reason)")
    }
  }
}

public enum RegistryRefusal: Error, Equatable, Sendable, CustomStringConvertible {
  case unreliableIdentity
  case conflictingOwners
  case claimedPath(UUID)
  case adverseHistory(UUID)
  case unverifiedFormerLocation(UUID)

  public var description: String {
    switch self {
    case .unreliableIdentity:
      "Cannot verify a unique, persistent directory identity on local APFS."
    case .conflictingOwners:
      "Conflicting environment records."
    case .claimedPath(let id):
      "Environment \(id) still owns this path. Resolve live use and detach it first."
    case .adverseHistory(let id):
      "Environment \(id) has recorded evidence of deletion, rollback or ID reuse."
    case .unverifiedFormerLocation(let id):
      "Cannot rule out a conflicting directory at the former location of environment \(id)."
    }
  }
}

struct RegistryError: Error, CustomStringConvertible {
  let description: String

  init(_ message: String) {
    description = escapedDiagnostic(message)
  }
}

enum RegistryPolicy {
  /// Includes detached matches by identity. Only active records can reserve a path.
  static func decide(
    records: [EnvironmentRecord], observation: WorkspaceObservation,
    alternatePaths: Set<FilePath>, formerLocationClear: (EnvironmentRecord) throws -> Bool
  ) rethrows -> RegistryDecision {
    guard observation.reliable else { return .refuse(.unreliableIdentity) }

    let matches = records.filter { $0.identity == observation.identity }
    let claims = records.filter {
      $0.active && matchesPath($0, of: observation, alternatePaths: alternatePaths)
    }
    guard matches.count <= 1, claims.count <= 1 else { return .refuse(.conflictingOwners) }

    if let claim = claims.first, claim.identity != observation.identity {
      guard matches.isEmpty else { return .refuse(.conflictingOwners) }
      return .refuse(.claimedPath(claim.id))
    }
    guard let owner = matches.first else { return .startFresh }
    guard owner.adverseHistory.isEmpty else { return .refuse(.adverseHistory(owner.id)) }

    if owner.lastVerifiedPath != observation.path {
      return try formerLocationClear(owner)
        ? .reconcile(owner) : .refuse(.unverifiedFormerLocation(owner.id))
    }

    guard owner.active, owner.onStartupDataVolume, observation.onStartupDataVolume else {
      return .reconcile(owner)
    }
    return .reuse(owner)
  }

  /// Detached occupants no longer reserve either path. Active owners must agree
  /// with both the occupant and its location, even after a directory swap.
  static func allowsFormerLocationOccupant(
    _ occupant: WorkspaceObservation, replacing owner: EnvironmentRecord,
    records: [EnvironmentRecord], alternatePaths: Set<FilePath>
  ) -> Bool {
    guard occupant.reliable, occupant.identity != owner.identity else { return false }

    for record in records where record.id != owner.id && record.active {
      let claimsPath = matchesPath(record, of: occupant, alternatePaths: alternatePaths)
      if record.identity == occupant.identity {
        guard claimsPath, record.adverseHistory.isEmpty else { return false }
      } else if claimsPath {
        return false
      }
    }
    return true
  }

  private static func matchesPath(
    _ record: EnvironmentRecord, of observation: WorkspaceObservation,
    alternatePaths: Set<FilePath>
  ) -> Bool {
    record.lastVerifiedPath == observation.path || alternatePaths.contains(record.lastVerifiedPath)
  }
}
