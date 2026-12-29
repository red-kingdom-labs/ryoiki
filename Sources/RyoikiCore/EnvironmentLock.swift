// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import System

/// Keep the lock independent of SQLite connections. A wait or a runtime callback
/// can outlast the registry file checks made by any earlier connection.
struct RegistryDirectory {
  private let directory: FilePath

  init(_ directory: FilePath, create: Bool = false) throws {
    guard let path = try RegistryDatabase.privateDirectory(directory, create: create) else {
      throw RegistryError("The environment registry is missing.")
    }
    self.directory = path
  }

  func transaction<Result>(
    _ access: RegistryDatabase.Access, _ body: (RegistryDatabase) throws -> Result
  ) throws -> Result {
    guard let db = try RegistryDatabase(directory: directory, access: access) else {
      throw RegistryError("The environment registry is missing.")
    }
    return try db.transaction { try body(db) }
  }

  /// The registry reserves this pair for one UUID, even after a move or detachment.
  /// Acquire it before starting a transaction, including on the first registration.
  func withEnvironmentLock<Result>(
    for identity: WorkspaceIdentity, onContention: () throws -> Void, _ body: () throws -> Result
  ) throws -> Result {
    let path = directory.appending("\(identity.volumeID)-\(identity.fileID).lock")
    let openFlags = O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK
    let fd = path.withPlatformString { open($0, openFlags, 0o600) }
    guard fd >= 0 else { throw RegistryError("Cannot open environment lock at \(path).") }

    // Never unlink the file. A waiter may already have this inode open.
    defer { close(fd) }

    func verifyLockFile() throws {
      var opened = stat()
      guard fstat(fd, &opened) == 0,
        let named = try RegistryDatabase.privateItem(path, type: S_IFREG),
        named.st_dev == opened.st_dev, named.st_ino == opened.st_ino
      else { throw RegistryError("Cannot verify environment lock at \(path).") }
    }

    try verifyLockFile()
    var lockFlags = LOCK_EX | LOCK_NB
    while flock(fd, lockFlags) != 0 {
      if errno == EINTR { continue }
      guard errno == EWOULDBLOCK, lockFlags & LOCK_NB != 0 else { throw Errno(rawValue: errno) }
      try onContention()
      lockFlags = LOCK_EX
    }

    try verifyLockFile()
    return try body()
  }
}
