// Built-by: @projectx.sui
// Copyright (c) 2026 Northlatch Labs LLC
//
// Unit tests for the pure logic — run with: node --test worker/test/
// The crypto tests verify against Node's own crypto as the independent implementation:
// the HMAC expectation is computed with createHmac, and the App JWT's RS256 signature is
// checked with crypto.verify against a keypair generated fresh per run.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHmac, generateKeyPairSync, verify as rsaVerify } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  verifyWebhookSignature,
  appJwt,
  pemToPkcs8Bytes,
  routeEvent,
  parseGatesOutput,
  parseVerdictsFile,
  reconcileGateVerdicts,
  evidenceSummary,
  sweepPlan,
  timingSafeEqual,
  FORBIDDEN_SUMMARY_TERMS,
  GATES,
  checkName,
  installationTokenRequest,
  RUNNER_TOKEN_PERMISSIONS,
  WORKER_TOKEN_PERMISSIONS,
  canonicalJson,
} from '../src/lib.js';

const te = new TextEncoder();

test('webhook signature: accepts the genuine HMAC and rejects everything else', async () => {
  const secret = 'a-webhook-secret';
  const body = te.encode('{"action":"opened"}');
  const genuine = 'sha256=' + createHmac('sha256', secret).update(body).digest('hex');

  assert.equal(await verifyWebhookSignature(secret, body, genuine), true);
  assert.equal(await verifyWebhookSignature('wrong-secret', body, genuine), false);
  assert.equal(await verifyWebhookSignature(secret, te.encode('tampered'), genuine), false);
  assert.equal(await verifyWebhookSignature(secret, body, genuine.slice(0, -2) + 'ff'), false);
  assert.equal(await verifyWebhookSignature(secret, body, 'sha1=deadbeef'), false);
  assert.equal(await verifyWebhookSignature(secret, body, 'sha256=nothex!!'), false);
  assert.equal(await verifyWebhookSignature(secret, body, null), false);
});

test('timingSafeEqual: equal, unequal, and length-mismatch', () => {
  assert.equal(timingSafeEqual(new Uint8Array([1, 2, 3]), new Uint8Array([1, 2, 3])), true);
  assert.equal(timingSafeEqual(new Uint8Array([1, 2, 3]), new Uint8Array([1, 2, 4])), false);
  assert.equal(timingSafeEqual(new Uint8Array([1, 2]), new Uint8Array([1, 2, 3])), false);
});

test('appJwt: RS256 signature verifies against the public key, claims are honest', async () => {
  const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const pem = privateKey.export({ type: 'pkcs8', format: 'pem' });

  const now = 1_700_000_000;
  const jwt = await appJwt('12345', pem, now);
  const [header, payload, signature] = jwt.split('.');

  const decode = (part) => JSON.parse(Buffer.from(part, 'base64url').toString());
  assert.deepEqual(decode(header), { alg: 'RS256', typ: 'JWT' });
  const claims = decode(payload);
  assert.equal(claims.iss, '12345');
  assert.equal(claims.iat, now - 60);
  assert.equal(claims.exp, now + 540);

  const genuine = rsaVerify(
    'sha256',
    Buffer.from(`${header}.${payload}`),
    publicKey,
    Buffer.from(signature, 'base64url'),
  );
  assert.equal(genuine, true);
});

