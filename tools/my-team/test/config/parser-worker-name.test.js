/** Worker names a config takes: the same rule every other command keeps (send-message, add-worker, the mailbox file). */

import test from 'node:test';
import assert from 'node:assert/strict';
import { tmpdir } from 'os';

import { validateConfig } from '../../src/config/parser.js';

const team = (...names) => () => validateConfig({
    team_name: 'name-test', workers: names.map((name) => ({ name, agent_type: 'claude', cwd: tmpdir() })),
});

test('a one-letter name is refused: send-message could not address it', () => {
    assert.throws(team('a'), /name must match/);
    assert.doesNotThrow(team('ab'));
});

test('names that share a mailbox file are refused: same but for case, or for what follows 50 characters', () => {
    assert.throws(team('Al', 'al'), /Duplicate worker name.*al/);
    const long = 'a'.repeat(50);
    assert.throws(team(`${long}x`, `${long}y`), /Duplicate worker name/);
    assert.doesNotThrow(team('al', 'all'));
});
