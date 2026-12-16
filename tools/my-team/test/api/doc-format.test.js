/**
 * `my-team api doc-format` through the real CLI: the format a report, a ticket and a decision are written in, by kind.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'child_process';
import { fileURLToPath } from 'url';

const MY_TEAM = fileURLToPath(new URL('../../bin/my-team', import.meta.url));

function run(input) {
    const env = { ...process.env };
    for (const k of ['MY_TEAM_WORKER', 'OMC_TEAM_WORKER', 'MY_TEAM_STATE_ROOT', 'TMUX', 'TMUX_PANE']) delete env[k];
    const r = spawnSync(process.execPath, [MY_TEAM, 'api', 'doc-format', '--input', JSON.stringify(input), '--json'], { env, encoding: 'utf-8' });
    return { code: r.status, err: r.stderr, json: JSON.parse(r.stdout) };
}

test('each kind prints its format: sections in order, the 간단히 ones before the 자세히 ones, and no team is needed', () => {
    const first = { report: '한 줄 요약', document: '한 줄 요약', ticket: '한 줄 요약', decision: '질문' };
    for (const [kind, section] of Object.entries(first)) {
        const r = run({ kind });
        assert.equal(r.code, 0, r.err);
        assert.deepEqual(Object.keys(r.json), ['ok', 'kind', 'format']);
        assert.equal(r.json.kind, kind);
        const brief = r.json.format.indexOf('| 간단히 |');
        assert.ok(brief > 0 && brief < r.json.format.indexOf('| 자세히 |'), kind);
        assert.match(r.json.format.slice(brief), new RegExp(`^\\| 간단히 \\| ${section} \\|`), kind);
    }
    assert.notEqual(run({ kind: 'report' }).json.format, run({ kind: 'document' }).json.format);
    for (const kind of ['report', 'document']) assert.match(run({ kind }).json.format, /\| \| 이어받을 사람에게 \|/, kind);
});

test('a format names no person, team or home folder, and cites nothing by id alone', () => {
    for (const kind of ['report', 'document', 'ticket', 'decision']) {
        assert.doesNotMatch(run({ kind }).json.format, /\/Users\/|~\/\.claude|D#\d|\bT\d+\b/, kind);
    }
});

test('a kind that has no format is refused with the kinds that have one', () => {
    for (const input of [{ kind: 'review' }, { kind: '../ticket' }, { kind: 'constructor' }, {}]) {
        const r = run(input);
        assert.equal(r.code, 1);
        assert.deepEqual(r.json, { ok: false, code: 'invalid', message: 'kind is one of report, document, ticket, decision' });
    }
});

test('the decision format is the one copy: writers stop at 자세히, the 아주 자세히 rows are control-tower\'s button\'s, refs are absolute, an empty field is left out', () => {
    const f = run({ kind: 'decision' }).json.format;
    for (const row of ['근거 발췌', '선택지 비교', '되돌리는 법']) assert.match(f, new RegExp(`\\| ${row} \\| \\(버튼\\) \\|`), row);
    assert.ok(f.indexOf('| 아주 자세히 |') > f.indexOf('| 자세히 |'));
    assert.match(f, /`자세히` 단계까지 쓴다[^\n]*`아주 자세히`는 control-tower[^\n]*버튼/);
    assert.match(f, /\| 참고 \| refs \|[^\n]*절대 경로/);
    assert.match(f, /내용이 없는 칸은 뺀다[^\n]*지어내지 않는다/);
});
