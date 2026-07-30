#!/usr/bin/env bash
# Tests for bin/fm-reconcile-endpoint.sh: converting the unsupported hand-edited
# `former_window=` convention into the supported canonical shape (restored
# window= + endpoint_task_id=<id> + endpoint_retired=1), without probing any
# backend, and idempotently.
#
# The endpoint_retired=1 marker is backend-gated on fm_backend_agent_state_verifiable:
# it is written only for tmux and herdr, the backends fm_backend_agent_state can
# classify and teardown's retirement gate can therefore clear. A zellij/orca/cmux
# record is still restored to its canonical shape - so ordinary teardown can clean
# it up - but ends with no endpoint_retired line at all, including a hand-written
# one, since a flag teardown could never verify would strand the record for good.
#
# Either way one run leaves the marker in exactly the shape teardown's gate accepts
# (a single `endpoint_retired=1`, or none), so the rewrite teardown's refusal points
# an operator at repairs a duplicated or non-1 hand-edited marker.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RECONCILE="$ROOT/bin/fm-reconcile-endpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-reconcile-endpoint)

# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"

make_home() {  # <name>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state"
  printf '%s\n' "$home"
}

run_reconcile() {  # <home> [id...]
  FM_HOME="$1" FM_ROOT_OVERRIDE="$ROOT" "$RECONCILE" "${@:2}"
}

# A herdr record in the hand-edited shape: former_window= instead of window=, and
# no endpoint_task_id= binding (exactly the shape of the stuck records).
write_herdr_former_window() {  # <state-dir> <id> <session> <pane>
  local state=$1 id=$2 session=$3 pane=$4
  fm_write_meta "$state/$id.meta" \
    "former_window=$session:$pane" \
    "worktree=/tmp/none" "project=/tmp/none" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "backend=herdr" \
    "herdr_session=$session" "herdr_workspace_id=${pane%%:*}" \
    "herdr_tab_id=${pane%%:*}:t${pane##*:p}" "herdr_pane_id=$pane"
}

# Verified backend (herdr has a recovery classifier): the marker IS written, so
# teardown's retirement gate can later clear this record.
test_herdr_former_window_reconciles_to_valid_canonical() {
  local home state id=rvp-x out
  home=$(make_home herdr-basic)
  state="$home/state"
  write_herdr_former_window "$state" "$id" default w4:pD

  out=$(run_reconcile "$home") || fail "reconcile exited nonzero: $out"
  assert_contains "$out" "RECONCILED $id" "expected a RECONCILED line"

  assert_grep "window=default:w4:pD" "$state/$id.meta" "canonical window= not restored"
  assert_grep "endpoint_task_id=$id" "$state/$id.meta" "endpoint_task_id binding not restored"
  assert_grep "endpoint_retired=1" "$state/$id.meta" "endpoint_retired flag not written"
  assert_no_grep "former_window=" "$state/$id.meta" "stray former_window= remained"

  # The reconciled record must pass the exact cleanup validator teardown uses.
  fm_backend_validate_task_endpoint "$state/$id.meta" "$id" \
    || fail "reconciled record does not pass fm_backend_validate_task_endpoint"
  [ "$FM_BACKEND_VALIDATED_TARGET" = "default:w4:pD" ] \
    || fail "validated target wrong: $FM_BACKEND_VALIDATED_TARGET"
  pass "reconcile: herdr former_window record becomes a valid canonical endpoint-retired record"
}

test_reconcile_is_idempotent() {
  local home state id=rvp-y first second
  home=$(make_home idempotent)
  state="$home/state"
  write_herdr_former_window "$state" "$id" default w4:pA

  run_reconcile "$home" >/dev/null || fail "first reconcile failed"
  first=$(cat "$state/$id.meta")

  local out
  out=$(run_reconcile "$home") || fail "second reconcile exited nonzero: $out"
  assert_contains "$out" "OK $id: already canonical" "second run should be a no-op OK"
  second=$(cat "$state/$id.meta")
  [ "$first" = "$second" ] || fail "second reconcile changed an already-canonical record"
  pass "reconcile: re-running is a no-op on an already-canonical record"
}

