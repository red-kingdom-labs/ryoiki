// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import RyoikiCore
import Testing

@Test(.enabled(if: ProcessInfo.processInfo.environment["RYOIKI_TEST_CONTAINER"] == "1"))
func disposableContainer() throws {
  let container = LinuxContainer(id: UUID())
  try #require(container.inspect() == .missing)

  // Reinspect even if creation or startup failed after changing the service's state.
  defer {
    let name = "ryoiki-\(container.id.uuidString.lowercased())"
    do {
      try container.stop()
      try container.remove()
      let state = container.inspect()
      #expect(state == .missing, "Check cleanup of \(name). Observed \(state).")
    } catch {
      Issue.record("Check cleanup of \(name). \(error)")
    }
  }

  try container.create(image: "docker.io/library/alpine:3.22", arguments: ["sleep", "120"])
  try #require(container.inspect() == .stopped)
  try container.start()
  try #require(container.inspect() == .running)
  try container.stop()
  try #require(container.inspect() == .stopped)
}
