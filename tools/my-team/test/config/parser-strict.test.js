/**
 * What a team config may hold: a name my-team does not know, or a value of the wrong type, is refused. Dropped
 * without a word, `denny` for `deny` starts a worker with no rules, and `"detached": "false"` means true.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { homedir, tmpdir } from 'os';
import { join } from 'path';

import { validateConfig } from '../../src/config/parser.js';

const cfg = (top = {}, worker = {}) => ({ team_name: 'demo', workers: [{ name: 'a', agent_type: 'claude', cwd: tmpdir(), ...worker }], ...top });

function withBase(base, fn) {
    const saved = process.env.MY_TEAM_STATE_ROOT_BASE;
    if (base === undefined) delete process.env.MY_TEAM_STATE_ROOT_BASE; else process.env.MY_TEAM_STATE_ROOT_BASE = base;
    try { return fn(); } finally {
        if (saved === undefined) delete process.env.MY_TEAM_STATE_ROOT_BASE; else process.env.MY_TEAM_STATE_ROOT_BASE = saved;
    }
}

test('an unknown name is refused at the top and in a worker, and named', () => {
    assert.throws(() => validateConfig(cfg({ boards: {} })), /'boards'.*team_name/s);
    assert.throws(() => validateConfig(cfg({}, { denny: ['push'] })), /workers\[0\].*'denny'.*deny/s);
});

test('every known name passes', () => {
    const c = validateConfig(cfg(
        { group: 'shop', new_window: false, detached: true, board: { store: 'sqlite' }, knowledge: [], solo: false },
        { role: 'orchestrator', description: 'd', extra_prompt: 'p', env: { A: '1' }, launch_args: ['-x'], deny: ['push'], long_lived: true },
    ));
    assert.equal(c.detached, true);
});

test('a value of the wrong type is refused', () => {
    assert.throws(() => validateConfig(cfg({ detached: 'false' })), /detached must be true or false.*"false"/);
    assert.throws(() => validateConfig(cfg({ new_window: 1 })), /new_window must be true or false/);
    assert.throws(() => validateConfig(cfg({}, { extra_prompt: ['a'] })), /extra_prompt must be a string/);
    assert.throws(() => validateConfig(cfg({}, { extra_prompt_file: 3 })), /extra_prompt_file must be a string/);
    assert.throws(() => validateConfig(cfg({}, { env: ['A=1'] })), /env must be an object/);
});

test('the default state_root is under MY_TEAM_STATE_ROOT_BASE when it is set, as for every other command', () => {
    assert.equal(withBase('/tmp/other-base', () => validateConfig(cfg()).state_root), '/tmp/other-base/demo');
    assert.equal(withBase(undefined, () => validateConfig(cfg()).state_root), join(homedir(), '.my-team', 'sessions', 'demo'));
});

test('a state_root outside the base is refused: no other command would find the team', () => {
    withBase('/tmp/other-base', () => {
        assert.equal(validateConfig(cfg({ state_root: '/tmp/other-base/copy' })).state_root, '/tmp/other-base/copy');
        for (const out of ['/tmp/elsewhere/demo', '/tmp/other-base', '/tmp/other-base/../demo', '/tmp/other-base-2/demo']) {
            assert.throws(() => validateConfig(cfg({ state_root: out })), /state_root.*MY_TEAM_STATE_ROOT_BASE/s, out);
        }
    });
});
