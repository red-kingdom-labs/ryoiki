// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

struct ProbeError: Error, CustomStringConvertible {
  let description: String

  init(_ message: String) {
    description = message
  }
}

func run(_ executable: String, _ arguments: String...) throws {
  let process = Process()
  process.executableURL = URL(filePath: executable)
  process.arguments = arguments
  try process.run()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else {
    throw ProbeError("\(executable) \(arguments.joined(separator: " ")) failed")
  }
}

func describeVolume(_ mount: String) throws -> UUID {
  let fields = UInt32(ATTR_VOL_CAPABILITIES | ATTR_VOL_UUID)
  var request = attrlist()
  request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
  request.commonattr = ATTR_CMN_RETURNED_ATTRS
  request.volattr = ATTR_VOL_INFO | fields

  // Darwin packs these fixed-size fields in attribute order on four-byte boundaries.
  let returnedOffset = MemoryLayout<UInt32>.size
  let capabilitiesOffset = returnedOffset + MemoryLayout<attribute_set_t>.size
  let uuidOffset = capabilitiesOffset + MemoryLayout<vol_capabilities_attr_t>.size
  let size = uuidOffset + MemoryLayout<uuid_t>.size
  var bytes = [UInt8](repeating: 0, count: size)
  let (capabilities, uuid) = try bytes.withUnsafeMutableBytes { buffer in
    guard getattrlist(mount, &request, buffer.baseAddress, size, 0) == 0,
      buffer.loadUnaligned(as: UInt32.self) == size,
      buffer.loadUnaligned(fromByteOffset: returnedOffset, as: attribute_set_t.self).volattr
        & fields == fields
    else { throw ProbeError("Missing volume attributes for \(mount)") }
    return (
      buffer.loadUnaligned(fromByteOffset: capabilitiesOffset, as: vol_capabilities_attr_t.self),
      buffer.loadUnaligned(fromByteOffset: uuidOffset, as: uuid_t.self)
    )
  }

  // VOL_CAPABILITIES_FORMAT is the first word of both arrays.
  let valid = capabilities.valid.0
  let flags = capabilities.capabilities.0
  print("\(mount) format valid=\(String(valid, radix: 16)) flags=\(String(flags, radix: 16))")
  for (name, bit) in [
    ("64BIT_OBJECT_IDS", VOL_CAP_FMT_64BIT_OBJECT_IDS),
    ("PERSISTENTOBJECTIDS", VOL_CAP_FMT_PERSISTENTOBJECTIDS),
    ("PATH_FROM_ID", VOL_CAP_FMT_PATH_FROM_ID),
  ] {
    let mask = UInt32(bit)
    print("  VOL_CAP_FMT_\(name):", valid & mask == 0 ? "unknown" : String(flags & mask != 0))
  }
  return UUID(uuid: uuid)
}

func withImage(_ image: String, at mount: String, body: () throws -> Void) throws {
  let path = FileManager.default.currentDirectoryPath + "/" + mount
  try run(
    "/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mount", "required",
    "-mountpoint", path, image)

  let result = Result { try body() }
  try run("/usr/bin/hdiutil", "detach", "-quiet", path)
  try result.get()
}

func directoryID(_ path: String) throws -> UInt64 {
  var info = stat()
  guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
    throw ProbeError("Cannot stat directory \(path)")
  }
  return info.st_ino
}

struct Observation: CustomStringConvertible {
  let path: String
  let volume: UUID
  var id: UInt64

  var description: String { "\(path) \(volume) \(id)" }
}

@discardableResult
func observe(_ label: String, _ path: String) throws -> Observation {
  guard let resolved = realpath(path, nil) else { throw ProbeError("Cannot resolve \(path)") }
  defer { free(resolved) }

  let physical = String(cString: resolved)
  let values = try URL(filePath: physical).resourceValues(forKeys: [.volumeUUIDStringKey])
  guard let uuid = values.volumeUUIDString.flatMap(UUID.init(uuidString:)) else {
    throw ProbeError("Missing volume UUID for \(path)")
  }

  let prefix = FileManager.default.currentDirectoryPath + "/"
  guard physical.hasPrefix(prefix) else { throw ProbeError("Unexpected path \(physical)") }
  let relative = String(physical.dropFirst(prefix.count))
  let result = Observation(path: relative, volume: uuid, id: try directoryID(physical))
  print("\(label): \(path) -> \(result)")
  return result
}

func probeReuse(on mount: String) throws {
  let files = FileManager.default
  let path = mount + "/repeated"
  var seen: [UInt64: Int] = [:]
  let count = 10_000

  for iteration in 1...count {
    try files.createDirectory(atPath: path, withIntermediateDirectories: false)
    let id = try directoryID(path)
    guard rmdir(path) == 0 else { throw ProbeError("Cannot remove \(path)") }

    if iteration == 1 || iteration == count { print("\(path) #\(iteration): \(id)") }
    if let previous = seen[id] {
      print("REUSE: \(path) ID \(id) at #\(previous) and #\(iteration)")
    } else {
      seen[id] = iteration
    }
  }
  print("\(path): \(seen.count) distinct IDs in \(count) creations")
}