test_tmux_former_window_reconciles() {
  local home state id=t1
  home=$(make_home tmux-basic)
  state="$home/state"
  fm_write_meta "$state/$id.meta" \
    "former_window=firstmate:fm-$id" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"

  run_reconcile "$home" >/dev/null || fail "tmux reconcile failed"
  assert_grep "window=firstmate:fm-$id" "$state/$id.meta" "tmux canonical window not restored"
  assert_grep "endpoint_retired=1" "$state/$id.meta" "tmux endpoint_retired not written"
  fm_backend_validate_task_endpoint "$state/$id.meta" "$id" \
    || fail "reconciled tmux record does not validate"
  pass "reconcile: tmux former_window record reconciles and validates"
}

test_inconsistent_former_window_is_preserved() {
  local home state id=bad out rc before
  home=$(make_home inconsistent)
  state="$home/state"
  # former_window disagrees with the herdr backend fields, so the proposed
  # canonical record would not validate: it must be preserved, not trusted.
  fm_write_meta "$state/$id.meta" \
    "former_window=default:w9:pZ" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes" \
    "backend=herdr" "herdr_session=default" "herdr_workspace_id=w4" \
    "herdr_tab_id=w4:tD" "herdr_pane_id=w4:pD"
  before=$(cat "$state/$id.meta")

  set +e
  out=$(run_reconcile "$home" "$id")
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile of an inconsistent record unexpectedly succeeded"
  assert_contains "$out" "SKIP $id" "expected a SKIP line for the inconsistent record"
  [ "$(cat "$state/$id.meta")" = "$before" ] || fail "inconsistent record was mutated"
  assert_grep "former_window=" "$state/$id.meta" "former_window= was removed despite the skip"
  pass "reconcile: a former_window value inconsistent with backend fields is preserved, not trusted"
}

test_conflicting_window_and_former_window_is_preserved() {
  local home state id=conflict out rc before
  home=$(make_home conflict)
  state="$home/state"
  fm_write_meta "$state/$id.meta" \
    "window=firstmate:fm-$id" \
    "former_window=firstmate:fm-other" \
    "endpoint_task_id=$id" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"
  before=$(cat "$state/$id.meta")

  set +e
  out=$(run_reconcile "$home" "$id")
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile with a disagreeing window/former_window unexpectedly succeeded"
  assert_contains "$out" "disagrees" "expected a disagreement SKIP"
  [ "$(cat "$state/$id.meta")" = "$before" ] || fail "conflicting record was mutated"
  pass "reconcile: a former_window that disagrees with an existing window= is preserved"
}

test_stray_matching_former_window_is_dropped() {
  local home state id=stray
  home=$(make_home stray)
  state="$home/state"
  # window= already correct; former_window= is a redundant stray with the same
  # value. Reconciliation drops the stray and keeps a single valid window=.
  fm_write_meta "$state/$id.meta" \
    "window=firstmate:fm-$id" \
    "former_window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"

  run_reconcile "$home" "$id" >/dev/null || fail "stray reconcile failed"
  assert_no_grep "former_window=" "$state/$id.meta" "stray former_window= not dropped"
  [ "$(grep -c '^window=' "$state/$id.meta")" = 1 ] || fail "window= is no longer singular"
  fm_backend_validate_task_endpoint "$state/$id.meta" "$id" || fail "dropped-stray record does not validate"
  pass "reconcile: a stray former_window matching window= is dropped, leaving one valid window="
}

