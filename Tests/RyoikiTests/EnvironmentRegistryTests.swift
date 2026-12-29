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

  private func checkRegistryFiles(for owner: EnvironmentRecord) throws {
    let lock = "\(owner.identity.volumeID)-\(owner.identity.fileID).lock"
    #expect(
      try Set(files.contentsOfDirectory(atPath: directory.string)) == ["registry.sqlite3", lock])
    let attributes = try files.attributesOfItem(atPath: directory.appending(lock).string)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    #expect(attributes[.type] as? FileAttributeType == .typeRegular)
  }

  @Test(arguments: [false, true])
  func replacementCannotBypassClaimByChangingCase(ofParent: Bool) throws {
    let original = ofParent ? root.appending("child") : root
    try configure(original)
    let owner = try registry.provision(at: original)
    let alternate = sandbox.appending("領域 PROJECT")
    let replacement = ofParent ? alternate.appending("child") : alternate
    let insensitive = files.fileExists(atPath: alternate.string)

    try files.moveItem(atPath: root.string, toPath: moved.string)
    try configure(replacement)
    if insensitive {
      #expect(try registry.lookup(at: replacement) == .refuse(.claimedPath(owner.id)))
      #expect(throws: RegistryError.self) { try registry.provision(at: replacement) }
      try files.removeItem(atPath: replacement.appending("ryoiki.toml").string)
      #expect(throws: RegistryError.self) {
        try WorkspaceDiscovery.findRoot(from: replacement, isRegistered: registry.isRegistered)
      }
      try configure(replacement)
      try registry.detach(owner, resolveLiveUse: {})
    }
    #expect(try registry.lookup(at: replacement) == .startFresh)
    #expect(try registry.provision(at: replacement).id != owner.id)
  }

  @Test(arguments: [false, true])
  func caseOnlyRenameCanBeConfirmed(ofParent: Bool) throws {
    let original = ofParent ? root.appending("child") : root
    try configure(original)
    let owner = try registry.provision(at: original)
    let alternate = sandbox.appending("領域 PROJECT")
    let renamed = ofParent ? alternate.appending("child") : alternate
    try #require(rename(root.string, alternate.string) == 0)

    #expect(try registry.lookup(at: renamed) == .reconcile(owner))
    #expect(throws: RegistryError.self) { try registry.provision(at: renamed) }
    try registry.detach(owner, resolveLiveUse: {})
    let detached = try #require(try registry.record(id: owner.id))
    #expect(try registry.lookup(at: renamed) == .reconcile(detached))
    let confirmed = try registry.reconcile(detached, at: renamed, resolveLiveUse: {})
    #expect(confirmed.id == owner.id)
    #expect(confirmed.lastVerifiedPath == renamed)
    #expect(try registry.lookup(at: renamed) == .reuse(confirmed))
  }

  @Test func startupVolumeSpellingSharesTheSameClaim() throws {
    let alternate = FilePath("/System/Volumes/Data" + root.string)
    try #require(files.fileExists(atPath: alternate.string))
    let owner = try registry.provision(at: root)
    #expect(try registry.lookup(at: alternate) == .reuse(owner))

    try files.moveItem(atPath: root.string, toPath: moved.string)
    try configure(root)
    #expect(try registry.lookup(at: alternate) == .refuse(.claimedPath(owner.id)))
    #expect(throws: RegistryError.self) { try registry.provision(at: alternate) }
    try registry.detach(owner, resolveLiveUse: {})
    let replacement = try registry.provision(at: alternate)
    #expect(replacement.lastVerifiedPath == root)
    #expect(try registry.lookup(at: root) == .reuse(replacement))
  }

  @Test func reconciliationRequiresTheResolvedDestinationAndStoresTheCanonicalPath() throws {
    let owner = try registry.provision(at: root)
    try files.moveItem(atPath: root.string, toPath: moved.string)
    let alias = sandbox.appending("alias")
    try files.createSymbolicLink(atPath: alias.string, withDestinationPath: moved.string)

    #expect(try registry.lookup(at: alias) == .reconcile(owner))
    #expect(throws: RegistryError.self) {
      try registry.reconcile(owner, at: alias, resolveLiveUse: {})
    }
    #expect(try registry.record(id: owner.id) == owner)

    let destination = FilePath("/System/Volumes/Data" + moved.string)
    #expect(try WorkspaceDiscovery.physicalPath(of: destination) == destination)
    let confirmed = try registry.reconcile(owner, at: destination, resolveLiveUse: {})
    #expect(confirmed.id == owner.id)
    #expect(confirmed.lastVerifiedPath == moved)
    #expect(try registry.lookup(at: alias) == .reuse(confirmed))
  }

  @Test func invalidConfirmationCannotCreateOrWaitForAnUnrelatedLock() throws {
    struct UnexpectedWait: Error {}
    let owner = try registry.provision(at: root)
    try configure(moved)
    #expect(throws: RegistryError.self) {
      try registry.reconcile(owner, at: moved, resolveLiveUse: {})
    }
    try checkRegistryFiles(for: owner)

    let alias = sandbox.appending("alias")
    try files.createSymbolicLink(atPath: alias.string, withDestinationPath: root.string)
    let store = EnvironmentRegistry(directory: directory) { throw UnexpectedWait() }
    for path in [moved, alias] {
      try registry.withProvisionedEnvironment(at: path) { _ -> Void in
        #expect(throws: RegistryError.self) {
          try store.reconcile(owner, at: path, resolveLiveUse: {})
        }
      }
    }
  }

  @Test func movedEntryNoLongerMatchesThePinnedSpelling() throws {
    let pinned = try OpenWorkspace(root)
    #expect(try pinned.isAlternateSpelling(root))
    try files.moveItem(atPath: root.string, toPath: moved.string)
    // Same volume and inode, but the directory has moved since the observation.
    #expect(try !pinned.isAlternateSpelling(moved))
  }

  @Test func equivalentUnicodeNamesReserveTheSameEntryEvenAcrossVolumeChanges() throws {
    let composed = sandbox.appending("caf\u{e9}")
    let decomposed = sandbox.appending("cafe\u{301}")
    try #require(mkdir(composed.string, 0o700) == 0)
    try configure(composed)
    let path = try OpenWorkspace(composed).observation.path
    let alternate = path == composed ? decomposed : composed
    try #require(path != alternate)
    try #require(files.fileExists(atPath: alternate.string))

    // Simulate an active reservation recorded on a previously mounted volume.
    let record = WorkspaceObservation(
      identity: WorkspaceIdentity(volumeID: UUID(), fileID: 42),
      path: alternate, onStartupDataVolume: false, reliable: true
    ).binding(id: UUID())
    let db = try #require(try RegistryDatabase(directory: directory, access: .provision))
    try db.transaction { try db.insert(record) }
    #expect(try registry.lookup(at: composed) == .refuse(.claimedPath(record.id)))
    #expect(throws: RegistryError.self) { try registry.provision(at: composed) }
    try registry.detach(record, resolveLiveUse: {})
    #expect(try registry.lookup(at: composed) == .startFresh)
  }

  @Test func symlinkedFormerAncestorIsNotACaseOnlyRename() throws {
    let child = root.appending("child")
    try configure(child)
    let owner = try registry.provision(at: child)
    try files.moveItem(atPath: root.string, toPath: moved.string)
    try files.createSymbolicLink(atPath: root.string, withDestinationPath: moved.string)
    let destination = moved.appending("child")
    #expect(try registry.lookup(at: destination) == .refuse(.unverifiedFormerLocation(owner.id)))
    #expect(throws: RegistryError.self) {
      try registry.reconcile(owner, at: destination, resolveLiveUse: {})
    }
  }

  @Test func regularFileReplacingFormerAncestorLeavesOldNameAbsent() throws {
    let child = root.appending("child")
    try configure(child)
    let owner = try registry.provision(at: child)
    try files.moveItem(atPath: root.string, toPath: moved.string)
    try "".write(toFile: root.string, atomically: false, encoding: .utf8)
    #expect(try registry.lookup(at: moved.appending("child")) == .reconcile(owner))
  }

  @Test func detachedSwapCanBeExplicitlyResolved() throws {
    try configure(moved)
    let a = try registry.provision(at: root)
    let b = try registry.provision(at: moved)
    try #require(renamex_np(root.string, moved.string, UInt32(RENAME_SWAP)) == 0)

    try registry.detach(a, resolveLiveUse: {})
    #expect(try registry.lookup(at: moved) == .refuse(.conflictingOwners))
    try registry.detach(b, resolveLiveUse: {})
    let detachedA = try #require(try registry.record(id: a.id))
    let detachedB = try #require(try registry.record(id: b.id))
    #expect(try registry.lookup(at: root) == .reconcile(detachedB))
    #expect(try registry.lookup(at: moved) == .reconcile(detachedA))
    #expect(try registry.reconcile(detachedA, at: moved, resolveLiveUse: {}).id == a.id)
    #expect(try registry.reconcile(detachedB, at: root, resolveLiveUse: {}).id == b.id)
  }

  @Test func unregisteredDiscoverySkipsIdentityChecksOnUnsupportedVolumes() throws {
    #expect(try !registry.isRegistered("/dev"))
    #expect(try registry.lookup(at: "/dev") == .startFresh)
    #expect(!files.fileExists(atPath: directory.string))
    _ = try registry.provision(at: root)
    #expect(throws: RegistryError.self) { try registry.isRegistered("/dev") }
  }

  @Test(.enabled(if: geteuid() != 0))
  func searchableDirectoriesDoNotRequireListingPermission() throws {
    let child = root.appending("src")
    try files.createDirectory(atPath: child.string, withIntermediateDirectories: false)
    try files.setAttributes([.posixPermissions: 0o111], ofItemAtPath: child.string)
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.string) }

    #expect(
      try WorkspaceDiscovery.findRoot(from: child, isRegistered: registry.isRegistered) == root)
    let owner = try registry.provision(at: root)
    #expect(
      try WorkspaceDiscovery.findRoot(from: child, isRegistered: registry.isRegistered) == root)
    #expect(try registry.lookup(at: root) == .reuse(owner))
  }

  @Test func firstRegistrationRollbackDoesNotBreakUnrelatedLookups() throws {
    struct Interrupted: Error {}
    let db = try #require(try RegistryDatabase(directory: directory, access: .provision))
    #expect(throws: Interrupted.self) {
      try db.transaction { throw Interrupted() }
    }

    #expect(try !databaseBytes().isEmpty)
    #expect(try registry.lookup(at: root) == .startFresh)
    #expect(try registry.record(id: UUID()) == nil)
    #expect(try !registry.isRegistered(root))
    let owner = try registry.provision(at: root)
    #expect(try registry.lookup(at: root) == .reuse(owner))
  }

  @Test func legacyEmptyFileRemainsUntouchedUntilProvisioning() throws {
    try #require(mkdir(directory.string, 0o700) == 0)
    try #require(
      files.createFile(
        atPath: file.string, contents: Data(), attributes: [.posixPermissions: 0o600]))
    #expect(try registry.lookup(at: root) == .startFresh)
    #expect(try registry.record(id: UUID()) == nil)
    #expect(try databaseBytes().isEmpty)
    let owner = try registry.provision(at: root)
    #expect(try registry.lookup(at: root) == .reuse(owner))
  }

  @Test func missingConfigurationCannotInitializeARegistry() throws {
    try files.removeItem(atPath: root.appending("ryoiki.toml").string)
    #expect(throws: RegistryError.self) { try registry.provision(at: root) }
    #expect(!files.fileExists(atPath: directory.string))
  }

  @Test(.enabled(if: geteuid() != 0))
  func unreadableConfigurationPreventsBinding() throws {
    let configuration = root.appending("ryoiki.toml").string
    try #require(chmod(configuration, 0) == 0)
    defer { _ = chmod(configuration, 0o600) }
    #expect(throws: RegistryError.self) { try registry.provision(at: root) }
    #expect(!files.fileExists(atPath: directory.string))
  }

  @Test(arguments: ["-journal", "-wal", "-shm"], [false, true])
  func orphanedSidecarsPreventInitialization(suffix: String, emptyMain: Bool) throws {
    try #require(mkdir(directory.string, 0o700) == 0)
    if emptyMain {
      try #require(
        files.createFile(
          atPath: file.string, contents: Data(), attributes: [.posixPermissions: 0o600]))
    }
    let sidecar = file.string + suffix
    let contents = Data([1, 2, 3])
    try #require(
      files.createFile(atPath: sidecar, contents: contents, attributes: [.posixPermissions: 0o600]))
    #expect(throws: RegistryError.self) { try registry.lookup(at: root) }
    #expect(throws: RegistryError.self) { try registry.provision(at: root) }
    #expect(try Data(contentsOf: URL(filePath: sidecar)) == contents)
    #expect(files.fileExists(atPath: file.string) == emptyMain)
    if emptyMain { #expect(try databaseBytes().isEmpty) }
  }

  @Test func racingFirstProvisionsReturnOneOwner() async throws {
    let path = root
    let store = registry
    let ids = try await withThrowingTaskGroup(of: UUID.self) { group in
      for _ in 0..<8 {
        group.addTask { try store.provision(at: path).id }
      }
      var ids = Set<UUID>()
      for try await id in group { ids.insert(id) }
      return ids
    }
    let owner = try #require(try registry.lookup(at: root).automaticOwner(at: root))
    #expect(ids == [owner.id])
    try checkRegistryFiles(for: owner)
  }

  @Test func failedRuntimeOperationReleasesLockAndPreservesOwnerForRetry() throws {
    struct Interrupted: Error {}
    let store = EnvironmentRegistry(directory: directory) {
      throw RegistryError("The previous operation still holds the lock.")
    }
    var initial: EnvironmentRecord?
    #expect(throws: Interrupted.self) {
      try store.withProvisionedEnvironment(at: self.root) { owner in
        initial = owner
        #expect(try store.record(id: owner.id) == owner)
        throw Interrupted()
      }
    }

    let retry = try store.withProvisionedEnvironment(at: root) { $0 }
    #expect(retry == initial)
  }

  @Test func executedHelperCannotKeepTheEnvironmentLocked() throws {
    // Use posix_spawn directly so the launcher does not close descriptors for us.
    var arguments = [strdup("sleep"), strdup("15"), nil]
    defer { for argument in arguments { free(argument) } }
    var environment: [UnsafeMutablePointer<CChar>?] = [nil]
    var child: pid_t = 0
    defer {
      if child > 0 {
        kill(child, SIGKILL)
        waitpid(child, nil, 0)
      }
    }

    let original = try registry.withProvisionedEnvironment(at: root) { owner in
      var pid: pid_t = 0
      let result = posix_spawn(&pid, "/bin/sleep", nil, nil, &arguments, &environment)
      try #require(result == 0)
      child = pid
      return owner
    }
    let next = EnvironmentRegistry(directory: directory) {
      throw RegistryError("The helper inherited the environment lock.")
    }
    #expect(try next.provision(at: root) == original)
    if waitpid(child, nil, WNOHANG) != 0 {
      child = 0
      Issue.record("The helper exited before the next caller acquired the lock.")
    }
  }

  @Test func replacementDuringRuntimeCannotReportSuccess() throws {
    let original = try registry.provision(at: root)
    #expect(throws: RegistryError.self) {
      try self.registry.withProvisionedEnvironment(at: self.root) { _ in
        try self.files.moveItem(atPath: self.root.string, toPath: self.moved.string)
        try self.configure(self.root)
      }
    }
    #expect(try registry.record(id: original.id) == original)
    #expect(try registry.lookup(at: root) == .refuse(.claimedPath(original.id)))
  }

  @Test(arguments: ["public", "symlink", "hardlink"])
  func unsafeLockFileBlocksMutationButNotLookup(kind: String) throws {
    let owner = try registry.provision(at: root)
    let lock = directory.appending("\(owner.identity.volumeID)-\(owner.identity.fileID).lock")
    let other = sandbox.appending("other")
    switch kind {
    case "symlink":
      try files.moveItem(atPath: lock.string, toPath: other.string)
      try files.createSymbolicLink(atPath: lock.string, withDestinationPath: other.string)
    case "hardlink":
      try files.linkItem(atPath: lock.string, toPath: other.string)
    default:
      try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lock.string)
    }

    #expect(throws: RegistryError.self) { try registry.provision(at: root) }
    #expect(throws: RegistryError.self) { try registry.detach(owner, resolveLiveUse: {}) }
    #expect(try registry.lookup(at: root) == .reuse(owner))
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
    try checkRegistryFiles(for: owner)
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

    let confirmed = try registry.reconcile(owner, at: moved, resolveLiveUse: {})
    #expect(confirmed.id == owner.id)
    #expect(confirmed.lastVerifiedPath == moved)
    #expect(try registry.lookup(at: moved) == .reuse(confirmed))
    #expect(throws: RegistryError.self) { try registry.detach(owner, resolveLiveUse: {}) }
    #expect(throws: RegistryError.self) {
      try registry.reconcile(owner, at: moved, resolveLiveUse: {})
    }
    #expect(try registry.record(id: owner.id) == confirmed)
  }

  @Test func replacementWaitsForDetachAndNeverInheritsData() throws {
    let owner = try registry.provision(at: root)
    try files.moveItem(atPath: root.string, toPath: moved.string)
    try configure(root)

    let original = try databaseBytes()
    #expect(try registry.lookup(at: root) == .refuse(.claimedPath(owner.id)))
    #expect(throws: RegistryError.self) { try registry.provision(at: root) }
    #expect(throws: RegistryError.self) {
      try registry.reconcile(owner, at: root, resolveLiveUse: {})
    }
    #expect(try registry.lookup(at: moved) == .reconcile(owner))
    #expect(try databaseBytes() == original)

    try registry.detach(owner, resolveLiveUse: {})
    let detached = try #require(try registry.record(id: owner.id))
    #expect(!detached.active)
    #expect(detached.lastVerifiedPath == root)
    #expect(try registry.lookup(at: root) == .startFresh)
    let replacement = try registry.provision(at: root)
    #expect(replacement.id != owner.id)
    #expect(try registry.lookup(at: moved) == .reconcile(detached))
    #expect(try registry.reconcile(detached, at: moved, resolveLiveUse: {}).id == owner.id)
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
    #expect(throws: RegistryError.self) {
      try registry.reconcile(first, at: moved, resolveLiveUse: {})
    }
    #expect(throws: RegistryError.self) { try registry.provision(at: root) }
    #expect(try databaseBytes() == original)
  }

  @Test func alternateClaimAtFormerLocationBlocksReconciliation() throws {
    let owner = try registry.provision(at: root)
    try files.moveItem(atPath: root.string, toPath: moved.string)
    try configure(root)
    #expect(try registry.lookup(at: moved) == .reconcile(owner))

    // A second owner reserved the same name under an older startup volume spelling.
    let claim = WorkspaceObservation(
      identity: WorkspaceIdentity(volumeID: UUID(), fileID: 42),
      path: FilePath("/System/Volumes/Data" + root.string),
      onStartupDataVolume: false, reliable: true
    ).binding(id: UUID())
    let db = try #require(try RegistryDatabase(directory: directory, access: .write))
    try db.transaction { try db.insert(claim) }
    #expect(try registry.lookup(at: moved) == .refuse(.unverifiedFormerLocation(owner.id)))
    #expect(throws: RegistryError.self) {
      try registry.reconcile(owner, at: moved, resolveLiveUse: {})
    }
    try registry.detach(claim, resolveLiveUse: {})
    #expect(try registry.lookup(at: moved) == .reconcile(owner))
  }

  @Test func adverseHistoryOfActiveReplacementBlocksReconciliation() throws {
    let owner = try registry.provision(at: root)
    try files.moveItem(atPath: root.string, toPath: moved.string)
    try registry.detach(owner, resolveLiveUse: {})
    let detached = try #require(try registry.record(id: owner.id))
    try configure(root)
    let replacement = try registry.provision(at: root)
    #expect(try registry.lookup(at: moved) == .reconcile(detached))

    try registry.recordAdverseHistory(.deletion, for: replacement.id)
    #expect(try registry.lookup(at: moved) == .refuse(.unverifiedFormerLocation(owner.id)))
    #expect(throws: RegistryError.self) {
      try registry.reconcile(detached, at: moved, resolveLiveUse: {})
    }
    #expect(try registry.record(id: owner.id) == detached)
  }

  @Test(arguments: ["moved", "dangling", "unregistered"])
  func uncertainFormerLocationPreventsReconciliation(target: String) throws {
    let owner = try registry.provision(at: root)
    let original = try databaseBytes()
    try files.moveItem(atPath: root.string, toPath: moved.string)
    if target == "unregistered" { try configure(sandbox.appending(target)) }
    try files.createSymbolicLink(atPath: root.string, withDestinationPath: target)
    #expect(try registry.lookup(at: moved) == .refuse(.unverifiedFormerLocation(owner.id)))
    #expect(throws: RegistryError.self) {
      try registry.reconcile(owner, at: moved, resolveLiveUse: {})
    }
    #expect(try databaseBytes() == original)
  }

  @Test func observedDeletionBlocksAnIdenticalPairEvenWhenDetachedOrMoved() throws {
    let owner = try registry.provision(at: root)
    try registry.recordAdverseHistory(.deletion, for: owner.id)
    #expect(try registry.lookup(at: root) == .refuse(.adverseHistory(owner.id)))
    let flagged = try #require(try registry.record(id: owner.id))
    try registry.detach(flagged, resolveLiveUse: {})
    try registry.recordAdverseHistory([.rollback, .idReuse], for: owner.id)

    try files.moveItem(atPath: root.string, toPath: moved.string)
    let detached = try #require(try registry.record(id: owner.id))
    #expect(detached.adverseHistory == [.deletion, .rollback, .idReuse])
    let original = try databaseBytes()
    #expect(try registry.lookup(at: moved) == .refuse(.adverseHistory(owner.id)))
    #expect(throws: RegistryError.self) {
      try registry.reconcile(detached, at: moved, resolveLiveUse: {})
    }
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
            try registry.detach(current, resolveLiveUse: {})
            active = false
          } else {
            #expect(throws: RegistryError.self) { try registry.detach(current, resolveLiveUse: {}) }
          }
        case .reconcile:
          if !active && !deleted {
            #expect(try registry.reconcile(current, at: path, resolveLiveUse: {}) == initial)
            active = true
          } else {
            #expect(throws: RegistryError.self) {
              try registry.reconcile(current, at: path, resolveLiveUse: {})
            }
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
