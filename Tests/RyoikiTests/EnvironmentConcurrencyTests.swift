// Copyright 2026 Red Kingdom Labs LLC
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import System
import Testing

@testable import RyoikiCore

// Swift Testing can pass the disposable registry path into subprocesses starting in Swift 6.3.
#if compiler(>=6.3)
  // Each scenario needs several subprocesses alive at once. Limit concurrent
  // scenarios so the test runner can always schedule the parent driving them.
  @Suite(.serialized)
  final class EnvironmentConcurrencyTests {
    private let sandbox: FilePath
    private let registry: EnvironmentRegistry
    private let root: FilePath
    private let files = FileManager.default

    init() throws {
      sandbox = try makeTemporaryDirectory()
      registry = EnvironmentRegistry(directory: sandbox.appending("registry"))
      root = sandbox.appending("project")
      try configure(root)
    }

    deinit {
      try? files.removeItem(atPath: sandbox.string)
    }

    private func configure(_ path: FilePath) throws {
      try files.createDirectory(atPath: path.string, withIntermediateDirectories: false)
      try Data().write(to: URL(filePath: path.appending("ryoiki.toml").string))
    }

    private func owner(at path: FilePath) throws -> EnvironmentRecord {
      try #require(try registry.lookup(at: path).automaticOwner(at: path))
    }

    @Test func simultaneousRegistrationAndIndependentProgress() async throws {
      let alias = sandbox.appending("alias")
      let sibling = sandbox.appending("sibling")
      try files.createSymbolicLink(atPath: alias.string, withDestinationPath: root.string)
      try configure(sibling)

      let first = Worker(root, name: "first")
      let second = Worker(alias, name: "second")
      let other = Worker(sibling, name: "other")
      async let firstRun: Void = first.run()
      async let secondRun: Void = second.run()
      try await first.wait(for: "ready")
      try await second.wait(for: "ready")
      try first.signal("start")
      try second.signal("start")

      let response = try await first.wait(for: "response")
      let (holder, waiter) = response == "waiting" ? (second, first) : (first, second)
      try await #require(waiter.wait(for: "response") == "waiting")
      let entered = try await holder.wait(for: "response")
      let original = try owner(at: root)
      try #require(entered == "initialize \(original.id)")

      // A sibling must finish while both the holder and the waiter are still blocked.
      try other.signal("start")
      try other.signal("release")
      try await other.run()
      let independent = try owner(at: sibling)
      #expect(independent.id != original.id)

      try holder.signal("release")
      try await #require(waiter.wait(for: "acquired") == "reuse \(original.id)")
      try waiter.signal("release")
      _ = try await (firstRun, secondRun)
      #expect(try owner(at: root) == original)
      #expect(try owner(at: sibling) == independent)
      #expect(try registry.record(id: original.id) == original)
      #expect(try registry.record(id: independent.id) == independent)
    }

    enum ChangeWhileWaiting: CaseIterable {
      case none, workspace, lockFile, missingConfig, linkedConfig

      var expectedError: String? {
        switch self {
        case .none: nil
        case .workspace: "Workspace changed"
        case .lockFile: "Cannot verify environment lock"
        case .missingConfig, .linkedConfig: "Expected a readable regular configuration"
        }
      }
    }

    @Test(arguments: ChangeWhileWaiting.allCases)
    func interruptedHolderReleasesWaiter(_ change: ChangeWhileWaiting) async throws {
      let holder = Worker(root, name: "holder")
      let waiter = Worker(root, name: "waiter")
      try holder.signal("start")
      async let holderRun: Void = holder.run(interrupt: true)
      let entered = try await holder.wait(for: "response")
      let original = try owner(at: root)
      try #require(entered == "initialize \(original.id)")

      try waiter.signal("start")
      async let waiterRun: Void = waiter.run(expectedError: change.expectedError)
      try await #require(waiter.wait(for: "response") == "waiting")

      let moved = sandbox.appending("moved")
      switch change {
      case .none:
        break
      case .workspace:
        try files.moveItem(atPath: root.string, toPath: moved.string)
        try configure(root)
      case .lockFile:
        let identity = original.identity
        let lock = sandbox.appending("registry/\(identity.volumeID)-\(identity.fileID).lock")
        try files.moveItem(atPath: lock.string, toPath: sandbox.appending("old.lock").string)
        try #require(
          files.createFile(
            atPath: lock.string, contents: Data(), attributes: [.posixPermissions: 0o600]))
      case .missingConfig, .linkedConfig:
        let config = root.appending("ryoiki.toml")
        let saved = sandbox.appending("original.toml")
        try files.moveItem(atPath: config.string, toPath: saved.string)
        if change == .linkedConfig {
          try files.createSymbolicLink(atPath: config.string, withDestinationPath: saved.string)
        }
      }

      try holder.signal("release")
      try waiter.signal("release")
      _ = try await (holderRun, waiterRun)

      #expect(try registry.record(id: original.id) == original)
      let resource = sandbox.appending(original.id.uuidString)
      if change == .none {
        let action = try await waiter.wait(for: "acquired")
        #expect(action == "initialize \(original.id)")
        #expect(files.fileExists(atPath: resource.string))
        #expect(try owner(at: root) == original)
      } else {
        #expect(!waiter.exists("acquired"))
        #expect(!files.fileExists(atPath: resource.string))
      }
      if change == .workspace {
        #expect(try registry.lookup(at: moved) == .reconcile(original))
        #expect(try registry.lookup(at: root) == .refuse(.claimedPath(original.id)))
      }
    }

    @Test(arguments: [false, true])
    func queuedProvisioningHonorsCommittedChanges(detach: Bool) async throws {
      let original = try registry.provision(at: root)
      let holder = Worker(root, name: "holder")
      async let running: Void = holder.holdLock(during: detach ? .detach : .deletion)
      try await holder.wait(for: "locked")

      let waiter = EnvironmentRegistry(directory: sandbox.appending("registry")) {
        try holder.signal("release")
      }
      let error = try #require(throws: RegistryError.self) {
        try waiter.withProvisionedEnvironment(at: root) { _ -> Void in
          Issue.record("The waiter ignored the committed ownership change")
        }
      }
      try await running
      let expected = detach ? "requires reconciliation" : "recorded evidence of deletion"
      #expect(error.description.contains(expected))
      let current = try #require(try registry.record(id: original.id))
      #expect(current.active == !detach)
      #expect(current.adverseHistory == (detach ? [] : .deletion))
    }

    @Test(arguments: [false, true])
    func queuedReconciliationChecksDestinationAndOwner(replace: Bool) async throws {
      let holder = Worker(root, name: "holder")
      let original = try registry.provision(at: root)
      async let running: Void = holder.holdLock(during: replace ? .provision : .detach)
      try await holder.wait(for: "locked")
      let moved = sandbox.appending("moved")
      try files.moveItem(atPath: root.string, toPath: moved.string)

      let writer = EnvironmentRegistry(directory: sandbox.appending("registry")) {
        if replace {
          try FileManager.default.moveItem(
            atPath: moved.string, toPath: original.lastVerifiedPath.string)
          try FileManager.default.copyItem(
            atPath: original.lastVerifiedPath.string, toPath: moved.string)
        }
        try holder.signal("release")
      }
      #expect(throws: RegistryError.self) {
        try writer.reconcile(original, at: moved) {
          Issue.record("Live-use check ran on a stale confirmation")
        }
      }
      try await running
      #expect(holder.exists("release"))
      let stored = try #require(try registry.record(id: original.id))
      #expect(stored.active == replace)
      #expect(stored.lastVerifiedPath == root)
    }

    enum Mutation: CaseIterable { case detach, reconcile, deletion }

    @Test func queuedDetachChecksForResourcesCreatedByProvisioning() async throws {
      struct StillInUse: Error {}
      let holder = Worker(root, name: "holder")
      try holder.signal("start")
      async let running: Void = holder.run()
      try await holder.wait(for: "response")
      let original = try owner(at: root)
      let resource = sandbox.appending(original.id.uuidString)
      try #require(!files.fileExists(atPath: resource.string))

      let writer = EnvironmentRegistry(directory: sandbox.appending("registry")) {
        try holder.signal("release")
      }
      #expect(throws: StillInUse.self) {
        try writer.detach(original) {
          if self.files.fileExists(atPath: resource.string) { throw StillInUse() }
        }
      }
      try await running
      #expect(try owner(at: root) == original)
    }

    @Test(arguments: Mutation.allCases)
    func lifecycleChangesWaitForProvisioning(_ mutation: Mutation) async throws {
      let holder = Worker(root, name: "holder")
      try holder.signal("start")
      async let running: Void = holder.run(interrupt: true)
      try await holder.wait(for: "response")
      let original = try owner(at: root)

      // Let the holder exit only once the mutation observes its lock.
      let writer = EnvironmentRegistry(directory: sandbox.appending("registry")) {
        try holder.signal("release")
      }
      switch mutation {
      case .detach:
        try writer.detach(original, resolveLiveUse: {})
        #expect(try registry.record(id: original.id)?.active == false)
      case .reconcile:
        let moved = sandbox.appending("moved")
        try files.moveItem(atPath: root.string, toPath: moved.string)
        let updated = try writer.reconcile(original, at: moved, resolveLiveUse: {})
        #expect(try owner(at: moved) == updated)
        #expect(updated.id == original.id)
      case .deletion:
        try writer.recordAdverseHistory(.deletion, for: original.id)
        #expect(try registry.lookup(at: root) == .refuse(.adverseHistory(original.id)))
      }
      #expect(holder.exists("release"))
      try await running
    }

    /// Each worker runs in its own process. Files outside the workspace form a barrier
    /// and report actual lock contention, so ordering never depends on a fixed delay.
    private struct Worker: Codable, Sendable {
      let root: FilePath
      let name: String
      var sandbox: FilePath { root.removingLastComponent() }

      init(_ root: FilePath, name: String) {
        self.root = root
        self.name = name
      }

      func run(interrupt: Bool = false, expectedError: String? = nil) async throws {
        let expected: ExitTest.Condition = interrupt ? .signal(SIGKILL) : .success
        _ = try await #require(processExitsWith: expected) {
          [worker = self as Worker, interrupt, expectedError] in
          // Also bound a blocked system call if the lock implementation regresses.
          alarm(15)
          if let expectedError {
            let error = try #require(throws: RegistryError.self) {
              try worker.provision(interrupt: false)
            }
            #expect(error.description.contains(expectedError))
          } else {
            try worker.provision(interrupt: interrupt)
          }
        }
      }

      enum Operation: Codable { case provision, detach, deletion }

      func holdLock(during operation: Operation) async throws {
        _ = try await #require(processExitsWith: .success) { [worker = self as Worker, operation] in
          alarm(15)
          let directory = worker.sandbox.appending("registry")
          let registry = EnvironmentRegistry(directory: directory)
          let original = try #require(
            try registry.lookup(at: worker.root).automaticOwner(at: worker.root))
          func hold() throws {
            try worker.signal("locked")
            while !worker.exists("release") { usleep(1000) }
          }

          switch operation {
          case .provision:
            // The source returns to its original location before provisioning completes.
            try registry.withProvisionedEnvironment(at: worker.root) { _ in try hold() }
          case .detach:
            try registry.detach(original, resolveLiveUse: hold)
          case .deletion:
            // History updates have no runtime callback. Pause between the same
            // lock acquisition and SQLite write to put the waiter in the queue.
            let store = try RegistryDirectory(directory)
            func unexpectedContention() throws {
              throw RegistryError("The holder must acquire the lock first.")
            }
            try store.withEnvironmentLock(
              for: original.identity, onContention: unexpectedContention
            ) {
              try hold()
              try store.transaction(.write) { db in
                try db.recordAdverseHistory(.deletion, id: original.id)
              }
            }
          }
        }
      }

      private func provision(interrupt: Bool) throws {
        let registry = EnvironmentRegistry(directory: sandbox.appending("registry")) {
          try signal("response", "waiting")
        }
        try signal("ready")
        while !exists("start") { usleep(1000) }

        try registry.withProvisionedEnvironment(at: root) { owner in
          // Model inspection and initialization of a runtime resource under the lock.
          let resource = URL(filePath: sandbox.appending(owner.id.uuidString).string)
          let initialized = FileManager.default.fileExists(atPath: resource.path)
          let action = initialized ? "reuse" : "initialize"
          try signal(exists("response") ? "acquired" : "response", "\(action) \(owner.id)")
          while !exists("release") { usleep(1000) }
          if interrupt {
            raise(SIGKILL)
            // Signal delivery can be asynchronous. Stay inside the critical section.
            pause()
            return
          }
          if !initialized { try Data().write(to: resource, options: .withoutOverwriting) }
        }
      }

      func exists(_ event: String) -> Bool {
        FileManager.default.fileExists(atPath: sandbox.appending("\(name)-\(event)").string)
      }

      func signal(_ event: String, _ message: String = "") throws {
        let path = sandbox.appending("\(name)-\(event)")
        try Data(message.utf8).write(to: URL(filePath: path.string), options: .atomic)
      }

      @discardableResult
      func wait(for event: String) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(5)
        while !exists(event), ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(5))
        }
        try #require(exists(event), "Timed out waiting for \(name) to report \(event)")
        return try String(
          contentsOfFile: sandbox.appending("\(name)-\(event)").string, encoding: .utf8)
      }
    }
  }
#endif