# Unverified backend (fm_backend_agent_state has no zellij classifier and always
# answers `unverified`): the canonical shape is restored so ordinary teardown can
# clean the record up, but no endpoint_retired marker is written - one would make
# teardown's gate refuse forever, stranding the record.
test_unverified_backend_gets_no_retired_marker() {
  local home state id=zj out second
  home=$(make_home zellij-unverified)
  state="$home/state"
  fm_write_meta "$state/$id.meta" \
    "former_window=zsession:3" \
    "worktree=/tmp/none" "project=/tmp/none" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "backend=zellij" \
    "zellij_session=zsession" "zellij_tab_id=2" "zellij_pane_id=3"

  out=$(run_reconcile "$home" "$id") || fail "zellij reconcile exited nonzero: $out"
  assert_contains "$out" "RECONCILED $id" "expected a RECONCILED line"
  assert_contains "$out" "no endpoint_retired marker" "RECONCILED line should say the marker was withheld"

  assert_grep "window=zsession:3" "$state/$id.meta" "canonical window= not restored"
  assert_grep "endpoint_task_id=$id" "$state/$id.meta" "endpoint_task_id binding not restored"
  assert_no_grep "former_window=" "$state/$id.meta" "stray former_window= remained"
  assert_no_grep "endpoint_retired" "$state/$id.meta" "endpoint_retired must not be written for an unverifiable backend"

  # Still cleanable through the ordinary path: the strict cleanup validator passes.
  fm_backend_validate_task_endpoint "$state/$id.meta" "$id" \
    || fail "reconciled zellij record does not pass fm_backend_validate_task_endpoint"
  [ "$FM_BACKEND_VALIDATED_TARGET" = "zsession:3" ] \
    || fail "validated target wrong: $FM_BACKEND_VALIDATED_TARGET"

  second=$(run_reconcile "$home" "$id") || fail "second zellij reconcile exited nonzero: $second"
  assert_contains "$second" "OK $id: already canonical" "re-run should be a no-op OK"
  assert_no_grep "endpoint_retired" "$state/$id.meta" "re-running must not add a marker for an unverifiable backend"
  pass "reconcile: an unverifiable backend is restored to canonical shape without an un-clearable retired marker"
}

# A hand-written endpoint_retired=1 on an unverifiable backend is exactly the
# hand-edit practice this migration replaces, and teardown's gate would refuse it
# forever. Reconciliation must strip it, not merely decline to add one - otherwise
# the record on disk contradicts the reported outcome and stays un-cleanable.
test_unverified_backend_strips_preexisting_retired_marker() {
  local home state id=zjhand out
  home=$(make_home zellij-preexisting-marker)
  state="$home/state"
  fm_write_meta "$state/$id.meta" \
    "former_window=zsession:5" \
    "endpoint_retired=1" \
    "worktree=/tmp/none" "project=/tmp/none" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "backend=zellij" \
    "zellij_session=zsession" "zellij_tab_id=4" "zellij_pane_id=5"

  out=$(run_reconcile "$home" "$id") || fail "zellij reconcile exited nonzero: $out"
  assert_contains "$out" "RECONCILED $id" "expected a RECONCILED line"
  assert_contains "$out" "no endpoint_retired marker" "RECONCILED line should say the marker was withheld"

  assert_grep "window=zsession:5" "$state/$id.meta" "canonical window= not restored"
  assert_grep "endpoint_task_id=$id" "$state/$id.meta" "endpoint_task_id binding not restored"
  assert_no_grep "former_window=" "$state/$id.meta" "stray former_window= remained"
  assert_no_grep "endpoint_retired" "$state/$id.meta" \
    "a pre-existing endpoint_retired must be stripped on an unverifiable backend"

  fm_backend_validate_task_endpoint "$state/$id.meta" "$id" \
    || fail "reconciled zellij record does not pass fm_backend_validate_task_endpoint"
  pass "reconcile: a hand-written retired marker on an unverifiable backend is stripped, not carried forward"
}

