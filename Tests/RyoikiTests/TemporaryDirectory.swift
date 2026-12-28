// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import System
import Testing

func makeTemporaryDirectory() throws -> FilePath {
  let directory = URL.temporaryDirectory.appending(
    component: UUID().uuidString, directoryHint: .isDirectory
  )
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

  // macOS often exposes the temporary directory through the /var symlink.
  let values = try directory.resourceValues(forKeys: [.canonicalPathKey])
  return FilePath(try #require(values.canonicalPath))
}
