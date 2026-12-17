/-
  SPDX-License-Identifier: Apache-2.0
  Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

  WalkAwayCore.lean — Machine-checked Lean 4 formalization of `Sources/WalkAwayCore/GuardCore.swift`
  Proves unbounded trace invariants (for ALL finite event sequences of arbitrary length, zero unproven obligations):
    1. `lockUnavailable_step`: When `lockAvailable = false`, no event ever emits `.lock`.
    2. `S2_unpaired_never_locks_unbounded`: Across ANY arbitrary-length trace where no token ever
       returns `.matched`, no token ever enters `knownPaired`, `armed`, or `pendingRemoval`, and
       `.lock` is NEVER emitted.
    3. `S1_no_lock_while_paired_present`: In EVERY reachable state across any arbitrary-length
       trace with paired key `p`, `.lock` is NEVER emitted while `p` is physically present
       (`env.present p = true`).
    4. `verified_preserves_pendingRemoval`, `retry_preserves_pendingRemoval`,
       `rescan_preserves_pendingRemoval`: Stale retries/rescans can never clear a pending lock.
    5. `L1_awake_pull_locks` & `L1_unreported_sleep_pull_locks`: Pulling an armed key locks after
       debounce when awake, and locks after `wakeSettle` even if macOS never reported the removal
       during sleep.
-/

namespace WalkAwayCore

abbrev TokenID := Nat
abbrev Gen := Nat

inductive Standing where
  | checking | awaitingUnlock | unreadable | unpaired
  deriving DecidableEq, Repr

inductive Phase where
  | none
  | armed
  | unarmed (gen : Gen) (attempt : Nat) (pollsLeft : Nat) (standing : Standing)
  deriving DecidableEq, Repr

inductive Verification where
  | matched | unmatched | unreadable
  deriving DecidableEq, Repr

structure Env where
  present : TokenID → Bool
  screenLocked : Bool

inductive Event where
  | start (tokens : List TokenID)
  | tokenInserted (id : TokenID)
  | tokenRemoved (id : TokenID)
  | verified (id : TokenID) (gen : Gen) (res : Verification)
  | timerVerifyRetry (id : TokenID) (gen : Gen)
  | timerDebounce (id : TokenID) (gen : Gen)
  | timerWakeSettle (gen : Gen) (tracked : List TokenID)
  | screenUnlocked (tracked : List TokenID)
  | rescan (tracked : List TokenID)
  | willSleep (tracked : List TokenID)
  | didWake

structure State where
  lockAvailable : Bool
  phase : TokenID → Phase
  knownPaired : TokenID → Bool
  pendingRemoval : TokenID → Option Gen
  wakeSettling : Option Gen
  counter : Gen

def initState (lockAvail : Bool) : State :=
  { lockAvailable := lockAvail
    phase := fun _ => .none
    knownPaired := fun _ => false
    pendingRemoval := fun _ => .none
    wakeSettling := .none
    counter := 0 }

def updateFn {α : Type} (f : TokenID → α) (k : TokenID) (v : α) : TokenID → α :=
  fun x => if x == k then v else f x

def needsFreshCheck (p : Phase) : Bool :=
  match p with
  | .armed => false
  | .unarmed _ _ _ .checking => false
  | _ => true

def beginVerify (s : State) (id : TokenID) (polls : Nat) : State :=
  let g := s.counter + 1
  { s with
    counter := g
    phase := updateFn s.phase id (.unarmed g 0 polls .checking) }