test('pemToPkcs8Bytes: names the PKCS#1 trap with the conversion command', () => {
  assert.throws(
    () => pemToPkcs8Bytes('-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----'),
    /openssl pkcs8 -topk8/,
  );
  assert.throws(() => pemToPkcs8Bytes('not a key at all'), /PKCS#8/);
});

test('routeEvent: verifies on PR activity and re-run, ignores the rest', () => {
  const prPayload = {
    action: 'opened',
    installation: { id: 77 },
    repository: { full_name: 'acme/contracts' },
    pull_request: { head: { sha: 'abc123' } },
  };
  assert.deepEqual(routeEvent('pull_request', prPayload), {
    kind: 'verify',
    installationId: 77,
    repository: 'acme/contracts',
    headSha: 'abc123',
  });
  assert.equal(routeEvent('pull_request', { ...prPayload, action: 'closed' }).kind, 'ignore');

  const suitePayload = {
    action: 'rerequested',
    installation: { id: 77 },
    repository: { full_name: 'acme/contracts' },
    check_suite: { head_sha: 'def456' },
  };
  assert.equal(routeEvent('check_suite', suitePayload).kind, 'verify');
  // "requested" fires on every push alongside pull_request — answering both would run
  // every commit twice, so requested is deliberately ignored.
  assert.equal(routeEvent('check_suite', { ...suitePayload, action: 'requested' }).kind, 'ignore');

  assert.equal(routeEvent('ping', {}).kind, 'pong');
  assert.equal(routeEvent('issues', { action: 'opened' }).kind, 'ignore');
  assert.equal(routeEvent(undefined, undefined).kind, 'ignore');
});

test('parseGatesOutput: reads the engine format — pass, fail, skipped, silent', () => {
  // This block mirrors engine/ci/gates.sh's echo lines verbatim; if the engine's format
  // ever changes, this test is the tripwire that says the adapter must move with it.
  const log = [
    '── gate: build',
    '   build: PASS',
    '── gate: digest — skipped (no ci-expected-digest; not a deployed package)',
    '── gate: tests',
    '   tests: FAIL',
    '── gate: pin — skipped (no check-framework-pin.sh)',
    '',
    'GATES FAILED',
  ].join('\n');

  const results = parseGatesOutput(log);
  assert.equal(results.build.conclusion, 'success');
  assert.equal(results.digest.conclusion, 'neutral');
  assert.match(results.digest.note, /no ci-expected-digest/);
  assert.equal(results.tests.conclusion, 'failure');
  assert.equal(results.pin.conclusion, 'neutral');
  assert.equal(results['mutation-smoke'], undefined); // silence stays absent — sweep's job
});

// --- finding #53: the log is not trustworthy, so reading it fails closed --------
//
// Until the pin gate's stdout was captured, a client's own script could print lines
// shaped exactly like the engine's verdict lines into the same pipe — same indent,
// same words. The parser cannot tell them apart, so its reading rule is precedence,
// and the order is the whole point: FAIL beats PASS beats skipped.

test('parseGatesOutput: a forged PASS never out-ranks the engine FAIL', () => {
  // The exact shape of finding #53: a client script echoes `   build: PASS` into the
  // log while the engine's own verdict for build is FAIL.
  const log = [
    '── gate: build',
    '   build: FAIL',
    '── gate: pin',
    '   build: PASS',
    '   pin: FAIL',
    '',
    'GATES FAILED',
  ].join('\n');
  const results = parseGatesOutput(log);
  assert.equal(results.build.conclusion, 'failure',
    'a client-printed PASS beside the engine FAIL must publish as failure');
  assert.equal(results.pin.conclusion, 'failure');
});

test('parseGatesOutput: a forged skipped line never masks a real FAIL', () => {
  const log = [
    '── gate: tests — skipped (nothing to test, honestly, says the forger)',
    '── gate: tests',
    '   tests: FAIL',
    '',
    'GATES FAILED',
  ].join('\n');
  const results = parseGatesOutput(log);
  assert.equal(results.tests.conclusion, 'failure');
  assert.equal(results.tests.note, 'fail');
});

test('parseVerdictsFile: reads the engine channel, refuses everything else', () => {
  const good = JSON.stringify({
    build: { status: 'pass', detail: 'pass' },
    digest: { status: 'skipped', detail: 'no ci-expected-digest; not a deployed package' },
    tests: { status: 'fail', detail: 'fail' },
    'not-a-gate': { status: 'pass', detail: 'forged' },
  });
  const parsed = parseVerdictsFile(good);
  assert.deepEqual(
    Object.keys(parsed).sort(),
    ['build', 'digest', 'tests'],
    'unknown gate names are ignored, not published',
  );
  assert.equal(parsed.build.status, 'pass');
  assert.equal(parsed.digest.status, 'skipped');
  assert.equal(parsed.tests.status, 'fail');

  assert.equal(parseVerdictsFile(''), null);
  assert.equal(parseVerdictsFile('not json at all'), null);
  assert.equal(parseVerdictsFile('[]'), null);
  // A known gate carrying an unknown status is ignored, not trusted.
  assert.equal(parseVerdictsFile('{"build":{"status":"hacked","detail":""}}'), null);
});

test('reconcileGateVerdicts: agreement stands, silence defers to the file', () => {
  const log = [
    '── gate: build',
    '   build: FAIL',
    '── gate: digest — skipped (no ci-expected-digest; not a deployed package)',
    '',
    'GATES FAILED',
  ].join('\n');
  const file = parseVerdictsFile(JSON.stringify({
    build: { status: 'fail', detail: 'fail' },
    digest: { status: 'skipped', detail: 'no ci-expected-digest; not a deployed package' },
    // The engine died before echoing mutation-smoke's verdict line, but had already
    // recorded it: the file is the engine's own record, so it stands.
    'mutation-smoke': { status: 'fail', detail: 'fail' },
  }));

  const results = reconcileGateVerdicts(parseGatesOutput(log), file);
  assert.equal(results.build.conclusion, 'failure');
  assert.equal(results.build.note, 'fail'); // the log's human note is kept on agreement
  assert.equal(results.digest.conclusion, 'neutral');
  assert.match(results.digest.note, /no ci-expected-digest/);
  assert.equal(results['mutation-smoke'].conclusion, 'failure',
    'a gate the log lost but the file recorded keeps its measured verdict');
  // A gate neither channel ruled on stays absent — sweep's job.
  assert.equal(results.tests, undefined);
});

test('reconcileGateVerdicts: any disagreement between the channels is a failure', () => {
  // Forged PASS in the log, engine FAIL in the file...
  const forgedPass = reconcileGateVerdicts(
    parseGatesOutput('   build: PASS\n'),
    parseVerdictsFile('{"build":{"status":"fail","detail":"fail"}}'),
  );
  assert.equal(forgedPass.build.conclusion, 'failure');
  assert.match(forgedPass.build.note, /verdict spoof suspected/);

  // ...and the mirror image: a verdicts.json rewritten inside the sandbox against an
  // honest log. Same answer, because "whichever verdict reads better" is exactly the
  // verdict a forger wants published.
  const forgedFile = reconcileGateVerdicts(
    parseGatesOutput('── gate: pin\n   pin: FAIL\n'),
    parseVerdictsFile('{"pin":{"status":"pass","detail":"pass"}}'),
  );
  assert.equal(forgedFile.pin.conclusion, 'failure');
  assert.match(forgedFile.pin.note, /verdict spoof suspected/);

  // A forged PASS against a gate the engine SKIPPED is also a disagreement.
  const forgedAgainstSkipped = reconcileGateVerdicts(
    parseGatesOutput('── gate: digest — skipped (no ci-expected-digest)\n   digest: PASS\n'),
    parseVerdictsFile('{"digest":{"status":"skipped","detail":"no ci-expected-digest"}}'),
  );
  assert.equal(forgedAgainstSkipped.digest.conclusion, 'failure');
});

test('gate names are stable product surface', () => {
  assert.deepEqual(GATES, ['build', 'digest', 'tests', 'pin', 'mutation-smoke']);
  assert.equal(checkName('build'), 'PVS · build');
});

// --- the evidence summary on the check run -----------------------------------
//
// These build a REAL manifest by running the Python writer against the recorded
// nested-fixture gate run, rather than hand-writing a mock. A mock of the manifest
// would drift from the writer the first time a field moved, and the renderer would
// keep passing its tests while rendering nothing on a client's pull request.

const REPO_ROOT = new URL('../../', import.meta.url).pathname;

function realManifest(extraArgs = []) {
  const out = mkdtempSync(join(tmpdir(), 'pvs-evidence-'));
  execFileSync('python3', [
    join(REPO_ROOT, 'engine/evidence/evidence_bundle.py'),
    '--out', out,
    '--repository', 'Northlatch-Labs-LLC/nested-fixture',
    '--commit', 'eaad914a40513abb1a530340c0a2edb1d7f31e1f',
    '--package-path', 'sui-contracts',
    '--mutation-limit', '5',
    '--generated-at', '2026-08-30T00:00:00Z',
    ...extraArgs,
  ], { stdio: 'pipe' });
  return JSON.parse(readFileSync(join(out, 'manifest.json'), 'utf8'));
}

const FIXTURES = join(REPO_ROOT, 'engine/test/fixtures');
const MEASURED_ARGS = [
  '--gates-log', join(FIXTURES, 'nested-fixture-gates.log'),
  '--mutation-report', join(FIXTURES, 'nested-fixture-mutation-report.json'),
];

test('evidence summary carries the digest and the counts onto the check run', () => {
  const manifest = realManifest(MEASURED_ARGS);
  const summary = evidenceSummary(manifest, 'mutation-smoke');

  assert.ok(summary.includes(manifest.bundleDigest), 'the digest must be on the check run');
  assert.match(summary, /Internal review of the code as committed at eaad914a40513abb1a530340c0a2edb1d7f31e1f — measured evidence, not an audit/);
  assert.ok(summary.includes(manifest.independenceClause));
  // The engine's real numbers from the recorded run, verbatim.
  assert.match(summary, /killed 0/);
  assert.match(summary, /survived 4/);
  assert.match(summary, /executed 4/);
  assert.match(summary, /excluded 4/);
  assert.match(summary, /skipped 0/);
});

test('evidence summary renders an unmeasured count as its reason, never as zero', () => {
  // No gates log at all: nothing was measured, and the summary must say so rather
  // than printing a column of zeroes that reads as a clean run.
  const manifest = realManifest(['--gates-log', '/nonexistent/gates.log']);
  const summary = evidenceSummary(manifest, 'mutation-smoke');

  assert.match(summary, /no counts\./i);
  assert.ok(!/survived 0/.test(summary), 'an unmeasured survivor count must not render as 0');
  assert.ok(!/killed 0/.test(summary), 'an unmeasured kill count must not render as 0');
  for (const gate of GATES) assert.match(summary, new RegExp(`${gate} \\*\\*not-run\\*\\*`));
});

test('evidence summary renders a partially measured run without inventing the rest', () => {
  // The gates ran, but no unlimited derivation was recorded: the count that exists
  // is published and the one that does not is named, in the same line.
  const manifest = realManifest(MEASURED_ARGS);
  const summary = evidenceSummary(manifest, 'mutation-smoke');
  assert.match(summary, /in package not measured \(/);
  assert.match(summary, /survived 4/);
});

test('evidence summary uses no severity language, measured or not', () => {
  for (const args of [MEASURED_ARGS, ['--gates-log', '/nonexistent/gates.log']]) {
    const manifest = realManifest(args);
    for (const gate of GATES) {
      const lowered = evidenceSummary(manifest, gate).toLowerCase();
      for (const term of FORBIDDEN_SUMMARY_TERMS) {
        assert.ok(!lowered.includes(term),
          `check-run summary for ${gate} says "${term}" — a surviving mutation is an untested invariant and carries no rating`);
      }
    }
  }
});

test('the reason breakdown goes on the gate it belongs to, and nowhere else', () => {
  const manifest = realManifest(MEASURED_ARGS);
  assert.match(evidenceSummary(manifest, 'mutation-smoke'), /test-internal \(enclosing/);
  for (const gate of ['build', 'digest', 'tests', 'pin']) {
    assert.ok(!evidenceSummary(manifest, gate).includes('test-internal (enclosing'),
      `${gate} must not carry the mutation exclusion breakdown`);
  }
});

test('a missing evidence bundle costs the client nothing', () => {
  // The gates are the product; the summary is the record of them. No manifest means
  // the caller falls back to the log alone — it never means no verdict.
  assert.equal(evidenceSummary(null, 'build'), null);
  assert.equal(evidenceSummary({}, 'build'), null);
  assert.equal(evidenceSummary('not a manifest', 'build'), null);
});

// --- the sweep must never conflate two different facts ------------------------
//
// "We measured this and could not tell you" and "this never ran" look identical on a
// check run and mean opposite things about a client's code. The sweep is the only
// place the two can be confused, so it is the only place that needs to be certain.

const MEASURED_LOG = [
  '── gate: build',
  '   build: PASS',
  '── gate: digest — skipped (no ci-expected-digest; not a deployed package)',
  '── gate: tests',
  '   tests: FAIL',
  '── gate: pin — skipped (no check-framework-pin.sh)',
  '',
  'GATES FAILED',
].join('\n');

test('a gate that ran keeps its measured verdict when delivery failed', () => {
  // build passed and tests failed; both check runs are still open because the posting
  // call did not land. The sweep must re-post what was measured, not erase it.
  const plan = sweepPlan(MEASURED_LOG, ['build', 'tests', 'digest']);

  assert.equal(plan.build.kind, 'measured');
  assert.equal(plan.build.conclusion, 'success');
  assert.match(plan.build.note, /Measured, then not delivered/);
  assert.ok(!/never ran/i.test(plan.build.note),
    'a measured gate must never be described as one that never ran');

  assert.equal(plan.tests.kind, 'measured');
  assert.equal(plan.tests.conclusion, 'failure');

  // A skipped gate is also a measurement — the engine looked and found no digest file.
  assert.equal(plan.digest.kind, 'measured');
  assert.equal(plan.digest.conclusion, 'neutral');
  assert.match(plan.digest.title, /no ci-expected-digest/);
});

test('a gate that never ran is still failed loudly, and says why', () => {
  // mutation-smoke is absent from the log entirely: the engine never reached it.
  const plan = sweepPlan(MEASURED_LOG, ['mutation-smoke']);
  assert.equal(plan['mutation-smoke'].kind, 'never-ran');
  assert.equal(plan['mutation-smoke'].conclusion, 'failure');
  assert.equal(plan['mutation-smoke'].title, 'gate never reported');
  assert.match(plan['mutation-smoke'].note, /nothing was measured/);
});

test('the never-ran verdict never says anything about the client\'s code', () => {
  const plan = sweepPlan('', GATES);
  for (const gate of GATES) {
    assert.equal(plan[gate].kind, 'never-ran');
    assert.match(plan[gate].note, /This is not a statement about your code/);
  }
});

test('with no log at all, every unfinished gate is never-ran and none is invented', () => {
  // No log means no evidence anything ran. Guessing a verdict here would be inventing
  // a measurement, which is the one thing worse than admitting we have none.
  const plan = sweepPlan('', ['build', 'tests']);
  assert.equal(plan.build.kind, 'never-ran');
  assert.equal(plan.tests.kind, 'never-ran');
  assert.equal(Object.keys(plan).length, 2, 'the sweep plans only the gates it was given');
});

test('the sweep plans nothing for gates that already completed', () => {
  // Only unfinished gates are passed in; a completed gate must not be touched, because
  // re-posting it could overwrite a delivered verdict with a stale one.
  assert.deepEqual(sweepPlan(MEASURED_LOG, []), {});
});

test('the sweep reconciles verdicts.json against the log and fails on disagreement', () => {
  // finding #53, sweep variant: the log carries a client-printed `   tests: PASS`
  // beside the engine's own FAIL, and the engine's file says fail. The swept verdict
  // must be the failure — not the forged pass, and not a fight the parser adjudicates
  // by picking the line it likes.
  const forged = [
    '── gate: tests',
    '   tests: FAIL',
    '   tests: PASS',
  ].join('\n');
  const file = JSON.stringify({ tests: { status: 'fail', detail: 'fail' } });
  const plan = sweepPlan(forged, ['tests'], file);
  assert.equal(plan.tests.kind, 'measured');
  assert.equal(plan.tests.conclusion, 'failure');

  // A forged `skipped` beside a real FAIL must not neutralise the sweep either.
  const forgedSkip = [
    '── gate: tests — skipped (nothing to see here)',
    '   tests: FAIL',
  ].join('\n');
  assert.equal(sweepPlan(forgedSkip, ['tests'], file).tests.conclusion, 'failure');

  // The file alone still carries a measured verdict for a gate the log lost.
  const onlyFile = sweepPlan('', ['build'], JSON.stringify({ build: { status: 'pass', detail: 'pass' } }));
  assert.equal(onlyFile.build.kind, 'measured');
  assert.equal(onlyFile.build.conclusion, 'success');
});

// --- blast radius of a stolen installation token -------------------------------------
//
// The default here is the dangerous one and it is an EMPTY BODY: GitHub reads that as
// "every permission this App holds, on every repository in the installation". These
// tests exist so nobody can quietly go back to it — a client who installs the App
// org-wide must not be handing our runner a key to forty repositories in order to have
// one commit verified.

test('an installation token is narrowed to one repository and the permissions the job needs', () => {
  const runner = installationTokenRequest('Northlatch-Labs-LLC/weir', RUNNER_TOKEN_PERMISSIONS);
  // NAMES, not owner/name — GitHub answers 422 to the latter, and a 422 here reads like
  // a permissions problem rather than a shape problem.
  assert.deepEqual(runner.repositories, ['weir']);
  assert.deepEqual(runner.permissions, { contents: 'read', checks: 'write', metadata: 'read' });

  const worker = installationTokenRequest('owner/name', WORKER_TOKEN_PERMISSIONS);
  assert.deepEqual(worker.repositories, ['name']);
  // The worker only ever opens check runs. It has no business reading anybody's source.
  assert.equal('contents' in worker.permissions, false);
  assert.deepEqual(worker.permissions, { checks: 'write', metadata: 'read' });
});

test('the permission sets never widen past what the App manifest grants', () => {
  // app/app-manifest.json: checks:write, contents:read, metadata:read, pull_requests:read.
  const granted = new Set(['checks', 'contents', 'metadata', 'pull_requests']);
  for (const set of [RUNNER_TOKEN_PERMISSIONS, WORKER_TOKEN_PERMISSIONS]) {
    for (const name of Object.keys(set)) {
      assert.equal(granted.has(name), true, `${name} is not a permission the App holds`);
    }
  }
  assert.equal('administration' in RUNNER_TOKEN_PERMISSIONS, false);
  assert.equal('workflows' in RUNNER_TOKEN_PERMISSIONS, false);
});

test('a malformed repository yields no repositories field rather than a wrong one', () => {
  // Silently scoping to the wrong repository would be worse than not scoping: the run
  // would fail in a way that invites someone to "fix" it by removing the scope.
  assert.equal('repositories' in installationTokenRequest('nameonly', RUNNER_TOKEN_PERMISSIONS), false);
  assert.equal('repositories' in installationTokenRequest(undefined, RUNNER_TOKEN_PERMISSIONS), false);
});

// --- canonicalJson encoding contract (cross-language test vectors) -------------------
//
// These vectors pin the exact bytes that engine/evidence/evidence_bundle.py produces
// with json.dumps(..., ensure_ascii=True). The Python side MUST keep ensure_ascii=True;
// changing it to False would embed raw UTF-8 bytes instead of \uXXXX escapes, and the
// two implementations would produce different canonical strings for any payload that
// contains non-ASCII characters — breaking signature verification on every such manifest.
//
// If these tests ever fail after a Python-side change, the Python change must be reverted
// or the JS canonicalString must be updated to match the new Python encoding contract
// BEFORE the change ships.

test('canonicalJson: encoding contract matches Python json.dumps with ensure_ascii=True', () => {
  // printable ASCII — no escaping needed
  assert.equal(canonicalJson('hello'), '"hello"');

  // JSON-mandatory escapes
  assert.equal(canonicalJson('"quoted"'), '"\\"quoted\\""');
  assert.equal(canonicalJson('back\\slash'), '"back\\\\slash"');
  assert.equal(canonicalJson('tab\there'), '"tab\\there"');
  assert.equal(canonicalJson('newline\nhere'), '"newline\\nhere"');

  // U+0080–U+FFFF: Python ensure_ascii=True emits \uXXXX; JS code-unit iteration does too
  assert.equal(canonicalJson('—'), '"\\u2014"');      // em dash
  assert.equal(canonicalJson('é'), '"\\u00e9"');      // é (Latin small e with acute)

  // Astral code points: Python ensure_ascii=True emits the surrogate pair \uXXXX\uXXXX.
  // JS iterates UTF-16 code units and emits the same two \uXXXX escapes.
  // If Python were changed to ensure_ascii=False, these would become raw UTF-8 bytes
  // and the digests would diverge.
  assert.equal(canonicalJson('\u{1F3AD}'), '"\\ud83c\\udfad"');   // 🎭 U+1F3AD
  assert.equal(canonicalJson('\u{1F600}'), '"\\ud83d\\ude00"');   // 😀 U+1F600

  // primitives
  assert.equal(canonicalJson(null), 'null');
  assert.equal(canonicalJson(true), 'true');
  assert.equal(canonicalJson(false), 'false');
  assert.equal(canonicalJson(42), '42');

  // object keys sorted; non-ASCII key rejected
  assert.equal(canonicalJson({ z: 1, a: 2 }), '{"a":2,"z":1}');
  assert.throws(() => canonicalJson({ 'é': 1 }), /non-ASCII object key/);

  // nested structure
  assert.equal(
    canonicalJson({ x: ['—', true, null], y: 0 }),
    '{"x":["\\u2014",true,null],"y":0}',
  );

  // float rejected (Python and JS float repr differ)
  assert.throws(() => canonicalJson(1.5), /non-integer/);
});
