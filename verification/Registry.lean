-- Copyright 2026 Red Kingdom Labs LLC
-- SPDX-License-Identifier: Apache-2.0

import Lean

-- At the policy boundary only equality matters for UUIDs and physical path bytes.
structure Record where
  id : Nat
  pair : Nat × Nat
  path : Nat
  startup : Bool
  active : Bool := true
  adverse : Bool := false
  deriving DecidableEq, Lean.ToJson

structure Observation where
  pair : Nat × Nat
  path : Nat
  startup : Bool
  reliable : Bool := true
  formerClear : Bool := false
  alternatePaths : List Nat := []
  deriving Lean.ToJson

inductive Decision where
  | refuse | startFresh | reconcile | reuse
  deriving DecidableEq, Lean.ToJson

abbrev Registry := List Record

def policy (candidates : Registry) (conflict : Bool) (o : Observation) : Decision :=
  if !o.reliable || conflict then .refuse else
  match candidates with
  | [] => .startFresh
  | [r] =>
    if r.adverse then .refuse
    else if r.path != o.path then
      if o.formerClear then .reconcile else .refuse
    else if r.active && r.startup && o.startup then .reuse
    else .reconcile
  | _ => .refuse

-- The filesystem supplies other recorded names that still resolve to this entry.
def conflictingClaim (o : Observation) (r : Record) : Bool :=
  r.active && (r.path == o.path || o.alternatePaths.contains r.path) && r.pair != o.pair

def decide (s : Registry) (o : Observation) : Decision :=
  policy (s.filter fun r => r.pair == o.pair)
    (s.any (conflictingClaim o)) o

theorem total_unique (s : Registry) (o : Observation) :
    ∃ d, decide s o = d ∧ ∀ other, decide s o = other → other = d :=
  ⟨decide s o, rfl, fun _ h => h.symm⟩

theorem non_startup (s : Registry) (c : Bool) (o : Observation) (h : o.startup = false) :
    policy s c o ≠ .reuse := by
  unfold policy
  split
  · simp
  split
  · simp
  · grind
  · simp

theorem no_inheritance (c : Bool) (o : Observation) :
    policy [] c o = .refuse ∨ policy [] c o = .startFresh := by
  unfold policy
  split <;> simp

theorem move (r : Record) (c : Bool) (o : Observation) (h : r.path ≠ o.path) :
    policy [r] c o ≠ .reuse ∧ (o.formerClear = false → policy [r] c o = .refuse) := by
  simp [policy, h]
  grind

theorem adverse (r : Record) (c : Bool) (o : Observation) (h : r.adverse = true) :
    policy [r] c o = .refuse := by
  simp [policy, h]

theorem claimed_path (s : Registry) (o : Observation) (r : Record) (hr : r ∈ s)
    (ha : r.active = true) (hp : r.path = o.path ∨ r.path ∈ o.alternatePaths)
    (hd : r.pair ≠ o.pair) :
    decide s o = .refuse := by
  have conflict : s.any (conflictingClaim o) = true :=
    List.any_eq_true.mpr ⟨r, hr, by simp [conflictingClaim, ha, hd, hp]⟩
  simp [_root_.decide, policy, conflict]

-- Model the database's primary key and two uniqueness constraints. Detached rows
-- still reserve their pair so a future match cannot bypass their history.
def compatible (a b : Record) : Bool :=
  a.id != b.id && a.pair != b.pair && !(a.active && b.active && a.path == b.path)

def uniqueOwners (s : Registry) := s.Pairwise fun a b => compatible a b = true

def commit (s : Registry) (r : Record) : Registry :=
  let rest := s.filter fun old => old.id != r.id
  if rest.all (compatible r) then r :: rest else s

inductive Write where
  | provision (fresh : Nat) (o : Observation)
  | reconcile (expected : Record) (o : Observation)
  | detach (expected : Record)
  | recordAdverseHistory (id : Nat)

def transition (s : Registry) : Write → Registry
  | .provision id o =>
    if decide s o == .startFresh && !s.any (fun r => r.id == id) then
      commit s { id, pair := o.pair, path := o.path, startup := o.startup }
    else s
  | .reconcile r o =>
    if s.contains r && r.pair == o.pair && decide s o == .reconcile then
      commit s { r with path := o.path, startup := o.startup, active := true }
    else s
  | .detach r =>
    if s.contains r then commit s { r with active := false } else s
  | .recordAdverseHistory id =>
    match s.find? (fun r => r.id == id) with
    | some r => commit s { r with adverse := true }
    | none => s

theorem commit_preserves (s : Registry) (r : Record) (h : uniqueOwners s) :
    uniqueOwners (commit s r) := by
  unfold commit
  dsimp only
  split
  next ok => exact List.pairwise_cons.mpr ⟨List.all_eq_true.mp ok, List.Pairwise.filter _ h⟩
  next => exact h

theorem transition_preserves (s : Registry) (w : Write) (h : uniqueOwners s) :
    uniqueOwners (transition s w) := by
  cases w <;> simp only [transition] <;> split <;> first | exact h | apply commit_preserves _ _ h

-- Generate the Swift differential tests without requiring Lean during swift test.
def main : IO Unit := do
  let a : Record := { id := 1, pair := (1, 21), path := 1, startup := true }
  let b : Record := { id := 2, pair := (1, 25), path := 2, startup := true }
  let root : Observation := { pair := a.pair, path := a.path, startup := true }
  let moved := { root with path := b.path, formerClear := true }
  let scenarios : List (Registry × Observation) := [
    ([], root), ([], { root with reliable := false }), ([a], root),
    ([a], { root with reliable := false }), ([a], { root with startup := false }),
    ([{ a with startup := false }], root), ([{ a with active := false }], root),
    ([a], moved), ([a], { moved with formerClear := false }), ([a], { moved with reliable := false }),
    ([a], { moved with alternatePaths := [a.path] }),
    ([a], { moved with pair := b.pair, alternatePaths := [a.path] }),
    ([{ a with active := false }], { moved with pair := b.pair, alternatePaths := [a.path] }),
    ([a], { root with pair := b.pair }), ([a], { root with pair := (2, 21), path := 2 }),
    ([{ a with active := false }], { root with pair := b.pair }),
    ([{ a with adverse := true }], root), ([{ a with adverse := true }], moved),
    ([a, b], moved), ([a, b], { root with pair := b.pair, formerClear := true }),
    ([a, { b with pair := a.pair }], root), ([a, { b with path := a.path }], root)]
  let rows := scenarios.map fun (s, o) =>
    (Lean.Json.mkObj [("records", Lean.toJson s), ("observation", Lean.toJson o),
      ("decision", Lean.toJson (decide s o))]).compress
  IO.println ("[\n" ++ String.intercalate ",\n" rows ++ "\n]")
