/-
  SPDX-License-Identifier: Apache-2.0
  Copyright 2026 Carey James Balboa / IT Help San Diego Inc.

  A Lean 4 model of `Sources/WalkAwayCore/GuardCore.swift`, with proofs about when a lock is
  emitted. No `sorry`; every theorem depends only on Lean's standard axioms (checked in CI
  with `#print axioms`).

  The model mirrors the Swift event handler one event at a time, including the order in which
  generation numbers are handed out. That is not taken on trust: `lean --run WalkAwayCore.lean
  <trace>` replays a trace of real Swift `handle()` calls through `step` and fails on the first
  difference (see the end of this file).

  Proved for traces of ANY length:
    S1   `S1_no_lock_while_paired_key_present`   no lock while the paired key is in
    S2   `S2_no_match_no_lock`                   no lock if no key ever verifies as paired
    L1a  `pending_removal_has_locking_timer`     every pending removal has a scheduled timer
                                                 whose delivery locks (key absent, unlocked)
    L1b  `owed_lock_is_never_dropped`            an armed or pending key that stays away is
                                                 still owed its lock after any events at all,
                                                 unless a lock was emitted
    L1c  `wake_then_settle_locks`                after a wake, the settle timer locks for an
                                                 owed key even if its removal was never reported
  Single-step facts behind those:
         `pending_survives_or_locks`, `armed_survives_or_locks`, `debounce_locks`,
         `wakeSettle_locks`, `lock_unavailable_never_locks`
  About the re-check of an armed key (for every state; see that section):
    R1   `recheck_disarms_on_second_unmatched`   two not-paired answers in a row disarm
    R2   `recheck_first_unmatched_keeps_armed`   one does not
    R3   `recheck_other_answers_keep_armed`      matched and unreadable never disarm
    R4   `recheck_ignores_absent_or_stale`       an absent key or a stale answer: no change
    R5   `recheck_never_locks_or_touches_pending` no check answer locks or cancels a lock
    R6   `armed_lost_only_for_a_stated_reason`   armed is lost only for five named reasons

  NOT proved here, and why:
    * That a scheduled timer is eventually delivered. That is the macOS shell's job (it uses
      `Task.sleep`). L1a-c say what happens when it is.
    * L2 (a present, readable paired key ends up armed). Covered by the bounded Swift check only.
    * Anything about time: there are no durations in the model.
    * Lock confirmation (`lockCheck`, `screenLocked`, `acknowledgeLockFailure`): these events
      never emit a lock and never change the fields modelled here; they appear as `.other`.
    * The armed re-check timer (`armedRecheck`) also appears as `.other`: when it fires it
      asks for a check or schedules itself again, and changes nothing modelled here. Its
      answer is modelled (`stepRecheck`). That the timer fires is the shell's job.
    * That macOS's answer to a check is right. Two wrong "not paired" answers in a row would
      disarm a paired key.
    * An unreported removal while awake. No event tells the guard about it, so nothing can be
      proved about it; `armed_survives_or_locks` only shows the key stays armed until some event
      (a wake, in practice) lets the guard notice.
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

/-- What the system looks like at the moment an event is handled.
    `tokens` is the sorted list of smart-card tokens present (Swift: `presentTokens.sorted()`). -/
structure Env where
  tokens : List TokenID
  screenLocked : Bool

def Env.present (env : Env) (id : TokenID) : Bool := env.tokens.contains id

/-- The two timers that can end in a lock. (Verification-retry and lock-check timers never
    emit a lock and are not tracked.) -/
inductive Timer where
  | debounce (id : TokenID) (gen : Gen)
  | wakeSettle (gen : Gen)
  deriving DecidableEq, Repr

inductive Event where
  | start
  | tokenInserted (id : TokenID)
  | tokenRemoved (id : TokenID)
  | verified (id : TokenID) (gen : Gen) (res : Verification)
  | timerVerifyRetry (id : TokenID) (gen : Gen)
  | timerDebounce (id : TokenID) (gen : Gen)
  | timerWakeSettle (gen : Gen)
  | screenUnlocked
  | rescan
  | willSleep
  | didWake
  /-- Swift events that change nothing modelled here: the lock-check timer, `screenLocked`,
      `acknowledgeLockFailure`, and the armed re-check timer. -/
  | other

structure State where
  lockAvailable : Bool
  phase : TokenID → Phase
  knownPaired : TokenID → Bool
  pendingRemoval : TokenID → Option Gen
  wakeSettling : Option Gen
  counter : Gen
  /-- Every token that has ever been given a phase. Stands in for the keys of the Swift dictionaries. -/
  seen : List TokenID
  /-- Lock-capable timers scheduled and not yet fired. -/
  timers : List Timer
  /-- For an armed key: the generation of its live re-check, and how many re-checks in a row
      read the key and found it not paired. Read only while the key is armed, and set afresh
      every time a key is armed. (Swift: `rechecks`.) -/
  recheck : TokenID → Gen × Nat

def initState (lockAvail : Bool) : State :=
  { lockAvailable := lockAvail
    phase := fun _ => .none
    knownPaired := fun _ => false
    pendingRemoval := fun _ => .none
    wakeSettling := .none
    counter := 0
    seen := []
    timers := []
    recheck := fun _ => (0, 0) }

def updateFn {α : Type} (f : TokenID → α) (k : TokenID) (v : α) : TokenID → α :=
  fun x => if x = k then v else f x

def needsFreshCheck (p : Phase) : Bool :=
  match p with
  | .armed => false
  | .unarmed _ _ _ .checking => false
  | _ => true

def beginVerify (s : State) (id : TokenID) (polls : Nat) : State :=
  { s with
    counter := s.counter + 1
    phase := updateFn s.phase id (.unarmed (s.counter + 1) 0 polls .checking)
    seen := id :: s.seen }

/-- Swift `requestLock`: no lock (and no counter use) if the screen is already locked. -/
def requestLock (s : State) (env : Env) : State × Bool :=
  if env.screenLocked then (s, false) else ({ s with counter := s.counter + 1 }, true)

/-- Start a fresh check for each listed token that satisfies `cond`, in list order. -/
def verifyEach (cond : State → TokenID → Bool) (polls : Nat) (ids : List TokenID) (s : State) : State :=
  ids.foldl (fun acc id => if cond acc id then beginVerify acc id polls else acc) s

/-- Swift `reverifyUnarmed`, first half: forget unarmed tokens that are no longer present. -/
def dropAbsentUnarmed (s : State) (env : Env) : State :=
  { s with phase := fun id => if s.phase id ≠ .armed ∧ env.present id = false then .none else s.phase id }

/-- Swift `reverifyUnarmed`. -/
def reverify (s : State) (env : Env) : State :=
  verifyEach (fun acc id => needsFreshCheck (acc.phase id)) 15 env.tokens (dropAbsentUnarmed s env)

/-- Swift, `.rescan`: every armed key that is present gets a new re-check generation, in sorted
    order. Its count of not-paired answers is kept. Nothing else changes. -/
def recheckArmed (s : State) (env : Env) : State :=
  env.tokens.foldl (fun acc id =>
    if acc.phase id = .armed then
      { acc with counter := acc.counter + 1, recheck := updateFn acc.recheck id (acc.counter + 1, (acc.recheck id).2) }
    else acc) s

/-- Swift `answerArmedRecheck`: the answer to a re-check of an armed key. A stale answer and an
    answer about an absent key change nothing. `matched` clears the count, `unreadable` leaves
    it, and the second `unmatched` in a row disarms the key and forgets that it was paired. -/
def stepRecheck (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env) : State :=
  if (s.recheck id).1 = gen ∧ env.present id = true then
    match res with
    | .matched => { s with recheck := updateFn s.recheck id (gen, 0) }
    | .unreadable => s
    | .unmatched =>
      if (s.recheck id).2 + 1 ≥ 2 then
        { s with
          knownPaired := updateFn s.knownPaired id false
          phase := updateFn s.phase id (.unarmed gen 0 0 .unpaired) }
      else
        { s with recheck := updateFn s.recheck id (gen, (s.recheck id).2 + 1) }
  else s

def stepVerified (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env) : State :=
  match s.phase id with
  | .unarmed g attempt polls _ =>
    if g = gen then
      if env.present id = false then
        { s with phase := updateFn s.phase id .none }
      else
        match res with
        | .matched =>
          { s with
            knownPaired := updateFn s.knownPaired id true
            phase := updateFn s.phase id .armed
            recheck := updateFn s.recheck id (g, 0) }
        | .unreadable =>
          if s.knownPaired id = true then
            { s with phase := updateFn s.phase id .armed, recheck := updateFn s.recheck id (g, 0) }
          else if env.screenLocked = true then
            { s with phase := updateFn s.phase id (.unarmed g attempt polls .awaitingUnlock) }
          else if attempt < 7 then
            { s with phase := updateFn s.phase id (.unarmed g (attempt + 1) polls .checking) }
          else
            { s with phase := updateFn s.phase id (.unarmed g attempt polls .unreadable) }
        | .unmatched =>
          { s with
            knownPaired := updateFn s.knownPaired id false
            phase := updateFn s.phase id
              (if polls > 0 then .unarmed g attempt (polls - 1) .checking else .unarmed g attempt polls .unpaired) }
    else s
  | .armed => stepRecheck s id gen res env
  | .none => s

def stepRetry (s : State) (id : TokenID) (gen : Gen) (env : Env) : State :=
  match s.phase id with
  | .unarmed g _ _ _ =>
    if g = gen ∧ env.present id = false then { s with phase := updateFn s.phase id .none } else s
  | _ => s

def stepRemoved (s : State) (id : TokenID) : State :=
  if s.phase id = .armed then
    { s with
      phase := updateFn s.phase id .none
      counter := s.counter + 1
      pendingRemoval := updateFn s.pendingRemoval id (some (s.counter + 1))
      timers := if s.wakeSettling.isSome then s.timers else .debounce id (s.counter + 1) :: s.timers }
  else
    { s with phase := updateFn s.phase id .none }

def stepDebounce (s : State) (id : TokenID) (gen : Gen) (env : Env) : State × Bool :=
  let s0 := { s with timers := s.timers.erase (.debounce id gen) }
  if s.pendingRemoval id = some gen then
    let s1 := { s0 with pendingRemoval := updateFn s.pendingRemoval id none }
    if env.present id = true then
      (if needsFreshCheck (s1.phase id) then beginVerify s1 id 15 else s1, false)
    else
      requestLock s1 env
  else
    (s0, false)

/-- Is some tracked token owed a lock: pending removal or armed, and not present? -/
def anyMissing (s : State) (env : Env) : Bool :=
  s.seen.any (fun id => (s.pendingRemoval id).isSome && !env.present id)
  || s.seen.any (fun id => decide (s.phase id = .armed) && !env.present id)

/-- Swift: an armed key that is absent at wake-settle is disarmed (and counted as missing). -/
def disarmAbsent (s : State) (env : Env) : State :=
  { s with phase := fun id => if s.phase id = .armed ∧ env.present id = false then .none else s.phase id }

def settleBase (s : State) (gen : Gen) : State :=
  { s with timers := s.timers.erase (.wakeSettle gen), wakeSettling := none, pendingRemoval := fun _ => none }

/-- Swift: each pending key that is back gets a fresh check, in sorted order. -/
def settleChecks (s : State) (env : Env) (base : State) : State :=
  verifyEach (fun acc id => (s.pendingRemoval id).isSome && needsFreshCheck (acc.phase id)) 15 env.tokens base

def stepWakeSettle (s : State) (gen : Gen) (env : Env) : State × Bool :=
  if s.wakeSettling = some gen then
    let s3 := disarmAbsent (settleChecks s env (settleBase s gen)) env
    let r := if anyMissing s env then requestLock s3 env else (s3, false)
    (reverify r.1 env, r.2)
  else
    ({ s with timers := s.timers.erase (.wakeSettle gen) }, false)

