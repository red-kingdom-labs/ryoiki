# Ryoiki roadmap

## Day 1 — Disposable workspaces

Most agent workspaces are short-lived. A developer should be able to create
an isolated environment, use it for one task, and discard it without
disturbing another workspace.

The physical workspace directory owns the environment. A private registry
on the Mac associates the directory with an environment UUID. Track the
persistent data independently of the container so it can survive a rebuild
or a workspace move. Removing the directory leaves the data discoverable by
UUID until someone explicitly removes it.

## Day 2 — Restore

**Restore is a required follow-up to the first release.** A team with a
complex stack should be able to prepare and seed a development database
once, then give each agent an independent copy in a fresh workspace.

Reattaching an environment transfers its existing UUID and data to another
workspace. Restore gives the destination a new UUID and its own writable
data. The source stays available for reuse.

### Acceptance scenario

1. Prepare a baseline environment with a recognizable set of seed records.
2. Restore that baseline into two fresh workspaces. Both see the records
   without repeating the expensive seed step.
3. Run a migration in one workspace and reset the database in the other.
   Neither operation changes the baseline or the sibling's data.
4. Destroy either restored environment. The other keeps working, and a
   third workspace can still restore from the original baseline.

### Design questions

- How do we capture a consistent baseline across all services?
- Which setup steps carry over with the data, and which must run again for
  the destination's revision?
- How do we keep credentials and workspace-specific settings out of copies?

The command syntax and storage mechanism are open.
