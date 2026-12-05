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
# digest-guard — the deployed-drift tripwire.
#
# A contract that is live on mainnet has one legitimate source: the one that builds to the
# byte-identical package the chain holds. This gate builds the package and compares its digest
# to the committed expectation (`ci-expected-digest` beside Move.toml). Any mismatch fails CI
# loudly — an accidental edit to deployed source is caught on the pull request, not during a
# ceremony.
#
# Updating the expectation is a DELIBERATE act that belongs in the same commit as an intended
# contract change (a planned upgrade), never a fix to make CI pass.
#
# THE CHAIN IS THE AUTHORITY (Sentinel scan 1, finding #57). `ci-expected-digest` is a file
# the client wrote, in the repository the client controls — the gate proved the source builds
# to somebody's NOTE about the deployment, never to the deployment. When the package's chain
# address is known — the SUI_PACKAGE_ID environment variable, or a `ci-package-id` file beside
# Move.toml — this script asks the chain, live, for the deployed package's digest and uses THAT
# as the authoritative expectation. The committed file stays a secondary check: a build that
# does not match it is still a FAIL, but only the chain can answer "deployed matches built",
# and only the chain's answer is reported as having done so. With no package id configured,
# that authoritative half of the gate is explicitly skipped — said as skipped, never implied —
# and the committed expectation is the only comparison made. Which of the two sources this run
# used is written to a `digest-facts.json` beside the gate battery's own verdicts, so the
# evidence bundle records the strength of the digest verdict, not just the verdict.
#
# Fail-closed throughout: a chain that cannot be read (unreachable endpoint, malformed answer,
# a configured package id that is not an address) exits 2 — "could not measure" — and never
# falls back to passing on the client's file alone once a package id was configured.
#
# Usage: digest-guard.sh <package-dir>
set -euo pipefail
# Resolved BEFORE the cd, because the helper lives beside this script and the package does not.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_DIR="$(pwd)"
PKG="${1:?usage: digest-guard.sh <package-dir>}"
cd "$PKG"
[[ -f Move.toml ]] || { echo "no Move.toml in $PKG" >&2; exit 2; }
[[ -f ci-expected-digest ]] || { echo "no ci-expected-digest in $PKG — record one first:"; echo "  (build digest) > ci-expected-digest"; exit 2; }

CLIENT_EXPECTED="$(cat ci-expected-digest | tr -d '[:space:]')"
# The intended digest, present only on an upgrade branch. See digest-compare.sh for why a second
# file rather than an edit to the first.
NEXT=""
[[ -f ci-next-digest ]] && NEXT="$(cat ci-next-digest | tr -d '[:space:]')"

# --- what this run measured, for the evidence bundle ----------------------------------------
# Written where the gate battery writes its verdicts (the sandbox's staged root in CI), and
# copied out beside gates.log like them. Best effort by nature: a fact file that cannot be
# written degrades the evidence bundle's precision, never the verdict — so the write can
# never fail the gate.
DIGEST_FACTS="${DIGEST_FACTS_FILE:-$RUN_DIR/digest-facts.json}"

json_str() {  # json_str <value> — a JSON string literal, or null when the value is empty
  local s="${1:-}"
  if [[ -z "$s" ]]; then printf 'null'; return; fi
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "$(printf '%s' "$s" | LC_ALL=C tr -d '\000-\010\013\014\016-\037')"
}

digest_facts_write() {  # digest_facts_write <packageId-lit> <chainDigest-lit> <source> <clientExpected-lit> <buildDigest-lit>
  printf '{"packageId":%s,"chainDigest":%s,"source":"%s","clientExpected":%s,"buildDigest":%s}\n' \
    "$1" "$2" "$3" "$4" "$5" > "$DIGEST_FACTS.tmp" 2>/dev/null \
    && mv -f "$DIGEST_FACTS.tmp" "$DIGEST_FACTS" 2>/dev/null || true
}

# --- the authoritative expectation: the chain, when the package id is known ------------------
PACKAGE_ID="${SUI_PACKAGE_ID:-}"
if [[ -z "$PACKAGE_ID" && -f ci-package-id ]]; then
  PACKAGE_ID="$(tr -d '[:space:]' < ci-package-id)"
