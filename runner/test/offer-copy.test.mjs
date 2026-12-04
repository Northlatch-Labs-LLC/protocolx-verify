// Copyright (c) 2026 Northlatch Labs LLC
// Ensures README.md aligns the BUSL-1.1 Additional Use Grant, corporate entity identity,
// and inquiry-based commercial offer copy without public prices or personal handles.

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const README = readFileSync(join(ROOT, 'README.md'), 'utf8');

function managedSection() {
  const start = README.indexOf('## Managed Hosted Service & Reports');
  assert.notEqual(start, -1, 'the managed service section heading is gone');
  const next = README.indexOf('\n## ', start + 4);
  return README.slice(start, next === -1 ? undefined : next);
}

test('the offer lists self-hosted CI grant first plus inquiry-quoted managed tiers', () => {
  const block = managedSection();
  assert.match(block, /The Action, in your own CI.*Additional Use Grant/,
    'self-hosted Action row must reference the BUSL-1.1 Additional Use Grant');
  assert.match(block, /First Report.*quoted upon inquiry/,
    'First Report row must state quoted upon inquiry');
  assert.match(block, /The Hosted App.*quoted upon inquiry/,
    'The Hosted App row must state quoted upon inquiry');
});

test('the offer does not publish public dollar pricing or personal handles', () => {
  const block = managedSection();
  assert.doesNotMatch(block, /\$[0-9,]+/,
    'commercial pricing must be quoted upon inquiry rather than published');
  assert.doesNotMatch(README, /kaela@|0xda7|@projectx\.sui|weir\.social|protocolx\.io/i,
    'README.md must not expose personal handles or retired off-brand domains');
});

test('the free lede is explicit about public and private repos without trial phrasing', () => {
  const block = managedSection();
  for (const weasel of ['trial', 'pilot', 'beta', 'public repos only', 'public repositories only']) {
    assert.ok(!block.toLowerCase().includes(weasel),
      `the managed section must not qualify the grant with "${weasel}"`);
  }
  const lede = README.match(/\*\*Running it yourself is free[^*]*\*\*/);
  assert.ok(lede, 'the free lede is gone');
  assert.match(lede[0], /public and private/i,
    'the free lede must state that public and private repositories are covered alike');
});

test('the license section still states the grant the offer section points at', () => {
  const start = README.indexOf('## License');
  assert.notEqual(start, -1, 'the License heading is missing');
  const end = README.indexOf('## Managed Hosted Service & Reports');
  const license = README.slice(start, end === -1 ? undefined : end);
  assert.match(license, /Additional Use Grant/,
    'the License section no longer names the Additional Use Grant');
  assert.match(license, /at no charge/,
    'the License section no longer says the grant is at no charge');
  assert.match(license, /hello@projectxprotocol\.dev/,
    'the License section must use corporate licensing email hello@projectxprotocol.dev');
});
