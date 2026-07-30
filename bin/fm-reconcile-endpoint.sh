#!/usr/bin/env bash
# Reconcile ad-hoc `former_window=` endpoint records to the supported shape.
#
# Background: some task metadata records were hand-edited to rename the canonical
# `window=` endpoint line to `former_window=` as an informal "endpoint retired"
# mark. No firstmate script has ever written or read `former_window`, and the
# strict cleanup validator (fm_backend_validate_task_endpoint in bin/fm-backend.sh)
# refuses any record without an exact `window=`, so those tasks cannot be cleaned
# up through any supported path. Such records were also missing the
# `endpoint_task_id=` binding a non-tmux endpoint requires.
#
# This migration converts each such record to the supported canonical shape,
# using only information that is definitionally recoverable from the record and
# its filename:
#   - restores the canonical `window=` line (the exact value the hand-edit
#     renamed to `former_window=`);
#   - restores `endpoint_task_id=<id>` when absent (the id is the metadata
#     filename stem, so this binding is not a guess); and
#   - appends the first-class flag `endpoint_retired=1`, but only for a backend
#     whose liveness fm_backend_agent_state can actually verify.
#
# `endpoint_retired=1` is a script-owned marker meaning "this endpoint was flagged
# as retired; teardown MUST confirm from the live backend inventory that no agent
# still owns it before retiring the task." It is a claim to verify, never a
# trusted assertion of death - bin/fm-teardown.sh owns that verification and
# refuses to destroy a flagged task whose endpoint is still live or unverifiable.
#
# That verification is why the marker is backend-gated, and
# fm_backend_agent_state_verifiable (bin/fm-backend.sh) is the single owner of
# which backends qualify. fm_backend_agent_state has a recovery classifier only
# for tmux and herdr; for zellij, orca, and cmux it always answers `unverified`,
# which teardown's gate can never accept. A marker there would make the record
# permanently un-cleanable through any supported path - the exact failure this
# migration exists to remove. So those backends get the canonical `window=` and
# `endpoint_task_id=` restored (all ordinary teardown needs) and end up with no
# `endpoint_retired` line at all: a hand-written one is dropped along with the
# rest of the hand-edited shape, never left behind to strand the record.
#
# The rewrite is representation-only: it never probes a backend, kills anything,
# or removes work. A record is only rewritten when its proposed canonical form
# passes fm_backend_validate_task_endpoint, so a `former_window=` value that is
# inconsistent with the record's backend fields is preserved and reported rather
# than trusted.
#
# Idempotent and safe to re-run: a record already carrying a valid `window=` is
# left unchanged - the one exception being an already-canonical record on an
# unverifiable backend carrying a hand-written `endpoint_retired`, whose marker is
# dropped for the same reason it is never written there - and a stray
# `former_window=` whose value matches an existing `window=` is dropped.
#
# Usage: fm-reconcile-endpoint.sh [<task-id> ...]
#   With no arguments, scans every state/<id>.meta record in this home.
#   Prints one RECONCILED / OK / SKIP line per record and exits non-zero if any
#   explicitly named record could not be reconciled or validated, or if any
#   scanned record carrying a `former_window=` could not be reconciled. A scanned
#   record with no `former_window=` is not this migration's business and never
#   fails the run.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"

# Same task-id path-safety rule as bin/fm-pr-lib.sh's fm_task_id_path_safe,
# inlined so reconciliation depends only on the backend library it already needs.
reconcile_id_safe() {  # <id>
  local id=${1-} LC_ALL=C
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

# Count matching `^key=` lines, normalized to a non-negative integer even when
# the file is absent (grep -c prints 0 and exits 1 on no match).
meta_key_count() {  # <meta> <key>
  local meta=$1 key=$2 n
  n=$(grep -c "^$key=" "$meta" 2>/dev/null || true)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s' "$n"
}

# Copy <src>'s mode onto <dst> before an atomic replace. `chmod --reference` is
# GNU-only, so read the mode portably (GNU stat, then BSD/macOS stat).
preserve_mode() {  # <src> <dst>
  local mode
  mode=$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || true)
  case "$mode" in
    ''|*[!0-7]*) ;;
    *) chmod "$mode" "$2" 2>/dev/null || true ;;
  esac
}

