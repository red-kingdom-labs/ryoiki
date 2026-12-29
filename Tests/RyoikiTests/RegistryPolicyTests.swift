// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import System
import Testing

@testable import RyoikiCore

struct RegistryPolicyTests {
  @Test(arguments: [false, true])
  func refusalReasonsPrioritizeReliableEvidenceThenConflicts(alternate: Bool) {
    let volume = UUID()
    let owner = EnvironmentRecord(
      id: UUID(), identity: WorkspaceIdentity(volumeID: volume, fileID: 1),
      lastVerifiedPath: "/old", onStartupDataVolume: true, active: true, adverseHistory: .deletion)
    let claim = WorkspaceObservation(
      identity: WorkspaceIdentity(volumeID: volume, fileID: 2),
      path: alternate ? "/NEW" : "/new", onStartupDataVolume: true, reliable: true
    ).binding(id: UUID())

    func decide(_ records: [EnvironmentRecord], reliable: Bool = true) -> RegistryDecision {
      let observation = WorkspaceObservation(
        identity: owner.identity, path: "/new", onStartupDataVolume: true, reliable: reliable)
      return RegistryPolicy.decide(
        records: records, observation: observation,
        alternatePaths: alternate ? [claim.lastVerifiedPath] : []
      ) { _ in
        Issue.record("A conclusive refusal must skip the former location check.")
        return true
      }
    }

    #expect(decide([owner, claim], reliable: false) == .refuse(.unreliableIdentity))
    #expect(decide([owner, claim]) == .refuse(.conflictingOwners))
    #expect(decide([claim]) == .refuse(.claimedPath(claim.id)))
    #expect(decide([owner]) == .refuse(.adverseHistory(owner.id)))
  }

  @Test func formerLocationOccupantMustBeReliableDistinctAndNonConflicting() {
    let volume = UUID()
    let owner = WorkspaceObservation(
      identity: WorkspaceIdentity(volumeID: volume, fileID: 1),
      path: "/old", onStartupDataVolume: true, reliable: true
    ).binding(id: UUID())
    let occupant = WorkspaceObservation(
      identity: WorkspaceIdentity(volumeID: volume, fileID: 2),
      path: "/old", onStartupDataVolume: true, reliable: true)

    func allows(
      _ observation: WorkspaceObservation = occupant, records: [EnvironmentRecord] = [],
      alternatePaths: Set<FilePath> = []
    ) -> Bool {
      RegistryPolicy.allowsFormerLocationOccupant(
        observation, replacing: owner, records: records, alternatePaths: alternatePaths)
    }

    #expect(allows(records: [owner]))
    #expect(
      !allows(
        WorkspaceObservation(
          identity: occupant.identity, path: "/old", onStartupDataVolume: true, reliable: false)))
    #expect(
      !allows(
        WorkspaceObservation(
          identity: owner.identity, path: "/old", onStartupDataVolume: true, reliable: true)))

    let matching = occupant.binding(id: UUID())
    #expect(allows(records: [owner, matching]))

    let moved = EnvironmentRecord(
      id: matching.id, identity: occupant.identity, lastVerifiedPath: "/elsewhere",
      onStartupDataVolume: true, active: true, adverseHistory: [])
    #expect(!allows(records: [owner, moved]))

    let detachedMoved = EnvironmentRecord(
      id: matching.id, identity: occupant.identity, lastVerifiedPath: "/elsewhere",
      onStartupDataVolume: true, active: false, adverseHistory: .deletion)
    #expect(allows(records: [owner, detachedMoved]))

    let adverse = EnvironmentRecord(
      id: matching.id, identity: occupant.identity, lastVerifiedPath: "/old",
      onStartupDataVolume: true, active: true, adverseHistory: .deletion)
    #expect(!allows(records: [owner, adverse]))

    let competingClaim = WorkspaceObservation(
      identity: WorkspaceIdentity(volumeID: volume, fileID: 3),
      path: "/OLD", onStartupDataVolume: true, reliable: true
    ).binding(id: UUID())
    #expect(!allows(records: [owner, competingClaim], alternatePaths: ["/OLD"]))
  }

  @Test func swiftDecisionsMatchTheVerifiedModel() throws {
    let source = URL(filePath: #filePath)
    let fixtures = source.deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appending(path: "verification/decisions.json")
    let cases = try JSONDecoder().decode([Scenario].self, from: Data(contentsOf: fixtures))
    try #require(!cases.isEmpty)

    for scenario in cases {
      let records = scenario.records.map(\.record)
      let observation = scenario.observation
      let decision = RegistryPolicy.decide(
        records: records,
        observation: WorkspaceObservation(
          identity: observation.identity, path: observation.physicalPath,
          onStartupDataVolume: observation.startup, reliable: observation.reliable),
        alternatePaths: Set(observation.alternatePaths.map { FilePath("/root-\($0)") })
      ) { owner in
        #expect(observation.reliable)
        #expect(owner.adverseHistory.isEmpty)
        #expect(owner.lastVerifiedPath != observation.physicalPath)
        #expect(
          !records.contains {
            $0.active && $0.identity != owner.identity
              && $0.lastVerifiedPath == observation.physicalPath
          })
        return observation.formerClear
      }
      let outcome: String
      switch decision {
      case .startFresh: outcome = "startFresh"
      case .refuse: outcome = "refuse"
      case .reuse(let owner), .reconcile(let owner):
        #expect(owner == records.first { $0.identity == observation.identity })
        outcome = decision == .reuse(owner) ? "reuse" : "reconcile"
      }
      #expect(outcome == scenario.decision, "\(scenario)")
    }
  }

  @Test(arguments: [
    VOL_CAP_FMT_64BIT_OBJECT_IDS, VOL_CAP_FMT_PERSISTENTOBJECTIDS, VOL_CAP_FMT_PATH_FROM_ID,
  ])
  func missingOrUnknownCapabilityBlocksIdentity(bit: Int32) {
    var volume = VolumeAttributes()
    volume.capabilities.valid.0 = .max
    volume.capabilities.capabilities.0 = .max
    #expect(volume.supportsPersistentIDs)

    volume.capabilities.valid.0 &= ~UInt32(bit)
    #expect(!volume.supportsPersistentIDs)
    volume.capabilities.valid.0 = .max
    volume.capabilities.capabilities.0 &= ~UInt32(bit)
    #expect(!volume.supportsPersistentIDs)
  }
}

private struct Scenario: Decodable {
  let decision: String
  let observation: Observation
  let records: [Record]

  struct Observation: Decodable {
    let pair: [UInt64]
    let path: Int
    let startup: Bool
    let formerClear: Bool
    let alternatePaths: [Int]
    let reliable: Bool
    var identity: WorkspaceIdentity { Scenario.identity(pair) }
    var physicalPath: FilePath { FilePath("/root-\(path)") }
  }

  struct Record: Decodable {
    let id: UInt8
    let pair: [UInt64]
    let path: Int
    let startup: Bool
    let active: Bool
    let adverse: Bool

    var record: EnvironmentRecord {
      EnvironmentRecord(
        id: Scenario.uuid(id), identity: Scenario.identity(pair),
        lastVerifiedPath: FilePath("/root-\(path)"), onStartupDataVolume: startup,
        active: active, adverseHistory: adverse ? .deletion : [])
    }
  }

  private static func identity(_ pair: [UInt64]) -> WorkspaceIdentity {
    WorkspaceIdentity(volumeID: uuid(UInt8(pair[0])), fileID: pair[1])
  }

  private static func uuid(_ value: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
  }
}
