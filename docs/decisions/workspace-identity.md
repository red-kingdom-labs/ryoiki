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
root, even beneath a familiar path.

Limit automatic reuse to the startup Data volume. This assumes that the
Mac's writable system data and private registry share one continuous
history. A separately mounted volume can be exchanged for a copy while
the registry stays in place. Require confirmation on those volumes even
at the same path.

Apply the following rules in order. These are proposed registry decisions.
Configuration, data ownership, and live resource checks still have to pass.

| Evidence | Action |
| --- | --- |
| Missing or unreliable identifiers, unsupported volume, unreadable evidence, changing root, duplicate volume UUIDs, known ID reuse or rollback, or conflicting claims | **Refuse attachment.** Preserve all records and data. Resolve the conflict before retrying. In a swap of two registered roots, neither path wins. |
| One active owner, matching pair and physical path, both verifications on the startup Data volume, no contrary history | **Reuse** its environment UUID and data. Symlink entry and replacing the contents in place qualify. |
| Exactly one matching pair, with a changed path, a detached owner, or a volume outside the automatic reuse policy | **Reconcile.** Show the environment UUID and both paths. Require explicit confirmation before updating the binding. |
| A reliable new pair with no owner | **Start fresh** on explicit provisioning with a new UUID and separate data. This covers copies, directory clones, cross-volume moves and replacements, once the old path claim and any live use have been resolved. |

For a suspected move, check the former location. A missing name alone
cannot distinguish a move from deletion. Verify that the expected volume
is present and the old name is absent or has a different, nonconflicting
occupant. An inaccessible location, an offline volume, or a second live
root claiming the pair blocks reconciliation.

If only the path matches a record, resolve any live use before detaching
that claim. Keep the old environment discoverable by UUID for explicit
recovery or cleanup. A replacement never takes the former occupant's data.

## Alternatives

**Path only** selects a replacement and follows the wrong owner through
a swap. It also loses a renamed root. **File ID only** conflates volumes.
In this run the cross-volume move kept the number 16. **Pair only** can
find a moved directory but silently accepts a changed location, including
a conflicting one. **Content matching** makes ordinary edits disruptive
and mistakes copies for their source.

## Consequences

- Keep a random environment UUID as the durable primary key. Store the
  volume UUID, the full unsigned file ID (for example, as an eight-byte
  SQLite BLOB), and the last verified path bytes. Avoid global case
  folding. Record whether the binding was verified on the startup Data
  volume and whether it remains active. Enforce one active owner per
  pair and per physical path. A detached record keeps its last evidence
  without reserving that path forever.
- Lookup stays read-only. A missing configuration at a registered root or
  an uncertain lookup must stop discovery before it selects a parent.
  Only explicit provisioning or reconciliation can establish a binding.
  Recheck both indexes in a transaction, keep the root open and verify the
  path still names that directory immediately before use. Roll back on
  disagreement. A database transaction cannot prevent a filesystem rename.
- Distinguish losing sight of a directory from observing its deletion.
  Record evidence of deletion, rollback, or ID reuse so a later match
  cannot silently clear it. An **undetected** rollback or
  substitution of a trusted volume can still fool all three checks.
  If that risk is unacceptable, require independent authorization before
  reattaching data. No additional comparison of these fields can resolve it.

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
| `A/copy 21` | Indistinguishable from an exact match. With a recorded deletion, block automatic reuse. |
| `A/moved/copy 21` | Looks like a move. Require reconciliation. If a distinct root at the old path still claims 21, refuse. |

Also test two owners claiming the same pair, a failed old-path lookup
and missing capability bits. Each should leave the registry unchanged.
This run did not exercise a reboot, snapshot rollback, simultaneous
mounts of duplicate volumes, network shares, other filesystems or races
with another process.

## Addendum: Formal verification

The registry decision table and ownership invariants are small, pure,
and high-stakes enough to verify formally (for example, in Lean 4)
before or alongside the Swift registry implementation.

### Scope and trust boundary

Formal verification can exhaustively prove properties of the **decision
policy and registry state machine**. It cannot prove macOS or APFS
kernel behavior, nor can it catch an undetected rollback of a trusted
volume; those remain empirical assumptions backed by the probe above.
It also cannot catch Swift or SQLite coding bugs unless the verified
model is connected back to the implementation under test.

### Architecture for verifiability

1. **Keep the Swift policy core pure.** Separate Darwin syscalls and
   SQLite I/O from a pure decision function
   `decide(registry, observation) -> Decision` over explicit value types
   (observed pair, physical path, startup-volume flag, capability and
   stability checks, former-location check, and matching records).
2. **Formalize the policy and transitions in Lean 4.** Mirror the pure
   `decide` function and the registry write operations (`provision`,
   `reconcile`, `detach`, `recordAdverseHistory`) as an executable spec
   and prove the safety theorems below.
3. **Bridge the spec to Swift via differential testing.** Emit generated
   edge-case scenarios and expected decisions from the verified spec as
   JSON fixtures, and assert in `swift test` that the Swift policy core
   matches on every fixture. Pair this with stateful property-based
   tests against real SQLite.
4. **Model filesystem/database races separately (optional).** Because
   a database transaction cannot prevent a concurrent `rename`,
   `RENAME_SWAP`, or delete/recreate, a bounded model checker such as
   TLA+ or Quint is better suited than Lean for checking interleavings
   across lookup, transaction commit, and open-fd path verification.

### Core theorems and invariants to prove

- **Non-startup volume policy:** Any observation with
  `onStartupDataVolume = false` never produces `reuse`.
- **No inheritance on replacement:** Any observation whose
  `(volumeUUID, fileID)` pair has no matching record never produces
  `reuse` or `reconcile` for an existing environment.
- **Move confirmation:** Any matching pair whose physical path differs
  from `lastVerifiedPath` never produces `reuse`, and produces `refuse`
  whenever the former-location check is blocked.
- **Adverse history memory:** Any matching record with recorded
  deletion, rollback, or ID reuse never produces `reuse`.
- **Swap safety:** Whenever the observed pair matches one record and
  the observed path has a different active owner, the result is
  `refuse` (neither path wins).
- **Determinism and totality:** Every valid observation maps to exactly
  one unambiguous decision without overlapping branches.
- **Registry uniqueness invariant:** Every mutating transition preserves
  at most one active owner per `(volumeUUID, fileID)` pair and at most
  one active owner per physical path.

### Boundary questions to settle before writing the proof

Formalizing the table above requires making two boundaries explicit:

1. **Replacement at an active path:** When a new `(volumeUUID, fileID)`
   pair appears at a path that still has an active record, should
   `decide` return `refuse` until the old claim is detached explicitly,
   or return a distinct outcome (for example,
   `startFreshAfterDetach(oldEnv)`) that gates provisioning on resolving
   live use and detaching the former owner?
2. **Reappearance after observed deletion:** When a `(volumeUUID, fileID)`
   pair with a recorded deletion reappears, should `decide` always
   `refuse` (treating it as suspected ID reuse or rollback), or permit
   explicit `reconcile` with a warning?
