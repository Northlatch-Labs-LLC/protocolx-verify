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
# chain-digest — the live digest of a deployed package, read straight off the chain.
#
# WHY THIS EXISTS. digest-guard compared a local build to `ci-expected-digest`, which is
# a file the CLIENT wrote and the CLIENT can edit — the comparison proved the source
# matches somebody's note about the deployment, never the deployment itself. (Sentinel
# scan 1, finding #57.) The chain is the one party in that comparison with no editing
# hand on the client's side: this script asks it, live, what bytes the package object
# holds, and digest-guard uses the answer as the authoritative expectation.
#
# FAILS CLOSED, deliberately. Every way this can fail to read — endpoint unreachable,
# answer not JSON, a GraphQL error envelope, an object that is not there — exits 2 with
# the reason on stderr. "I could not measure" is a different answer from "it matches",
# and a caller that cannot tell them apart has no business gating a deployment. This is
# the same rule digest-of-dump.py follows, for the same reason.
#
# Usage: chain-digest.sh <package-id>          (0x + 64 hex; anything else is refused)
# Env:   SUI_GRAPHQL_ENDPOINT — defaults to mainnet's public GraphQL endpoint, the same
#        one runner/lib/drift-watch.mjs uses. The override exists so tests can point
#        this at a local fixture server; a self-gate that can be reddened by somebody
#        else's endpoint is not a self-gate. Nothing here opens a socket unless a
#        caller asks for a live read.
set -uo pipefail
ENDPOINT="${SUI_GRAPHQL_ENDPOINT:-https://graphql.mainnet.sui.io/graphql}"
ID="${1:?usage: chain-digest.sh <package-id>}"

if [[ ! "$ID" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
  echo "chain-digest: ERROR — '$ID' is not a Sui address (expected 0x followed by 64 hex)" >&2
  exit 2
fi
command -v curl >/dev/null 2>&1 || { echo "chain-digest: ERROR — curl is not on PATH" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "chain-digest: ERROR — python3 is not on PATH" >&2; exit 2; }

RESP="$(mktemp)"
trap 'rm -f "$RESP"' EXIT
# The id is validated above as pure hex, so it is safe inside the JSON body: it cannot
# close a string, escape a quote, or add a field.
if ! curl -sS --max-time 30 -X POST \
     -H 'content-type: application/json' \
     --data '{"query":"query($a:SuiAddress!){ object(address:$a){ digest } }","variables":{"a":"'"$ID"'"}}' \
     "$ENDPOINT" > "$RESP"; then
  echo "chain-digest: ERROR — the endpoint did not answer: $ENDPOINT" >&2
  exit 2
fi

if ! DIGEST="$(python3 - "$RESP" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, ValueError):
    sys.exit("chain-digest: ERROR — the endpoint's answer is not JSON")
if data.get("errors"):
    sys.exit("chain-digest: ERROR — the endpoint answered with GraphQL errors: %s"
             % data["errors"])
obj = (data.get("data") or {}).get("object") or {}
digest = obj.get("digest")
if not isinstance(digest, str) or not digest:
    sys.exit("chain-digest: ERROR — the answer carries no object digest "
             "(is the address a package, and is it on this chain?)")
print(digest)
PY
)"; then
  # python3 already said which read failed, on stderr.
  exit 2
fi
# Shape check, on top of the JSON parse: a hostile or broken endpoint must not be able to
# hand back a string that would read as a digest downstream. Sui object digests are base64
# (43 characters, optional padding); accepting anything looser than that is how a wrong
# string gets to wear a digest's name.
if [[ ! "$DIGEST" =~ ^[A-Za-z0-9+/=]{20,128}$ ]]; then
  echo "chain-digest: ERROR — the endpoint returned a value that is not shaped like an object digest" >&2
  exit 2
fi
printf '%s\n' "$DIGEST"