/-- Swift: on unlock, an armed key that is absent with no pending removal is disarmed. The person
    at the keyboard has just authenticated, so a missed removal report is not a reason to lock. -/
def disarmOnUnlock (s : State) (env : Env) : State :=
  { s with phase := fun id =>
      if s.phase id = .armed ∧ env.present id = false ∧ s.pendingRemoval id = none then .none else s.phase id }

def stepUnlocked (s : State) (env : Env) : State := reverify (disarmOnUnlock s env) env

def stepSleep (s : State) (env : Env) : State × Bool :=
  let gone := s.seen.any (fun id => (s.pendingRemoval id).isSome && !env.present id)
  let s1 := { s with wakeSettling := none, pendingRemoval := fun _ => none }
  let r := if gone then requestLock s1 env else (s1, false)
  (verifyEach (fun acc id => decide (acc.phase id = .none)) 15 env.tokens r.1, r.2)

def stepWake (s : State) : State :=
  { s with counter := s.counter + 1, wakeSettling := some (s.counter + 1), timers := .wakeSettle (s.counter + 1) :: s.timers }

/-- One call of Swift `GuardCore.handle`. The Bool is "a `.lock` effect was emitted". -/
def step (s : State) (ev : Event) (env : Env) : State × Bool :=
  if s.lockAvailable = false then (s, false)
  else
    match ev with
    | .start => (verifyEach (fun _ _ => true) 60 env.tokens s, false)
    | .tokenInserted id =>
      if env.present id = true ∧ needsFreshCheck (s.phase id) = true then (beginVerify s id 60, false) else (s, false)
    | .tokenRemoved id => (stepRemoved s id, false)
    | .verified id gen res => (stepVerified s id gen res env, false)
    | .timerVerifyRetry id gen => (stepRetry s id gen env, false)
    | .timerDebounce id gen => stepDebounce s id gen env
    | .timerWakeSettle gen => stepWakeSettle s gen env
    | .screenUnlocked => (stepUnlocked s env, false)
    | .rescan => (recheckArmed (reverify s env) env, false)
    | .willSleep => stepSleep s env
    | .didWake => (stepWake s, false)
    | .other => (s, false)


/-! ## `step`, one event at a time -/

theorem step_unavailable {s : State} (ev : Event) (env : Env) (h : s.lockAvailable = false) :
    step s ev env = (s, false) := by simp [step, h]

section
variable {s : State} (env : Env) (h : s.lockAvailable = true)
include h

theorem step_start : step s .start env = (verifyEach (fun _ _ => true) 60 env.tokens s, false) := by
  simp [step, h]
theorem step_inserted (id : TokenID) : step s (.tokenInserted id) env =
    if env.present id = true ∧ needsFreshCheck (s.phase id) = true then (beginVerify s id 60, false) else (s, false) := by
  simp [step, h]
theorem step_removed (id : TokenID) : step s (.tokenRemoved id) env = (stepRemoved s id, false) := by
  simp [step, h]
theorem step_verified (id : TokenID) (gen : Gen) (res : Verification) :
    step s (.verified id gen res) env = (stepVerified s id gen res env, false) := by simp [step, h]
theorem step_retry (id : TokenID) (gen : Gen) :
    step s (.timerVerifyRetry id gen) env = (stepRetry s id gen env, false) := by simp [step, h]
theorem step_debounce (id : TokenID) (gen : Gen) :
    step s (.timerDebounce id gen) env = stepDebounce s id gen env := by simp [step, h]
theorem step_wakeSettle (gen : Gen) :
    step s (.timerWakeSettle gen) env = stepWakeSettle s gen env := by simp [step, h]
theorem step_unlocked : step s .screenUnlocked env = (stepUnlocked s env, false) := by simp [step, h]
theorem step_rescan : step s .rescan env = (recheckArmed (reverify s env) env, false) := by simp [step, h]
theorem step_sleep : step s .willSleep env = stepSleep s env := by simp [step, h]
theorem step_wake : step s .didWake env = (stepWake s, false) := by simp [step, h]
theorem step_other : step s .other env = (s, false) := by simp [step, h]
end

/-! ## Frame: what a round of "start fresh checks" can and cannot change -/

/-- `b` differs from `a` only in unarmed bookkeeping: no key gained armed status, nothing about
    pending removals, known-paired keys, wake settling or timers changed, and `seen` only grew. -/
structure Frame (a b : State) : Prop where
  la : b.lockAvailable = a.lockAvailable
  kp : b.knownPaired = a.knownPaired
  pr : b.pendingRemoval = a.pendingRemoval
  ws : b.wakeSettling = a.wakeSettling
  tm : b.timers = a.timers
  armed : ∀ t, b.phase t = .armed → a.phase t = .armed
  seen : ∀ t, t ∈ a.seen → t ∈ b.seen

theorem Frame.refl (a : State) : Frame a a :=
  ⟨rfl, rfl, rfl, rfl, rfl, fun _ h => h, fun _ h => h⟩

theorem Frame.trans {a b c : State} (h1 : Frame a b) (h2 : Frame b c) : Frame a c :=
  ⟨h2.la.trans h1.la, h2.kp.trans h1.kp, h2.pr.trans h1.pr, h2.ws.trans h1.ws, h2.tm.trans h1.tm,
   fun t h => h1.armed t (h2.armed t h), fun t h => h2.seen t (h1.seen t h)⟩

theorem beginVerify_frame (s : State) (id : TokenID) (polls : Nat) : Frame s (beginVerify s id polls) := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, ?_, ?_⟩
  · intro t h
    simp only [beginVerify, updateFn] at h
    split at h
    · cases h
    · exact h
  · intro t h
    simp [beginVerify, h]

theorem verifyEach_frame (cond : State → TokenID → Bool) (polls : Nat) (ids : List TokenID) :
    ∀ s, Frame s (verifyEach cond polls ids s) := by
  induction ids with
  | nil => intro s; exact Frame.refl s
  | cons hd tl ih =>
    intro s
    simp only [verifyEach, List.foldl_cons]
    split
    · exact Frame.trans (beginVerify_frame s hd polls) (ih _)
    · exact ih s

/-- A token that is not in the list keeps its phase exactly. -/
theorem verifyEach_phase_of_not_mem (cond : State → TokenID → Bool) (polls : Nat) (t : TokenID)
    (ids : List TokenID) : ∀ s, t ∉ ids → (verifyEach cond polls ids s).phase t = s.phase t := by
  induction ids with
  | nil => intro s _; rfl
  | cons hd tl ih =>
    intro s hnot
    have hne : t ≠ hd := fun h => hnot (h ▸ List.mem_cons_self ..)
    have htl : t ∉ tl := fun h => hnot (List.mem_cons_of_mem _ h)
    simp only [verifyEach, List.foldl_cons]
    split
    · have := ih (beginVerify s hd polls) htl
      simp only [verifyEach] at this
      rw [this]
      simp [beginVerify, updateFn, hne]
    · exact ih s htl

/-- A token for which `cond` can never hold while it is armed stays armed. -/
theorem verifyEach_keeps_armed (cond : State → TokenID → Bool) (polls : Nat) (t : TokenID)
    (hc : ∀ acc, acc.phase t = .armed → cond acc t = false)
    (ids : List TokenID) : ∀ s, s.phase t = .armed → (verifyEach cond polls ids s).phase t = .armed := by
  induction ids with
  | nil => intro s h; exact h
  | cons hd tl ih =>
    intro s h
    simp only [verifyEach, List.foldl_cons]
    split
    · rename_i hcond
      have hne : t ≠ hd := by
        intro heq
        subst heq
        rw [hc s h] at hcond
        cases hcond
      apply ih
      simp [beginVerify, updateFn, hne, h]
    · exact ih s h

theorem dropAbsentUnarmed_frame (s : State) (env : Env) : Frame s (dropAbsentUnarmed s env) := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, ?_, fun _ h => h⟩
  intro t h
  simp only [dropAbsentUnarmed] at h
  split at h
  · cases h
  · exact h

theorem disarmAbsent_frame (s : State) (env : Env) : Frame s (disarmAbsent s env) := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, ?_, fun _ h => h⟩
  intro t h
  simp only [disarmAbsent] at h
  split at h
  · cases h
  · exact h

theorem disarmOnUnlock_frame (s : State) (env : Env) : Frame s (disarmOnUnlock s env) := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, ?_, fun _ h => h⟩
  intro t h
  simp only [disarmOnUnlock] at h
  split at h
  · cases h
  · exact h

theorem reverify_frame (s : State) (env : Env) : Frame s (reverify s env) :=
  Frame.trans (dropAbsentUnarmed_frame s env) (verifyEach_frame _ _ _ _)

theorem reverify_keeps_armed (s : State) (env : Env) (t : TokenID) (h : s.phase t = .armed) :
    (reverify s env).phase t = .armed := by
  apply verifyEach_keeps_armed
  · intro acc ha
    simp [ha, needsFreshCheck]
  · simp [dropAbsentUnarmed, h]

theorem requestLock_frame (s : State) (env : Env) : Frame s (requestLock s env).1 := by
  unfold requestLock
  split
  · exact Frame.refl s
  · exact ⟨rfl, rfl, rfl, rfl, rfl, fun _ h => h, fun _ h => h⟩

theorem requestLock_phase (s : State) (env : Env) : (requestLock s env).1.phase = s.phase := by
  unfold requestLock; split <;> rfl

theorem requestLock_seen (s : State) (env : Env) : (requestLock s env).1.seen = s.seen := by
  unfold requestLock; split <;> rfl

theorem requestLock_emits (s : State) (env : Env) :
    (requestLock s env).2 = true ↔ env.screenLocked = false := by
  unfold requestLock
  cases h : env.screenLocked <;> simp

/-! ## Safety: only a key that verified as paired can ever cause a lock (S1, S2) -/

/-- Every key that is known-paired, armed, or has a pending removal belongs to `P`, the set of
    keys whose certificate has matched a paired identity. -/
structure Authorized (P : TokenID → Prop) (s : State) : Prop where
  kp_ok : ∀ t, s.knownPaired t = true → P t
  armed_ok : ∀ t, s.phase t = .armed → P t
  pend_ok : ∀ t g, s.pendingRemoval t = some g → P t

theorem Authorized.of_frame {P : TokenID → Prop} {a b : State} (h : Authorized P a) (f : Frame a b) :
    Authorized P b :=
  ⟨fun t ht => h.kp_ok t (f.kp ▸ ht), fun t ht => h.armed_ok t (f.armed t ht),
   fun t g ht => h.pend_ok t g (f.pr ▸ ht)⟩

theorem initState_authorized (P : TokenID → Prop) (b : Bool) : Authorized P (initState b) :=
  ⟨fun t h => by simp [initState] at h, fun t h => by simp [initState] at h,
   fun t g h => by simp [initState] at h⟩

/-- A state whose phase function is pointwise "armed only where `s` was armed", with the other
    lock-relevant fields equal, is still authorized. -/
theorem Authorized.of_phase {P : TokenID → Prop} {s : State} (h : Authorized P s) (ph : TokenID → Phase)
    (hph : ∀ t, ph t = .armed → s.phase t = .armed) :
    Authorized P { s with phase := ph } :=
  ⟨h.kp_ok, fun t ht => h.armed_ok t (hph t ht), h.pend_ok⟩

theorem updateFn_armed {s : State} {id : TokenID} {v : Phase} (hv : v ≠ .armed) :
    ∀ t, updateFn s.phase id v t = .armed → s.phase t = .armed := by
  intro t h
  simp only [updateFn] at h
  split at h
  · exact absurd h hv
  · exact h