fi
CHAIN_DIGEST=""
CHAIN_SOURCE="client-file"
if [[ -n "$PACKAGE_ID" ]]; then
  if [[ ! "$PACKAGE_ID" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
    echo "digest-guard: ERROR — package id '$PACKAGE_ID' is not a Sui address (expected 0x + 64 hex)." >&2
    echo "A configured id that cannot be queried must not silently downgrade this gate to the" >&2
    echo "client's own file. Fix SUI_PACKAGE_ID or ci-package-id, or remove it to say explicitly" >&2
    echo "that only the committed expectation is checked." >&2
    exit 2
  fi
  echo "digest-guard: asking the chain for the deployed digest of $PACKAGE_ID"
  if ! CHAIN_DIGEST="$("$SCRIPT_DIR/chain-digest.sh" "$PACKAGE_ID")"; then
    echo "digest-guard: ERROR — the chain digest could not be read; the deployed-drift check" >&2
    echo "cannot be measured, so no verdict is given. (A chain that answers nothing is not a" >&2
    echo "chain that agrees with the build.)" >&2
    exit 2
  fi
  CHAIN_SOURCE="chain"
  echo "digest-guard: the chain holds $CHAIN_DIGEST — this is the authoritative expectation"
  digest_facts_write "$(json_str "$PACKAGE_ID")" "$(json_str "$CHAIN_DIGEST")" chain \
    "$(json_str "$CLIENT_EXPECTED")" null
else
  echo "digest-guard: chain digest — skipped (no package id configured; set SUI_PACKAGE_ID or commit ci-package-id)"
  echo "digest-guard: the committed ci-expected-digest is the only expectation this run can check"
  digest_facts_write null null client-file "$(json_str "$CLIENT_EXPECTED")" null
fi

# ------------------------------------------------------------------------------------------------
# Which compiler produced the expectation.
#
# A package digest is a function of the SOURCE and the COMPILER. Only the source is versioned in
# git. `ci-expected-digest` is a bare hash: it records neither the toolchain that produced it nor
# the fact that it depends on one.
#
# The estate already holds that fact one file away. `Published.toml` carries `toolchain-version`
# beside the published `version`, written when the package was published. This reads it.
#
# Nothing here changes what PASSES or FAILS. It changes what a failure is allowed to SAY. A gate
# whose job is to accuse somebody's source of drifting must not make that accusation when the only
# thing that moved was the compiler — and it cannot know which it is looking at unless it asks.
#
# Absent on either side, the comparison is skipped and said to be skipped. An unmeasured fact is
# reported as unmeasured, never as agreement: that is the same rule the build and read failures
# above already follow, and the reason this gate exits 2 rather than 1 when it cannot measure.
# ------------------------------------------------------------------------------------------------
RECORDED_TOOLCHAIN=""
if [[ -f Published.toml ]]; then
  RECORDED_TOOLCHAIN="$(sed -n 's/^[[:space:]]*toolchain-version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' Published.toml | head -1)"
fi

RUNNING_TOOLCHAIN=""
if command -v sui >/dev/null 2>&1; then
  # `sui --version` prints e.g. "sui 1.77.2-51d177ad7d65"; Published.toml records "1.77.2".
  RUNNING_TOOLCHAIN="$(sui --version 2>/dev/null | awk '{print $2}' | cut -d- -f1)"
fi

source "$SCRIPT_DIR/toolchain-note.sh"


# Build on its own, with the compiler's stderr VISIBLE, into a file.
#
# This was a single pipeline ending `2>/dev/null | python3 -c "… json.load …"`, and it had three
# faults that combined into one false accusation:
#
#   1. `2>/dev/null` discarded the compiler's error, so a build failure produced no reason.
#   2. Without `--no-tree-shaking` the dump tree-shakes the dependency list through RPC calls, and
#      on a fresh runner that path has produced an EMPTY dump with exit code 0.
#   3. The resulting JSONDecodeError propagated out of the pipeline and this script exited
#      non-zero — which the runner published as `digest: fail`, meaning DRIFT.
#
# So a gate that COULD NOT MEASURE the digest reported that the source no longer builds to the
# deployed package. That is a failed read presented as a measurement, and it is the one thing this
# product exists to refuse.
#
# Observed 2026-09-01 on weir PR #88: no Move source changed at all, the digest gate said fail, and
# the next push on byte-identical source said pass. The only remedy available to the reader was to
# push again and watch it go green — exactly the habit a verification gate must never teach.
#
# `weir`'s own ci.yml already carries both fixes and both comments, including "that opaque shape is
# exactly how this gate's first real run died". The fix travelled to the consumer and never came
# back to the product.
DUMP="$(mktemp)"
trap 'rm -f "$DUMP"' EXIT
if ! sui move build --dump-bytecode-as-base64 --no-tree-shaking > "$DUMP"; then
  echo "digest-guard: ERROR — the package did not build; the compiler's output is above." >&2
  echo "This is NOT a drift verdict: the digest was not measured, so nothing can be said of it." >&2
  exit 2
fi

# Exit 2, never 1. The runner maps a non-zero exit to a gate verdict, and `fail` on this gate means
# DRIFT — an accusation about somebody's source. "I could not measure" is a different answer and
# must not wear the same badge.
if ! ACTUAL="$(python3 "$SCRIPT_DIR/digest-of-dump.py" "$DUMP")"; then
  echo "digest-guard: ERROR — the digest could not be read, so no verdict is given." >&2
  exit 2
fi
# The build's digest is now measured; update the fact file so a reader never has to infer it.
digest_facts_write "$(json_str "${PACKAGE_ID:-}")" "$(json_str "$CHAIN_DIGEST")" "$CHAIN_SOURCE" \
  "$(json_str "$CLIENT_EXPECTED")" "$(json_str "$ACTUAL")"

# The committed expectation, whoever else the authoritative comparison uses, stays a real check:
# a build that matches neither the committed file nor the recorded intent has broken the
# repository's own record, whatever the chain says.
if ! "$SCRIPT_DIR/digest-compare.sh" "$ACTUAL" "$CLIENT_EXPECTED" "$NEXT" >/dev/null; then
  toolchain_note mismatch
  echo "digest-guard: FAIL — this build does not match the committed ci-expected-digest."
  echo "  ci-expected-digest: $CLIENT_EXPECTED"
  [[ -n "$NEXT" ]] && echo "  ci-next-digest:     $NEXT"
  echo "  built:              $ACTUAL"
  echo "The chain comparison is authoritative for 'deployed matches built', but the committed"
  echo "expectation is this repository's own record of what it believes is deployed, and a source"
  echo "that no longer builds to it has drifted from that record. A deliberate upgrade records the"
  echo "built digest in ci-next-digest in the same commit (and promotes it into ci-expected-digest"
  echo "in the ceremony commit); updating the expectation to make this check pass records agreement"
  echo "without establishing it."
  exit 1
fi

AUTH_EXPECTED="$CLIENT_EXPECTED"
AUTH_LABEL="ci-expected-digest"
if [[ -n "$CHAIN_DIGEST" ]]; then
  AUTH_EXPECTED="$CHAIN_DIGEST"
  AUTH_LABEL="the chain's live package digest"
fi
if "$SCRIPT_DIR/digest-compare.sh" "$ACTUAL" "$AUTH_EXPECTED" "$NEXT" "$AUTH_LABEL"; then
  # Stated on success too. A match produced by a compiler nobody compared is a weaker fact than a
  # match produced by the recorded one, and the report should not present them as the same.
  toolchain_note match
else
  toolchain_note mismatch
  echo "This build does not match the deployed package. If the compiler above is the recorded one,"
  echo "the source has drifted from the deployed contract and this failure is doing its job. If it"
  echo "is not, establish which moved before concluding anything. A deliberate upgrade records the"
  echo "built digest in ci-next-digest in the same commit (and promotes it into ci-expected-digest"
  echo "in the ceremony commit); a compiler change is not that, and"
  echo "updating the expectation to match a different compiler records agreement without"
  echo "establishing it."
  exit 1
fi
