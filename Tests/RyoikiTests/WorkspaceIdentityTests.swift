// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import System
import Testing

@testable import RyoikiCore

struct WorkspaceIdentityTests {
  @Test func packedVolumeAttributesRequireCompleteEvidence() throws {
    let expected = UUID()
    let fields = UInt32(ATTR_VOL_CAPABILITIES | ATTR_VOL_UUID)
    func read(length: UInt32 = 72, returned: UInt32 = fields, withID: Bool = true) throws
      -> VolumeAttributes
    {
      try VolumeAttributes.read { request, buffer, size in
        #expect(request.pointee.commonattr == ATTR_CMN_RETURNED_ATTRS)
        #expect(request.pointee.volattr == ATTR_VOL_INFO | fields)
        #expect(size == 72)
        guard size == 72 else { return -1 }
        // Darwin packs the length, returned attribute set, capabilities and UUID in order.
        buffer.storeBytes(of: length, as: UInt32.self)
        var attributes = attribute_set_t()
        attributes.volattr = returned
        buffer.storeBytes(of: attributes, toByteOffset: 4, as: attribute_set_t.self)
        buffer.storeBytes(of: UInt32(0x9876), toByteOffset: 24, as: UInt32.self)
        buffer.storeBytes(of: UInt32(0x3456), toByteOffset: 40, as: UInt32.self)
        if withID { buffer.storeBytes(of: expected.uuid, toByteOffset: 56, as: uuid_t.self) }
        return 0
      }
    }

    let result = try read()
    #expect(UUID(uuid: result.uuid) == expected)
    #expect(result.capabilities.capabilities.0 == 0x9876)
    #expect(result.capabilities.valid.0 == 0x3456)
    #expect(throws: RegistryError.self) { try read(length: 68) }
    #expect(throws: RegistryError.self) { try read(returned: UInt32(ATTR_VOL_CAPABILITIES)) }
    #expect(throws: RegistryError.self) { try read(returned: UInt32(ATTR_VOL_UUID)) }
    #expect(throws: RegistryError.self) { try read(withID: false) }
  }

  @Test func onlyOneMountCanSupplyThePinnedVolumeID() throws {
    let id = UUID()
    let expected = statfs()
    var other = statfs()
    other.f_fsid.val.0 = 1
    func unique(_ mounts: [statfs], otherID: UUID) throws -> Bool {
      try OpenWorkspace.isUniqueMount(
        expected, id: id, mounts: { mounts },
        identify: {
          #expect($0.f_fsid.val.0 == 1)
          return otherID
        })
    }
    #expect(try unique([expected, other], otherID: UUID()))
    #expect(try !unique([expected, other], otherID: id))
    #expect(try !unique([other, expected], otherID: id))
    #expect(try !unique([other], otherID: UUID()))
    #expect(try !unique([expected, expected], otherID: UUID()))
  }

  @Test func vanishedMountTriggersOneNewSnapshotAndUnknownMountBlocksReuse() throws {
    let expected = statfs()
    var other = statfs()
    other.f_fsid.val.0 = 1
    withUnsafeMutableBytes(of: &other.f_mntonname) { $0.copyBytes(from: "/private/image".utf8) }
    var attempts = 0
    func inspect(remains: Bool) throws -> Bool {
      try OpenWorkspace.isUniqueMount(expected, id: UUID()) {
        attempts += 1
        return remains || attempts == 1 ? [expected, other] : [expected]
      } identify: { _ in
        throw Errno.noSuchFileOrDirectory
      }
    }
    #expect(try inspect(remains: false))
    #expect(attempts == 2)
    attempts = 0
    let error = try #require(throws: RegistryError.self) { try inspect(remains: true) }
    #expect(error.description.contains("/private/image"))
    #expect(attempts == 2)
  }

  @Test(arguments: [EACCES, EPERM])
  func backingVolumeFallbackExcludesSnapshots(permissionError: Int32) {
    let error = Errno(rawValue: permissionError)
    let device = "/dev/disk12s34"
    #expect(OpenWorkspace.canUseBackingVolume(device: device, after: error))
    for other in [device + "s1", "snapshot@" + device, "/dev/disk12", "/unknown"] {
      #expect(!OpenWorkspace.canUseBackingVolume(device: other, after: error))
    }
    for failure in [EIO, ENOENT] {
      #expect(!OpenWorkspace.canUseBackingVolume(device: device, after: Errno(rawValue: failure)))
    }
  }

  @Test(.enabled(if: geteuid() != 0))
  func inaccessibleMountUsesBackingVolumeAndStillDetectsDuplicates() throws {
    let directory = try makeTemporaryDirectory()
    defer {
      _ = chmod(directory.string, 0o700)
      try? FileManager.default.removeItem(atPath: directory.string)
    }
    let workspace = try OpenWorkspace(directory)
    let id = workspace.observation.identity.volumeID
    var other = statfs()
    try #require(statfs(directory.string, &other) == 0)
    // Keep the real Data device but hide the path behind an unsearchable ancestor.
    let hidden = directory.appending("hidden")
    withUnsafeMutableBytes(of: &other.f_mntonname) {
      $0.copyBytes(from: (hidden.string + "\0").utf8)
    }
    try #require(chmod(directory.string, 0) == 0)
    let expected = statfs()
    func unique(_ candidate: UUID) throws -> Bool {
      try OpenWorkspace.isUniqueMount(expected, id: candidate, mounts: { [expected, other] })
    }
    #expect(try !unique(id))
    #expect(try unique(UUID()))

    withUnsafeMutableBytes(of: &other.f_mntfromname) { $0.copyBytes(from: "/unknown\0".utf8) }
    let error = try #require(throws: RegistryError.self) { try unique(UUID()) }
    #expect(error.description.contains(hidden.string))
  }
}