# Same stranding, reached without a former_window: a fully canonical zellij record
# that someone hand-flagged. Reconciliation is the supported tool, so it must drop
# the marker here too rather than reporting the record as already fine.
test_canonical_unverified_backend_drops_retired_marker() {
  local home state id=zjcanon out second
  home=$(make_home zellij-canonical-marker)
  state="$home/state"
  fm_write_meta "$state/$id.meta" \
    "window=zsession:7" \
    "endpoint_task_id=$id" \
    "endpoint_retired=1" \
    "worktree=/tmp/none" "project=/tmp/none" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "backend=zellij" \
    "zellij_session=zsession" "zellij_tab_id=6" "zellij_pane_id=7"

  out=$(run_reconcile "$home" "$id") || fail "canonical zellij reconcile exited nonzero: $out"
  assert_contains "$out" "RECONCILED $id" "expected the marker drop to be reported"
  assert_contains "$out" "teardown cannot verify" "outcome line should name the reason"
  assert_no_grep "endpoint_retired" "$state/$id.meta" "un-clearable marker was left on a canonical record"
  assert_grep "window=zsession:7" "$state/$id.meta" "validated endpoint was disturbed"
  fm_backend_validate_task_endpoint "$state/$id.meta" "$id" \
    || fail "record no longer validates after dropping the marker"

  second=$(run_reconcile "$home" "$id") || fail "second run exited nonzero: $second"
  assert_contains "$second" "OK $id: already canonical" "re-run should settle to a no-op OK"
  pass "reconcile: an un-clearable marker on an already-canonical record is dropped, restoring ordinary teardown"
}

# A verified backend keeps its marker on the already-canonical path: teardown's
# gate can clear it, so there is nothing to strip.
test_canonical_verified_backend_keeps_retired_marker() {
  local home state id=t2 out before
  home=$(make_home tmux-canonical-marker)
  state="$home/state"
  fm_write_meta "$state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "endpoint_retired=1" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"
  before=$(cat "$state/$id.meta")

  out=$(run_reconcile "$home" "$id") || fail "tmux canonical reconcile exited nonzero: $out"
  assert_contains "$out" "OK $id: already canonical" "a verified backend's marker should be left alone"
  [ "$(cat "$state/$id.meta")" = "$before" ] || fail "canonical tmux record was mutated"
  pass "reconcile: a verified backend keeps its endpoint_retired marker untouched"
}

# teardown refuses a marker that is not an exact single `endpoint_retired=1` and
# tells the operator to rewrite the record with this script, so that rewrite has to
# actually repair it. A hand-written value on a verifiable backend normalizes to
# the accepted shape rather than being reported as already fine.
test_verified_backend_normalizes_malformed_marker() {
  local home state id=t3 out second
  home=$(make_home tmux-malformed-marker)
  state="$home/state"
  fm_write_meta "$state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "endpoint_retired=yes" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"

  out=$(run_reconcile "$home" "$id") || fail "malformed-marker reconcile exited nonzero: $out"
  assert_contains "$out" "RECONCILED $id" "a malformed marker should be reported as repaired"
  assert_grep "endpoint_retired=1" "$state/$id.meta" "marker not normalized to endpoint_retired=1"
  assert_no_grep "endpoint_retired=yes" "$state/$id.meta" "the hand-written value survived"
  [ "$(grep -c '^endpoint_retired=' "$state/$id.meta")" = 1 ] \
    || fail "expected exactly one endpoint_retired line"
  fm_backend_validate_task_endpoint "$state/$id.meta" "$id" \
    || fail "normalized record does not pass fm_backend_validate_task_endpoint"

  second=$(run_reconcile "$home" "$id") || fail "second run exited nonzero: $second"
  assert_contains "$second" "OK $id: already canonical" "the repaired record should settle to a no-op OK"
  pass "reconcile: a malformed marker on a verifiable backend normalizes to a single endpoint_retired=1"
}