/-! ### The re-check of an armed key: what it can and cannot touch -/

/-- A re-check answer changes nothing that decides a lock: pending removals, wake settling,
    timers, the tracked keys and lock availability are all untouched. -/
theorem stepRecheck_fields (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env) :
    (stepRecheck s id gen res env).pendingRemoval = s.pendingRemoval ∧
    (stepRecheck s id gen res env).wakeSettling = s.wakeSettling ∧
    (stepRecheck s id gen res env).timers = s.timers ∧
    (stepRecheck s id gen res env).seen = s.seen ∧
    (stepRecheck s id gen res env).lockAvailable = s.lockAvailable := by
  unfold stepRecheck
  repeat (first | exact ⟨rfl, rfl, rfl, rfl, rfl⟩ | split)

/-- A re-check answer about one key leaves every other key's phase alone. -/
theorem stepRecheck_phase_other (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env)
    (t : TokenID) (hne : t ≠ id) : (stepRecheck s id gen res env).phase t = s.phase t := by
  unfold stepRecheck
  split
  · cases res with
    | matched => rfl
    | unreadable => rfl
    | unmatched =>
      simp only []
      split
      · simp [updateFn, hne]
      · rfl
  · rfl

/-- A re-check answer never arms anything. -/
theorem stepRecheck_armed (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env) :
    ∀ t, (stepRecheck s id gen res env).phase t = .armed → s.phase t = .armed := by
  intro t ht
  unfold stepRecheck at ht
  split at ht
  · cases res with
    | matched => exact ht
    | unreadable => exact ht
    | unmatched =>
      simp only [] at ht
      split at ht
      · exact updateFn_armed (by simp) t ht
      · exact ht
  · exact ht

/-- A re-check answer never marks a key as known-paired. -/
theorem stepRecheck_knownPaired (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env) :
    ∀ t, (stepRecheck s id gen res env).knownPaired t = true → s.knownPaired t = true := by
  intro t ht
  unfold stepRecheck at ht
  split at ht
  · cases res with
    | matched => exact ht
    | unreadable => exact ht
    | unmatched =>
      simp only [] at ht
      split at ht
      · simp only [updateFn] at ht
        split at ht
        · cases ht
        · exact ht
      · exact ht
  · exact ht

/-- A key that was armed still has a phase after its re-check answer (armed, or not paired). -/
theorem stepRecheck_phase_self_ne_none (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env)
    (ha : s.phase id = .armed) : (stepRecheck s id gen res env).phase id ≠ .none := by
  unfold stepRecheck
  split
  · cases res with
    | matched => simp [ha]
    | unreadable => simp [ha]
    | unmatched =>
      simp only []
      split
      · simp [updateFn]
      · simp [ha]
  · simp [ha]

/-- A re-scan's new re-check generations change no key's phase. -/
theorem recheckArmed_fields (ids : List TokenID) : ∀ s : State,
    let r := ids.foldl (fun acc id =>
      if acc.phase id = .armed then
        { acc with counter := acc.counter + 1, recheck := updateFn acc.recheck id (acc.counter + 1, (acc.recheck id).2) }
      else acc) s
    r.phase = s.phase ∧ r.knownPaired = s.knownPaired ∧ r.pendingRemoval = s.pendingRemoval ∧
    r.wakeSettling = s.wakeSettling ∧ r.timers = s.timers ∧ r.seen = s.seen ∧ r.lockAvailable = s.lockAvailable := by
  induction ids with
  | nil => intro s; exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  | cons hd tl ih =>
    intro s
    simp only [List.foldl_cons]
    split
    · exact ih _
    · exact ih s

theorem recheckArmed_phase (s : State) (env : Env) : (recheckArmed s env).phase = s.phase :=
  (recheckArmed_fields env.tokens s).1

theorem recheckArmed_frame (s : State) (env : Env) : Frame s (recheckArmed s env) := by
  obtain ⟨hph, hkp, hpr, hws, htm, hseen, hla⟩ := recheckArmed_fields env.tokens s
  exact ⟨hla, hkp, hpr, hws, htm, fun t h => by rw [recheckArmed, hph] at h; exact h,
    fun t h => by rw [recheckArmed, hseen]; exact h⟩

theorem rescan_frame (s : State) (env : Env) : Frame s (recheckArmed (reverify s env) env) :=
  Frame.trans (reverify_frame s env) (recheckArmed_frame _ env)

theorem stepVerified_authorized (P : TokenID → Prop) (s : State) (id : TokenID) (gen : Gen)
    (res : Verification) (env : Env) (h : Authorized P s) (hM : res = .matched → P id) :
    Authorized P (stepVerified s id gen res env) := by
  unfold stepVerified
  split
  · split
    · split
      · exact h.of_phase _ (updateFn_armed (by simp))
      · cases res with
        | matched =>
          have hP := hM rfl
          refine ⟨?_, ?_, h.pend_ok⟩
          · intro t ht
            simp only [updateFn] at ht
            split at ht
            · rename_i e; exact e ▸ hP
            · exact h.kp_ok t ht
          · intro t ht
            simp only [updateFn] at ht
            split at ht
            · rename_i e; exact e ▸ hP
            · exact h.armed_ok t ht
        | unreadable =>
          simp only []
          split
          · rename_i hk
            refine ⟨h.kp_ok, ?_, h.pend_ok⟩
            intro t ht
            simp only [updateFn] at ht
            split at ht
            · rename_i e; exact e ▸ h.kp_ok id hk
            · exact h.armed_ok t ht
          · split
            · exact h.of_phase _ (updateFn_armed (by simp))
            · split
              · exact h.of_phase _ (updateFn_armed (by simp))
              · exact h.of_phase _ (updateFn_armed (by simp))
        | unmatched =>
          refine ⟨?_, ?_, h.pend_ok⟩
          · intro t ht
            simp only [updateFn] at ht
            split at ht
            · cases ht
            · exact h.kp_ok t ht
          · intro t ht
            simp only [updateFn] at ht
            split at ht
            · split at ht <;> cases ht
            · exact h.armed_ok t ht
    · exact h
  · exact ⟨fun t ht => h.kp_ok t (stepRecheck_knownPaired s id gen res env t ht),
      fun t ht => h.armed_ok t (stepRecheck_armed s id gen res env t ht),
      fun t g ht => h.pend_ok t g ((stepRecheck_fields s id gen res env).1 ▸ ht)⟩
  · exact h

theorem stepRetry_frame (s : State) (id : TokenID) (gen : Gen) (env : Env) :
    Frame s (stepRetry s id gen env) := by
  unfold stepRetry
  split
  · split
    · exact ⟨rfl, rfl, rfl, rfl, rfl, updateFn_armed (by simp), fun _ h => h⟩
    · exact Frame.refl s
  · exact Frame.refl s

theorem present_false_iff (env : Env) (t : TokenID) : env.present t = false ↔ t ∉ env.tokens := by
  simp [Env.present]

theorem anyMissing_spec (s : State) (env : Env) (h : anyMissing s env = true) :
    ∃ t, t ∈ s.seen ∧ env.present t = false ∧ ((∃ g, s.pendingRemoval t = some g) ∨ s.phase t = .armed) := by
  simp only [anyMissing, Bool.or_eq_true, List.any_eq_true, Bool.and_eq_true, Bool.not_eq_true',
    decide_eq_true_eq] at h
  rcases h with ⟨t, hm, hs, hp⟩ | ⟨t, hm, ha, hp⟩
  · refine ⟨t, hm, hp, Or.inl ?_⟩
    cases hq : s.pendingRemoval t with
    | none => simp [hq] at hs
    | some g => exact ⟨g, rfl⟩
  · exact ⟨t, hm, hp, Or.inr ha⟩

/-- One step keeps `Authorized`, and a lock is only ever emitted with the screen unlocked and
    some key in `P` absent. -/
