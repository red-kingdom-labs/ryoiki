// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

extension WorkspaceRegistry {
    /// Keep the verified owner's lock through the caller's lifecycle decision.
    /// The nonescaping inspection closure rechecks the same resources without
    /// taking the workspace lock again or creating a missing container.
    /// Only startup supplies an environment. Lookup never reserves or repairs resources.
    func withContainer<Result>(
        for workspace: Workspace,
        preparing environment: ProjectConfiguration.Environment? = nil,
        using runtime: any PreparationRuntime,
        _ body: (String, ContainerState, () throws -> ContainerState) throws -> Result,
    ) throws -> Result {
        try withWorkspace(workspace, access: environment == nil ? .existing : .registerIfNeeded) { owner in
            try verifySource(workspace.root)
            let saved = try withStore(create: false) { try $0.resources(for: owner) }
            let record = saved ?? EnvironmentResources(owner: owner, token: UUID(), source: workspace.root.path)
            guard !record.rejected else {
                throw WorkspaceIdentityError.refused("A previous build of \(record.tag) failed workspace validation.")
            }
            guard record.source == workspace.root.path else {
                throw WorkspaceIdentityError.refused(
                    "Stale source for \(record.id). Recorded \(record.source), now \(workspace.root.path).",
                )
            }
            if let environment {
                try runtime.validate(record.specification(environment))
            }
            var preparation = ContainerPreparation(
                workspace: workspace, registry: self, runtime: runtime, record: record,
            )
            let state = try preparation.resolve(environment, reserved: saved != nil)
            return try body(record.id, state) {
                try preparation.currentState(environment, reserved: saved != nil || environment != nil)
            }
        }
    }
}

private struct ContainerPreparation {
    let workspace: Workspace
    let registry: WorkspaceRegistry
    let runtime: any PreparationRuntime
    var record: EnvironmentResources

    private struct Inventory {
        let image: String?
        let volume: VolumeIdentity?
        let container: ObservedContainer?
    }

    /// After a failed command, only a complete observation can distinguish a
    /// missing resource from an operation which succeeded before the caller died.
    private func inspect(_ environment: ProjectConfiguration.Environment?) throws -> Inventory {
        let container = try runtime.container(record.id)
        let image = try runtime.image(record.tag)
        let volume = try runtime.volume(record.volumeName)
        guard image == nil || image?.token == record.label,
              record.digest == nil || image?.value == record.digest
        else {
            throw WorkspaceIdentityError.refused("Missing or conflicting image \(record.tag).")
        }
        guard volume == nil || (record.digest != nil && volume?.token == record.label),
              record.volume == nil || volume?.value == record.volume
        else {
            throw WorkspaceIdentityError.refused("Missing or conflicting data volume \(record.volumeName).")
        }
        if let container {
            try record.verify(container, environment: environment)
        }
        return Inventory(image: image?.value, volume: volume?.value, container: container)
    }

    func currentState(_ environment: ProjectConfiguration.Environment?, reserved: Bool) throws -> ContainerState {
        let inventory = try inspect(environment)
        try revalidate(environment, reserved: reserved)
        return inventory.container?.state ?? .missing
    }

    mutating func resolve(_ environment: ProjectConfiguration.Environment?, reserved: Bool) throws -> ContainerState {
        var inventory = try inspect(environment)
        try revalidate(environment, reserved: reserved)
        if let container = inventory.container {
            return container.state
        }
        guard let environment else { return .missing }

        try ensureImage(environment, inventory: &inventory, reserved: reserved)
        if record.volume == nil {
            if inventory.volume == nil {
                try runtime.createVolume(record.volumeName, token: record.label)
                inventory = try inspect(environment)
                try revalidate(environment)
            }
            guard let volume = inventory.volume else {
                throw WorkspaceIdentityError.refused("Cannot confirm data volume \(record.volumeName).")
            }
            try registry.withStore(create: false) { try $0.recordVolume(volume, for: record) }
            record.volume = volume
        }

        // A named mount can implicitly create a volume. Only request the mount
        // after confirming the explicit volume and its original identity.
        try runtime.create(record.specification(environment))
        let created = try inspect(environment)
        try revalidate(environment)
        guard created.container?.state == .stopped else {
            throw WorkspaceIdentityError.refused("Expected a stopped container after creating \(record.id).")
        }
        return .stopped
    }

    private mutating func ensureImage(
        _ environment: ProjectConfiguration.Environment, inventory: inout Inventory, reserved: Bool,
    ) throws {
        guard record.digest == nil else { return }
        let file = try containerfile(environment.containerfile)
        if reserved {
            guard record.buildFile == file else {
                throw WorkspaceIdentityError.refused("Containerfile changed for pending build of \(record.tag).")
            }
        } else {
            record.buildFile = file
            try registry.withStore(create: false) { try $0.reserve(record) }
        }
        if inventory.image == nil {
            // A timed-out command may have published its tag. Check the workspace
            // even on command failure before allowing a retry to adopt the image.
            let result = Result {
                try runtime.build(context: record.source, file: file, tag: record.tag, token: record.label)
                return try inspect(environment)
            }
            do {
                guard try containerfile(environment.containerfile) == file else {
                    throw WorkspaceIdentityError.refused("Containerfile changed during build at \(file).")
                }
                try revalidate(environment)
            } catch {
                try registry.withStore(create: false) { try $0.rejectBuild(record) }
                throw error
            }
            inventory = try result.get()
        }
        guard let digest = inventory.image else {
            throw WorkspaceIdentityError.refused("Build did not produce \(record.tag).")
        }
        try registry.withStore(create: false) { try $0.recordImage(digest, for: record) }
        record.digest = digest
    }

    /// A build can take minutes. The UUID lock excludes competing Ryoiki
    /// commands, but cannot prevent an external rename or metadata change.
    private func revalidate(_ environment: ProjectConfiguration.Environment?, reserved: Bool = true) throws {
        if let environment, try ProjectConfiguration.load(for: workspace).environment != environment {
            throw WorkspaceIdentityError.refused("Environment configuration changed at \(record.source).")
        }
        try registry.withStore(create: false) { store in
            let pairing = try WorkspaceVerifier().verify(workspace, claims: store.claims())
            guard pairing.newMarker == nil, pairing.identity.id == record.owner,
                  try store.resources(for: record.owner) == (reserved ? record : nil)
            else {
                throw WorkspaceIdentityError.refused("Owner or resources changed at \(record.source).")
            }
        }
    }

    private func containerfile(_ relative: String) throws -> String {
        let path = record.source + "/" + relative
        let invalid = WorkspaceIdentityError
            .refused("Expected a regular Containerfile inside \(record.source) at \(path).")
        guard let resolved = realpath(path, nil) else { throw invalid }
        defer { free(resolved) }
        var info = stat()
        guard let file = String(validatingCString: resolved),
              file.utf8.starts(with: (record.source + "/").utf8),
              lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw invalid }
        return file
    }
}
