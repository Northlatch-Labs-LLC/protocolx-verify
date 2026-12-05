#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# GENERATED FILE — DO NOT EDIT. Downstream artifact of verification-tools.
# Edit the canonical copy there, then run sync-engine.sh. Edits here are lost
# on the next sync and cause the engine to differ from the tree it claims.
# source_commit: ff5884f1708900a7c8b05cbbddbd271ff25ec3ab
# ─────────────────────────────────────────────────────────────────────────────
# Built-by: @projectx.sui /|\
# Copyright (c) 2026 Northlatch Labs LLC
#
# gates — the ordered verification gates for a Move package, runnable locally or in CI.
#
#   1. build        the package compiles
#   2. digest       deployed-drift tripwire (only when ci-expected-digest exists)
#   3. tests        the suite is green
#   4. pin          scripts/check-framework-pin.sh, when the repo has one
#   5. mutation     move-mutate smoke (--limit N); the full run is a scheduled/manual job,
#                   never a per-push gate — it costs one suite run per assert
#
# On CD, for the avoidance of ambition: contracts do not auto-deploy. Deployment is a multisig
# ceremony with a human saying "send" — that is a control, not a gap, and no pipeline should
# ever replace it. CD here means: the gates green-light a tree the ceremony can trust.
#
# TWO VERDICT CHANNELS LEAVE THIS SCRIPT.
#
# The human log ("── gate: build" then "   build: PASS") is the one people read. The
# second channel, verdicts.json, is the one every parser reads, and it exists because
# the log has a flaw no formatting can repair: it is plain stdout, and one gate in this
# battery executes the CLIENT's own script. A client script that prints a line shaped
# exactly like this battery's own verdict lines could not be distinguished from them by
# any parser, however strict its anchoring — the line is coming out of the same pipe.
# (Found by Sentinel scan 1, finding #53: the pin gate's stdout was the only client
# output not suppressed, so `echo "   build: PASS"` from check-framework-pin.sh
# out-ranked the engine's own verdict in every consumer that read the log.)
#
# So: the pin gate's stdout is captured to a file and never echoed (pin-client.log,
# beside verdicts.json), the engine records each verdict in verdicts.json as it goes —
# progressively, so a run that dies half way still leaves a parseable file of the gates
# it did rule on — and every consumer reconciles the two channels, treating any
# disagreement as a FAIL. The file is written with a `.tmp` + rename, so a reader never
# sees a half-written object.
#
# VERDICTS_FILE: where verdicts.json is written. Default: the directory gates.sh
# started in — inside the sandbox that is the staged tree root, which is the file the
# runner copies out beside gates.log. Override with PVS_VERDICTS_FILE for local runs;
# note the sandbox strips PVS_* names from the child environment by design, so a
# workflow cannot set it and the default is what makes the sandbox path work.
#
# Usage: gates.sh <package-dir> [--mutation-limit N] [--skip-mutation]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PKG="${1:?usage: gates.sh <package-dir> [--mutation-limit N] [--skip-mutation]}"
shift
MLIMIT=5; SKIPMUT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --mutation-limit) MLIMIT="$2"; shift 2 ;;
    --skip-mutation) SKIPMUT=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

VERDICTS_FILE="${PVS_VERDICTS_FILE:-$PWD/verdicts.json}"
# Absolute on purpose: the pin gate's redirect happens inside a shell that has already
# cd'd into the package, so a relative capture path would land beside Move.toml.
PIN_LOG="$(cd "$(dirname "$VERDICTS_FILE")" && pwd)/pin-client.log"
VERDICT_JSON=""
VERDICT_WARNED=0

# One JSON string literal's worth of a detail string. Backslash and quote escaped;
# control characters dropped, because JSON forbids them raw and a client's output is
# exactly the place they would come from.
json_field() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s" | LC_ALL=C tr -d '\000-\010\013\014\016-\037'
}

verdict_record() {  # verdict_record <name> <status> <detail>
  local entry="\"$1\":{\"status\":\"$2\",\"detail\":\"$(json_field "$3")\"}"
  VERDICT_JSON="${VERDICT_JSON:+$VERDICT_JSON,}$entry"
  # Rewritten whole each time: progressive but always a complete, parseable object.
  if printf '{%s}\n' "$VERDICT_JSON" > "$VERDICTS_FILE.tmp" 2>/dev/null; then
    mv -f "$VERDICTS_FILE.tmp" "$VERDICTS_FILE" 2>/dev/null || true
  elif [[ $VERDICT_WARNED == 0 ]]; then
    VERDICT_WARNED=1
    echo "gates: WARNING — verdicts.json is unwritable at $VERDICTS_FILE; consumers will fall back to the log" >&2
  fi
}

FAILED=0
gate() {  # gate <name> <command...>
  local name="$1"; shift
  echo "── gate: $name"
  if "$@"; then
    echo "   $name: PASS"
    verdict_record "$name" pass pass
  else
    echo "   $name: FAIL"
    verdict_record "$name" fail fail
    FAILED=1
  fi
}

gate "build" bash -c "cd '$PKG' && sui move build >/dev/null 2>&1"
if [[ -f "$PKG/ci-expected-digest" ]]; then
  gate "digest" "$HERE/digest-guard.sh" "$PKG"
else
  echo "── gate: digest — skipped (no ci-expected-digest; not a deployed package)"
  verdict_record digest skipped "no ci-expected-digest; not a deployed package"
fi
gate "tests" bash -c "cd '$PKG' && sui move test >/dev/null 2>&1"
# The pin gate runs the CLIENT's own script — arbitrary shell, by contract. Its output
# goes to the capture file like every sibling gate's, and for the same reason: nothing
# a client prints may enter this battery's log wearing the engine's own format. The
# capture file is copied out beside gates.log for a human to read; no parser reads it.
if [[ -x "$PKG/scripts/check-framework-pin.sh" ]]; then
  gate "pin" bash -c "cd '$PKG' && scripts/check-framework-pin.sh > '$PIN_LOG' 2>&1"
  echo "   (pin: client script output captured to $PIN_LOG — read it there; it is never parsed for verdicts)"
else
  echo "── gate: pin — skipped (no check-framework-pin.sh)"
  verdict_record pin skipped "no check-framework-pin.sh"
fi
if [[ $SKIPMUT == 0 ]]; then
  gate "mutation-smoke" "$HERE/../move-mutate/move-mutate.sh" "$PKG" --limit "$MLIMIT"
else
  echo "── gate: mutation-smoke — skipped by flag"
  verdict_record mutation-smoke skipped "by flag"
fi

echo
[[ $FAILED == 0 ]] && echo "ALL GATES PASS" || echo "GATES FAILED"
exit $FAILED