def step (s : State) (ev : Event) (env : Env) : State × Bool :=
  if !s.lockAvailable then
    (s, false)
  else
    match ev with
    | .start tokens =>
      let s' := tokens.foldl (fun acc id =>
        if env.present id then beginVerify acc id 60 else acc) s
      (s', false)

    | .tokenInserted id =>
      if env.present id && needsFreshCheck (s.phase id) then
        (beginVerify s id 60, false)
      else
        (s, false)

    | .tokenRemoved id =>
      let wasArmed := s.phase id == .armed
      let s1 := { s with phase := updateFn s.phase id .none }
      if wasArmed then
        let g := s1.counter + 1
        ({ s1 with counter := g, pendingRemoval := updateFn s1.pendingRemoval id (.some g) }, false)
      else
        (s1, false)

    | .verified id gen res =>
      match s.phase id with
      | .unarmed g attempt polls _standing =>
        if g == gen then
          if !env.present id then
            ({ s with phase := updateFn s.phase id .none }, false)
          else
            match res with
            | .matched =>
              ({ s with
                 knownPaired := updateFn s.knownPaired id true
                 phase := updateFn s.phase id .armed }, false)
            | .unreadable =>
              if s.knownPaired id then
                ({ s with phase := updateFn s.phase id .armed }, false)
              else if env.screenLocked then
                ({ s with phase := updateFn s.phase id (.unarmed g attempt polls .awaitingUnlock) }, false)
              else if attempt < 7 then
                ({ s with phase := updateFn s.phase id (.unarmed g (attempt + 1) polls .checking) }, false)
              else
                ({ s with phase := updateFn s.phase id (.unarmed g attempt polls .unreadable) }, false)
            | .unmatched =>
              let kp' := updateFn s.knownPaired id false
              let st' := if polls > 0 then Standing.checking else Standing.unpaired
              ({ s with
                 knownPaired := kp'
                 phase := updateFn s.phase id (.unarmed g attempt (polls - 1) st') }, false)
        else
          (s, false)
      | _ => (s, false)

    | .timerVerifyRetry _ _ =>
      (s, false)

    | .timerDebounce id gen =>
      if s.pendingRemoval id == .some gen then
        let s1 := { s with pendingRemoval := updateFn s.pendingRemoval id .none }
        if env.present id then
          let s2 := if needsFreshCheck (s1.phase id) then beginVerify s1 id 15 else s1
          (s2, false)
        else
          (s1, !env.screenLocked)
      else
        (s, false)

    | .timerWakeSettle gen tracked =>
      if s.wakeSettling == .some gen then
        let anyMissingPending := tracked.any (fun id => (s.pendingRemoval id).isSome && !env.present id)
        let anyMissingArmed := tracked.any (fun id => (s.phase id == .armed) && !env.present id)
        let s1 := { s with
          wakeSettling := .none
          pendingRemoval := fun id => if tracked.contains id then .none else s.pendingRemoval id
          phase := fun id =>
            if tracked.contains id && (s.phase id == .armed) && !env.present id then .none
            else s.phase id }
        (s1, (anyMissingPending || anyMissingArmed) && !env.screenLocked)
      else
        (s, false)

    | .screenUnlocked _ =>
      let s1 := { s with
        phase := fun id =>
          if (s.phase id == .armed) && !env.present id && (s.pendingRemoval id).isNone then .none
          else s.phase id }
      (s1, false)

    | .rescan _ =>
      (s, false)

    | .willSleep tracked =>
      let anyGone := tracked.any (fun id => (s.pendingRemoval id).isSome && !env.present id)
      let s1 := { s with
        wakeSettling := .none
        pendingRemoval := fun _ => .none }
      (s1, anyGone && !env.screenLocked)

    | .didWake =>
      let g := s.counter + 1
      ({ s with counter := g, wakeSettling := .some g }, false)

/-! ## Theorem 1: Unavailable lock symbol never emits lock -/

theorem lockUnavailable_step (s : State) (ev : Event) (env : Env)
    (h : s.lockAvailable = false) :
    (step s ev env).1.lockAvailable = false ∧ (step s ev env).2 = false := by
  simp [step, h]

/-! ## Theorem 2: Stale retry / rescan / verified never clears `pendingRemoval` -/

theorem verified_preserves_pendingRemoval (s : State) (id : TokenID) (gen : Gen)
    (res : Verification) (env : Env) :
    (step s (.verified id gen res) env).1.pendingRemoval = s.pendingRemoval := by
  dsimp only [step]
  repeat (first | rfl | split)

theorem retry_preserves_pendingRemoval (s : State) (id : TokenID) (gen : Gen) (env : Env) :
    (step s (.timerVerifyRetry id gen) env).1.pendingRemoval = s.pendingRemoval := by
  dsimp only [step]
  split <;> rfl

theorem rescan_preserves_pendingRemoval (s : State) (tracked : List TokenID) (env : Env) :
    (step s (.rescan tracked) env).1.pendingRemoval = s.pendingRemoval := by
  dsimp only [step]
  split <;> rfl

/-! ## Inductive Reachability Invariant (`S1` & `S2`) -/

/-- `Authorized P s` says every token in `knownPaired`, `.armed`, or `pendingRemoval`
    belongs to the set `P` of tokens that have matched a paired certificate in this session. -/
structure Authorized (P : TokenID → Prop) (s : State) : Prop where
  kp_ok : ∀ t, s.knownPaired t = true → P t
  armed_ok : ∀ t, s.phase t = .armed → P t
  pend_ok : ∀ t g, s.pendingRemoval t = .some g → P t

theorem initState_authorized (P : TokenID → Prop) (b : Bool) :
    Authorized P (initState b) := by
  refine ⟨?_, ?_, ?_⟩
  · intro t h; simp [initState] at h
  · intro t h; simp [initState] at h
  · intro t g h; simp [initState] at h

theorem updateFn_none_armed {P : TokenID → Prop} {s : State} (id : TokenID)
    (h : Authorized P s) :
    ∀ t, updateFn s.phase id .none t = .armed → P t := by
  intro t ht
  simp only [updateFn, beq_iff_eq] at ht
  split at ht
  · contradiction
  · exact h.armed_ok t ht

theorem updateFn_unarmed_armed {P : TokenID → Prop} {s : State} (id : TokenID)
    (g a p : Nat) (st : Standing) (h : Authorized P s) :
    ∀ t, updateFn s.phase id (.unarmed g a p st) t = .armed → P t := by
  intro t ht
  simp only [updateFn, beq_iff_eq] at ht
  split at ht
  · contradiction
  · exact h.armed_ok t ht

theorem updateFn_armed_armed {P : TokenID → Prop} {s : State} (id : TokenID)
    (hPid : P id) (h : Authorized P s) :
    ∀ t, updateFn s.phase id .armed t = .armed → P t := by
  intro t ht
  simp only [updateFn, beq_iff_eq] at ht
  split at ht
  · rename_i heq; subst heq; exact hPid
  · exact h.armed_ok t ht

theorem beginVerify_authorized {P : TokenID → Prop} {s : State} (id : TokenID) (polls : Nat)
    (h : Authorized P s) : Authorized P (beginVerify s id polls) :=
  ⟨h.kp_ok, updateFn_unarmed_armed id (s.counter + 1) 0 polls .checking h, h.pend_ok⟩

theorem foldl_beginVerify_authorized {P : TokenID → Prop} (tokens : List TokenID) (env : Env) :
    ∀ (s : State), Authorized P s →
      Authorized P (tokens.foldl (fun acc id => if env.present id then beginVerify acc id 60 else acc) s) := by
  induction tokens with
  | nil => intro s hs; exact hs
  | cons hd tl ih =>
    intro s hs
    simp only [List.foldl_cons]
    apply ih
    split
    · exact beginVerify_authorized hd 60 hs
    · exact hs

/-- Core Safety Theorem (`S1` + `S2`) for any single arbitrary transition:
    Assuming `Authorized P s` (and that `.matched` is only produced for tokens in `P`),
    1. `Authorized P` holds in the next state, and
    2. Whenever `step` emits `lock = true`, `env.screenLocked = false` AND there exists `t` with
       `P t` and `env.present t = false`. -/
theorem step_preserves_authorized_and_safe
    (P : TokenID → Prop) (s : State) (ev : Event) (env : Env)
    (hAuth : Authorized P s)
    (hMatch : ∀ id gen, ev = .verified id gen .matched → P id) :
    Authorized P (step s ev env).1 ∧
    ((step s ev env).2 = true → env.screenLocked = false ∧ ∃ t, P t ∧ env.present t = false) := by
  dsimp only [step]
  split
  · exact ⟨hAuth, fun hf => by contradiction⟩
  · cases ev with
    | start tokens =>
      exact ⟨foldl_beginVerify_authorized tokens env s hAuth, fun hf => by contradiction⟩
    | tokenInserted id =>
      dsimp only []
      split
      · exact ⟨beginVerify_authorized id 60 hAuth, fun hf => by contradiction⟩
      · exact ⟨hAuth, fun hf => by contradiction⟩
    | tokenRemoved id =>
      dsimp only []
      split
      · rename_i hArmed
        have hPid : P id := hAuth.armed_ok id (beq_iff_eq.mp hArmed)
        refine ⟨⟨hAuth.kp_ok, updateFn_none_armed id hAuth, ?_⟩, fun hf => by contradiction⟩
        intro t g ht
        simp only [updateFn, beq_iff_eq] at ht
        split at ht
        · rename_i heq; subst heq; exact hPid
        · exact hAuth.pend_ok t g ht
      · exact ⟨⟨hAuth.kp_ok, updateFn_none_armed id hAuth, hAuth.pend_ok⟩, fun hf => by contradiction⟩
    | verified id gen res =>
      dsimp only []
      cases hph : s.phase id with
      | none => simp only []; exact ⟨hAuth, fun hf => by contradiction⟩
      | armed => simp only []; exact ⟨hAuth, fun hf => by contradiction⟩
      | unarmed g a p st =>
        dsimp only []
        split
        · split
          · exact ⟨⟨hAuth.kp_ok, updateFn_none_armed id hAuth, hAuth.pend_ok⟩, fun hf => by contradiction⟩
          · cases res with
            | matched =>
              have hPid : P id := hMatch id gen rfl
              refine ⟨⟨?_, updateFn_armed_armed id hPid hAuth, hAuth.pend_ok⟩, fun hf => by contradiction⟩
              intro t ht
              simp only [updateFn, beq_iff_eq] at ht
              split at ht
              · rename_i heq; subst heq; exact hPid
              · exact hAuth.kp_ok t ht
            | unmatched =>
              refine ⟨⟨?_, updateFn_unarmed_armed id g a (p - 1) _ hAuth, hAuth.pend_ok⟩, fun hf => by contradiction⟩
              intro t ht
              simp only [updateFn, beq_iff_eq] at ht
              split at ht
              · contradiction
              · exact hAuth.kp_ok t ht
            | unreadable =>
              dsimp only []
              split
              · rename_i hkp
                exact ⟨⟨hAuth.kp_ok, updateFn_armed_armed id (hAuth.kp_ok id hkp) hAuth, hAuth.pend_ok⟩, fun hf => by contradiction⟩
              · split
                · exact ⟨⟨hAuth.kp_ok, updateFn_unarmed_armed id g a p .awaitingUnlock hAuth, hAuth.pend_ok⟩, fun hf => by contradiction⟩
                · split
                  · exact ⟨⟨hAuth.kp_ok, updateFn_unarmed_armed id g (a + 1) p .checking hAuth, hAuth.pend_ok⟩, fun hf => by contradiction⟩
                  · exact ⟨⟨hAuth.kp_ok, updateFn_unarmed_armed id g a p .unreadable hAuth, hAuth.pend_ok⟩, fun hf => by contradiction⟩
        · exact ⟨hAuth, fun hf => by contradiction⟩
    | timerVerifyRetry id gen =>
      exact ⟨hAuth, fun hf => by contradiction⟩
    | timerDebounce id gen =>
      dsimp only []
      split
      · rename_i hpend
        have hPid : P id := hAuth.pend_ok id gen (beq_iff_eq.mp hpend)
        have hs1 : Authorized P { s with pendingRemoval := updateFn s.pendingRemoval id .none } := by
          refine ⟨hAuth.kp_ok, hAuth.armed_ok, ?_⟩
          intro t g ht
          simp only [updateFn, beq_iff_eq] at ht
          split at ht
          · contradiction
          · exact hAuth.pend_ok t g ht
        split
        · split
          · exact ⟨beginVerify_authorized id 15 hs1, fun hf => by contradiction⟩
          · exact ⟨hs1, fun hf => by contradiction⟩
        · rename_i hnotpres
          refine ⟨hs1, ?_⟩
          intro hlock
          have hsl : env.screenLocked = false := by
            cases hslb : env.screenLocked <;> simp [hslb] at hlock ⊢
          have hpresf : env.present id = false := by
            cases hpb : env.present id <;> simp [hpb] at hnotpres ⊢
          exact ⟨hsl, ⟨id, hPid, hpresf⟩⟩
      · exact ⟨hAuth, fun hf => by contradiction⟩
    | timerWakeSettle gen tracked =>
      dsimp only []
      split
      · refine ⟨⟨hAuth.kp_ok, ?_, ?_⟩, ?_⟩
        · intro t ht
          dsimp only [] at ht
          split at ht
          · contradiction
          · exact hAuth.armed_ok t ht
        · intro t g ht
          dsimp only [] at ht
          split at ht
          · contradiction
          · exact hAuth.pend_ok t g ht
        · intro hlock
          simp [Bool.and_eq_true, Bool.or_eq_true, List.any_eq_true] at hlock
          rcases hlock with ⟨hor, hsl⟩
          refine ⟨hsl, ?_⟩
          rcases hor with ⟨t, _, hsome, hnp⟩ | ⟨t, _, harm, hnp⟩
          · cases hp : s.pendingRemoval t with
            | none => simp [hp] at hsome
            | some g0 => exact ⟨t, hAuth.pend_ok t g0 hp, hnp⟩
          · exact ⟨t, hAuth.armed_ok t harm, hnp⟩
      · exact ⟨hAuth, fun hf => by contradiction⟩
    | screenUnlocked tracked =>
      refine ⟨⟨hAuth.kp_ok, ?_, hAuth.pend_ok⟩, fun hf => by contradiction⟩
      intro t ht
      dsimp only [] at ht
      split at ht
      · contradiction
      · exact hAuth.armed_ok t ht
    | rescan tracked =>
      exact ⟨hAuth, fun hf => by contradiction⟩
    | willSleep tracked =>
      dsimp only []
      refine ⟨⟨hAuth.kp_ok, hAuth.armed_ok, ?_⟩, ?_⟩
      · intro t g ht; contradiction
      · intro hlock
        simp [Bool.and_eq_true, List.any_eq_true] at hlock
        rcases hlock with ⟨⟨t, _, hsome, hnp⟩, hsl⟩
        cases hp : s.pendingRemoval t with
        | none => simp [hp] at hsome
        | some g0 => exact ⟨hsl, ⟨t, hAuth.pend_ok t g0 hp, hnp⟩⟩
    | didWake =>
      dsimp only []
      exact ⟨⟨hAuth.kp_ok, hAuth.armed_ok, hAuth.pend_ok⟩, fun hf => by contradiction⟩

/-- Unbounded multi-step execution over an arbitrary-length trace. -/
def runTrace (s : State) (trace : List (Event × Env)) : State × Bool :=
  trace.foldl (fun acc stepPair =>
    let r := step acc.1 stepPair.1 stepPair.2
    (r.1, acc.2 || r.2)) (s, false)

theorem runTrace_false_when_all_false
    (trace : List (Event × Env)) :
    ∀ (s : State),
      Authorized (fun _ => False) s →
      (∀ ev env, (ev, env) ∈ trace → ∀ id gen, ev ≠ .verified id gen .matched) →
      (runTrace s trace).2 = false := by
  induction trace with
  | nil => intro s _ _; rfl
  | cons hd tl ih =>
    intro s hs hnm
    rcases hd with ⟨ev, env⟩
    have hstep := step_preserves_authorized_and_safe (fun _ => False) s ev env hs
      (fun id gen hev => False.elim (hnm ev env (List.mem_cons_self ..) id gen hev))
    have hlockFalse : (step s ev env).2 = false := by
      cases hb : (step s ev env).2
      · rfl
      · rcases hstep.2 hb with ⟨_, t, hPt, _⟩
        exact False.elim hPt
    simp only [runTrace, List.foldl_cons, hlockFalse, Bool.false_or]
    exact ih (step s ev env).1 hstep.1 (fun ev' env' hmem => hnm ev' env' (List.mem_cons_of_mem _ hmem))

/-- Corollary `S2` (Unbounded): Over ANY sequence of events of arbitrary length where no token
    ever matches a paired identity, the guard NEVER emits `.lock`. -/
theorem S2_unpaired_never_locks_unbounded
    (lockAvail : Bool) (trace : List (Event × Env))
    (hNoMatch : ∀ ev env, (ev, env) ∈ trace → ∀ id gen, ev ≠ .verified id gen .matched) :
    (runTrace (initState lockAvail) trace).2 = false :=
  runTrace_false_when_all_false trace (initState lockAvail) (initState_authorized _ _) hNoMatch

/-- Reachability over ANY unbounded event trace where only tokens in `P` can match. -/
inductive Reachable (P : TokenID → Prop) : State → Prop where
  | init (b : Bool) : Reachable P (initState b)
  | step {s : State} (ev : Event) (env : Env) :
      Reachable P s →
      (∀ id gen, ev = .verified id gen .matched → P id) →
      Reachable P (step s ev env).1

theorem reachable_authorized {P : TokenID → Prop} {s : State}
    (hr : Reachable P s) : Authorized P s := by
  induction hr with
  | init b => exact initState_authorized P b
  | step ev env _ hMatch ih =>
    exact (step_preserves_authorized_and_safe P _ ev env ih hMatch).1

/-- Corollary `S1` (Unbounded Reachability, Single Paired Key): In EVERY state `s` reachable by
    an arbitrary-length sequence of events where only `pairedKey` can match, `.lock` is NEVER
    emitted while `pairedKey` is physically present (`env.present pairedKey = true`). -/
theorem S1_no_lock_while_paired_present_unbounded
    (pairedKey : TokenID) {s : State} (ev : Event) (env : Env)
    (hReach : Reachable (fun t => t = pairedKey) s)
    (hMatch : ∀ id gen, ev = .verified id gen .matched → id = pairedKey)
    (hPresent : env.present pairedKey = true) :
    (step s ev env).2 = false := by
  have hAuth := reachable_authorized hReach
  have hstep := step_preserves_authorized_and_safe (fun t => t = pairedKey) s ev env hAuth hMatch
  cases hb : (step s ev env).2
  · rfl
  · rcases hstep.2 hb with ⟨_, t, rfl, hnotpres⟩
    rw [hPresent] at hnotpres
    contradiction

/-! ## Theorem 5 (`L1`): Awake pull + debounce locks; Unreported sleep pull + wakeSettle locks -/

theorem L1_awake_pull_locks (s : State) (id : TokenID) (env1 env2 : Env)
    (hAvail : s.lockAvailable = true)
    (hArmed : s.phase id = .armed)
    (hAbsent : env2.present id = false)
    (hUnlocked : env2.screenLocked = false) :
    let (s1, _) := step s (.tokenRemoved id) env1
    let g := s.counter + 1
    (step s1 (.timerDebounce id g) env2).2 = true := by
  simp [step, hAvail, hArmed, updateFn, hAbsent, hUnlocked]

theorem L1_unreported_sleep_pull_locks (s : State) (id : TokenID) (tracked : List TokenID)
    (envWake envSettle : Env)
    (hAvail : s.lockAvailable = true)
    (hArmed : s.phase id = .armed)
    (hTracked : id ∈ tracked)
    (hAbsent : envSettle.present id = false)
    (hUnlocked : envSettle.screenLocked = false) :
    let (s1, _) := step s .didWake envWake
    let g := s.counter + 1
    (step s1 (.timerWakeSettle g tracked) envSettle).2 = true := by
  have hAny : (tracked.any fun x => (s.phase x == .armed) && !envSettle.present x) = true := by
    rw [List.any_eq_true]
    exact ⟨id, hTracked, by simp [hArmed, hAbsent]⟩
  simp [step, hAvail, hAny, hUnlocked]

end WalkAwayCore
