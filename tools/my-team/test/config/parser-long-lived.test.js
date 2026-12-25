/**
 * Config `long_lived`: a worker whose conversation is kept however long it idles (docs/fresh-wake-design.md).
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { validateConfig } from '../../src/config/parser.js';

function withCwd(fn) {
    const cwd = mkdtempSync(join(tmpdir(), 'my-team-long-lived-'));
    try {
        return fn(cwd);
    } finally {
        rmSync(cwd, { recursive: true, force: true });
    }
}

const cfg = (cwd, workers) => ({ team_name: 'll', workers: workers.map((w) => ({ agent_type: 'claude', cwd, ...w })) });

test('long_lived is false unless the worker says true', () => {
    withCwd((cwd) => {
        const c = validateConfig(cfg(cwd, [{ name: 'wa' }, { name: 'wb', long_lived: true }, { name: 'wc', long_lived: false }]));
        assert.deepEqual(c.workers.map((w) => w.long_lived), [false, true, false]);
    });
});

test('long_lived that is not a boolean is refused', () => {
    withCwd((cwd) => {
        assert.throws(() => validateConfig(cfg(cwd, [{ name: 'wa', long_lived: 'yes' }])), /long_lived must be true or false/);
    });
});
