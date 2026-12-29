// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import DiskArbitration
import Foundation
import System

/// Pin the directory across the registry operation. A SQLite lock cannot pin a pathname.
final class OpenWorkspace {
  let observation: WorkspaceObservation
  let resolvedPath: FilePath
  private let requestedPath: FilePath
  private let directory: FileDescriptor
  private let device: dev_t

  init(_ requestedPath: FilePath) throws {
    let path = try WorkspaceDiscovery.physicalPath(of: requestedPath)
    let directory = try Self.openDirectory(path)

    do {
      var info = stat()
      guard fstat(directory.rawValue, &info) == 0 else { throw Errno(rawValue: errno) }
      self.device = info.st_dev
      self.resolvedPath = path
      self.observation = try Self.observe(directory, fileID: info.st_ino)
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

  private static func openDirectory(_ path: FilePath) throws -> FileDescriptor {
    try FileDescriptor.open(
      path, .init(rawValue: O_SEARCH), options: [.init(rawValue: O_NOFOLLOW_ANY), .closeOnExec])
  }

  // F_GETPATH gives both spellings of a startup Data firmlink the same path. Keep
  // realpath's spelling separately so we can detect a retargeted entry path.
  private static func canonicalPath(_ directory: FileDescriptor) throws -> FilePath {
    var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(directory.rawValue, F_GETPATH, &name) == 0 else { throw Errno(rawValue: errno) }
    return FilePath(platformString: name)
  }

  enum PathOccupant {
    case absent
    case regularFile
    case sameDirectory
    case directory(OpenWorkspace)
    case unverifiable
  }

  /// Ask the filesystem whether a recorded spelling still names this directory.
  /// A symlink installed at the old path or in its ancestors is not a spelling change.
  func isAlternateSpelling(_ path: FilePath) throws -> Bool {
    var info = stat()
    guard path.withPlatformString({ lstat($0, &info) }) == 0,
      info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device,
      info.st_ino == observation.identity.fileID
    else { return false }

    do {
      let other = try Self.openDirectory(path)
      return try other.closeAfter { try Self.canonicalPath(other) == observation.path }
    } catch let error as Errno where error.rawValue == ELOOP {
      return false
    }
  }

  /// Inspect what currently exists at another recorded path relative to this workspace.
  /// Absence is evidence about the name alone; callers must never record deletion from this check.
  func occupant(at path: FilePath) throws -> PathOccupant {
    var info = stat()
    guard path.withPlatformString({ lstat($0, &info) }) == 0 else {
      return errno == ENOENT || errno == ENOTDIR ? .absent : .unverifiable
    }

    switch info.st_mode & S_IFMT {
    case S_IFREG:
      return .regularFile
    case S_IFDIR:
      if try isAlternateSpelling(path) { return .sameDirectory }
      guard let occupant = try? OpenWorkspace(path) else { return .unverifiable }
      return .directory(occupant)
    default:
      return .unverifiable
    }
  }

  func verifyConfiguration() throws {
    let name = WorkspaceDiscovery.configurationName
    var info = stat()
    guard fstatat(directory.rawValue, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
      info.st_mode & S_IFMT == S_IFREG,
      faccessat(directory.rawValue, name, R_OK, AT_SYMLINK_NOFOLLOW) == 0
    else {
      throw RegistryError(
        "Expected a readable regular configuration at \(observation.path.appending(name)).")
    }
  }

  /// Committing a binding can take time. Check the pinned root immediately before
  /// handing it to the runtime and again before reporting success.
  func withVerifiedRoot<Result>(_ operation: () throws -> Result) throws -> Result {
    try verifyConfiguration()
    try verify()
    let result = try operation()
    try verify()
    return result
  }

  func verify() throws {
    // Another copy of the volume could have appeared while we waited for the transaction.
    let current = try Self.observe(directory, fileID: observation.identity.fileID)
    var info = stat()
    guard current == observation,
      try WorkspaceDiscovery.physicalPath(of: requestedPath) == resolvedPath,
      resolvedPath.withPlatformString({ lstat($0, &info) }) == 0,
      info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device,
      info.st_ino == observation.identity.fileID
    else {
      throw RegistryError("Workspace changed during verification at \(observation.path).")
    }
  }

  private static func observe(
    _ directory: FileDescriptor, fileID: UInt64
  ) throws -> WorkspaceObservation {
    let path = try canonicalPath(directory)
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

  private static func localMounts() throws -> [statfs] {
    let count = getfsstat(nil, 0, MNT_NOWAIT)
    guard count > 0 else { throw Errno(rawValue: errno) }
    var mounts = Array(repeating: statfs(), count: Int(count) + 1)
    let bytes = Int32(mounts.count * MemoryLayout<statfs>.stride)
    let filled = getfsstat(&mounts, bytes, MNT_NOWAIT)
    guard filled > 0, filled < mounts.count else {
      throw RegistryError("Cannot obtain a complete list of local mounts.")
    }
    return mounts.prefix(Int(filled)).filter(isLocalAPFS)
  }

  /// A different mount of a copied volume may present exactly the same UUID and file IDs.
  static func isUniqueMount(
    _ expected: statfs, id: UUID, mounts: () throws -> [statfs] = localMounts,
    identify: (statfs) throws -> UUID = volumeID
  ) throws -> Bool {
    // A mount can disappear between getfsstat and getattrlist. Retry one full snapshot.
    snapshot: for attempt in 0...1 {
      var found = false
      for mount in try mounts() {
        if mount.f_fsid.val == expected.f_fsid.val {
          guard !found else { return false }
          found = true  // Already inspected through the pinned descriptor.
          continue
        }
        do {
          if try identify(mount) == id { return false }
        } catch let error as Errno where error.rawValue == ENOENT && attempt == 0 {
          continue snapshot
        } catch {
          let path = withUnsafeBytes(of: mount.f_mntonname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
          }
          throw RegistryError("Cannot verify the APFS volume mounted at \(path).")
        }
      }
      return found
    }
    return false
  }

  private static func volumeID(_ mount: statfs) throws -> UUID {
    do {
      let attributes = try VolumeAttributes.read { request, buffer, size in
        withUnsafeBytes(of: mount.f_mntonname) { name in
          getattrlist(name.baseAddress, request, buffer, size, 0)
        }
      }
      return UUID(uuid: attributes.uuid)
    } catch let error as Errno {
      // A mount below another user's private directory may be unsearchable. Ask
      // Disk Arbitration about the backing volume. A snapshot has its own UUID.
      let device = withUnsafeBytes(of: mount.f_mntfromname) {
        String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
      }
      guard canUseBackingVolume(device: device, after: error),
        let session = DASessionCreate(nil),
        let disk = DADiskCreateFromBSDName(nil, session, device),
        let description = DADiskCopyDescription(disk) as? [String: Any],
        let value = description[kDADiskDescriptionVolumeUUIDKey as String],
        CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID(),
        let uuid = UUID(uuidString: CFUUIDCreateString(nil, (value as! CFUUID)) as String)
      else { throw error }
      return uuid
    }
  }

  static func canUseBackingVolume(device: String, after error: Errno) -> Bool {
    guard error.rawValue == EACCES || error.rawValue == EPERM else { return false }
    return device.wholeMatch(of: #/\/dev\/disk[0-9]+s[0-9]+/#) != nil
  }
}

// getattrlist packs these fields on four-byte boundaries, in attribute order.
struct VolumeAttributes {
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

    let returnedOffset = MemoryLayout<UInt32>.size
    let capabilitiesOffset = returnedOffset + MemoryLayout<attribute_set_t>.size
    let uuidOffset = capabilitiesOffset + MemoryLayout<vol_capabilities_attr_t>.size
    let size = uuidOffset + MemoryLayout<uuid_t>.size
    var bytes = [UInt8](repeating: 0, count: size)
    return try bytes.withUnsafeMutableBytes { buffer in
      guard let base = buffer.baseAddress, readAttributes(&request, base, size) == 0
      else { throw Errno(rawValue: errno) }

      let length = buffer.loadUnaligned(as: UInt32.self)
      let returned = buffer.loadUnaligned(fromByteOffset: returnedOffset, as: attribute_set_t.self)
      let uuid = buffer.loadUnaligned(fromByteOffset: uuidOffset, as: uuid_t.self)
      guard length == size, returned.volattr & fields == fields,
        withUnsafeBytes(of: uuid, { $0.contains { $0 != 0 } })
      else { throw RegistryError("Cannot verify the mounted APFS volume identifiers.") }

      return Self(
        capabilities: buffer.loadUnaligned(
          fromByteOffset: capabilitiesOffset, as: vol_capabilities_attr_t.self),
        uuid: uuid)
    }
  }
}
