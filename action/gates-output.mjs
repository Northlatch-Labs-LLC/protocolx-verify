// Built-by: @projectx.sui
// Copyright (c) 2026 Northlatch Labs LLC
//
// gates-output — read the gate battery's own output back into per-gate verdicts: the
// human log, the machine-readable verdicts.json, and the reconciliation of the two.
//
// WHY THIS FILE EXISTS AS A SEPARATE FILE. action/summary.mjs used to import this
// logic from a module outside the action's own directories. That module does not ship
// with the composite action, so in a tree without it the last step of every run died
// with ERR_MODULE_NOT_FOUND: no verdicts, no summary, no outputs — the run failed for a
// reason that had nothing to do with the client's code, after doing all the work.
// Measured on a hosted runner against a tree that omitted it, which is the only way
// that class of defect is ever found.
//
// So the action's runtime closure now reaches only into action/, runner/ and engine/,
// and this file is the copy it reaches.
//
// THE COST, STATED. Two implementations of one parser can drift, and a drifted parser
// reports a gate verdict differently from the one that reads the same lines elsewhere.
// A mirror test runs both against the same inputs — including a real captured
// gates.log and forged-log vectors — and fails if they ever disagree.
//
// The formats matched here are the engine's own echo lines, verbatim:
//   "── gate: build"       then "   build: PASS" | "   build: FAIL"
//   "── gate: digest — skipped (…)"          (a skipped gate never gets a PASS/FAIL line)

export const GATES = ['build', 'digest', 'tests', 'pin', 'mutation-smoke'];

export function parseGatesOutput(text) {
  const results = {};
  for (const gate of GATES) {
    const skipped = text.match(new RegExp(`^── gate: ${gate} — skipped ?(.*)$`, 'm'));
    const passed = new RegExp(`^   ${gate}: PASS$`, 'm').test(text);
    const failed = new RegExp(`^   ${gate}: FAIL$`, 'm').test(text);
    // STRICT PRECEDENCE, and the order is the point (finding #53): FAIL beats PASS
    // beats skipped, so a client-printed line shaped like a verdict can never
    // out-rank the engine's own — and a forged `skipped` never masks a real FAIL.
    // The primary defence is upstream (gates.sh captures every client-executing
    // gate's stdout), but this parser is the last line, and the last line fails closed.
    if (failed) results[gate] = { conclusion: 'failure', note: 'fail' };
    else if (passed) results[gate] = { conclusion: 'success', note: 'pass' };
    else if (skipped) {
      results[gate] = { conclusion: 'neutral', note: (skipped[1] || 'skipped').trim() };
    }
    // A gate with no line at all stays absent — the caller turns silence into an
    // explicit failure, because "never ran" must not read as "passed".
  }
  return results;
}

// The engine writes verdicts.json progressively as it rules (finding #53's structural
// fix): gate → {status: pass|fail|skipped, detail}, always a complete object on disk.
// Consumers prefer it and reconcile it against the log; the log alone is the fallback
// for runs that predate the channel.
export function parseVerdictsFile(text) {
  if (typeof text !== 'string' || !text.trim()) return null;
  let data;
  try {
    data = JSON.parse(text);
  } catch {
    return null;
  }
  if (!data || typeof data !== 'object' || Array.isArray(data)) return null;
  const out = {};
  for (const gate of GATES) {
    const entry = data[gate];
    if (!entry || typeof entry !== 'object') continue;
    const { status } = entry;
    if (status !== 'pass' && status !== 'fail' && status !== 'skipped') continue;
    out[gate] = { status, detail: typeof entry.detail === 'string' ? entry.detail : '' };
  }
  return Object.keys(out).length > 0 ? out : null;
}

const FILE_STATUS_CONCLUSION = { pass: 'success', fail: 'failure', skipped: 'neutral' };

// Reconcile the two channels. File wins when the log is silent; agreement keeps the
// log's note; DISAGREEMENT is a failure — a forged log line was finding #53 and a
// verdicts.json rewritten inside the sandbox is the same move in its second act, so
// two channels that disagree mean one of them is not the engine's, and the answer
// is fail closed, never whichever verdict reads better.
export function reconcileGateVerdicts(logResults, fileVerdicts) {
  const results = {};
  for (const gate of GATES) {
    const fromLog = logResults[gate];
    const fromFile = fileVerdicts?.[gate];
    if (!fromFile) {
      if (fromLog) results[gate] = fromLog;
      continue;
    }
    const fileConclusion = FILE_STATUS_CONCLUSION[fromFile.status];
    if (!fromLog) {
      results[gate] = fileConclusion === 'neutral'
        ? { conclusion: 'neutral', note: fromFile.detail || 'skipped' }
        : { conclusion: fileConclusion, note: fromFile.status };
      continue;
    }
    if (fromLog.conclusion === fileConclusion) {
      results[gate] = fromLog.conclusion === 'neutral'
        ? { conclusion: 'neutral', note: fromFile.detail || fromLog.note || 'skipped' }
        : fromLog;
      continue;
    }
    results[gate] = {
      conclusion: 'failure',
      note: `verdict spoof suspected: gates.log says ${fromLog.conclusion}, `
        + `verdicts.json says ${fromFile.status} — failing closed`,
    };
  }
  return results;
}
