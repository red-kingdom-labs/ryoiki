# When can a workspace reuse its data?

## Context

A workspace's physical root owns its environment. Editing every file inside
that directory should preserve its database. Creating another directory at
the same path must never grant access by name alone.

**Even a matching volume UUID, directory file ID, and physical path cannot
prove continuity across copies of a volume.** In the [macOS probe](#macos-probe),
two directories created independently on separate copies of a disk image
matched all three fields. Within one volume, a rename preserved the pair,
and a directory swap exchanged the IDs at two unchanged paths.

### What macOS promises

- [`volumeUUIDStringKey`](https://developer.apple.com/documentation/foundation/urlresourcekey/volumeuuidstringkey)
  provides the volume's persistent UUID or `nil` when unavailable.
- Darwin's [`getattrlist(2)`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/getattrlist.2)
  defines `ATTR_CMN_FILEID` as the 64-bit `stat.st_ino`. Its uniqueness
  applies within a mounted volume. Apple warns against persisting
  [Foundation's inode value](https://developer.apple.com/documentation/foundation/urlresourcekey/fileidentifierkey)
  across arbitrary mounts.
- Check the [volume format capabilities](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/attr.h)
  in both the `valid` and `capabilities` masks. `VOL_CAP_FMT_64BIT_OBJECT_IDS`
  identifies `ATTR_CMN_FILEID` as an object ID. `VOL_CAP_FMT_PERSISTENTOBJECTIDS`
  covers remounts. `VOL_CAP_FMT_PATH_FROM_ID` also promises that the
  filesystem doesn't recycle object IDs. Persistence alone is insufficient.
  These promises apply to a volume's own history.
- [Discovery](../../Sources/RyoikiCore/WorkspaceDiscovery.swift) uses
  `realpath` to resolve directory symlinks. A physical path tells us
  where to look again. Its occupant can change between two lookups.

## Decision

Use the **volume UUID and root directory file ID** to find a candidate.
Compare its **last verified physical path** with the current root and
check for competing claims by both pair and path. Never use the ID of
`ryoiki.toml` or the symlink used to enter the workspace.

Initially support local APFS volumes that report all three capabilities
above at registration and lookup. Verify the actual volume holding the
root, even beneath a familiar path. Read the volume attributes from the
open directory and check other local APFS mounts for a duplicate UUID.
Retry the mount list once if a mount disappears. For a volume mounted
under an unsearchable directory, use Disk Arbitration to check its device
UUID. A snapshot can have a different UUID from its backing volume, so
this fallback is restricted to ordinary volume devices. If identification
still fails, report the mount and stop.

Limit automatic reuse to the startup Data volume. This assumes that the
Mac's writable system data and private registry share one continuous
history. A separately mounted volume can be exchanged for a copy while
the registry stays in place. Require confirmation on those volumes even
at the same path.

Apply the following registry rules in order.
Configuration, data ownership, and live resource checks still have to pass.

| Evidence | Action |
| --- | --- |
| Missing or unreliable identifiers, unsupported volume, unreadable evidence, changing root, duplicate volume UUIDs, recorded deletion, known ID reuse or rollback, or conflicting claims | **Refuse attachment.** Preserve all records and data. Resolve the conflict before retrying. In a swap of two registered roots, neither path wins. |
| One active owner, matching pair and physical path, both verifications on the startup Data volume, no contrary history | **Reuse** its environment UUID and data. Symlink entry and replacing the contents in place qualify. |
| Exactly one matching pair, with a changed path, a detached owner, or a volume outside the automatic reuse policy | **Reconcile.** Show the environment UUID and both paths. Require explicit confirmation before updating the binding. |
| A reliable new pair with no owner | **Start fresh** on explicit provisioning with a new UUID and separate data. This covers copies, directory clones, cross-volume moves and replacements, once the old path claim and any live use have been resolved. |

For a suspected move, check the former location. A missing name alone
cannot distinguish a move from deletion. Verify that the expected volume
is present and the old name is absent or has a different, nonconflicting
occupant. An inaccessible location, an offline volume, or a second live
root claiming the pair blocks reconciliation. A case-only rename can leave
the old spelling usable. If both names open the same directory without
following symlinks and give the same descriptor path, allow confirmation
of the rename. A symlink left at the former path cannot establish this.

### Replacement and deletion

**Refuse a replacement at an actively claimed path.** The caller must
resolve live use and explicitly detach the former owner or confirm its
move. Then provision the replacement separately with a new UUID. Combining
detachment with provisioning would allow a request for a new workspace to
change an unrelated owner's binding. Keep the old record discoverable by
UUID for recovery or cleanup.

After a swap, resolve live use and detach both owners before reconciling
each directory at its new path. A detached record still owns its pair
and history, but no longer reserves a path.

**Refuse a pair that reappears after a recorded deletion**, even if the
path matches and the user offers to reconcile. The pair now suggests
recycled IDs or a rolled-back volume. Confirming a location cannot establish
continuity in either case. Mere absence of a name never records deletion.
Detachment releases the path and retains the evidence against the pair.

## Alternatives

**Path only** selects a replacement and follows the wrong owner through
a swap. It also loses a renamed root. **File ID only** conflates volumes.
In this run the cross-volume move kept the number 16. **Pair only** can
find a moved directory but silently accepts a changed location, including
a conflicting one. **Content matching** makes ordinary edits disruptive
and mistakes copies for their source.

## Consequences

- Keep a random environment UUID as the durable primary key. Store the
  volume UUID, the full unsigned file ID as an eight-byte big-endian
  BLOB, and the last verified path bytes. Avoid global case folding.
  Record whether the binding was verified on the startup Data volume
  and whether it remains active. Reserve a pair across both active and
  detached records. A unique index reserves the exact path bytes only
  while active. Use `F_GETPATH` on the open directory to unify startup
  Data volume paths. Check other active claims against the filesystem
  inside the transaction so equivalent names cannot bypass a reservation,
  including after a volume change. Case-sensitive volumes can still
  distinguish names that differ only in case.
- Lookup stays read-only. A missing configuration at a registered root or
  an uncertain lookup must stop discovery before it selects a parent.
  Only explicit provisioning or reconciliation can establish a binding.
  Without a registry there are no claims to check. Otherwise, keep the root
  open with search permission, recheck both indexes in a transaction and
  verify the path still names that directory immediately before use. Roll
  back on disagreement. A database transaction cannot prevent a filesystem rename.
- Distinguish losing sight of a directory from observing its deletion.
  Record evidence of deletion, rollback, or ID reuse so a later match
  cannot silently clear it. An **undetected** rollback or
  substitution of a trusted volume can still fool all three checks.
  If that risk is unacceptable, require independent authorization before
  reattaching data. No additional comparison of these fields can resolve it.

### Registry storage

[Schema version 1](../../Sources/RyoikiCore/RegistryDatabase.swift) uses
SQLite's rollback journal. The private user directory has mode `0700`
and the database has mode `0600`. Read-only connections never create
the directory, initialize the schema or recover an interrupted write.
Every connection rejects a WAL header or stray `-wal` or `-shm` files
before querying. SQLite can replay a stale WAL beside a rollback-mode
database and update shared memory even from a read-only connection.
If a rollback journal needs recovery, lookup fails until a writer can
recover it.

Only [explicit provisioning](../../Sources/RyoikiCore/EnvironmentRegistry.swift)
can initialize an empty registry. Publish a complete schema with an atomic,
exclusive rename before attempting the first binding. A failed binding
leaves a readable empty registry. Treat a legacy zero-byte file as absent
only when no journal or sidecars exist.

Binding changes use `BEGIN EXCLUSIVE` to wait for other readers before
checking claims. Before commit, recheck the readable regular configuration
relative to the open root and verify the root again. Reconciliation and
detachment require the caller to supply a `resolveLiveUse` callback. The
registry checks the confirmed owner under the environment lock before
invoking it. The callback must check for live resources and either resolve
their use or throw. It runs outside SQLite transactions. The final write
transaction rechecks the owner and any destination evidence before changing
the binding.

### Concurrent operations

Registration, runtime provisioning, reconciliation, detachment and adverse
history updates share an [exclusive file lock](../../Sources/RyoikiCore/EnvironmentLock.swift)
in the private registry directory. The volume UUID and directory file ID
identify the lock before an environment UUID exists. Aliases and moves
retain that pair, and the registry reserves it even after detachment.
Each lock file has mode `0600`. Leave it in place so all waiters use the
same inode. Closing the descriptor or exiting the process releases the
lock. The descriptor closes on exec.

Pin the workspace before waiting. When only a UUID is available, read
the pair in a short transaction that allows other readers. Wait for the
environment lock outside SQLite. Open a freshly validated connection for
each transaction so a stale WAL restored during the wait or a live-use
check cannot hide recorded history. Read the current claims again in the
transaction that changes them.
The binding check verifies the pinned directory and configuration before
commit. Read-only discovery and status never acquire environment locks.

Use `withProvisionedEnvironment(at:_:)` for runtime work. When lookup
requires confirmation, pass the exact confirmed owner and destination to
`withProvisionedEnvironment(at:confirming:resolveLiveUse:_:)`. This keeps
the lock across reconciliation and runtime work. On a non-startup volume
every retry with an existing owner still requires confirmation.

The runtime callback runs after commit with only the environment lock
held. Inspect resources and initialize anything missing inside that
callback. If a process exits midway, the next caller finds the same UUID
and can check what completed.
The registry rechecks the directory before and after the callback. A
rename can still occur during the operation, so the runtime must also
verify the source at the point of attachment.

## macOS probe

From a checkout with [Xcode installed](../../README.md#build-and-test), run
the [standalone probe](../../scripts/WorkspaceIdentity.swift).

```sh
xcrun swift scripts/WorkspaceIdentity.swift
```

The probe uses a private temporary directory and `hdiutil` to create two
64 MiB images and an offline copy. It detaches the images and removes
the scratch directory on success. If interrupted, check the printed
directory for mounts and detach them before removing the images. It
never runs Ryoiki. Compare relationships between values across runs.
The UUIDs and allocation order can vary.

### Observed on 2026-12-28

Apple silicon (`arm64`), macOS 26.6.2 (25G83), Swift 6.4.4. All three
APFS volumes reported the three capabilities above as valid and set.
The format validity mask was `0x07ffffff` throughout.

| Volume | Format | Volume UUID | Format flags |
| --- | --- | --- | --- |
| Host scratch, `/System/Volumes/Data` | APFS | Withheld | `0x019b6edf` |
| A | APFS, case-insensitive | `8B65F496-7A51-4A83-978A-3866181C1628` | `0x009b6edf` |
| B | APFS, case-sensitive | `D63828EE-2AC8-4EE9-9EF8-0E70E0713773` | `0x009b6fdf` |

Each cell gives the physical path relative to the scratch directory and
the decimal directory ID. The first component identifies the volume above.
The probe reads `volumeUUIDString` and `stat.st_ino` after `realpath` and
cross-checks the source and destination UUIDs against `ATTR_VOL_UUID`.

| Operation in execution order | Before | After |
| --- | --- | --- |
| Enter through symlink `A/alias` and through `A/PROJECT` | `A/project 16` | Both resolve to `A/project 16` |
| Delete and recreate the only file, `ryoiki.toml`, with new contents | `A/project 16` | `A/project 16` |
| Rename on A | `A/project 16` | `A/moved 16` |
| Create a new directory at the old path and follow `A/alias` again | `A/moved 16` | Original `A/moved 16`, alias resolves to `A/project 20` |
| Atomically swap with `renamex_np(RENAME_SWAP)` | `A/project 20`, `A/moved 16` | `A/project 16`, `A/moved 20` |
| Copy with `FileManager.copyItem` and clone with `clonefile` | `A/project 16` | Original `A/project 16`, copy `A/copy 21`, clone `A/clone 23` |
| Remove and recreate the directory | `A/copy 21` | `A/copy 25` |
| Move the replacement into another parent on A | `A/copy 25` | `A/moved/copy 25` |
| Move with `FileManager.moveItem` to B | `A/project 16` | `B/project 16`, source gone |
| Detach A, copy its image, then mount each image in turn at A | `A/moved/copy 25` | `A/moved/copy 25` on both |
| Create the same new name independently after each mount | Absent on both | `A/independent 10026` on both, same UUID |

Before detaching, the probe repeatedly created, measured and removed
`repeated` at a fixed path on each test volume. The host loop ran before
image creation. Each loop compared every ID with **all** earlier IDs in
that loop, including nonadjacent ones.

| Volume | First ID | Last ID | Distinct / creations | Repeats |
| --- | --- | --- | --- | --- |
| Host scratch | 104053145 | 104063146 | 10,000 / 10,000 | 0 |
| A | 26 | 10025 | 10,000 / 10,000 | 0 |
| B | 18 | 10017 | 10,000 / 10,000 | 0 |

These finite runs provide no general bound on reuse. The collision at
`A/independent` occurred across two histories of the same image. Neither
filesystem had to recycle an ID.

### Simulated and untested cases

The probe prints two `SIMULATED` comparisons. In this run it substituted
the deleted directory's ID 21 for the replacement's ID 25 in memory. Use
these as fixtures for registry tests against an owner of `A/copy 21`.

| Injected observation | What the registry can tell |
| --- | --- |
| `A/copy 21` | Indistinguishable from an exact match. With a recorded deletion, refuse attachment. |
| `A/moved/copy 21` | Looks like a move. Require reconciliation. If a distinct root at the old path still claims 21, refuse. |

Also test two owners claiming the same pair, a failed old-path lookup
and missing capability bits. Each should leave the registry unchanged.
This run did not exercise a reboot, snapshot rollback, simultaneous
mounts of duplicate volumes, network shares, other filesystems or races
with another process.

## Addendum: Formal verification

The [Lean 4 model](../../verification/Registry.lean) checks the decision
policy and the four registry transitions. IDs and path bytes are represented
by numbers because the policy only compares them for equality. The model
takes filesystem reliability, alternate path spellings established by
the filesystem and the former-location check as inputs. It
assumes that transactions are atomic and that the database enforces its
uniqueness constraints.

The proofs cover the model. APFS behavior, concurrent renames, SQLite
and the Swift implementation remain outside that proof. A root can change
again after verification. A future runtime must revalidate before use.

### Reproducing the checks

Follow [Build and test](../../README.md#build-and-test) to install the Lean
version pinned in [mise.toml](../../mise.toml). From the repository root,
run the same proof check as CI.

```sh
mise run proofs
```

The task checks the proofs, treats Lean warnings (including `sorry`) as
errors, and compares the generated decisions with the checked-in
[fixtures](../../verification/decisions.json). A difference fails the check
and prints a diff without changing the fixtures. `mise run check` includes
this task.

`swift test` needs no Lean installation. It checks the
[Swift policy](../../Sources/RyoikiCore/RegistryPolicy.swift) against the
fixtures and exercises every three-operation sequence of provisioning,
detachment, reconciliation and recording deletion on a real SQLite registry.

### Properties checked in Lean

- **Non-startup volume policy:** Any observation with
  `onStartupDataVolume = false` never produces `reuse`.
- **No inheritance on replacement:** Any observation whose
  `(volumeUUID, fileID)` pair has no matching record never produces
  `reuse` or `reconcile` for an existing environment.
- **Move confirmation:** Any matching pair whose physical path differs
  from `lastVerifiedPath` never produces `reuse`, and produces `refuse`
  whenever the former-location check is blocked.
- **Adverse history memory:** Any matching record with recorded
  deletion, rollback, or ID reuse produces `refuse`.
- **Active claims and swaps** prevent attachment when a different pair
  owns the observed path or a verified alternate spelling. This applies
  even when the observed pair has no matching record.
- **Determinism and totality:** Every valid observation maps to exactly
  one unambiguous decision without overlapping branches.
- **Registry uniqueness invariant:** Every mutating transition preserves
  at most one active owner per `(volumeUUID, fileID)` pair and at most
  one active owner per physical path.