func exploreDirectories() throws {
  let files = FileManager.default
  let sourceVolume = try describeVolume("A")
  let destinationVolume = try describeVolume("B")
  guard sourceVolume != destinationVolume else { throw ProbeError("Expected distinct volumes") }

  try files.createDirectory(atPath: "A/project", withIntermediateDirectories: false)
  try "# original".write(toFile: "A/project/ryoiki.toml", atomically: false, encoding: .utf8)
  let original = try observe("original", "A/project")

  try files.createSymbolicLink(atPath: "A/alias", withDestinationPath: "project")
  try observe("symlink", "A/alias")
  try observe("case variant", "A/PROJECT")

  try files.removeItem(atPath: "A/project/ryoiki.toml")
  try "# replacement".write(toFile: "A/project/ryoiki.toml", atomically: false, encoding: .utf8)
  try observe("all contents replaced", "A/project")

  try files.moveItem(atPath: "A/project", toPath: "A/moved")
  try observe("rename", "A/moved")
  try files.createDirectory(atPath: "A/project", withIntermediateDirectories: false)
  try observe("old name reused", "A/project")
  try observe("symlink after replacement", "A/alias")
  try observe("original after replacement", "A/moved")

  guard renamex_np("A/project", "A/moved", UInt32(RENAME_SWAP)) == 0 else {
    throw ProbeError("Directory swap failed")
  }
  try observe("swap", "A/project")
  try observe("swap", "A/moved")

  try files.copyItem(atPath: "A/project", toPath: "A/copy")
  let copy = try observe("copy", "A/copy")
  guard clonefile("A/project", "A/clone", 0) == 0 else {
    throw ProbeError("Directory clone failed")
  }
  try observe("clonefile", "A/clone")
  try observe("source after copy", "A/project")

  try files.removeItem(atPath: "A/copy")
  try files.createDirectory(atPath: "A/copy", withIntermediateDirectories: false)
  var replacement = try observe("delete and recreate", "A/copy")

  try files.moveItem(atPath: "A/copy", toPath: "A/moved/copy")
  var relocated = try observe("move between parents", "A/moved/copy")

  // Inject a recycled ID only in memory, leaving the real observations above intact.
  replacement.id = copy.id
  relocated.id = copy.id
  print("SIMULATED reuse at same path: \(copy) -> \(replacement)")
  print("SIMULATED reuse elsewhere: \(copy) -> \(relocated)")

  try files.moveItem(atPath: "A/project", toPath: "B/project")
  let moved = try observe("cross-volume move", "B/project")
  guard original.volume == sourceVolume, moved.volume == destinationVolume else {
    throw ProbeError("Volume UUID mismatch")
  }
  guard !files.fileExists(atPath: "A/project") else { throw ProbeError("Source still exists") }

  try probeReuse(on: "A")
  try probeReuse(on: "B")
}

func probe() throws {
  let files = FileManager.default
  try run("/usr/bin/sw_vers")
  try run("/usr/bin/uname", "-m")

  // Also exercise the host filesystem without logging its persistent UUID.
  var host = statfs()
  guard statfs(".", &host) == 0 else { throw ProbeError("Cannot identify scratch volume") }
  let mount = withUnsafeBytes(of: host.f_mntonname) {
    String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
  }
  let format = withUnsafeBytes(of: host.f_fstypename) {
    String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
  }
  print("Scratch volume: \(format)")
  _ = try describeVolume(mount)
  try probeReuse(on: ".")

  for (name, format) in [("A", "APFS"), ("B", "Case-sensitive APFS")] {
    print("\(name): \(format)")
    try run(
      "/usr/bin/hdiutil", "create", "-quiet", "-size", "64m", "-fs", format,
      "-volname", "Ryoiki-\(name)", "\(name).dmg")
  }

  try withImage("A.dmg", at: "A") {
    try withImage("B.dmg", at: "B") {
      try exploreDirectories()
      try observe("before unmount", "A/moved/copy")
    }
  }

  // Fork the volume's history while it is offline. Mount only one copy at a time.
  try files.copyItem(atPath: "A.dmg", toPath: "duplicate.dmg")
  for image in ["A.dmg", "duplicate.dmg"] {
    try withImage(image, at: "A") {
      try observe("mount \(image)", "A/moved/copy")
      try files.createDirectory(atPath: "A/independent", withIntermediateDirectories: false)
      try observe("created independently on \(image)", "A/independent")
    }
  }
}

let scratch = FileManager.default.temporaryDirectory.appending(path: "ryoiki-\(UUID())")
do {
  let files = FileManager.default
  try files.createDirectory(
    at: scratch, withIntermediateDirectories: false,
    attributes: [.posixPermissions: 0o700])
  guard files.changeCurrentDirectoryPath(scratch.path) else {
    throw ProbeError("Cannot enter scratch directory")
  }
  print("Scratch directory: \(files.currentDirectoryPath)")

  try probe()

  for image in ["A.dmg", "B.dmg", "duplicate.dmg"] { try files.removeItem(atPath: image) }
  guard chdir("/") == 0, rmdir(scratch.path) == 0 else { throw ProbeError("Cleanup failed") }
} catch {
  fputs("\(error)\nCheck for remaining images and mounts in \(scratch.path)\n", stderr)
  exit(1)
}