theorem step_authorized_and_safe (P : TokenID → Prop) (s : State) (ev : Event) (env : Env)
    (hA : Authorized P s) (hM : ∀ id gen, ev = .verified id gen .matched → P id) :
    Authorized P (step s ev env).1 ∧
    ((step s ev env).2 = true → env.screenLocked = false ∧ ∃ t, P t ∧ env.present t = false) := by
  cases hla : s.lockAvailable with
  | false => rw [step_unavailable ev env hla]; exact ⟨hA, by simp⟩
  | true =>
    cases ev with
    | start =>
      rw [step_start env hla]
      exact ⟨hA.of_frame (verifyEach_frame _ _ _ _), by simp⟩
    | tokenInserted id =>
      rw [step_inserted env hla]
      split
      · exact ⟨hA.of_frame (beginVerify_frame _ _ _), by simp⟩
      · exact ⟨hA, by simp⟩
    | tokenRemoved id =>
      rw [step_removed env hla]
      refine ⟨?_, by simp⟩
      unfold stepRemoved
      split
      · rename_i ha
        refine ⟨hA.kp_ok, fun t ht => hA.armed_ok t (updateFn_armed (by simp) t ht), ?_⟩
        intro t g ht
        simp only [updateFn] at ht
        split at ht
        · rename_i e; exact e ▸ hA.armed_ok id ha
        · exact hA.pend_ok t g ht
      · exact hA.of_phase _ (updateFn_armed (by simp))
    | verified id gen res =>
      rw [step_verified env hla]
      refine ⟨stepVerified_authorized P s id gen res env hA ?_, by simp⟩
      intro hr; subst hr; exact hM id gen rfl
    | timerVerifyRetry id gen =>
      rw [step_retry env hla]
      exact ⟨hA.of_frame (stepRetry_frame _ _ _ _), by simp⟩
    | timerDebounce id gen =>
      rw [step_debounce env hla]
      simp only [stepDebounce]
      split
      · rename_i hp
        have hPid : P id := hA.pend_ok id gen hp
        have h1 : Authorized P { s with timers := s.timers.erase (.debounce id gen),
                                        pendingRemoval := updateFn s.pendingRemoval id none } := by
          refine ⟨hA.kp_ok, hA.armed_ok, ?_⟩
          intro t g ht
          simp only [updateFn] at ht
          split at ht
          · cases ht
          · exact hA.pend_ok t g ht
        split
        · refine ⟨?_, by simp⟩
          split
          · exact h1.of_frame (beginVerify_frame _ _ _)
          · exact h1
        · rename_i hnp
          refine ⟨h1.of_frame (requestLock_frame _ _), ?_⟩
          intro hl
          exact ⟨(requestLock_emits _ _).mp hl, id, hPid, by simpa using hnp⟩
      · exact ⟨⟨hA.kp_ok, hA.armed_ok, hA.pend_ok⟩, by simp⟩
    | timerWakeSettle gen =>
      rw [step_wakeSettle env hla]
      simp only [stepWakeSettle]
      split
      · have h1 : Authorized P (settleBase s gen) :=
          ⟨hA.kp_ok, hA.armed_ok, fun t g ht => by cases ht⟩
        have h3 : Authorized P (disarmAbsent (settleChecks s env (settleBase s gen)) env) :=
          (h1.of_frame (verifyEach_frame _ _ _ _)).of_frame (disarmAbsent_frame _ _)
        split
        · rename_i hmiss
          refine ⟨(h3.of_frame (requestLock_frame _ _)).of_frame (reverify_frame _ _), ?_⟩
          intro hl
          obtain ⟨t, _, hnp, hor⟩ := anyMissing_spec s env hmiss
          refine ⟨(requestLock_emits _ _).mp hl, t, ?_, hnp⟩
          rcases hor with ⟨g, hg⟩ | ha
          · exact hA.pend_ok t g hg
          · exact hA.armed_ok t ha
        · exact ⟨h3.of_frame (reverify_frame _ _), by simp⟩
      · exact ⟨⟨hA.kp_ok, hA.armed_ok, hA.pend_ok⟩, by simp⟩
    | screenUnlocked =>
      rw [step_unlocked env hla]
      exact ⟨(hA.of_frame (disarmOnUnlock_frame _ _)).of_frame (reverify_frame _ _), by simp⟩
    | rescan =>
      rw [step_rescan env hla]
      exact ⟨hA.of_frame (rescan_frame _ _), by simp⟩
    | willSleep =>
      rw [step_sleep env hla]
      simp only [stepSleep]
      have h1 : Authorized P { s with wakeSettling := none, pendingRemoval := fun _ => none } :=
        ⟨hA.kp_ok, hA.armed_ok, fun t g ht => by cases ht⟩
      split
      · rename_i hgone
        refine ⟨(h1.of_frame (requestLock_frame _ _)).of_frame (verifyEach_frame _ _ _ _), ?_⟩
        intro hl
        simp only [List.any_eq_true, Bool.and_eq_true, Bool.not_eq_true'] at hgone
        obtain ⟨t, _, hs, hnp⟩ := hgone
        refine ⟨(requestLock_emits _ _).mp hl, t, ?_, hnp⟩
        cases hq : s.pendingRemoval t with
        | none => simp [hq] at hs
        | some g => exact hA.pend_ok t g hq
      · exact ⟨h1.of_frame (verifyEach_frame _ _ _ _), by simp⟩
    | didWake =>
      rw [step_wake env hla]
      simp only [stepWake]
      exact ⟨⟨hA.kp_ok, hA.armed_ok, hA.pend_ok⟩, by simp⟩
    | other =>
      rw [step_other env hla]
      exact ⟨hA, by simp⟩


/-- Unbounded execution: run a whole trace, remembering whether any step emitted a lock. -/
def runTrace : State → List (Event × Env) → State × Bool
  | s, [] => (s, false)
  | s, (ev, env) :: rest =>
    let r := step s ev env
    let r' := runTrace r.1 rest
    (r'.1, r.2 || r'.2)

/-- States reachable from start-up by any events at all, where only keys in `P` verify as paired. -/
inductive Reachable (P : TokenID → Prop) : State → Prop where
  | init (b : Bool) : Reachable P (initState b)
  | step {s : State} (ev : Event) (env : Env) :
      Reachable P s → (∀ id gen, ev = .verified id gen .matched → P id) → Reachable P (step s ev env).1

theorem Reachable.authorized {P : TokenID → Prop} {s : State} (h : Reachable P s) : Authorized P s := by
  induction h with
  | init b => exact initState_authorized P b
  | step ev env _ hM ih => exact (step_authorized_and_safe P _ ev env ih hM).1

/-- **S1.** In every reachable state, when only `pairedKey` can verify as paired, no step emits
    a lock while `pairedKey` is present. Holds for traces of any length. -/
theorem S1_no_lock_while_paired_key_present (pairedKey : TokenID) {s : State} (ev : Event) (env : Env)
    (hR : Reachable (fun t => t = pairedKey) s)
    (hM : ∀ id gen, ev = .verified id gen .matched → id = pairedKey)
    (hPresent : env.present pairedKey = true) :
    (step s ev env).2 = false := by
  cases hb : (step s ev env).2 with
  | false => rfl
  | true =>
    obtain ⟨_, t, rfl, hnp⟩ := (step_authorized_and_safe _ s ev env hR.authorized hM).2 hb
    rw [hPresent] at hnp
    cases hnp

/-- **S2.** Over any trace in which no verification ever returns `matched`, no lock is emitted. -/
theorem S2_no_match_no_lock (lockAvail : Bool) (trace : List (Event × Env))
    (hNo : ∀ ev env, (ev, env) ∈ trace → ∀ id gen, ev ≠ .verified id gen .matched) :
    (runTrace (initState lockAvail) trace).2 = false := by
  suffices h : ∀ (tr : List (Event × Env)) (s : State), Authorized (fun _ => False) s →
      (∀ ev env, (ev, env) ∈ tr → ∀ id gen, ev ≠ .verified id gen .matched) → (runTrace s tr).2 = false from
    h trace _ (initState_authorized _ _) hNo
  intro tr
  induction tr with
  | nil => intro s _ _; rfl
  | cons hd tl ih =>
    intro s hA hN
    obtain ⟨ev, env⟩ := hd
    have hstep := step_authorized_and_safe (fun _ => False) s ev env hA
      (fun id gen he => (hN ev env (List.mem_cons_self ..) id gen he).elim)
    have h1 : (step s ev env).2 = false := by
      cases hb : (step s ev env).2 with
      | false => rfl
      | true => obtain ⟨_, _, hF, _⟩ := hstep.2 hb; exact hF.elim
    have h2 := ih (step s ev env).1 hstep.1 (fun ev' env' hm => hN ev' env' (List.mem_cons_of_mem _ hm))
    simp [runTrace, h1, h2]

/-! ## Bookkeeping invariants -/

/-- Every key with a phase or a pending removal is in `seen`. This is what lets the model's
    "for every tracked key" loops stand in for Swift's loops over dictionary keys. -/
structure Tracked (s : State) : Prop where
  ph : ∀ t, s.phase t ≠ .none → t ∈ s.seen
  pend : ∀ t g, s.pendingRemoval t = some g → t ∈ s.seen

theorem Tracked.mono {s s' : State} (h : Tracked s)
    (hph : ∀ t, s'.phase t ≠ .none → s.phase t ≠ .none)
    (hpend : ∀ t g, s'.pendingRemoval t = some g → ∃ g', s.pendingRemoval t = some g')
    (hseen : ∀ t, t ∈ s.seen → t ∈ s'.seen) : Tracked s' :=
  ⟨fun t ht => hseen t (h.ph t (hph t ht)),
   fun t g ht => by obtain ⟨g', hg'⟩ := hpend t g ht; exact hseen t (h.pend t g' hg')⟩

theorem beginVerify_tracked {s : State} (id : TokenID) (polls : Nat) (h : Tracked s) :
    Tracked (beginVerify s id polls) := by
  refine ⟨?_, ?_⟩
  · intro t ht
    simp only [beginVerify, updateFn] at ht ⊢
    by_cases e : t = id
    · simp [e]
    · simp only [e, if_false] at ht
      exact List.mem_cons_of_mem _ (h.ph t ht)
  · intro t g ht
    exact List.mem_cons_of_mem _ (h.pend t g ht)

theorem verifyEach_tracked (cond : State → TokenID → Bool) (polls : Nat) (ids : List TokenID) :
    ∀ s, Tracked s → Tracked (verifyEach cond polls ids s) := by
  induction ids with
  | nil => intro s h; exact h
  | cons hd tl ih =>
    intro s h
    simp only [verifyEach, List.foldl_cons]
    split
    · exact ih _ (beginVerify_tracked hd polls h)
    · exact ih s h

theorem reverify_tracked {s : State} (env : Env) (h : Tracked s) : Tracked (reverify s env) := by
  apply verifyEach_tracked
  refine h.mono ?_ (fun t g ht => ⟨g, ht⟩) (fun _ ht => ht)
  intro t ht
  simp only [dropAbsentUnarmed] at ht
  split at ht
  · exact absurd rfl ht
  · exact ht

theorem disarmAbsent_tracked {s : State} (env : Env) (h : Tracked s) : Tracked (disarmAbsent s env) := by
  refine h.mono ?_ (fun t g ht => ⟨g, ht⟩) (fun _ ht => ht)
  intro t ht
  simp only [disarmAbsent] at ht
  split at ht
  · exact absurd rfl ht
  · exact ht

theorem disarmOnUnlock_tracked {s : State} (env : Env) (h : Tracked s) : Tracked (disarmOnUnlock s env) := by
  refine h.mono ?_ (fun t g ht => ⟨g, ht⟩) (fun _ ht => ht)
  intro t ht
  simp only [disarmOnUnlock] at ht
  split at ht
  · exact absurd rfl ht
  · exact ht

theorem requestLock_tracked {s : State} (env : Env) (h : Tracked s) : Tracked (requestLock s env).1 := by
  unfold requestLock
  split
  · exact h
  · exact ⟨h.ph, h.pend⟩

theorem stepVerified_fields (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env) :
    (stepVerified s id gen res env).pendingRemoval = s.pendingRemoval ∧
    (stepVerified s id gen res env).wakeSettling = s.wakeSettling ∧
    (stepVerified s id gen res env).timers = s.timers ∧
    (stepVerified s id gen res env).seen = s.seen ∧
    (stepVerified s id gen res env).lockAvailable = s.lockAvailable := by
  unfold stepVerified
  repeat (first | exact ⟨rfl, rfl, rfl, rfl, rfl⟩ | exact stepRecheck_fields s id gen res env | split)

theorem stepVerified_phase_other (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env)
    (t : TokenID) (hne : t ≠ id) : (stepVerified s id gen res env).phase t = s.phase t := by
  have hu : ∀ v : Phase, updateFn s.phase id v t = s.phase t := fun v => by simp [updateFn, hne]
  unfold stepVerified
  split
  · split
    · split
      · exact hu _
      · cases res with
        | matched => exact hu _
        | unmatched => exact hu _
        | unreadable =>
          simp only []
          split
          · exact hu _
          · split
            · exact hu _
            · split <;> exact hu _
    · rfl
  · exact stepRecheck_phase_other s id gen res env t hne
  · rfl

theorem stepVerified_phase_ne_none (s : State) (id : TokenID) (gen : Gen) (res : Verification) (env : Env)
    (t : TokenID) (ht : (stepVerified s id gen res env).phase t ≠ .none) : s.phase t ≠ .none := by
  by_cases e : t = id
  · subst e
    intro hn
    apply ht
    simp [stepVerified, hn]
  · rwa [stepVerified_phase_other s id gen res env t e] at ht

theorem stepRetry_phase_other (s : State) (id : TokenID) (gen : Gen) (env : Env)
    (t : TokenID) (hne : t ≠ id) : (stepRetry s id gen env).phase t = s.phase t := by
  have hu : ∀ v : Phase, updateFn s.phase id v t = s.phase t := fun v => by simp [updateFn, hne]
  unfold stepRetry
  split
  · split
    · exact hu _
    · rfl
  · rfl

theorem Tracked.of_frame_phase {s s' : State} (h : Tracked s)
    (hph : ∀ t, s'.phase t ≠ .none → s.phase t ≠ .none)
    (hp : s'.pendingRemoval = s.pendingRemoval) (hs : s'.seen = s.seen) : Tracked s' :=
  h.mono hph (fun _ g ht => ⟨g, hp ▸ ht⟩) (fun _ ht => hs ▸ ht)

theorem step_tracked (s : State) (ev : Event) (env : Env) (hT : Tracked s) : Tracked (step s ev env).1 := by
  cases hla : s.lockAvailable with
  | false => rw [step_unavailable ev env hla]; exact hT
  | true =>
    cases ev with
    | start => rw [step_start env hla]; exact verifyEach_tracked _ _ _ _ hT
    | tokenInserted id =>
      rw [step_inserted env hla]
      split
      · exact beginVerify_tracked _ _ hT
      · exact hT
    | tokenRemoved id =>
      rw [step_removed env hla]
      simp only [stepRemoved]
      split
      · rename_i ha
        refine ⟨?_, ?_⟩
        · intro t ht
          simp only [updateFn] at ht
          split at ht
          · exact absurd rfl ht
          · exact hT.ph t ht
        · intro t g ht
          simp only [updateFn] at ht
          split at ht
          · rename_i e; rw [e]; exact hT.ph id (by rw [ha]; simp)
          · exact hT.pend t g ht
      · refine hT.of_frame_phase ?_ rfl rfl
        intro t ht
        simp only [updateFn] at ht
        split at ht
        · exact absurd rfl ht
        · exact ht
    | verified id gen res =>
      rw [step_verified env hla]
      obtain ⟨hp, _, _, hs, _⟩ := stepVerified_fields s id gen res env
      exact hT.of_frame_phase (stepVerified_phase_ne_none s id gen res env) hp hs
    | timerVerifyRetry id gen =>
      rw [step_retry env hla]
      have hf := stepRetry_frame s id gen env
      refine hT.mono ?_ (fun t g ht => ⟨g, hf.pr ▸ ht⟩) hf.seen
      intro t ht
      by_cases e : t = id
      · subst e
        intro hn
        apply ht
        simp [stepRetry, hn]
      · rwa [stepRetry_phase_other s id gen env t e] at ht
    | timerDebounce id gen =>
      rw [step_debounce env hla]
      simp only [stepDebounce]
      have h1 : Tracked { s with timers := s.timers.erase (.debounce id gen),
                                 pendingRemoval := updateFn s.pendingRemoval id none } := by
        refine hT.mono (fun _ ht => ht) ?_ (fun _ ht => ht)
        intro t g ht
        simp only [updateFn] at ht
        split at ht
        · cases ht
        · exact ⟨g, ht⟩
      split
      · split
        · split
          · exact beginVerify_tracked _ _ h1
          · exact h1
        · exact requestLock_tracked env h1
      · exact ⟨hT.ph, hT.pend⟩
    | timerWakeSettle gen =>
      rw [step_wakeSettle env hla]
      simp only [stepWakeSettle]
      split
      · have h1 : Tracked (settleBase s gen) := ⟨hT.ph, fun t g ht => by cases ht⟩
        have h3 : Tracked (disarmAbsent (settleChecks s env (settleBase s gen)) env) :=
          disarmAbsent_tracked env (verifyEach_tracked _ _ _ _ h1)
        split
        · exact reverify_tracked env (requestLock_tracked env h3)
        · exact reverify_tracked env h3
      · exact ⟨hT.ph, hT.pend⟩
    | screenUnlocked =>
      rw [step_unlocked env hla]
      exact reverify_tracked env (disarmOnUnlock_tracked env hT)
    | rescan =>
      rw [step_rescan env hla]
      have hR := reverify_tracked env hT
      obtain ⟨hph, _, hpr, _, _, hseen, _⟩ := recheckArmed_fields env.tokens (reverify s env)
      exact hR.of_frame_phase (fun t ht => by rw [recheckArmed, hph] at ht; exact ht)
        (by rw [recheckArmed, hpr]) (by rw [recheckArmed, hseen])
    | willSleep =>
      rw [step_sleep env hla]
      simp only [stepSleep]
      have h1 : Tracked { s with wakeSettling := none, pendingRemoval := fun _ => none } :=
        ⟨hT.ph, fun t g ht => by cases ht⟩
      split
      · exact verifyEach_tracked _ _ _ _ (requestLock_tracked env h1)
      · exact verifyEach_tracked _ _ _ _ h1
    | didWake => rw [step_wake env hla]; exact ⟨hT.ph, hT.pend⟩
    | other => rw [step_other env hla]; exact hT


/-- Every pending removal has a scheduled timer that will judge it: its own debounce timer, or
    the wake-settle timer if the Mac has just woken. -/
structure TimersOK (s : State) : Prop where
  ws : ∀ w, s.wakeSettling = some w → Timer.wakeSettle w ∈ s.timers
  pend : ∀ t g, s.pendingRemoval t = some g → Timer.debounce t g ∈ s.timers ∨ s.wakeSettling.isSome = true

theorem TimersOK.of_frame {a b : State} (h : TimersOK a) (f : Frame a b) : TimersOK b := by
  refine ⟨?_, ?_⟩
  · intro w hw
    rw [f.tm]; exact h.ws w (f.ws ▸ hw)
  · intro t g ht
    rw [f.tm, f.ws]; exact h.pend t g (f.pr ▸ ht)

theorem TimersOK.of_fields {a b : State} (h : TimersOK a) (hp : b.pendingRemoval = a.pendingRemoval)
    (hw : b.wakeSettling = a.wakeSettling) (ht : b.timers = a.timers) : TimersOK b := by
  refine ⟨?_, ?_⟩
  · intro w hw'
    rw [ht]; exact h.ws w (hw ▸ hw')
  · intro t g ht'
    rw [ht, hw]; exact h.pend t g (hp ▸ ht')

theorem step_timersOK (s : State) (ev : Event) (env : Env) (hK : TimersOK s) : TimersOK (step s ev env).1 := by
  cases hla : s.lockAvailable with
  | false => rw [step_unavailable ev env hla]; exact hK
  | true =>
    cases ev with
    | start => rw [step_start env hla]; exact hK.of_frame (verifyEach_frame _ _ _ _)
    | tokenInserted id =>
      rw [step_inserted env hla]
      split
      · exact hK.of_frame (beginVerify_frame _ _ _)
      · exact hK
    | tokenRemoved id =>
      rw [step_removed env hla]
      simp only [stepRemoved]
      split
      · refine ⟨?_, ?_⟩
        · intro w hw
          have := hK.ws w hw
          simp only []
          split
          · exact this
          · exact List.mem_cons_of_mem _ this
        · intro t g ht
          simp only [updateFn] at ht
          simp only []
          cases hws : s.wakeSettling.isSome with
          | true => exact Or.inr rfl
          | false =>
            left
            simp only [Bool.false_eq_true, if_false]
            split at ht
            · rename_i e
              cases ht
              rw [e]
              exact List.mem_cons_self ..
            · rcases hK.pend t g ht with h | h
              · exact List.mem_cons_of_mem _ h
              · rw [hws] at h; cases h
      · exact hK.of_fields rfl rfl rfl
    | verified id gen res =>
      rw [step_verified env hla]
      obtain ⟨hp, hw, ht, _, _⟩ := stepVerified_fields s id gen res env
      exact hK.of_fields hp hw ht
    | timerVerifyRetry id gen => rw [step_retry env hla]; exact hK.of_frame (stepRetry_frame _ _ _ _)
    | timerDebounce id gen =>
      rw [step_debounce env hla]
      simp only [stepDebounce]
      split
      · rename_i hp
        have h1 : TimersOK { s with timers := s.timers.erase (.debounce id gen),
                                    pendingRemoval := updateFn s.pendingRemoval id none } := by
          refine ⟨?_, ?_⟩
          · intro w hw
            exact (List.mem_erase_of_ne (by simp)).mpr (hK.ws w hw)
          · intro t g ht
            simp only [updateFn] at ht
            split at ht
            · cases ht
            · rename_i hne
              rcases hK.pend t g ht with h | h
              · left
                exact (List.mem_erase_of_ne (by simp [hne])).mpr h
              · exact Or.inr h
        split
        · split
          · exact h1.of_frame (beginVerify_frame _ _ _)
          · exact h1
        · exact h1.of_frame (requestLock_frame _ _)
      · rename_i hp
        refine ⟨?_, ?_⟩
        · intro w hw
          exact (List.mem_erase_of_ne (by simp)).mpr (hK.ws w hw)
        · intro t g ht
          rcases hK.pend t g ht with h | h
          · left
            refine (List.mem_erase_of_ne ?_).mpr h
            intro heq
            injection heq with e1 e2
            subst e1; subst e2
            exact hp ht
          · exact Or.inr h
    | timerWakeSettle gen =>
      rw [step_wakeSettle env hla]
      simp only [stepWakeSettle]
      split
      · have h1 : TimersOK (settleBase s gen) :=
          ⟨fun w hw => (by cases hw), fun t g ht => (by cases ht)⟩
        have h3 : TimersOK (disarmAbsent (settleChecks s env (settleBase s gen)) env) :=
          (h1.of_frame (verifyEach_frame _ _ _ _)).of_frame (disarmAbsent_frame _ _)
        split
        · exact (h3.of_frame (requestLock_frame _ _)).of_frame (reverify_frame _ _)
        · exact h3.of_frame (reverify_frame _ _)
      · rename_i hne
        refine ⟨?_, ?_⟩
        · intro w hw
          refine (List.mem_erase_of_ne ?_).mpr (hK.ws w hw)
          intro heq
          injection heq with e
          subst e
          exact hne hw
        · intro t g ht
          rcases hK.pend t g ht with h | h
          · exact Or.inl ((List.mem_erase_of_ne (by simp)).mpr h)
          · exact Or.inr h
    | screenUnlocked =>
      rw [step_unlocked env hla]
      exact (hK.of_frame (disarmOnUnlock_frame _ _)).of_frame (reverify_frame _ _)
    | rescan => rw [step_rescan env hla]; exact hK.of_frame (rescan_frame _ _)
    | willSleep =>
      rw [step_sleep env hla]
      simp only [stepSleep]
      have h1 : TimersOK { s with wakeSettling := none, pendingRemoval := fun _ => none } :=
        ⟨fun w hw => (by cases hw), fun t g ht => (by cases ht)⟩
      split
      · exact (h1.of_frame (requestLock_frame _ _)).of_frame (verifyEach_frame _ _ _ _)
      · exact h1.of_frame (verifyEach_frame _ _ _ _)
    | didWake =>
      rw [step_wake env hla]
      refine ⟨?_, ?_⟩
      · intro w hw
        simp only [stepWake] at hw ⊢
        cases hw
        exact List.mem_cons_self ..
      · intro t g ht
        exact Or.inr rfl
    | other => rw [step_other env hla]; exact hK


/-! ## A lock that is owed is never dropped -/

theorem anyMissing_of_pending {s : State} {env : Env} {id : TokenID} {g : Gen} (hT : Tracked s)
    (hp : s.pendingRemoval id = some g) (habs : env.present id = false) : anyMissing s env = true := by
  simp only [anyMissing, Bool.or_eq_true, List.any_eq_true, Bool.and_eq_true, Bool.not_eq_true']
  exact Or.inl ⟨id, hT.pend id g hp, by simp [hp], habs⟩

theorem anyMissing_of_armed {s : State} {env : Env} {id : TokenID} (hT : Tracked s)
    (ha : s.phase id = .armed) (habs : env.present id = false) : anyMissing s env = true := by
  simp only [anyMissing, Bool.or_eq_true, List.any_eq_true, Bool.and_eq_true, Bool.not_eq_true',
    decide_eq_true_eq]
  exact Or.inr ⟨id, hT.ph id (by rw [ha]; simp), ha, habs⟩

/-- **Pending removals are only discharged by a lock.** If key `id` has a pending removal, is
    absent, and the screen is unlocked, then whatever event arrives next, either a lock is
    emitted or the removal is still pending. No retry, re-scan, stale timer, insertion report,
    sleep or wake can make it disappear. -/
theorem pending_survives_or_locks (s : State) (ev : Event) (env : Env) (id : TokenID) (g : Gen)
    (hT : Tracked s) (hp : s.pendingRemoval id = some g)
    (habs : env.present id = false) (hun : env.screenLocked = false) :
    (step s ev env).2 = true ∨ ∃ g', (step s ev env).1.pendingRemoval id = some g' := by
  have keep : ∀ s' : State, Frame s s' → ∃ g', s'.pendingRemoval id = some g' :=
    fun s' f => ⟨g, f.pr ▸ hp⟩
  have emits : ∀ x : State, (requestLock x env).2 = true := fun x => (requestLock_emits x env).mpr hun
  cases hla : s.lockAvailable with
  | false => rw [step_unavailable ev env hla]; exact Or.inr ⟨g, hp⟩
  | true =>
    cases ev with
    | start => rw [step_start env hla]; exact Or.inr (keep _ (verifyEach_frame _ _ _ _))
    | tokenInserted id' =>
      rw [step_inserted env hla]
      split
      · exact Or.inr (keep _ (beginVerify_frame _ _ _))
      · exact Or.inr ⟨g, hp⟩
    | tokenRemoved id' =>
      rw [step_removed env hla]
      right
      simp only [stepRemoved]
      split
      · simp only [updateFn]
        split
        · exact ⟨_, rfl⟩
        · exact ⟨g, hp⟩
      · exact ⟨g, hp⟩
    | verified id' gen res =>
      rw [step_verified env hla]
      exact Or.inr ⟨g, (stepVerified_fields s id' gen res env).1 ▸ hp⟩
    | timerVerifyRetry id' gen =>
      rw [step_retry env hla]; exact Or.inr (keep _ (stepRetry_frame _ _ _ _))
    | timerDebounce id' gen =>
      rw [step_debounce env hla]
      simp only [stepDebounce]
      split
      · by_cases e : id' = id
        · subst e
          simp only [habs, Bool.false_eq_true, if_false]
          exact Or.inl (emits _)
        · have hp1 : updateFn s.pendingRemoval id' none id = some g := by
            simp only [updateFn]
            rw [if_neg (fun h => e h.symm)]
            exact hp
          split
          · right
            split
            · exact ⟨g, by simpa [beginVerify] using hp1⟩
            · exact ⟨g, hp1⟩
          · right
            refine ⟨g, ?_⟩
            rw [(requestLock_frame _ env).pr]
            exact hp1
      · exact Or.inr ⟨g, hp⟩
    | timerWakeSettle gen =>
      rw [step_wakeSettle env hla]
      simp only [stepWakeSettle]
      split
      · left
        rw [if_pos (anyMissing_of_pending hT hp habs)]
        exact emits _
      · exact Or.inr ⟨g, hp⟩
    | screenUnlocked =>
      rw [step_unlocked env hla]
      exact Or.inr (keep _ (Frame.trans (disarmOnUnlock_frame _ _) (reverify_frame _ _)))
    | rescan => rw [step_rescan env hla]; exact Or.inr (keep _ (rescan_frame _ _))
    | willSleep =>
      rw [step_sleep env hla]
      simp only [stepSleep]
      left
      have hgone : (s.seen.any fun t => (s.pendingRemoval t).isSome && !env.present t) = true := by
        simp only [List.any_eq_true, Bool.and_eq_true, Bool.not_eq_true']
        exact ⟨id, hT.pend id g hp, by simp [hp], habs⟩
      rw [if_pos hgone]
      exact emits _
    | didWake => rw [step_wake env hla]; exact Or.inr ⟨g, hp⟩
    | other => rw [step_other env hla]; exact Or.inr ⟨g, hp⟩

/-- **An armed key that has left is only disarmed by a lock, a registered removal, or an
    unlock.** If `id` is armed, absent, and the screen is unlocked, then after any event other
    than an unlock: a lock was emitted, or `id` is still armed, or its removal is now pending. -/
theorem armed_survives_or_locks (s : State) (ev : Event) (env : Env) (id : TokenID)
    (hT : Tracked s) (ha : s.phase id = .armed)
    (habs : env.present id = false) (hun : env.screenLocked = false) (hev : ev ≠ .screenUnlocked) :
    (step s ev env).2 = true ∨ (step s ev env).1.phase id = .armed ∨
      ∃ g, (step s ev env).1.pendingRemoval id = some g := by
  have emits : ∀ x : State, (requestLock x env).2 = true := fun x => (requestLock_emits x env).mpr hun
  have hnm : id ∉ env.tokens := (present_false_iff env id).mp habs
  cases hla : s.lockAvailable with
  | false => rw [step_unavailable ev env hla]; exact Or.inr (Or.inl ha)
  | true =>
    cases ev with
    | start =>
      rw [step_start env hla]
      exact Or.inr (Or.inl ((verifyEach_phase_of_not_mem _ _ id env.tokens s hnm).trans ha))
    | tokenInserted id' =>
      rw [step_inserted env hla]
      right; left
      split
      · rename_i hc
        have hne : id ≠ id' := by
          intro e; subst e; rw [habs] at hc; exact absurd hc.1 (by simp)
        simp [beginVerify, updateFn, hne, ha]
      · exact ha
    | tokenRemoved id' =>
      rw [step_removed env hla]
      simp only [stepRemoved]
      by_cases e : id' = id
      · subst e
        right; right
        rw [if_pos ha]
        exact ⟨s.counter + 1, by simp [updateFn]⟩
      · right; left
        have hne : id ≠ id' := fun h => e h.symm
        split <;> simp [updateFn, hne, ha]
    | verified id' gen res =>
      rw [step_verified env hla]
      right; left
      by_cases e : id' = id
      · subst e
        simp [stepVerified, stepRecheck, ha, habs]
      · rw [stepVerified_phase_other s id' gen res env id (fun h => e h.symm)]; exact ha
    | timerVerifyRetry id' gen =>
      rw [step_retry env hla]
      right; left
      by_cases e : id' = id
      · subst e
        simp [stepRetry, ha]
      · rw [stepRetry_phase_other s id' gen env id (fun h => e h.symm)]; exact ha
    | timerDebounce id' gen =>
      rw [step_debounce env hla]
      simp only [stepDebounce]
      split
      · by_cases e : id' = id
        · subst e
          simp only [habs, Bool.false_eq_true, if_false]
          exact Or.inl (emits _)
        · have hne : id ≠ id' := fun h => e h.symm
          right; left
          split
          · split
            · simp [beginVerify, updateFn, hne, ha]
            · exact ha
          · rw [requestLock_phase]; exact ha
      · exact Or.inr (Or.inl ha)
    | timerWakeSettle gen =>
      rw [step_wakeSettle env hla]
      simp only [stepWakeSettle]
      split
      · left
        rw [if_pos (anyMissing_of_armed hT ha habs)]
        exact emits _
      · exact Or.inr (Or.inl ha)
    | screenUnlocked => exact absurd rfl hev
    | rescan =>
      rw [step_rescan env hla]
      refine Or.inr (Or.inl ?_)
      rw [recheckArmed_phase]
      exact reverify_keeps_armed s env id ha
    | willSleep =>
      rw [step_sleep env hla]
      simp only [stepSleep]
      right; left
      apply verifyEach_keeps_armed
      · intro acc h; simp [h]
      · split
        · rw [requestLock_phase]; exact ha
        · exact ha
    | didWake => rw [step_wake env hla]; exact Or.inr (Or.inl ha)
    | other => rw [step_other env hla]; exact Or.inr (Or.inl ha)

/-! ## The timer that is scheduled does lock -/

/-- The event that delivers a scheduled timer. -/
def Timer.fire : Timer → Event
  | .debounce id gen => .timerDebounce id gen
  | .wakeSettle gen => .timerWakeSettle gen

theorem debounce_locks (s : State) (env : Env) (id : TokenID) (g : Gen)
    (hla : s.lockAvailable = true) (hp : s.pendingRemoval id = some g)
    (habs : env.present id = false) (hun : env.screenLocked = false) :
    (step s (.timerDebounce id g) env).2 = true := by
  rw [step_debounce env hla]
  simp only [stepDebounce, hp, habs, if_true, Bool.false_eq_true, if_false]
  exact (requestLock_emits _ env).mpr hun

theorem wakeSettle_locks (s : State) (env : Env) (id : TokenID) (w : Gen)
    (hla : s.lockAvailable = true) (hT : Tracked s) (hw : s.wakeSettling = some w)
    (howed : s.phase id = .armed ∨ ∃ g, s.pendingRemoval id = some g)
    (habs : env.present id = false) (hun : env.screenLocked = false) :
    (step s (.timerWakeSettle w) env).2 = true := by
  rw [step_wakeSettle env hla]
  have hm : anyMissing s env = true := by
    rcases howed with ha | ⟨g, hp⟩
    · exact anyMissing_of_armed hT ha habs
    · exact anyMissing_of_pending hT hp habs
  simp only [stepWakeSettle, hw, if_true, hm]
  exact (requestLock_emits _ env).mpr hun

/-! ## Reachable states, and the three results stated on them -/

/-- States reachable from start-up by any sequence of events whatsoever. -/
inductive Run : State → Prop where
  | init (b : Bool) : Run (initState b)
  | step {s : State} (ev : Event) (env : Env) : Run s → Run (step s ev env).1

theorem Run.tracked {s : State} (h : Run s) : Tracked s := by
  induction h with
  | init b => exact ⟨fun t ht => absurd rfl ht, fun t g ht => by cases ht⟩
  | step ev env _ ih => exact step_tracked _ ev env ih

theorem Run.timersOK {s : State} (h : Run s) : TimersOK s := by
  induction h with
  | init b => exact ⟨fun w hw => (by cases hw), fun t g ht => (by cases ht)⟩
  | step ev env _ ih => exact step_timersOK _ ev env ih

theorem Run.unavailable_never_pending {s : State} (h : Run s) (hla : s.lockAvailable = false) :
    ∀ t, s.pendingRemoval t = none := by
  induction h with
  | init b => intro t; rfl
  | @step s0 ev env hr ih =>
    cases h0 : s0.lockAvailable with
    | false =>
      rw [step_unavailable ev env h0] at hla ⊢
      exact ih h0
    | true =>
      have hkeep : (WalkAwayCore.step s0 ev env).1.lockAvailable = true := by
        cases ev with
        | start => rw [step_start env h0]; exact (verifyEach_frame _ _ _ _).la.trans h0
        | tokenInserted id =>
          rw [step_inserted env h0]
          split
          · exact h0
          · exact h0
        | tokenRemoved id => rw [step_removed env h0]; simp only [stepRemoved]; split <;> exact h0
        | verified id gen res =>
          rw [step_verified env h0]; exact (stepVerified_fields s0 id gen res env).2.2.2.2.trans h0
        | timerVerifyRetry id gen => rw [step_retry env h0]; exact (stepRetry_frame _ _ _ _).la.trans h0
        | timerDebounce id gen =>
          rw [step_debounce env h0]
          simp only [stepDebounce]
          split
          · split
            · split
              · exact h0
              · exact h0
            · exact (requestLock_frame _ env).la.trans h0
          · exact h0
        | timerWakeSettle gen =>
          rw [step_wakeSettle env h0]
          simp only [stepWakeSettle]
          have hb : (disarmAbsent (settleChecks s0 env (settleBase s0 gen)) env).lockAvailable = true :=
            ((disarmAbsent_frame _ env).la.trans (verifyEach_frame _ _ _ _).la).trans h0
          split
          · split
            · exact ((reverify_frame _ env).la.trans (requestLock_frame _ env).la).trans hb
            · exact (reverify_frame _ env).la.trans hb
          · exact h0
        | screenUnlocked =>
          rw [step_unlocked env h0]
          exact ((reverify_frame _ env).la.trans (disarmOnUnlock_frame _ env).la).trans h0
        | rescan => rw [step_rescan env h0]; exact (rescan_frame _ env).la.trans h0
        | willSleep =>
          rw [step_sleep env h0]
          simp only [stepSleep]
          split
          · exact ((verifyEach_frame _ _ _ _).la.trans (requestLock_frame _ env).la).trans h0
          · exact (verifyEach_frame _ _ _ _).la.trans h0
        | didWake => rw [step_wake env h0]; exact h0
        | other => rw [step_other env h0]; exact h0
      rw [hkeep] at hla
      cases hla

/-- **L1a. A reported removal always has a live timer that locks.** In every reachable state,
    if key `id` has a pending removal, then some timer is scheduled whose delivery emits a lock
    whenever `id` is still absent and the screen is unlocked. -/
theorem pending_removal_has_locking_timer {s : State} (hR : Run s) (id : TokenID) (g : Gen)
    (hp : s.pendingRemoval id = some g) :
    ∃ tm, tm ∈ s.timers ∧ ∀ env : Env, env.present id = false → env.screenLocked = false →
      (step s tm.fire env).2 = true := by
  have hla : s.lockAvailable = true := by
    cases h : s.lockAvailable with
    | true => rfl
    | false => have := hR.unavailable_never_pending h id; rw [this] at hp; cases hp
  cases hws : s.wakeSettling with
  | some w =>
    refine ⟨.wakeSettle w, hR.timersOK.ws w hws, ?_⟩
    intro env habs hun
    exact wakeSettle_locks s env id w hla hR.tracked hws (Or.inr ⟨g, hp⟩) habs hun
  | none =>
    rcases hR.timersOK.pend id g hp with h | h
    · refine ⟨.debounce id g, h, ?_⟩
      intro env habs hun
      exact debounce_locks s env id g hla hp habs hun
    · rw [hws] at h; cases h

/-- The key is owed a lock: it is armed, or its removal is pending. -/
def Owed (s : State) (id : TokenID) : Prop := s.phase id = .armed ∨ ∃ g, s.pendingRemoval id = some g

/-- **L1b. An owed lock is never dropped, over traces of any length.** Start in a reachable
    state where `id` is owed a lock. Run any trace during which `id` stays absent, the screen
    stays unlocked, and nobody unlocks. Then either some step emitted a lock, or `id` is still
    owed one at the end. -/
theorem owed_lock_is_never_dropped (id : TokenID) (trace : List (Event × Env)) :
    ∀ s, Run s → Owed s id →
      (∀ ev env, (ev, env) ∈ trace →
        env.present id = false ∧ env.screenLocked = false ∧ ev ≠ .screenUnlocked) →
      (runTrace s trace).2 = true ∨ Owed (runTrace s trace).1 id := by
  induction trace with
  | nil => intro s _ ho _; exact Or.inr ho
  | cons hd tl ih =>
    intro s hR ho hq
    obtain ⟨ev, env⟩ := hd
    obtain ⟨habs, hun, hev⟩ := hq ev env (List.mem_cons_self ..)
    have hstep : (step s ev env).2 = true ∨ Owed (step s ev env).1 id := by
      by_cases hpend : ∃ g, s.pendingRemoval id = some g
      · obtain ⟨g, hp⟩ := hpend
        rcases pending_survives_or_locks s ev env id g hR.tracked hp habs hun with h | h
        · exact Or.inl h
        · exact Or.inr (Or.inr h)
      · rcases ho with ha | hp
        · rcases armed_survives_or_locks s ev env id hR.tracked ha habs hun hev with h | h | h
          · exact Or.inl h
          · exact Or.inr (Or.inl h)
          · exact Or.inr (Or.inr h)
        · exact absurd hp hpend
    simp only [runTrace]
    rcases hstep with h | h
    · left; simp [h]
    · rcases ih (step s ev env).1 (Run.step ev env hR) h
          (fun ev' env' hm => hq ev' env' (List.mem_cons_of_mem _ hm)) with h2 | h2
      · left; simp [h2]
      · exact Or.inr h2

/-- **L1c. After a wake, the wake-settle timer locks for any owed key.** In a reachable state
    where `id` is owed a lock, a wake schedules a timer whose delivery emits a lock whenever
    `id` is absent and the screen is unlocked, even if macOS never reported the removal. -/
theorem wake_then_settle_locks {s : State} (hR : Run s) (id : TokenID) (envWake env : Env)
    (hla : s.lockAvailable = true) (ho : Owed s id)
    (habs : env.present id = false) (hun : env.screenLocked = false) :
    Timer.wakeSettle (s.counter + 1) ∈ (step s .didWake envWake).1.timers ∧
    (step (step s .didWake envWake).1 (.timerWakeSettle (s.counter + 1)) env).2 = true := by
  have hR' : Run (step s .didWake envWake).1 := Run.step .didWake envWake hR
  rw [step_wake envWake hla] at hR' ⊢
  refine ⟨List.mem_cons_self .., ?_⟩
  exact wakeSettle_locks (stepWake s) env id (s.counter + 1) hla hR'.tracked rfl ho habs hun

/-- When the lock function is unavailable, nothing is ever emitted. -/
theorem lock_unavailable_never_locks (s : State) (ev : Event) (env : Env) (h : s.lockAvailable = false) :
    (step s ev env).2 = false := by
  rw [step_unavailable ev env h]

/-! ## L2: a present key is never left unchecked, and a matched answer arms it

The Swift search checks "a present, readable, paired key is armed within 100 s". The model has
no clock and does not track verification requests or retry timers, so that statement cannot be
made here. What can be proved for every state and every sequence:

* `matched_answer_arms`: an answer of `matched` to a key's current check arms it, whatever
  its standing was (checking, awaiting unlock, unreadable, unpaired).
* `known_key_arms_while_unreadable`: a key already verified in this session arms even when its
  certificates cannot be read (the lock-screen case).
* `stale_answer_changes_nothing`: an answer to an old check is ignored.
* `recheck_covers_every_present_key`: after start, an unlock or a re-scan (which is what the
  30 s recheck timer delivers), every present key is either armed or has a check in progress.
  No present key is left sitting in a dead-end standing.

Not proved: that the check's answer arrives, or that the timers fire. Those are the shell's. -/

theorem matched_answer_arms (s : State) (env : Env) (id : TokenID) (g a p : Nat) (st : Standing)
    (hla : s.lockAvailable = true) (hph : s.phase id = .unarmed g a p st) (hpr : env.present id = true) :
    (step s (.verified id g .matched) env).1.phase id = .armed := by
  simp [step, hla, stepVerified, hph, hpr, updateFn]

theorem known_key_arms_while_unreadable (s : State) (env : Env) (id : TokenID) (g a p : Nat) (st : Standing)
    (hla : s.lockAvailable = true) (hph : s.phase id = .unarmed g a p st) (hpr : env.present id = true)
    (hk : s.knownPaired id = true) :
    (step s (.verified id g .unreadable) env).1.phase id = .armed := by
  simp [step, hla, stepVerified, hph, hpr, hk, updateFn]

theorem stale_answer_changes_nothing (s : State) (env : Env) (id : TokenID) (g g' a p : Nat) (st : Standing)
    (res : Verification) (hph : s.phase id = .unarmed g a p st) (hne : g ≠ g') :
    (step s (.verified id g' res) env).1 = s := by
  by_cases hla : s.lockAvailable = false
  · simp [step, hla]
  · simp [step, hla, stepVerified, hph, hne]

theorem needsFreshCheck_false_iff (p : Phase) :
    needsFreshCheck p = false ↔ p = .armed ∨ ∃ g a n, p = .unarmed g a n .checking := by
  cases p with
  | none => simp [needsFreshCheck]
  | armed => simp [needsFreshCheck]
  | unarmed g a n st => cases st <;> simp [needsFreshCheck]

/-- If `cond` starts a check for every token that needs one, then after `verifyEach` over a list
    containing `t`, token `t` is armed or being checked. -/
theorem verifyEach_settles (cond : State → TokenID → Bool) (polls : Nat) (t : TokenID)
    (hc : ∀ acc id, needsFreshCheck (acc.phase id) = true → cond acc id = true)
    (ids : List TokenID) : ∀ s, (t ∈ ids ∨ needsFreshCheck (s.phase t) = false) →
      needsFreshCheck ((verifyEach cond polls ids s).phase t) = false := by
  induction ids with
  | nil =>
    intro s hs
    rcases hs with hmem | hdone
    · cases hmem
    · exact hdone
  | cons hd tl ih =>
    intro s hs
    simp only [verifyEach, List.foldl_cons]
    have key : t ∈ tl ∨ needsFreshCheck ((if cond s hd = true then beginVerify s hd polls else s).phase t) = false := by
      by_cases hmem : t ∈ tl
      · exact Or.inl hmem
      · refine Or.inr ?_
        by_cases hcond : cond s hd = true
        · rw [if_pos hcond]
          by_cases hth : t = hd
          · subst hth; simp [beginVerify, updateFn, needsFreshCheck]
          · have hdone : needsFreshCheck (s.phase t) = false := by
              rcases hs with hm | hd'
              · rcases List.mem_cons.mp hm with h1 | h2
                · exact absurd h1 hth
                · exact absurd h2 hmem
              · exact hd'
            simpa [beginVerify, updateFn, hth] using hdone
        · rw [if_neg hcond]
          rcases hs with hm | hd'
          · rcases List.mem_cons.mp hm with h1 | h2
            · subst h1
              cases hn : needsFreshCheck (s.phase t) with
              | false => rfl
              | true => exact absurd (hc s t hn) hcond
            · exact absurd h2 hmem
          · exact hd'
    have := ih _ key
    simpa [verifyEach] using this

theorem reverify_checks_present (s : State) (env : Env) (id : TokenID) (hpr : env.present id = true) :
    needsFreshCheck ((reverify s env).phase id) = false := by
  have hmem : id ∈ env.tokens := by simpa [Env.present] using hpr
  exact verifyEach_settles _ 15 id (fun _ _ h => h) env.tokens _ (Or.inl hmem)

/-- L2, the part that holds for every state: after start, an unlock, or a re-scan, every present
    key is armed or has a check in progress. -/
theorem recheck_covers_every_present_key (s : State) (ev : Event) (env : Env) (id : TokenID)
    (hla : s.lockAvailable = true)
    (hev : ev = .start ∨ ev = .screenUnlocked ∨ ev = .rescan)
    (hpr : env.present id = true) :
    (step s ev env).1.phase id = .armed ∨ ∃ g a n, (step s ev env).1.phase id = .unarmed g a n .checking := by
  rw [← needsFreshCheck_false_iff]
  rcases hev with h | h | h
  · subst h
    rw [step_start env hla]
    have hmem : id ∈ env.tokens := by simpa [Env.present] using hpr
    exact verifyEach_settles _ 60 id (fun _ _ _ => rfl) env.tokens _ (Or.inl hmem)
  · subst h
    rw [step_unlocked env hla]
    exact reverify_checks_present _ env id hpr
  · subst h
    rw [step_rescan env hla, recheckArmed_phase]
    exact reverify_checks_present _ env id hpr

/-! ## The re-check of an armed key

An armed key that stays plugged in is looked at again (Swift: every 30 s, and on a re-scan).
What is proved about it, for every state:

* `recheck_disarms_on_second_unmatched`: the second answer in a row that reads the key and
  finds it not paired disarms it, and the guard forgets it was ever paired.
* `recheck_first_unmatched_keeps_armed`: the first such answer does not.
* `recheck_other_answers_keep_armed`: `matched` and `unreadable` never disarm.
* `recheck_ignores_absent_or_stale`: an answer about a key that is not there, or to a re-check
  that has been superseded, changes nothing at all.
* `recheck_never_locks_or_touches_pending`: no answer to any check emits a lock or changes a
  pending removal, so a re-check cannot cancel or cause a lock.
* `armed_lost_only_for_a_stated_reason`: over ANY single event, an armed key stays armed unless
  one of five named things happened.

Not proved: that the re-check timer fires, or that macOS's answer is right. Two wrong answers in
a row from macOS would disarm a paired key; the menu would then say so. -/

theorem recheck_disarms_on_second_unmatched (s : State) (env : Env) (id : TokenID) (g : Gen)
    (hla : s.lockAvailable = true) (ha : s.phase id = .armed) (hpr : env.present id = true)
    (hg : (s.recheck id).1 = g) (hstrikes : (s.recheck id).2 ≥ 1) :
    (step s (.verified id g .unmatched) env).1.phase id = .unarmed g 0 0 .unpaired ∧
    (step s (.verified id g .unmatched) env).1.knownPaired id = false := by
  have h2 : (s.recheck id).2 + 1 ≥ 2 := by omega
  simp [step, hla, stepVerified, stepRecheck, ha, hpr, hg, h2, updateFn]

theorem recheck_first_unmatched_keeps_armed (s : State) (env : Env) (id : TokenID) (g : Gen)
    (ha : s.phase id = .armed) (hstrikes : (s.recheck id).2 = 0) :
    (step s (.verified id g .unmatched) env).1.phase id = .armed := by
  by_cases hla : s.lockAvailable = false
  · simp [step, hla, ha]
  · have hla' : s.lockAvailable = true := by simpa using hla
    rw [step_verified env hla']
    simp only [stepVerified, ha, stepRecheck, hstrikes]
    split
    · simp [ha]
    · exact ha

theorem recheck_other_answers_keep_armed (s : State) (env : Env) (id : TokenID) (g : Gen)
    (res : Verification) (ha : s.phase id = .armed) (hres : res ≠ .unmatched) :
    (step s (.verified id g res) env).1.phase id = .armed := by
  by_cases hla : s.lockAvailable = false
  · simp [step, hla, ha]
  · cases res with
    | unmatched => exact absurd rfl hres
    | matched =>
      rw [step_verified env (by simpa using hla)]
      simp only [stepVerified, ha, stepRecheck]
      split <;> simp [ha]
    | unreadable =>
      rw [step_verified env (by simpa using hla)]
      simp only [stepVerified, ha, stepRecheck]
      split <;> simp [ha]

theorem recheck_ignores_absent_or_stale (s : State) (env : Env) (id : TokenID) (g : Gen)
    (res : Verification) (ha : s.phase id = .armed)
    (h : env.present id = false ∨ (s.recheck id).1 ≠ g) :
    (step s (.verified id g res) env).1 = s := by
  by_cases hla : s.lockAvailable = false
  · simp [step, hla]
  · rcases h with h | h
    · simp [step, hla, stepVerified, stepRecheck, ha, h]
    · simp [step, hla, stepVerified, stepRecheck, ha, h]

theorem recheck_never_locks_or_touches_pending (s : State) (env : Env) (id : TokenID) (g : Gen)
    (res : Verification) :
    (step s (.verified id g res) env).2 = false ∧
    (step s (.verified id g res) env).1.pendingRemoval = s.pendingRemoval ∧
    (step s (.verified id g res) env).1.timers = s.timers := by
  by_cases hla : s.lockAvailable = false
  · simp [step, hla]
  · have hla' : s.lockAvailable = true := by simpa using hla
    rw [step_verified env hla']
    obtain ⟨hp, _, ht, _, _⟩ := stepVerified_fields s id g res env
    exact ⟨rfl, hp, ht⟩

/-- **An armed key stays armed unless one of five named things happened.** For any state and
    any single event, a key that was armed is still armed afterwards, except when:
    its removal was reported; or it was absent when a wake settled or the screen was unlocked;
    or the guard was (re)started; or this was at least the second answer in a row, to its
    current re-check, that read the key while it was plugged in and found it not paired. -/
theorem armed_lost_only_for_a_stated_reason (s : State) (ev : Event) (env : Env) (id : TokenID)
    (ha : s.phase id = .armed) :
    (step s ev env).1.phase id = .armed ∨
    ev = .tokenRemoved id ∨
    (env.present id = false ∧ ((∃ g, ev = .timerWakeSettle g) ∨ ev = .screenUnlocked)) ∨
    ev = .start ∨
    (∃ g, ev = .verified id g .unmatched ∧ env.present id = true ∧
      (s.recheck id).1 = g ∧ (s.recheck id).2 ≥ 1) := by
  cases hla : s.lockAvailable with
  | false => rw [step_unavailable ev env hla]; exact Or.inl ha
  | true =>
    cases ev with
    | start => exact Or.inr (Or.inr (Or.inr (Or.inl rfl)))
    | tokenInserted id' =>
      rw [step_inserted env hla]
      left
      split
      · rename_i hc
        have hne : id ≠ id' := by
          intro e; subst e
          have := hc.2
          simp [ha, needsFreshCheck] at this
        simp [beginVerify, updateFn, hne, ha]
      · exact ha
    | tokenRemoved id' =>
      by_cases e : id' = id
      · subst e; exact Or.inr (Or.inl rfl)
      · left
        rw [step_removed env hla]
        simp only [stepRemoved]
        have hne : id ≠ id' := fun h => e h.symm
        split <;> simp [updateFn, hne, ha]
    | verified id' gen res =>
      rw [step_verified env hla]
      by_cases e : id' = id
      · subst e
        by_cases hdis : res = .unmatched ∧ env.present id' = true ∧ (s.recheck id').1 = gen ∧ (s.recheck id').2 ≥ 1
        · obtain ⟨hr, hp, hg, hs⟩ := hdis
          subst hr
          exact Or.inr (Or.inr (Or.inr (Or.inr ⟨gen, rfl, hp, hg, hs⟩)))
        · left
          simp only [stepVerified, ha, stepRecheck]
          split
          · rename_i hc
            cases res with
            | matched => simp [ha]
            | unreadable => exact ha
            | unmatched =>
              simp only []
              split
              · rename_i h2
                exact absurd ⟨rfl, hc.2, hc.1, by omega⟩ hdis
              · simp [ha]
          · exact ha
      · left
        rw [stepVerified_phase_other s id' gen res env id (fun h => e h.symm)]; exact ha
    | timerVerifyRetry id' gen =>
      rw [step_retry env hla]
      left
      by_cases e : id' = id
      · subst e
        simp [stepRetry, ha]
      · rw [stepRetry_phase_other s id' gen env id (fun h => e h.symm)]; exact ha
    | timerDebounce id' gen =>
      rw [step_debounce env hla]
      left
      simp only [stepDebounce]
      split
      · split
        · split
          · rename_i hn
            have hne : id ≠ id' := by
              intro e; subst e
              simp [ha, needsFreshCheck] at hn
            simp [beginVerify, updateFn, hne, ha]
          · exact ha
        · rw [requestLock_phase]; exact ha
      · exact ha
    | timerWakeSettle gen =>
      cases hp : env.present id with
      | false => exact Or.inr (Or.inr (Or.inl ⟨rfl, Or.inl ⟨gen, rfl⟩⟩))
      | true =>
        left
        rw [step_wakeSettle env hla]
        simp only [stepWakeSettle]
        split
        · have h1 : (settleChecks s env (settleBase s gen)).phase id = .armed := by
            apply verifyEach_keeps_armed
            · intro acc h; simp [h, needsFreshCheck]
            · exact ha
          have h3 : (disarmAbsent (settleChecks s env (settleBase s gen)) env).phase id = .armed := by
            simp [disarmAbsent, h1, hp]
          split
          · exact reverify_keeps_armed _ env id (by rw [requestLock_phase]; exact h3)
          · exact reverify_keeps_armed _ env id h3
        · exact ha
    | screenUnlocked =>
      cases hp : env.present id with
      | false => exact Or.inr (Or.inr (Or.inl ⟨rfl, Or.inr rfl⟩))
      | true =>
        left
        rw [step_unlocked env hla]
        exact reverify_keeps_armed _ env id (by simp [disarmOnUnlock, ha, hp])
    | rescan =>
      left
      rw [step_rescan env hla, recheckArmed_phase]
      exact reverify_keeps_armed s env id ha
    | willSleep =>
      left
      rw [step_sleep env hla]
      simp only [stepSleep]
      apply verifyEach_keeps_armed
      · intro acc h; simp [h]
      · split
        · rw [requestLock_phase]; exact ha
        · exact ha
    | didWake => rw [step_wake env hla]; exact Or.inl ha
    | other => rw [step_other env hla]; exact Or.inl ha

end WalkAwayCore

/-! ## Differential check against the Swift implementation

`swift test` writes a trace of real `GuardCore.handle` calls (event, environment, and what the
Swift code did). `lean --run WalkAwayCore.lean <trace>` replays every call through `step` above
and fails on the first difference in: lock emitted, generation counter, each key's phase, each
key's pending removal, and whether a wake is settling. This is what ties the model that the
theorems are about to the code that ships. -/

namespace WalkAwayCore.Diff

def parseList (s : String) : List Nat :=
  if s == "-" then [] else (s.splitOn ",").filterMap String.toNat?

def parseEvent (kind : String) (id gen : Nat) (res : String) : Option Event :=
  match kind with
  | "start" => some .start
  | "ins" => some (.tokenInserted id)
  | "rem" => some (.tokenRemoved id)
  | "ver" =>
    match res with
    | "m" => some (.verified id gen .matched)
    | "u" => some (.verified id gen .unmatched)
    | "r" => some (.verified id gen .unreadable)
    | _ => none
  | "tretry" => some (.timerVerifyRetry id gen)
  | "tdeb" => some (.timerDebounce id gen)
  | "twake" => some (.timerWakeSettle gen)
  | "unlock" => some .screenUnlocked
  | "rescan" => some .rescan
  | "sleep" => some .willSleep
  | "wake" => some .didWake
  | "other" => some .other
  | _ => none

/-- 0 none, 1 armed, 2 checking, 3 awaiting unlock, 4 unreadable, 5 unpaired. -/
def phaseCode : Phase → Nat
  | .none => 0
  | .armed => 1
  | .unarmed _ _ _ .checking => 2
  | .unarmed _ _ _ .awaitingUnlock => 3
  | .unarmed _ _ _ .unreadable => 4
  | .unarmed _ _ _ .unpaired => 5

/-- The two keys the Swift trace generator uses: 1 = paired key, 2 = unpaired key. -/
def keys : List Nat := [1, 2]

def summary (s : State) (lock : Bool) : String :=
  let b (x : Bool) := if x then "1" else "0"
  s!"{b lock} {s.counter} {",".intercalate (keys.map fun k => toString (phaseCode (s.phase k)))} " ++
  s!"{",".intercalate (keys.map fun k => b (s.pendingRemoval k).isSome)} {b s.wakeSettling.isSome}"

/-- Replays one `E` line. Returns the new state, or an error describing the mismatch. -/
def replay (s : State) (f : List String) : Except String State :=
  match f with
  | ["E", kind, id, gen, res, locked, tokens, lock, counter, phases, pending, settling] =>
    match parseEvent kind id.toNat! gen.toNat! res with
    | none => .error s!"unknown event {kind} {res}"
    | some ev =>
      let env : Env := { tokens := parseList tokens, screenLocked := locked == "1" }
      let r := step s ev env
      let got := summary r.1 r.2
      let want := s!"{lock} {counter} {phases} {pending} {settling}"
      if got == want then .ok r.1 else .error s!"model [{got}] but Swift [{want}]"
  | _ => .error "malformed line"

end WalkAwayCore.Diff

open WalkAwayCore WalkAwayCore.Diff in
def main (args : List String) : IO UInt32 := do
  let some path := args.head? | do
    IO.eprintln "usage: lean --run WalkAwayCore.lean <trace file written by swift test>"
    return 2
  let lines ← IO.FS.lines path
  let mut s := initState true
  let mut calls := 0
  let mut runs := 0
  let mut lineNo := 0
  for line in lines do
    lineNo := lineNo + 1
    let f := line.splitOn " "
    match f with
    | ["R", avail] =>
      s := initState (avail == "1")
      runs := runs + 1
    | _ =>
      match replay s f with
      | .ok s' =>
        s := s'
        calls := calls + 1
      | .error e =>
        IO.eprintln s!"MISMATCH at line {lineNo}: {e}\n  {line}"
        return 1
  if calls < 10000 then
    IO.eprintln s!"Trace too small to mean anything: {calls} calls."
    return 1
  IO.println s!"Lean model agrees with Swift GuardCore on {calls} handle() calls across {runs} runs."
  return 0
