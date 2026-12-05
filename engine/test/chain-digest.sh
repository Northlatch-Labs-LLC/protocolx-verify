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
# chain-digest — the live-read script answers for the deployed half of the digest gate,
# so the first question about it is what happens on every way a read can fail.
#
# NOTHING HERE OPENS A SOCKET to the outside world: the endpoint is a python3 HTTP
# server on 127.0.0.1 serving fixture answers, and chain-digest.sh reaches it through
# the SUI_GRAPHQL_ENDPOINT override, which exists for exactly this. A self-gate that can
# be reddened by somebody else's endpoint is not a self-gate; a self-gate that reddens
# because MAINNET was slow would be worse. (The address in the fixtures is a real Sui
# mainnet package, captured once, the same one runner/test/fixtures/drift-watch uses.)
#
# Every failure path under test must exit non-zero with a reason on stderr — fail
# closed — because "the chain could not be read" must never wear a "matches" badge.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHAIN="$HERE/../ci/chain-digest.sh"
fails=0
check() { local name="$1" want="$2" got="$3"; if [[ "$want" == "$got" ]]; then echo "  ok    $name"; else echo "  FAIL  $name — expected $want, got $got"; fails=$((fails+1)); fi; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; [[ -n "${SERVER_PID:-}" ]] && kill "$SERVER_PID" 2>/dev/null' EXIT

# A real mainnet package and its real object digest, captured once.
ADDR="0x743646865d4a67ec6e6826cf1ffccf653f1afe8a986f5c1386b509f3c017dbc1"
DIGEST="G5fLL8EqaGCSoFEwF4Hd8eFHzydaP71QaKDN8gB6MLMp"
ADDR_ERR="0x$(printf 'e1%.0s' $(seq 1 32))"
ADDR_NONE="0x$(printf 'e2%.0s' $(seq 1 32))"
ADDR_HTML="0x$(printf 'e3%.0s' $(seq 1 32))"
ADDR_SHAPE="0x$(printf 'e4%.0s' $(seq 1 32))"

cat > "$WORK/server.py" <<'PY'
import http.server, json, socketserver, sys

SPEC = json.load(open(sys.argv[1]))
COUNT = sys.argv[2]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        with open(COUNT, "a") as fh:
            fh.write("1\n")
        n = int(self.headers.get("content-length", 0))
        try:
            payload = json.loads(self.rfile.read(n))
        except ValueError:
            self.send_response(400); self.end_headers(); return
        address = (payload.get("variables") or {}).get("a")
        entry = SPEC.get(address)
        if entry is None:
            self.send_response(404); self.end_headers(); return
        body = entry if isinstance(entry, str) else json.dumps(entry)
        data = body.encode("utf-8")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass

socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("127.0.0.1", int(sys.argv[3])), Handler).serve_forever()
PY

python3 - "$WORK/spec.json" <<PY
import json
spec = {
    "$ADDR":       {"data": {"object": {"digest": "$DIGEST"}}},
    "$ADDR_ERR":   {"errors": [{"message": "unknown object"}]},
    "$ADDR_NONE":  {"data": {"object": None}},
    "$ADDR_HTML":  "<html>gateway timed out</html>",
    "$ADDR_SHAPE": {"data": {"object": {"digest": "** not a digest at all **"}}},
}
json.dump(spec, open("$WORK/spec.json", "w"))
PY

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
python3 "$WORK/server.py" "$WORK/spec.json" "$WORK/count" "$PORT" &
SERVER_PID=$!
# Wait for the fixture server to accept connections; a self-gate must not race its own setup.
for _ in $(seq 1 100); do
  curl -s -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null && break
  sleep 0.1
done
ENDPOINT="http://127.0.0.1:$PORT/graphql"

out="$(SUI_GRAPHQL_ENDPOINT="$ENDPOINT" bash "$CHAIN" "$ADDR")"
check "a good answer exits 0" 0 $?
check "a good answer prints the chain digest" "$DIGEST" "$out"

SUI_GRAPHQL_ENDPOINT="$ENDPOINT" bash "$CHAIN" "$ADDR_ERR" >"$WORK/out" 2>"$WORK/err"
check "a GraphQL errors envelope fails closed" "yes" "$([[ $? != 0 ]] && echo yes || echo no)"
check "  and says it was GraphQL errors" "yes" "$(grep -q 'GraphQL errors' "$WORK/err" && echo yes || echo no)"

SUI_GRAPHQL_ENDPOINT="$ENDPOINT" bash "$CHAIN" "$ADDR_NONE" >"$WORK/out" 2>"$WORK/err"
check "an absent object fails closed" "yes" "$([[ $? != 0 ]] && echo yes || echo no)"
check "  and says no digest was in the answer" "yes" "$(grep -q 'no object digest' "$WORK/err" && echo yes || echo no)"

SUI_GRAPHQL_ENDPOINT="$ENDPOINT" bash "$CHAIN" "$ADDR_HTML" >"$WORK/out" 2>"$WORK/err"
check "an HTML answer (a captive portal, a proxy) fails closed" "yes" "$([[ $? != 0 ]] && echo yes || echo no)"
check "  and says the answer was not JSON" "yes" "$(grep -q 'not JSON' "$WORK/err" && echo yes || echo no)"

SUI_GRAPHQL_ENDPOINT="$ENDPOINT" bash "$CHAIN" "$ADDR_SHAPE" >"$WORK/out" 2>"$WORK/err"
check "a digest-shaped-wrong value fails closed" "yes" "$([[ $? != 0 ]] && echo yes || echo no)"
check "  and says the value is not shaped like a digest" "yes" \
  "$(grep -q 'not shaped like an object digest' "$WORK/err" && echo yes || echo no)"

# Unreachable endpoint: a port with nothing listening. Same contract as drift-watch:
# an endpoint having a bad minute must yield "could not read", never a verdict.
FREE_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
SUI_GRAPHQL_ENDPOINT="http://127.0.0.1:$FREE_PORT/graphql" bash "$CHAIN" "$ADDR" >"$WORK/out" 2>"$WORK/err"
check "an unreachable endpoint fails closed" "yes" "$([[ $? != 0 ]] && echo yes || echo no)"
check "  and names the endpoint" "yes" "$(grep -q 'did not answer' "$WORK/err" && echo yes || echo no)"

# A malformed id is refused BEFORE any request leaves: the counter file must not move.
BEFORE="$(wc -l < "$WORK/count" 2>/dev/null || echo 0)"
SUI_GRAPHQL_ENDPOINT="$ENDPOINT" bash "$CHAIN" "0xdeadbeef" >"$WORK/out" 2>"$WORK/err"
check "a malformed package id is refused" "yes" "$([[ $? != 0 ]] && echo yes || echo no)"
check "  and says it is not a Sui address" "yes" "$(grep -q 'not a Sui address' "$WORK/err" && echo yes || echo no)"
AFTER="$(wc -l < "$WORK/count" 2>/dev/null || echo 0)"
check "  and sends nothing to the endpoint" "$BEFORE" "$AFTER"

kill "$SERVER_PID" 2>/dev/null
[[ $fails -eq 0 ]] && echo "chain-digest: all checks passed" || { echo "chain-digest: $fails failing"; exit 1; }
