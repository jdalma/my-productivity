/**
 * What the my-team skills (plugins/workflow/skills/my-team*) tell a worker, held to the AGENTS.md and the CLI they
 * go with: a skill that names a command the CLI refuses, or another way to do what the board rules say, fails here.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';

import { generateGuide, generateWorkerOverlay } from '../../src/lib/worker-bootstrap.js';

const skill = (name) => readFileSync(new URL(`../../../../plugins/workflow/skills/${name}/SKILL.md`, import.meta.url), 'utf-8');
const skills = readdirSync(new URL('../../../../plugins/workflow/skills/', import.meta.url)).filter((n) => n.startsWith('my-team'));
const design = readFileSync(new URL('../../docs/fresh-wake-design.md', import.meta.url), 'utf-8');

test('the succession command of the instructions and of the skill passes add-worker: its team, and the cwd it shares with the worker it follows', () => {
    const overlay = generateWorkerOverlay({
        teamName: 'demo', workerName: 'dev', agentType: 'claude', workerRole: 'worker', bootstrapInstructions: '', instructionStateRoot: '/s/demo',
        teamRoster: [{ name: 'dev', agentType: 'claude', role: 'dev', teamRole: 'worker' }], board: { store: 'sqlite' },
    });
    const inOverlay = /\*\*Succession[^\n]*?`(add-worker [^`]*)`/.exec(overlay)[1];
    const inSkill = /## Worker succession[\s\S]*?\n(my-team add-worker [\s\S]*?)\n```/.exec(skill('my-team'))[1];
    for (const command of [inOverlay, inSkill]) {
        assert.match(command, /--cwd "\$PWD"/);
        assert.match(command, /--allow-shared-cwd/);
        assert.match(command, /--team (demo|<team>)/);
    }
});

test('a reviewer wakes in a new conversation like every role-worker: no skill or design keeps its conversation', () => {
    assert.doesNotMatch(skill('my-team-config'), /long_lived|--long-lived/);
    assert.doesNotMatch(design, /reviewer는[^\n]*장수|비목표[\s\S]*- reviewer/);
});

test('a skill sends a question to a peer by message and a decision of the user to the board', () => {
    for (const text of [skill('my-team'), skill('my-team-config')]) {
        assert.doesNotMatch(text, /질문과 결정 요청은/);
        assert.match(text, /동료에게 묻는 질문은[^\n]*`my-team api send-message`[^\n]*사용자가 정할 일은[^\n]*작업판에/);
    }
});

test('handoff and takeover of a board team keep the decisions on the board, and start the team with --continue', () => {
    const handoff = skill('my-team-handoff'), takeover = skill('my-team-takeover');
    assert.match(handoff, /작업판 팀[^\n]*열린 결정[^\n]*`board-ask`/);
    assert.match(takeover, /^description:[^\n]*my-team start --continue/m);
    assert.doesNotMatch(takeover, /워커가 각자 묶음을 뒤지지 않는다/, 'a worker started with --continue has read its file');
    const forBoard = takeover.split('### A6.')[1].split('워커마다 한 통:')[0];
    for (const re of [/작업판 팀/, /`board-assign`/, /board-note/]) assert.match(forBoard, re);
    assert.match(takeover, /\[pm 위임\]/, 'pm decides what is not the user\'s');
});

test('my-team-resume reads the board before the mail', () => {
    const text = skill('my-team-resume');
    const board = text.indexOf('board-inbox'), open = text.indexOf('"open":true'), mail = text.indexOf('mailbox-list');
    assert.ok(board > 0 && open > 0 && board < mail && open < mail, `${board} ${open} ${mail}`);
});

test('every board-status a skill names says which part of the board: the whole board does not fit an output', () => {
    const bare = skills.flatMap((name) => skill(name).split('\n').flatMap((line) => line.split('board-status').slice(1)
        .filter((after) => !/^.{0,40}?("open":true|`?"?task"?`)/.test(after)).map((after) => `${name}: board-status${after.slice(0, 50)}`)));
    assert.deepEqual(bare, []);
});

test('a skill or a pm guide that closes a decision with 철회 says what closes a waiting task\'s question, which takes no 철회', () => {
    const guide = generateGuide('pm', { teamName: 'demo', workerRole: 'orchestrator' });
    for (const texts of [skills.map(skill), [guide]]) {
        const lines = texts.flatMap((text) => text.split('\n')).filter((line) => line.includes('철회'));
        assert.ok(lines.length > 0);
        for (const line of lines) assert.match(line, /`D#…`[^\n]*`철회`[^\n]*(대기 질문|waiting task's question)[^\n]*`기타`/);
    }
});
