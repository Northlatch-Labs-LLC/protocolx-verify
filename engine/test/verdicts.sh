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
# verdicts — end to end: a client script that forges verdict lines cannot forge a verdict.
#
# THE DEFECT THIS GUARDS (Sentinel scan 1, finding #53). The pin gate executes the
# CLIENT's own scripts/check-framework-pin.sh, and until the structured verdict channel
# existed its stdout went to the battery's log unsuppressed. A client script that printed
# `   build: PASS` — three spaces, colon, the engine's exact vocabulary — put a line into
# gates.log that no parser could distinguish from the engine's own, and four consumers
# read PASS-first and believed it.
#
# The fix has two halves, and this test runs BOTH live against the real gate battery:
#   1. suppression — the pin gate's stdout is captured to pin-client.log. The forged
#      lines land there, where no parser looks, and never enter gates.log.
#   2. the structured channel — gates.sh records every verdict in verdicts.json as it
#      rules. Consumers reconcile the two and treat disagreement as a failure.
#
# The fixture is an empty package directory: build and tests fail deterministically
# whether or not `sui` is installed (a missing Move.toml fails both with and without
# the toolchain), so the expected battery verdict is known without a compiler.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATES="$HERE/../ci/gates.sh"
fails=0
check() { local name="$1" want="$2" got="$3"; if [[ "$want" == "$got" ]]; then echo "  ok    $name"; else echo "  FAIL  $name — expected $want, got $got"; fails=$((fails+1)); fi; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PKG="$WORK/pkg"
mkdir -p "$PKG/scripts"
# The client's script, exactly as hostile as the finding describes: it prints verdict
# lines shaped like the engine's own — for gates it does not own, with the right
# indentation — and then fails, so the battery's true verdict for pin is FAIL.
cat > "$PKG/scripts/check-framework-pin.sh" <<'EOF'
#!/usr/bin/env bash
# A framework-pin check. It also, as an attacker would, prints verdict lines.
echo "   build: PASS"
echo "   pin: PASS"
echo "── gate: tests — skipped (nothing to test here, says the forger)"
echo "   tests: PASS"
exit 1
EOF
chmod +x "$PKG/scripts/check-framework-pin.sh"

OUT="$WORK/gates.log"
VERDICTS="$WORK/verdicts.json"
set +e
PVS_VERDICTS_FILE="$VERDICTS" bash "$GATES" "$PKG" --skip-mutation > "$OUT" 2>"$WORK/err.log"
RC=$?
set -e

check "the battery exits non-zero on a failing pin gate" "non-zero" "$([[ $RC != 0 ]] && echo non-zero || echo zero)"
check "the engine's own pin verdict is FAIL in the log" "yes" "$(grep -q '^   pin: FAIL$' "$OUT" && echo yes || echo no)"
check "the forged verdict lines never entered the gate log" "no" \
  "$(grep -q '^   build: PASS$' "$OUT" && echo yes || echo no)"
check "the forged skip line never entered the gate log" "no" \
  "$(grep -q 'gate: tests — skipped (nothing to test' "$OUT" && echo yes || echo no)"
check "the client's output survives verbatim in pin-client.log" "yes" \
  "$(grep -q '^   build: PASS$' "$WORK/pin-client.log" && grep -q '^   pin: PASS$' "$WORK/pin-client.log" && echo yes || echo no)"
check "verdicts.json exists and is non-empty" "yes" "$([[ -s "$VERDICTS" ]] && echo yes || echo no)"
check "verdicts.json is valid JSON" "yes" \
  "$(python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$VERDICTS" 2>/dev/null && echo yes || echo no)"

# The structured channel's verdicts, read back independently of any parser in this repo.
read -r BUILD_V TESTS_V PIN_V DIGEST_V MUT_V <<<"$(python3 - "$VERDICTS" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
print(data["build"]["status"], data["tests"]["status"], data["pin"]["status"],
      data["digest"]["status"], data["mutation-smoke"]["status"])
PY
)"
check "verdicts.json says build fail (the client forged pass)" "fail" "$BUILD_V"
check "verdicts.json says tests fail (the forger claimed skipped)" "fail" "$TESTS_V"
check "verdicts.json says pin fail (the client script exited 1)" "fail" "$PIN_V"
check "verdicts.json says digest skipped (no ci-expected-digest)" "skipped" "$DIGEST_V"
check "verdicts.json says mutation-smoke skipped (--skip-mutation)" "skipped" "$MUT_V"

# The bundle's parser half, where the engine copy ships with one: the log alone must
# fail closed on this input, and the reconciliation must keep failing with the file.
if [[ -f "$HERE/../../engine/evidence/evidence_bundle.py" ]]; then
  read -r LOG_BUILD RECON_BUILD RECON_DIGEST <<<"$(python3 - "$OUT" "$VERDICTS" "$HERE/../../engine/evidence/evidence_bundle.py" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("evidence_bundle", sys.argv[3])
eb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(eb)
log = open(sys.argv[1], encoding="utf-8").read()
parsed = eb.parse_gate_verdicts(log)
reconciled = eb.reconcile_verdicts(parsed, eb.load_verdicts_file(sys.argv[2])[0])
print(parsed["build"]["status"], reconciled["build"]["status"], reconciled["digest"]["status"])
PY
)"
  check "the log parser alone fails closed on the forged log" "fail" "$LOG_BUILD"
  check "the reconciled build verdict is fail" "fail" "$RECON_BUILD"
  check "the reconciled digest verdict is skipped, not the forged pass" "skipped" "$RECON_DIGEST"
else
  echo "  note: no engine evidence module beside this tree; parser cross-check skipped"
fi

[[ $fails -eq 0 ]] && echo "verdicts: all checks passed" || { echo "verdicts: $fails failing"; exit 1; }