# Emit the proposed reconciled record to stdout. Restores window= from the
# former_window value (unless a window= line is already present, in which case the
# stray former_window is dropped), guarantees endpoint_task_id=<id>, and - when
# <retire> is 1 - guarantees a single endpoint_retired=1 flag. With <retire> 0 the
# record is left with NO endpoint_retired line at all: any pre-existing one (a
# hand-edit, since no script writes it for such a backend) is dropped, because a
# marker teardown can never clear would strand the record on the supported path.
proposed_record() {  # <meta> <id> <window-value> <window-present:0|1> <retire:0|1>
  local meta=$1 id=$2 win=$3 win_present=$4 retire=$5 line have_flag=0 have_binding=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      former_window=*)
        [ "$win_present" -eq 1 ] || printf 'window=%s\n' "$win"
        ;;
      endpoint_retired=*)
        have_flag=1
        [ "$retire" -eq 0 ] || printf 'endpoint_retired=1\n'
        ;;
      endpoint_task_id=*)
        have_binding=1
        printf '%s\n' "$line"
        ;;
      *)
        printf '%s\n' "$line"
        ;;
    esac
  done < "$meta"
  [ "$have_binding" -eq 1 ] || printf 'endpoint_task_id=%s\n' "$id"
  [ "$have_flag" -eq 1 ] || [ "$retire" -eq 0 ] || printf 'endpoint_retired=1\n'
}

# An already-canonical record still needs one check before it can be called done:
# an endpoint_retired line on a backend fm_backend_agent_state cannot classify is
# a hand-edit teardown's gate would refuse forever, and no other script ever
# clears it. Drop it - alone, leaving the validated endpoint untouched - so the
# task stays cleanable through ordinary teardown and its full landed-work checks.
# Prints this record's outcome line.
settle_canonical_record() {  # <meta> <id>
  local meta=$1 id=$2 backend tmp
  backend=$(fm_backend_of_meta "$meta")
  if fm_backend_agent_state_verifiable "$backend" \
    || [ "$(meta_key_count "$meta" endpoint_retired)" -eq 0 ]; then
    printf 'OK %s: already canonical\n' "$id"
    return 0
  fi
  tmp=$(mktemp "$meta.reconcile.XXXXXX") || {
    printf 'SKIP %s: could not create a temporary file for the rewrite\n' "$id"
    return 1
  }
  grep -v '^endpoint_retired=' "$meta" > "$tmp" || true
  if ! fm_backend_validate_task_endpoint "$tmp" "$id" >/dev/null 2>&1; then
    rm -f "$tmp"
    printf 'SKIP %s: dropping the unverifiable endpoint_retired marker would not leave a valid record; leaving for manual review\n' "$id"
    return 1
  fi
  preserve_mode "$meta" "$tmp"
  mv "$tmp" "$meta"
  printf 'RECONCILED %s: dropped an endpoint_retired marker teardown cannot verify (%s); the record is cleanable through ordinary teardown\n' "$id" "$backend"
}

