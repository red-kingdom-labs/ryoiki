// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import System

/// Pin the directory across the registry operation. A SQLite lock cannot pin a pathname.
final class OpenWorkspace {
  let observation: WorkspaceObservation
  private let requestedPath: FilePath
  private let directory: FileDescriptor
  private let device: dev_t

  init(_ requestedPath: FilePath) throws {
    let path = try WorkspaceDiscovery.physicalPath(of: requestedPath)
    let directory = try FileDescriptor.open(
      path, .readOnly, options: [.directory, .noFollow, .closeOnExec])

    do {
      var info = stat()
      guard fstat(directory.rawValue, &info) == 0 else { throw Errno(rawValue: errno) }
      self.device = info.st_dev
      self.observation = try Self.observe(directory, path: path, fileID: info.st_ino)
      self.requestedPath = requestedPath
      self.directory = directory
    } catch {
      try? directory.close()
      throw error
    }
  }

  deinit {
    try? directory.close()
  }

  func verify() throws {
    // Another copy of the volume could have appeared while we waited for the transaction.
    let current = try Self.observe(
      directory, path: observation.path, fileID: observation.identity.fileID)
    var info = stat()
    guard current == observation,
      try WorkspaceDiscovery.physicalPath(of: requestedPath) == observation.path,
      observation.path.withPlatformString({ lstat($0, &info) }) == 0,
      info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device,
      info.st_ino == observation.identity.fileID
    else {
      throw RegistryError("Workspace changed during verification at \(observation.path).")
    }
  }

  private static func observe(
    _ directory: FileDescriptor, path: FilePath, fileID: UInt64
  ) throws -> WorkspaceObservation {
    var volume = statfs()
    guard fstatfs(directory.rawValue, &volume) == 0 else { throw Errno(rawValue: errno) }
    guard isLocalAPFS(volume) else {
      throw RegistryError("Cannot verify \(path). Expected a local APFS volume.")
    }

    let attributes = try VolumeAttributes.read { request, buffer, size in
      fgetattrlist(directory.rawValue, request, buffer, size, 0)
    }
    let identity = WorkspaceIdentity(volumeID: UUID(uuid: attributes.uuid), fileID: fileID)
    let reliable =
      try fileID != 0 && attributes.supportsPersistentIDs
      && isUniqueMount(volume, id: identity.volumeID)

    return WorkspaceObservation(
      identity: identity, path: path,
      onStartupDataVolume: volume.f_flags_ext & UInt32(MNT_EXT_ROOT_DATA_VOL) != 0,
      reliable: reliable)
  }

  private static func isLocalAPFS(_ volume: statfs) -> Bool {
    volume.f_flags & UInt32(MNT_LOCAL) != 0
      && withUnsafeBytes(of: volume.f_fstypename) { $0.starts(with: "apfs\0".utf8) }
  }

  /// A different mount of a copied volume may present exactly the same UUID and file IDs.
  private static func isUniqueMount(_ expected: statfs, id: UUID) throws -> Bool {
    let count = getfsstat(nil, 0, MNT_NOWAIT)
    guard count > 0 else { throw Errno(rawValue: errno) }
    var mounts = Array(repeating: statfs(), count: Int(count) + 1)
    let bytes = Int32(mounts.count * MemoryLayout<statfs>.stride)
    let filled = getfsstat(&mounts, bytes, MNT_NOWAIT)
    guard filled > 0, filled < mounts.count else { return false }

    var found = false
    for mount in mounts.prefix(Int(filled)) where isLocalAPFS(mount) {
      let attributes = try VolumeAttributes.read { request, buffer, size in
        withUnsafeBytes(of: mount.f_mntonname) { name in
          getattrlist(name.baseAddress, request, buffer, size, 0)
        }
      }
      if UUID(uuid: attributes.uuid) == id {
        guard !found, mount.f_fsid.val == expected.f_fsid.val else { return false }
        found = true
      }
    }
    return found
  }
}

// getattrlist packs these fields on four-byte boundaries, in attribute order.
struct VolumeAttributes {
  var length: UInt32 = 0
  var returned = attribute_set_t()
  var capabilities = vol_capabilities_attr_t()
  var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

  var supportsPersistentIDs: Bool {
    let required = UInt32(
      VOL_CAP_FMT_64BIT_OBJECT_IDS | VOL_CAP_FMT_PERSISTENTOBJECTIDS | VOL_CAP_FMT_PATH_FROM_ID)
    // VOL_CAPABILITIES_FORMAT is the first word in both masks.
    return capabilities.valid.0 & capabilities.capabilities.0 & required == required
  }

  static func read(
    _ readAttributes: (UnsafeMutablePointer<attrlist>, UnsafeMutableRawPointer, Int) -> Int32
  ) throws -> Self {
    let fields = UInt32(ATTR_VOL_CAPABILITIES | ATTR_VOL_UUID)
    var request = attrlist()
    request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    request.commonattr = ATTR_CMN_RETURNED_ATTRS
    request.volattr = ATTR_VOL_INFO | fields

    var result = Self()
    let size = MemoryLayout<Self>.size
    guard readAttributes(&request, &result, size) == 0,
      result.length == size, result.returned.volattr & fields == fields,
      withUnsafeBytes(of: result.uuid, { $0.contains { $0 != 0 } })
    else {
      throw RegistryError("Cannot verify the mounted APFS volume identifiers.")
    }
    return result
  }
}
