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
#   - appends the first-class flag `endpoint_retired=1`.
#
# `endpoint_retired=1` is a script-owned marker meaning "this endpoint was flagged
# as retired; teardown MUST confirm from the live backend inventory that no agent
# still owns it before retiring the task." It is a claim to verify, never a
# trusted assertion of death - bin/fm-teardown.sh owns that verification and
# refuses to destroy a flagged task whose endpoint is still live or unverifiable.
#
# The rewrite is representation-only: it never probes a backend, kills anything,
# or removes work. A record is only rewritten when its proposed canonical form
# passes fm_backend_validate_task_endpoint, so a `former_window=` value that is
# inconsistent with the record's backend fields is preserved and reported rather
# than trusted.
#
# Idempotent and safe to re-run: a record already carrying a valid `window=`
# (with or without endpoint_retired) is left unchanged, and a stray `former_window=`
# whose value matches an existing `window=` is dropped.
#
# Usage: fm-reconcile-endpoint.sh [<task-id> ...]
#   With no arguments, scans every state/<id>.meta record in this home.
#   Prints one RECONCILED / OK / SKIP line per record and exits non-zero if any
#   named or scanned record could not be reconciled or validated.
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

# Emit the proposed reconciled record to stdout. Restores window= from the
# former_window value (unless a window= line is already present, in which case the
# stray former_window is dropped), guarantees endpoint_task_id=<id>, and guarantees
# a single endpoint_retired=1 flag.
proposed_record() {  # <meta> <id> <window-value> <window-present:0|1>
  local meta=$1 id=$2 win=$3 win_present=$4 line have_flag=0 have_binding=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      former_window=*)
        [ "$win_present" -eq 1 ] || printf 'window=%s\n' "$win"
        ;;
      endpoint_retired=*)
        have_flag=1
        printf 'endpoint_retired=1\n'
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
  [ "$have_flag" -eq 1 ] || printf 'endpoint_retired=1\n'
}

reconcile_one() {  # <meta> <id>
  local meta=$1 id=$2 fw_count win_count bind_count fw win binding win_present tmp
  fw_count=$(meta_key_count "$meta" former_window)
  win_count=$(meta_key_count "$meta" window)
  bind_count=$(meta_key_count "$meta" endpoint_task_id)

  if [ "$fw_count" -eq 0 ]; then
    if [ "$win_count" -ge 1 ] && fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null 2>&1; then
      printf 'OK %s: already canonical\n' "$id"
      return 0
    fi
    printf 'SKIP %s: no former_window= to reconcile\n' "$id"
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
  proposed_record "$meta" "$id" "$fw" "$win_present" > "$tmp"
  if ! fm_backend_validate_task_endpoint "$tmp" "$id" >/dev/null 2>&1; then
    rm -f "$tmp"
    printf 'SKIP %s: reconciled record would not validate (former_window=%s inconsistent with backend fields); leaving for manual review\n' "$id" "$fw"
    return 1
  fi
  # Preserve the original file mode across the atomic replace.
  chmod --reference="$meta" "$tmp" 2>/dev/null || true
  mv "$tmp" "$meta"
  printf 'RECONCILED %s: restored window=%s, endpoint_task_id=%s, endpoint_retired=1\n' "$id" "$fw" "$id"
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
      reconcile_one "$meta" "$id" || rc=1
    done
  else
    for meta in "$STATE"/*.meta; do
      [ -e "$meta" ] && [ ! -L "$meta" ] || continue
      id=$(basename "$meta" .meta)
      reconcile_id_safe "$id" || continue
      reconcile_one "$meta" "$id" || rc=1
    done
  fi
  return "$rc"
}

main "$@"