reconcile_one() {  # <meta> <id> <named:0|1>
  local meta=$1 id=$2 named=$3 fw_count win_count bind_count fw win binding win_present tmp
  local backend note
  fw_count=$(meta_key_count "$meta" former_window)
  win_count=$(meta_key_count "$meta" window)
  bind_count=$(meta_key_count "$meta" endpoint_task_id)

  if [ "$fw_count" -eq 0 ]; then
    if [ "$win_count" -ge 1 ] && fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null 2>&1; then
      settle_canonical_record "$meta" "$id"
      return $?
    fi
    # Nothing to reconcile and not a valid canonical endpoint either. A scan is
    # not this record's business, but a caller who named it asked a question that
    # was answered "no", and chaining on a false success would be worse.
    printf 'SKIP %s: no former_window= to reconcile and the record is not a valid canonical endpoint\n' "$id"
    if [ "$named" -eq 1 ]; then
      return 1
    fi
    return 0
  fi

  if [ "$fw_count" -ne 1 ]; then
    printf 'SKIP %s: ambiguous former_window= (%s occurrences); leaving for manual review\n' "$id" "$fw_count"
    return 1
  fi

  fw=$(grep '^former_window=' "$meta" | cut -d= -f2-)
  if [ -z "$fw" ]; then
    printf 'SKIP %s: empty former_window=; leaving for manual review\n' "$id"
    return 1
  fi

  win_present=0
  if [ "$win_count" -ge 1 ]; then
    win_present=1
    win=$(grep '^window=' "$meta" | tail -1 | cut -d= -f2-)
    if [ "$win" != "$fw" ]; then
      printf 'SKIP %s: former_window=%s disagrees with window=%s; leaving for manual review\n' "$id" "$fw" "$win"
      return 1
    fi
  fi

  if [ "$bind_count" -ge 1 ]; then
    binding=$(grep '^endpoint_task_id=' "$meta" | tail -1 | cut -d= -f2-)
    if [ "$binding" != "$id" ]; then
      printf 'SKIP %s: endpoint_task_id=%s does not bind this task; leaving for manual review\n' "$id" "$binding"
      return 1
    fi
  fi

  tmp=$(mktemp "$meta.reconcile.XXXXXX") || {
    printf 'SKIP %s: could not create a temporary file for the rewrite\n' "$id"
    return 1
  }
  # The marker is only carried by a backend teardown can later verify, so resolve
  # the backend from the proposed record before deciding to write it.
  # fm_backend_agent_state_verifiable (bin/fm-backend.sh) owns that set.
  proposed_record "$meta" "$id" "$fw" "$win_present" 0 > "$tmp"
  backend=$(fm_backend_of_meta "$tmp")
  if fm_backend_agent_state_verifiable "$backend"; then
    note=', endpoint_retired=1'
    proposed_record "$meta" "$id" "$fw" "$win_present" 1 > "$tmp"
  else
    note="; no endpoint_retired marker (teardown cannot verify $backend endpoint liveness)"
  fi
  if ! fm_backend_validate_task_endpoint "$tmp" "$id" >/dev/null 2>&1; then
    rm -f "$tmp"
    printf 'SKIP %s: reconciled record would not validate (former_window=%s inconsistent with backend fields); leaving for manual review\n' "$id" "$fw"
    return 1
  fi
  preserve_mode "$meta" "$tmp"
  mv "$tmp" "$meta"
  printf 'RECONCILED %s: restored window=%s, endpoint_task_id=%s%s\n' "$id" "$fw" "$id" "$note"
}

main() {
  local rc=0 id meta
  if [ ! -d "$STATE" ]; then
    echo "error: no state directory at $STATE" >&2
    return 1
  fi
  if [ "$#" -gt 0 ]; then
    for id in "$@"; do
      if ! reconcile_id_safe "$id"; then
        printf 'SKIP %s: invalid task id\n' "$id"
        rc=1
        continue
      fi
      meta="$STATE/$id.meta"
      if [ ! -f "$meta" ] || [ -L "$meta" ]; then
        printf 'SKIP %s: no regular meta at %s\n' "$id" "$meta"
        rc=1
        continue
      fi
      reconcile_one "$meta" "$id" 1 || rc=1
    done
  else
    for meta in "$STATE"/*.meta; do
      [ -e "$meta" ] && [ ! -L "$meta" ] || continue
      id=$(basename "$meta" .meta)
      reconcile_id_safe "$id" || continue
      reconcile_one "$meta" "$id" 0 || rc=1
    done
  fi
  return "$rc"
}

main "$@"
