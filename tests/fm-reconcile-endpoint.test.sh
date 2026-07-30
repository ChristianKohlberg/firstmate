#!/usr/bin/env bash
# Tests for bin/fm-reconcile-endpoint.sh: converting the unsupported hand-edited
# `former_window=` convention into the supported canonical shape (restored
# window= + endpoint_task_id=<id> + endpoint_retired=1), without probing any
# backend, and idempotently.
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
test_endpoint_task_id_mismatch_is_preserved