# Teardown also refuses a duplicated marker on its count check, so neither rewrite
# path may leave more than one line behind - whatever the input carried.
test_duplicate_markers_collapse_to_one() {
  local home state id=dup out canon=dupcanon
  home=$(make_home duplicate-markers)
  state="$home/state"
  # Migration path: a former_window record whose marker is duplicated.
  fm_write_meta "$state/$id.meta" \
    "former_window=firstmate:fm-$id" \
    "endpoint_retired=1" \
    "endpoint_retired=1" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"
  # Already-canonical path: same duplication, nothing to migrate.
  fm_write_meta "$state/$canon.meta" \
    "window=firstmate:fm-$canon" \
    "endpoint_task_id=$canon" \
    "endpoint_retired=yes" \
    "endpoint_retired=1" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"

  out=$(run_reconcile "$home" "$id" "$canon") || fail "duplicate-marker reconcile exited nonzero: $out"
  [ "$(grep -c '^endpoint_retired=' "$state/$id.meta")" = 1 ] \
    || fail "migration path left $(grep -c '^endpoint_retired=' "$state/$id.meta") endpoint_retired lines"
  [ "$(grep -c '^endpoint_retired=' "$state/$canon.meta")" = 1 ] \
    || fail "canonical path left $(grep -c '^endpoint_retired=' "$state/$canon.meta") endpoint_retired lines"
  assert_grep "endpoint_retired=1" "$state/$id.meta" "collapsed marker is not endpoint_retired=1"
  assert_grep "endpoint_retired=1" "$state/$canon.meta" "collapsed marker is not endpoint_retired=1"
  fm_backend_validate_task_endpoint "$state/$id.meta" "$id" || fail "migrated record does not validate"
  fm_backend_validate_task_endpoint "$state/$canon.meta" "$canon" || fail "repaired record does not validate"
  pass "reconcile: duplicated endpoint_retired lines collapse to exactly one on both rewrite paths"
}

# The usage header promises a non-zero exit when a NAMED record could not be
# reconciled or validated; a caller chaining `reconcile && teardown` depends on it.
test_named_unreconcilable_record_exits_nonzero() {
  local home state id=nofw out rc
  home=$(make_home named-no-former-window)
  state="$home/state"
  # No former_window= to reconcile, and not a valid canonical endpoint either
  # (window= is absent entirely).
  fm_write_meta "$state/$id.meta" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"

  set +e
  out=$(run_reconcile "$home" "$id")
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "naming an unreconcilable, non-validating record exited 0: $out"
  assert_contains "$out" "SKIP $id" "expected a SKIP line for the named record"

  # The same record under a scan is not this migration's business: it must not
  # fail the run.
  set +e
  out=$(run_reconcile "$home")
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "a scan failed on an unrelated record with no former_window=: $out"
  pass "reconcile: a named record that neither reconciles nor validates exits non-zero; a scan does not"
}

test_endpoint_task_id_mismatch_is_preserved() {
  local home state id=mism out rc before
  home=$(make_home mismatch)
  state="$home/state"
  fm_write_meta "$state/$id.meta" \
    "former_window=firstmate:fm-$id" \
    "endpoint_task_id=some-other-task" \
    "worktree=/tmp/none" "project=/tmp/none" "kind=ship" "mode=no-mistakes"
  before=$(cat "$state/$id.meta")

  set +e
  out=$(run_reconcile "$home" "$id")
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile with a mismatched binding unexpectedly succeeded"
  assert_contains "$out" "does not bind this task" "expected a binding-mismatch SKIP"
  [ "$(cat "$state/$id.meta")" = "$before" ] || fail "mismatched-binding record was mutated"
  pass "reconcile: an endpoint_task_id that binds another task is preserved, not overwritten"
}

test_herdr_former_window_reconciles_to_valid_canonical
test_reconcile_is_idempotent
test_tmux_former_window_reconciles
test_inconsistent_former_window_is_preserved
test_conflicting_window_and_former_window_is_preserved
test_stray_matching_former_window_is_dropped
test_unverified_backend_gets_no_retired_marker
test_unverified_backend_strips_preexisting_retired_marker
test_canonical_unverified_backend_drops_retired_marker
test_canonical_verified_backend_keeps_retired_marker
test_verified_backend_normalizes_malformed_marker
test_duplicate_markers_collapse_to_one
test_named_unreconcilable_record_exits_nonzero
test_endpoint_task_id_mismatch_is_preserved
