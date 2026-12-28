// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import System

public enum WorkspaceDiscovery {
  static let configurationName = "ryoiki.toml"

  /// Finds the nearest workspace without reading configuration contents or registering a root.
  ///
  /// For each directory without a configuration entry, `isRegistered` receives its physical
  /// path. The read-only lookup returns true for a registered root and throws if the
  /// registration status is unknown. By default, it checks the local registry.
  public static func findRoot(
    from directory: FilePath = ".",
    isRegistered: (FilePath) throws -> Bool = EnvironmentRegistry().isRegistered
  ) throws -> FilePath {
    let start = try physicalPath(of: directory)
    var candidate = start

    repeat {
      if try hasReadableRegularFile(at: candidate.appending(configurationName)) {
        return candidate
      }

      if try isRegistered(candidate) {
        throw WorkspaceDiscoveryError.missingConfiguration(root: candidate)
      }
    } while candidate.removeLastComponent()

    throw WorkspaceDiscoveryError.notFound(startingAt: start)
  }

  static func physicalPath(of path: FilePath) throws -> FilePath {
    try path.withPlatformString { name in
      guard let resolved = realpath(name, nil) else {
        throw WorkspaceDiscoveryError.inaccessible(path, Errno(rawValue: errno))
      }
      defer { free(resolved) }

      return FilePath(platformString: resolved)
    }
  }

  static func hasReadableRegularFile(at path: FilePath) throws -> Bool {
    try path.withPlatformString { name in
      // A dangling symlink is an entry too. Only absence lets us try the parent.
      var info = stat()
      guard lstat(name, &info) == 0 else {
        let error = Errno(rawValue: errno)
        if error == .noSuchFileOrDirectory {
          return false
        }
        throw WorkspaceDiscoveryError.inaccessible(path, error)
      }

      guard info.st_mode & S_IFMT == S_IFREG else {
        throw WorkspaceDiscoveryError.notRegularFile(path)
      }

      guard access(name, R_OK) == 0 else {
        throw WorkspaceDiscoveryError.inaccessible(path, Errno(rawValue: errno))
      }

      return true
    }
  }
}

public enum WorkspaceDiscoveryError: Error, Equatable, CustomStringConvertible {
  case notFound(startingAt: FilePath)
  case missingConfiguration(root: FilePath)
  case notRegularFile(FilePath)
  case inaccessible(FilePath, Errno)

  public var description: String {
    let message =
      switch self {
      case .notFound(let start):
        "No workspace found. Expected ryoiki.toml in \(start) or one of its parents."
      case .missingConfiguration(let root):
        "Registered workspace at \(root) is missing ryoiki.toml."
      case .notRegularFile(let path):
        "Expected a regular file at \(path)."
      case .inaccessible(let path, let error):
        "Cannot access \(path) (\(error))."
      }
    return escapedDiagnostic(message)
  }
}
