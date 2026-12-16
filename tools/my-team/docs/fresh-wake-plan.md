# fresh-wake 구현 계획

> 실행하는 사람에게: task를 순서대로 하나씩 진행한다. 단계는 체크박스(`- [ ]`)로 표시한다. 각 task 끝에 commit하고, 다음 task 전에 리뷰를 받는다.

**목표:** 1시간 넘게 쉰 작업 워커(`role: worker`, `long_lived` 아님)에게 메시지가 오면, 옛 context로 깨우지 않고 같은 pane에서 `/clear` → `/workflow:my-team-resume`으로 새 context로 깨운다.

**구조:** 판단과 실행은 새 모듈 `src/lib/fresh-wake.js` 하나에 둔다. `sendTmuxTrigger`가 pane 소유 검사 뒤에 이 모듈의 `wakeRecipient`를 부른다. 수신자 정보(`role`, `long_lived`)는 manifest에서 읽어 `queueDirectMessage`로 넘긴다. 판단에 쓰는 sessions 파일과 transcript는 Claude Code가 쓰는 파일을 읽기만 한다.

**기술:** Node 22 ESM, `node:test`, tmux. 새 의존성 없음.

**설계 문서:** `tools/my-team/docs/fresh-wake-design.md`

## 전역 제약

- 기준 시간: 1시간 상수 (`IDLE_LIMIT_MS = 60 * 60 * 1000`)
- sessions 파일: `~/.claude/sessions/*.json`의 `tmux`, `status`, `statusUpdatedAt`, `sessionId`, `cwd`
- transcript: `~/.claude/projects/<cwd의 영문자·숫자 아닌 UTF-16 단위를 - 로>/<sessionId>.jsonl`, 없으면 `~/.claude/projects/*/<sessionId>.jsonl`
- `/clear` 완료 확인: 같은 pane의 sessions 파일 `sessionId`가 바뀜. 10초 안에 안 바뀌면 실패
- 판단할 수 없으면 기존 trigger를 보낸다. 메시지 전달은 어떤 경우에도 막지 않는다
- 테스트 명령: `tools/my-team`에서 `npm test` (전체) 또는 `node --test <파일>` (하나)
- 주석은 코드만으로 알 수 없는 이유만 쓴다. 작업 번호, 날짜, 변경 이력을 쓰지 않는다
- commit 메시지는 레포 관례를 따른다: `my-team: <사용자가 겪는 변화를 한 문장으로>`

## 파일 구조

| 파일 | 역할 | 변경 |
|---|---|---|
| `src/config/parser.js` | 워커 config 검증 | `long_lived` 추가 |
| `src/commands/start.js` | 팀 시작, manifest 작성 | manifest 워커 항목과 dry-run 출력에 `long_lived` |
| `src/commands/add-worker.js`, `src/cli.js` | 워커 추가 | `--long-lived` |
| `src/lib/fresh-wake.js` | 세션 조회, transcript 판정, 분기 판단, 실행 | 새 파일 |
| `src/lib/tmux-comm.js` | trigger 입력, 메시지 전달 | `wakeRecipient` 연결, `logWake` |
| `src/commands/api/send-message.js`, `src/board/compose.js` | 메시지 보내는 두 경로 | 수신자 정보 전달, `logWake` 호출 |
| `src/lib/events.js`, `src/commands/monitor.js`, `docs/events-format.md` | 타임라인 | `fresh-wake` 종류 |
| `src/formats/report.md`, `src/formats/document.md` | 보고서 형식 | "이어받을 사람에게" 칸 |
| `src/lib/worker-bootstrap.js`, `docs/worker-bootstrap.md` | 워커 지침 | pane 지시를 `board-note`로 남기는 문장 |
| `plugins/workflow/skills/my-team-config/SKILL.md` | 팀 config 작성 스킬 | 리뷰 워커에 `long_lived: true` |
| `test/config/parser-long-lived.test.js`, `test/lib/fresh-wake.test.js` | 테스트 | 새 파일 |

---

### Task 1: config `long_lived`

**Files:**
- Modify: `src/config/parser.js` (`validateWorker`의 return 직전과 return 객체)
- Modify: `src/commands/start.js:286-289` (dry-run 출력), `src/commands/start.js:419-431` (manifest push)
- Modify: `src/commands/add-worker.js:109-113` (newWorker), `src/commands/add-worker.js:303-312` (manifest push)
- Modify: `src/cli.js` add-worker 명령 옵션 (`--deny` 옵션 바로 위)
- Create: `test/config/parser-long-lived.test.js`
- Modify: `test/commands/add-worker.test.js` (테스트 2개 추가)

**Interfaces:**
- Produces: manifest 워커 항목의 `long_lived: boolean`. Task 3이 읽는다.

- [ ] **Step 1: 실패하는 parser 테스트 작성**

`test/config/parser-long-lived.test.js`:

```js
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
        const c = validateConfig(cfg(cwd, [{ name: 'a' }, { name: 'b', long_lived: true }, { name: 'c', long_lived: false }]));
        assert.deepEqual(c.workers.map((w) => w.long_lived), [false, true, false]);
    });
});

test('long_lived that is not a boolean is refused', () => {
    withCwd((cwd) => {
        assert.throws(() => validateConfig(cfg(cwd, [{ name: 'a', long_lived: 'yes' }])), /long_lived must be true or false/);
    });
});
```

- [ ] **Step 2: 실패 확인**

Run: `node --test test/config/parser-long-lived.test.js`
Expected: FAIL. 첫 테스트는 `[undefined, undefined, undefined]`, 둘째는 throw하지 않아 실패.

- [ ] **Step 3: parser 구현**

`src/config/parser.js`의 `validateWorker`에서 `deny` 블록 다음, `return {` 직전에 넣는다:

```js
    // long_lived (optional): this worker's conversation is kept however long it idles; without it a
    // role-worker idle past the prompt cache's lifetime wakes in a new conversation (docs/fresh-wake-design.md)
    if (w.long_lived !== undefined && typeof w.long_lived !== 'boolean') {
        throw new Error(`${where}.long_lived must be true or false. Got: ${JSON.stringify(w.long_lived)}`);
    }
```

return 객체의 `deny,` 다음 줄에 넣는다:

```js
        long_lived: w.long_lived === true,
```

- [ ] **Step 4: parser 테스트 통과 확인**

Run: `node --test test/config/parser-long-lived.test.js`
Expected: PASS 2개

- [ ] **Step 5: 실패하는 add-worker 테스트 작성**

`test/commands/add-worker.test.js`의 `test('success: appends 5-field entry to manifest on disk'` 테스트 바로 뒤에 넣는다:

```js
test('--long-lived puts long_lived: true on the new worker in the manifest', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        await runAddWorker(validOpts({ longLived: true }), okDeps());
        assert.equal(readManifest(ctx).workers.find((w) => w.name === 'carol').long_lived, true);
    } finally {
        cleanup(ctx);
    }
});

test('without --long-lived the new worker is long_lived: false', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        await runAddWorker(validOpts(), okDeps());
        assert.equal(readManifest(ctx).workers.find((w) => w.name === 'carol').long_lived, false);
    } finally {
        cleanup(ctx);
    }
});
```

- [ ] **Step 6: 실패 확인**

Run: `node --test test/commands/add-worker.test.js`
Expected: 새 테스트 2개 FAIL (`undefined !== true`, `undefined !== false`)

- [ ] **Step 7: add-worker와 CLI 구현**

`src/commands/add-worker.js`의 `if (opts.deny !== undefined)` 줄 다음에:

```js
    if (opts.longLived) newWorker.long_lived = true;
```

같은 파일 manifest push(`fresh.workers.push({`)의 `role: workerRole,` 다음에:

```js
            long_lived: validated.long_lived,
```

`src/cli.js` add-worker 명령의 `.option('--deny <rules>', …)` 바로 위에:

```js
        .option('--long-lived', "keep this worker's conversation however long it idles (a reviewer); without it a role-worker idle for over an hour wakes in a new conversation")
```

- [ ] **Step 8: start.js 구현**

`src/commands/start.js` manifest push(`manifest.workers.push({`)의 `role: w.role ?? null,` 다음에:

```js
            // Persisted so a message to this worker can tell whether to wake it in a new conversation.
            long_lived: w.long_lived === true,
```

같은 파일 dry-run 출력의 `role: w.role, launch_args: w.launch_args,`를 다음으로 바꾼다:

```js
                name: w.name, cwd: w.cwd, agent_type: w.agent_type, role: w.role, long_lived: w.long_lived, launch_args: w.launch_args,
```

(위 줄은 기존 `name: w.name, cwd: w.cwd, agent_type: w.agent_type, role: w.role, launch_args: w.launch_args,` 한 줄 전체를 대체한다.)

- [ ] **Step 9: 전체 테스트 통과 확인**

Run: `npm test`
Expected: 전부 PASS. 새 테스트 4개 포함.

- [ ] **Step 10: Commit**

```bash
git add src/config/parser.js src/commands/start.js src/commands/add-worker.js src/cli.js test/config/parser-long-lived.test.js test/commands/add-worker.test.js
git commit -m "my-team: 워커 config와 add-worker에 long_lived를 두어, 오래 쉬어도 대화를 유지할 워커를 표시한다"
```

---

### Task 2: 세션 조회, transcript 판정, 분기 판단

**Files:**
- Create: `src/lib/fresh-wake.js`
- Create: `test/lib/fresh-wake.test.js`

**Interfaces:**
- Produces (Task 3이 쓴다):
  - `IDLE_LIMIT_MS: number`
  - `readPaneSession(paneId: string, sessionsDir?: string): {sessionId, cwd, status, statusUpdatedAt} | null`
  - `readTranscript(session, projectsDir?: string): string | null`
  - `paneInputSinceLand(jsonl: string): boolean`
  - `decideWake(recipient: {role, long_lived} | null, session | null, now: number): {result: 'trigger'} | {result: 'skipped', reason: string} | {result: 'idle'}`

- [ ] **Step 1: 실패하는 테스트 작성**

`test/lib/fresh-wake.test.js`:

```js
/**
 * Fresh wake: the reads and the decision (docs/fresh-wake-design.md). Fixture directories stand in for
 * ~/.claude/sessions and ~/.claude/projects.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { IDLE_LIMIT_MS, decideWake, paneInputSinceLand, readPaneSession, readTranscript } from '../../src/lib/fresh-wake.js';

function withDir(fn) {
    const dir = mkdtempSync(join(tmpdir(), 'my-team-fresh-wake-'));
    try {
        return fn(dir);
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
}

const sessionFile = (over = {}) => JSON.stringify({
    pid: 1, sessionId: 's-1', cwd: '/w/repo', status: 'idle', statusUpdatedAt: 1_000, updatedAt: 1_000,
    tmux: 'my-team-t:@3.%12', ...over,
});

test('readPaneSession finds the session of the pane and ignores other panes', () => {
    withDir((dir) => {
        writeFileSync(join(dir, '1.json'), sessionFile({ tmux: 'my-team-t:@3.%1' }));
        writeFileSync(join(dir, '2.json'), sessionFile({ sessionId: 's-12' }));
        assert.deepEqual(readPaneSession('%12', dir), { sessionId: 's-12', cwd: '/w/repo', status: 'idle', statusUpdatedAt: 1_000 });
        assert.equal(readPaneSession('%2', dir), null);
    });
});

test('readPaneSession takes the most recently updated file when two name the pane', () => {
    withDir((dir) => {
        writeFileSync(join(dir, '1.json'), sessionFile({ sessionId: 'old', updatedAt: 1 }));
        writeFileSync(join(dir, '2.json'), sessionFile({ sessionId: 'new', updatedAt: 2 }));
        assert.equal(readPaneSession('%12', dir).sessionId, 'new');
    });
});

test('readPaneSession is null for a missing directory, broken JSON or a missing field', () => {
    withDir((dir) => {
        assert.equal(readPaneSession('%12', join(dir, 'none')), null);
        writeFileSync(join(dir, '1.json'), '{broken');
        assert.equal(readPaneSession('%12', dir), null);
        writeFileSync(join(dir, '2.json'), sessionFile({ statusUpdatedAt: undefined }));
        assert.equal(readPaneSession('%12', dir), null);
    });
});

test('readTranscript reads the file under the cwd folder, else under any folder, else null', () => {
    withDir((dir) => {
        const session = { sessionId: 's-1', cwd: '/w/my.repo' };
        assert.equal(readTranscript(session, dir), null);
        mkdirSync(join(dir, 'elsewhere'));
        writeFileSync(join(dir, 'elsewhere', 's-1.jsonl'), 'B');
        assert.equal(readTranscript(session, dir), 'B');
        mkdirSync(join(dir, '-w-my-repo'));
        writeFileSync(join(dir, '-w-my-repo', 's-1.jsonl'), 'A');
        assert.equal(readTranscript(session, dir), 'A');
    });
});

const line = (o) => JSON.stringify(o);
const user = (content, extra = {}) => line({ type: 'user', message: { role: 'user', content }, ...extra });
const land = line({ type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Bash', input: { command: "my-team api board-land --input '{}'" } }] } });
const tool = line({ type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Bash', input: { command: 'ls' } }] } });
const result = user([{ type: 'tool_result', content: 'ok' }]);
const BOOT = user('Team is live. Follow /x/AGENTS.md for the peer protocol');

test('paneInputSinceLand: a person typing after the last board-land counts, typing before it does not', () => {
    assert.equal(paneInputSinceLand([BOOT, user('추천 방법으로 진행'), tool, result, land].join('\n')), false);
    assert.equal(paneInputSinceLand([BOOT, land, user('finding 2건 처리해')].join('\n')), true);
});

test('paneInputSinceLand: with no board-land, any typing in the conversation counts', () => {
    assert.equal(paneInputSinceLand([BOOT, tool, result, user('T120 시작해')].join('\n')), true);
});

test('paneInputSinceLand: the first line, triggers, harness lines, sidechains and meta lines are not typing', () => {
    const notTyped = [
        user('do whatever the bootstrap says'),
        user('new-message:pm'),
        user('Team is live again; your AGENTS.md is unchanged.'),
        user('<command-name>/workflow:my-team-resume</command-name>'),
        user('[Request interrupted by user]'),
        user('Another Claude session sent a message: hi'),
        user([{ type: 'text', text: 'typed inside a sub-agent' }], { isSidechain: true }),
        user('Caveat: meta', { isMeta: true }),
        result,
        'not json',
    ];
    assert.equal(paneInputSinceLand(notTyped.join('\n')), false);
});

test('decideWake: only a role-worker that is not long_lived and idle past the limit is a candidate', () => {
    const now = 10 * IDLE_LIMIT_MS;
    const idle = (ms) => ({ sessionId: 's', cwd: '/w', status: 'idle', statusUpdatedAt: now - ms });
    const worker = { role: 'worker', long_lived: false };
    assert.deepEqual(decideWake(null, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: 'orchestrator', long_lived: false }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: null, long_lived: false }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: 'worker', long_lived: true }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.equal(decideWake(worker, null, now).result, 'skipped');
    assert.deepEqual(decideWake(worker, { ...idle(2 * IDLE_LIMIT_MS), status: 'busy' }, now), { result: 'trigger' });
    assert.deepEqual(decideWake(worker, idle(IDLE_LIMIT_MS - 60_000), now), { result: 'trigger' });
    assert.deepEqual(decideWake(worker, idle(IDLE_LIMIT_MS + 60_000), now), { result: 'idle' });
});
```

- [ ] **Step 2: 실패 확인**

Run: `node --test test/lib/fresh-wake.test.js`
Expected: FAIL, `Cannot find module '../../src/lib/fresh-wake.js'`

- [ ] **Step 3: 구현**

`src/lib/fresh-wake.js`:

```js
/**
 * Fresh wake (docs/fresh-wake-design.md): a role-worker idle for longer than the prompt cache lives is woken in a new
 * conversation (/clear, then /workflow:my-team-resume) instead of rewriting its whole old context into the cache.
 * Its work goes on from the board. What tells how long it idled is the session file Claude Code keeps per process,
 * and what tells whether the user typed to it is its transcript: both are Claude Code's undocumented files, so a
 * read that fails falls back to the plain trigger.
 */

import { existsSync, readdirSync, readFileSync } from 'fs';
import { homedir } from 'os';
import { join } from 'path';

/** The prompt cache's longest lifetime: idle longer and the next call rewrites the whole context into the cache. */
export const IDLE_LIMIT_MS = 60 * 60 * 1000;

const CLAUDE_DIR = join(homedir(), '.claude');

/** The Claude Code session in tmux pane `paneId` ('%12') from ~/.claude/sessions, or null. */
export function readPaneSession(paneId, sessionsDir = join(CLAUDE_DIR, 'sessions')) {
    let names;
    try {
        names = readdirSync(sessionsDir).filter((n) => n.endsWith('.json'));
    } catch {
        return null;
    }
    // a process that died without cleaning up leaves its file: the latest update is the live one
    let found = null;
    for (const name of names) {
        let o;
        try {
            o = JSON.parse(readFileSync(join(sessionsDir, name), 'utf-8'));
        } catch {
            continue;
        }
        if (typeof o?.tmux !== 'string' || !o.tmux.endsWith(`.${paneId}`)) continue;
        if (!found || (o.updatedAt ?? 0) > (found.updatedAt ?? 0)) found = o;
    }
    if (!found) return null;
    const { sessionId, cwd, status, statusUpdatedAt } = found;
    if (typeof sessionId !== 'string' || typeof cwd !== 'string' || typeof status !== 'string' || !Number.isFinite(statusUpdatedAt)) return null;
    return { sessionId, cwd, status, statusUpdatedAt };
}

/** The session's transcript text, or null. The folder name is Claude Code's: every UTF-16 unit not [A-Za-z0-9] becomes '-'. */
export function readTranscript(session, projectsDir = join(CLAUDE_DIR, 'projects')) {
    const file = `${session.sessionId}.jsonl`;
    let path = join(projectsDir, session.cwd.replace(/[^A-Za-z0-9]/g, '-'), file);
    if (!existsSync(path)) {
        let dirs = [];
        try {
            dirs = readdirSync(projectsDir);
        } catch {
            return null;
        }
        path = dirs.map((d) => join(projectsDir, d, file)).find((p) => existsSync(p));
        if (!path) return null;
    }
    try {
        return readFileSync(path, 'utf-8');
    } catch {
        return null;
    }
}

// user lines that a tool, my-team or the harness typed, not the person at the pane
const NOT_TYPED = ['new-message', 'Team is live', '<', '[Request interrupted', 'Another Claude session'];

/**
 * Whether the person at the pane typed to the worker after its last board-land (anywhere in the conversation when it
 * never landed). What a person said there is only in the conversation, so a new one would lose it.
 */
export function paneInputSinceLand(jsonl) {
    let typed = false;
    let first = true;
    for (const raw of jsonl.split('\n')) {
        let o;
        try {
            o = JSON.parse(raw);
        } catch {
            continue;
        }
        if (o.isSidechain) continue;
        if (o.type === 'assistant') {
            const content = Array.isArray(o.message?.content) ? o.message.content : [];
            if (content.some((b) => b?.type === 'tool_use' && JSON.stringify(b.input ?? '').includes('board-land'))) typed = false;
            continue;
        }
        if (o.type !== 'user' || o.isMeta) continue;
        const c = o.message?.content;
        if (Array.isArray(c) && c.some((b) => b?.type === 'tool_result')) continue;
        const text = (typeof c === 'string' ? c : Array.isArray(c) ? c.map((b) => b?.text ?? '').join(' ') : '').trim();
        if (first) {
            first = false;
            continue;
        }
        if (text && !NOT_TYPED.some((p) => text.startsWith(p))) typed = true;
    }
    return typed;
}

/**
 * The first cut, from the recipient and its session alone: 'trigger' (wake it as before), 'skipped' (a candidate
 * whose idle time cannot be told) or 'idle' (a candidate idle past the limit; the transcript decides the rest).
 */
export function decideWake(recipient, session, now) {
    if (recipient?.role !== 'worker' || recipient.long_lived) return { result: 'trigger' };
    if (!session) return { result: 'skipped', reason: 'no Claude Code session file names the pane' };
    if (session.status !== 'idle' || now - session.statusUpdatedAt < IDLE_LIMIT_MS) return { result: 'trigger' };
    return { result: 'idle' };
}
```

- [ ] **Step 4: 통과 확인**

Run: `node --test test/lib/fresh-wake.test.js`
Expected: PASS 8개

- [ ] **Step 5: Commit**

```bash
git add src/lib/fresh-wake.js test/lib/fresh-wake.test.js
git commit -m "my-team: 작업 워커가 1시간 넘게 쉬었는지와 마지막 land 뒤 사용자가 pane에 입력했는지를 Claude Code 파일에서 읽는다"
```

---

### Task 3: fresh-wake 실행, trigger 연결, 타임라인

**Files:**
- Modify: `src/lib/fresh-wake.js` (`wakeRecipient` 추가)
- Modify: `src/lib/tmux-comm.js` (`sendTmuxTrigger`, `queueDirectMessage`, `logWake` 추가)
- Modify: `src/commands/api/send-message.js:196-243`, `:282-287`
- Modify: `src/board/compose.js:79-90`
- Modify: `src/lib/events.js:30-35`, `src/commands/monitor.js:42`
- Modify: `docs/events-format.md` (keys 표의 `type` 행, Types 표)
- Modify: `test/lib/fresh-wake.test.js` (테스트 추가), `test/lib/events.test.js` (테스트 1개 추가)

**Interfaces:**
- Consumes: Task 2의 `readPaneSession`, `readTranscript`, `paneInputSinceLand`, `decideWake`. Task 1의 manifest `long_lived`.
- Produces:
  - `wakeRecipient(trigger: string, recipient, deps: {send, paneId, readSession?, readTranscript?, now?, sleep?, clearWaitMs?}): Promise<{sent: boolean, wake?: {result: 'fresh'|'failed'|'skipped', reason?: string}}>`
  - `queueDirectMessage(…, fields = {}, recipient = null)`: 반환 `trigger`에 `wake`가 실릴 수 있다
  - `logWake(stateRoot, {team, from, to, pane, wake}): Promise<boolean>`
  - events 종류 `fresh-wake`: required `to`, `pane`, `result`; optional `reason`

- [ ] **Step 1: 실패하는 wakeRecipient 테스트 작성**

`test/lib/fresh-wake.test.js` 맨 아래에 추가하고, 파일 위 import에 `wakeRecipient`를 더한다:

```js
// ── wakeRecipient: what is typed into the pane, with the pane, files and clock faked ──

function fake({ sessions, transcript = [BOOT, land].join('\n'), sendOk = true }) {
    const typed = [];
    let i = 0;
    return {
        typed,
        deps: {
            paneId: '%12',
            send: async (text) => { typed.push(text); return sendOk; },
            // each read returns the next session in the list, then keeps the last
            readSession: () => sessions[Math.min(i++, sessions.length - 1)],
            readTranscript: () => transcript,
            now: () => 10 * IDLE_LIMIT_MS,
            sleep: async () => {},
            clearWaitMs: 1_000,
        },
    };
}

const WORKER = { role: 'worker', long_lived: false };
const idleSince = (ms, id = 's-old') => ({ sessionId: id, cwd: '/w', status: 'idle', statusUpdatedAt: 10 * IDLE_LIMIT_MS - ms });

test('wakeRecipient: idle past the limit with no typing since the land → /clear, then the resume skill once the session id changes', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS), idleSince(2 * IDLE_LIMIT_MS), idleSince(2 * IDLE_LIMIT_MS), idleSince(0, 's-new')] });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['/clear', '/workflow:my-team-resume']);
    assert.deepEqual(r, { sent: true, wake: { result: 'fresh' } });
});

test('wakeRecipient: a recipient that is not a candidate gets the plain trigger and no wake', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)] });
    assert.deepEqual(await wakeRecipient('new-message:pm', { role: 'worker', long_lived: true }, f.deps), { sent: true });
    assert.deepEqual(f.typed, ['new-message:pm']);
});

test('wakeRecipient: idle under the limit gets the plain trigger', async () => {
    const f = fake({ sessions: [idleSince(60_000)] });
    assert.deepEqual(await wakeRecipient('new-message:pm', WORKER, f.deps), { sent: true });
    assert.deepEqual(f.typed, ['new-message:pm']);
});

test('wakeRecipient: no session file → plain trigger, skipped', async () => {
    const f = fake({ sessions: [null] });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['new-message:pm']);
    assert.equal(r.wake.result, 'skipped');
});

test('wakeRecipient: the user typed since the last land, or the transcript cannot be read → plain trigger, skipped', async () => {
    const typedAfter = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)], transcript: [BOOT, land, user('push해줘')].join('\n') });
    const r1 = await wakeRecipient('new-message:pm', WORKER, typedAfter.deps);
    assert.deepEqual(typedAfter.typed, ['new-message:pm']);
    assert.equal(r1.wake.result, 'skipped');
    const unreadable = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)], transcript: null });
    const r2 = await wakeRecipient('new-message:pm', WORKER, unreadable.deps);
    assert.deepEqual(unreadable.typed, ['new-message:pm']);
    assert.equal(r2.wake.result, 'skipped');
});

test('wakeRecipient: the worker turned busy before /clear → plain trigger, no /clear', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS), { ...idleSince(2 * IDLE_LIMIT_MS), status: 'busy' }] });
    assert.deepEqual(await wakeRecipient('new-message:pm', WORKER, f.deps), { sent: true });
    assert.deepEqual(f.typed, ['new-message:pm']);
});

test('wakeRecipient: the session id never changes after /clear → plain trigger, failed', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)] });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['/clear', 'new-message:pm']);
    assert.equal(r.wake.result, 'failed');
});
```

- [ ] **Step 2: 실패 확인**

Run: `node --test test/lib/fresh-wake.test.js`
Expected: FAIL, `wakeRecipient` is not exported

- [ ] **Step 3: wakeRecipient 구현**

`src/lib/fresh-wake.js` 맨 아래에 추가한다:

```js
const RESUME = '/workflow:my-team-resume';

/**
 * Wake `recipient` ({role, long_lived} from the manifest, or null) for a message: type `trigger` as before, or, for a
 * role-worker idle past IDLE_LIMIT_MS that nobody typed to since its last board-land, start a new conversation in its
 * pane and have it resume from its protocol, mailbox and board. `send(text)` types a line into the pane and resolves
 * to whether it did. Returns {sent} and, when the recipient was a candidate, `wake` {result, reason}.
 */
export async function wakeRecipient(trigger, recipient, deps) {
    const {
        send, paneId, readSession = readPaneSession, readTranscript: read = readTranscript,
        now = Date.now, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), clearWaitMs = 10_000,
    } = deps;
    const plain = async (wake) => ({ sent: await send(trigger), ...(wake ? { wake } : {}) });

    const session = readSession(paneId);
    const first = decideWake(recipient, session, now());
    if (first.result === 'trigger') return plain();
    if (first.result === 'skipped') return plain(first);

    const transcript = read(session);
    if (transcript === null) return plain({ result: 'skipped', reason: 'its transcript could not be read' });
    if (paneInputSinceLand(transcript)) return plain({ result: 'skipped', reason: 'the user typed in its pane after its last board-land' });

    // it may have started a turn since the first read: /clear would cut that turn off
    const again = readSession(paneId);
    if (again?.sessionId !== session.sessionId || again.status !== 'idle') return plain();

    if (!await send('/clear')) return plain({ result: 'failed', reason: '/clear was not typed' });
    for (let waited = 0; waited < clearWaitMs; waited += 250) {
        await sleep(250);
        const after = readSession(paneId);
        if (after && after.sessionId !== session.sessionId) return { sent: await send(RESUME), wake: { result: 'fresh' } };
    }
    return plain({ result: 'failed', reason: `its session id did not change within ${clearWaitMs / 1000}s of /clear` });
}
```

- [ ] **Step 4: wakeRecipient 테스트 통과 확인**

Run: `node --test test/lib/fresh-wake.test.js`
Expected: PASS 15개

- [ ] **Step 5: 실패하는 events 테스트 작성**

`test/lib/events.test.js` 끝에 추가한다 (`eventLine`은 이미 import돼 있다):

```js
test('a fresh-wake line needs to, pane and result, and may carry a reason', () => {
    const l = eventLine({ type: 'fresh-wake', team: 'tt', worker: 'pm', to: 'dev', pane: '%3', result: 'skipped', reason: 'no Claude Code session file names the pane' });
    assert.equal(l.result, 'skipped');
    assert.throws(() => eventLine({ type: 'fresh-wake', team: 'tt', worker: 'pm', to: 'dev', pane: '%3' }), /needs result/);
});
```

- [ ] **Step 6: 실패 확인**

Run: `node --test test/lib/events.test.js`
Expected: FAIL, `events: unknown type 'fresh-wake'`

- [ ] **Step 7: events, monitor, 문서 구현**

`src/lib/events.js`의 `EVENT_TYPES`에서 `'trigger-refused'` 항목 다음에:

```js
    // a message to a role-worker that may have idled past the prompt cache: woken in a new conversation (fresh), or
    // given the plain trigger because that could not be done (failed) or told (skipped); worker = the sender
    'fresh-wake': { required: ['to', 'pane', 'result'], optional: ['reason'], legacy: [] },
```

같은 파일 `eventLine`의 `if (line.type === 'trigger-refused') line.reason = cut(line.reason);` 다음에:

```js
    if (line.type === 'fresh-wake' && line.reason !== undefined) line.reason = cut(line.reason);
```

`src/commands/monitor.js`의 `trigger-refused` 줄 다음에:

```js
    if (entry.type === 'fresh-wake') {
        const what = { fresh: '새 대화로 깨움', failed: '새 대화로 깨우지 못해 알림만 입력', skipped: '알림만 입력' }[entry.result] ?? entry.result;
        return `[${ts}] ${entry.worker} → ${entry.to}: ${what} (pane ${entry.pane}${entry.reason ? `, ${entry.reason}` : ''})\n\n`;
    }
```

`docs/events-format.md`:
- "Keys on every line written now" 표의 `type` 행 값을 `` `message`, `tmux-denied`, `tool-denied`, `board`, `trigger-refused` or `fresh-wake` ``로 바꾼다.
- "Types" 표 마지막 행 다음에 추가한다:

```markdown
| `fresh-wake` | `api send-message` or a board notice, when the recipient is a role-worker that is not `long_lived` and may have idled past the prompt cache (docs/fresh-wake-design.md) | `to`, `pane`, `result` (`fresh`: woken in a new conversation; `failed` or `skipped`: given the plain trigger) | `reason` |
```

- [ ] **Step 8: events 테스트 통과 확인**

Run: `node --test test/lib/events.test.js`
Expected: PASS

- [ ] **Step 9: tmux-comm 연결**

`src/lib/tmux-comm.js` 위쪽 import에 추가한다:

```js
import { wakeRecipient } from './fresh-wake.js';
```

`sendTmuxTrigger`를 다음으로 바꾼다 (doc comment의 마지막 문장 뒤에 `recipient` 설명 한 문장을 더하고 본문의 try 블록을 교체):

```js
/**
 * Send a short tmux trigger to a worker pane, only while the pane is still `owner`'s
 * ({session, worker}, see paneOwnedBy). Message MUST be < 200 chars. Never throws. Returns {sent}; when the
 * ownership check refused it, also `refused` (the reason). An unanswered prompt or a busy pane is
 * `sent: false` without `refused`: the recipient's next poll picks the message up. `recipient` ({role, long_lived}
 * from the manifest) lets a role-worker idle past the prompt cache wake in a new conversation instead (fresh-wake.js);
 * then the result also carries `wake`.
 */
export async function sendTmuxTrigger(paneId, triggerType, payload, owner, recipient = null) {
    const message = payload ? `${triggerType}:${payload}` : triggerType;
    if (message.length > 200) {
        console.warn(`[tmux-comm] sendTmuxTrigger: message rejected (${message.length} chars exceeds 200 char limit)`);
        return { sent: false };
    }
    const check = await paneOwnedBy(paneId, owner);
    if (!check.ok) return { sent: false, refused: check.reason };
    try {
        return await wakeRecipient(message, recipient, { paneId, send: (text) => sendToWorker('', paneId, text) });
    } catch {
        return { sent: false };
    }
}
```

`queueDirectMessage`의 시그니처 끝 `fields = {}`를 `fields = {},\n    recipient = null`로 바꾸고, doc comment의 마지막 문단 끝에 다음 문장을 더한다: `` `recipient` ({role, long_lived} of the recipient's manifest entry) goes to sendTmuxTrigger. ``

같은 함수 4단계 줄을 바꾼다:

```js
    const trigger = await sendTmuxTrigger(toPaneId, 'new-message', fromWorker, { session, worker: toWorker }, recipient);
```

`logRefusedTrigger` 함수 바로 뒤에 추가한다:

```js
/**
 * Puts what a message to a fresh-wake candidate did on the recipient team's timeline: monitor and the user see when a
 * worker started a new conversation, and why one was given the plain trigger. Never throws, like logRefusedTrigger.
 */
export async function logWake(stateRoot, { team, from, to, pane, wake }) {
    if (!wake) return false;
    try {
        return await appendEvent(stateRoot, {
            type: 'fresh-wake', team, worker: from, to, pane: pane ?? null, result: wake.result,
            ...(wake.reason ? { reason: wake.reason } : {}),
        });
    } catch {
        return false;
    }
}
```

- [ ] **Step 10: send-message 연결**

`src/commands/api/send-message.js`:

import 줄을 바꾼다:

```js
import { AWAITS_ANSWER, MESSAGE_KINDS, logRefusedTrigger, logWake, queueDirectMessage } from '../../lib/tmux-comm.js';
```

`let crossTeam = null;` 다음 줄에:

```js
    let recipientEntry;
```

cross-team 분기의 `recipientPaneId = await resolvePane(…)` 다음 줄에 `recipientEntry = targetWorker;`, same-team 분기의 `recipientPaneId = recipient.pane_id;` 다음 줄에 `recipientEntry = recipient;`를 넣는다.

`queueDirectMessage(` 호출의 마지막 인자 `fields`를 다음으로 바꾼다:

```js
        fields,
        { role: recipientEntry.role ?? null, long_lived: recipientEntry.long_lived === true }
```

`if (message.trigger?.refused) { … }` 블록 바로 뒤에:

```js
    await logWake(crossTeam?.toStateRoot ?? manifest.state_root, {
        team: team_name, from: safeFrom, to: safeTo, pane: recipientPaneId, wake: message.trigger?.wake,
    });
```

- [ ] **Step 11: board 알림 연결**

`src/board/compose.js`:

import 줄을 바꾼다:

```js
import { logRefusedTrigger, logWake, queueDirectMessage } from '../lib/tmux-comm.js';
```

`notify`의 루프 본문을 다음으로 바꾼다:

```js
            for (const name of to) {
                const entry = manifest.workers.find((w) => w.name === name);
                const pane = entry?.pane_id;
                try {
                    const sent = await queueDirectMessage(manifest.team_name, actor, name, 'board', `${ref} ${action}`, pane, dirname(root),
                        null, null, manifest.session_name, {}, entry ? { role: entry.role ?? null, long_lived: entry.long_lived === true } : null);
                    if (sent.trigger?.refused) {
                        warnings.push(`notice to ${name} not typed into its pane (${sent.trigger.refused}); it waits in the mailbox`);
                        await logRefusedTrigger(root, { team: manifest.team_name, from: actor, to: name, pane, reason: sent.trigger.refused });
                    }
                    await logWake(root, { team: manifest.team_name, from: actor, to: name, pane, wake: sent.trigger?.wake });
                } catch (err) {
                    warnings.push(`notice to ${name}: ${err.message}`);
                }
            }
```

- [ ] **Step 12: 전체 테스트 통과 확인**

Run: `npm test`
Expected: 전부 PASS. 기존 메시지 테스트는 수신자 pane이 실제 tmux pane이 아니라 소유 검사에서 refused되므로 `wakeRecipient`까지 가지 않는다. 실패하면 그 테스트가 `trigger` 결과의 키 목록을 정확히 비교하는지 확인한다 (`wake`는 후보일 때만 붙는다).

- [ ] **Step 13: Commit**

```bash
git add src/lib/fresh-wake.js src/lib/tmux-comm.js src/commands/api/send-message.js src/board/compose.js src/lib/events.js src/commands/monitor.js docs/events-format.md test/lib/fresh-wake.test.js test/lib/events.test.js
git commit -m "my-team: 1시간 넘게 쉰 작업 워커에게 메시지가 오면 같은 pane에서 새 대화로 깨우고, 타임라인에 남긴다"
```

---

### Task 4: 워커 규칙, 보고서 형식, config 스킬

**Files:**
- Modify: `src/lib/worker-bootstrap.js:236` (`boardGuidance`의 board-progress 줄 다음)
- Modify: `test/lib/worker-bootstrap-board.test.js` (단언 1개), `test/lib/worker-bootstrap-size.test.js` (상한과 주석)
- Modify: `docs/worker-bootstrap.md:77` 부근
- Modify: `src/formats/report.md`, `src/formats/document.md`, `test/api/doc-format.test.js` (단언 1개)
- Modify: `plugins/workflow/skills/my-team-config/SKILL.md:111` 부근 (레포 루트 기준 경로)

**Interfaces:**
- Consumes: 없음 (문구와 형식만)

- [ ] **Step 1: 실패하는 테스트 작성**

`test/lib/worker-bootstrap-board.test.js`에서 `assert.match(dev, /board-progress[^\n]*item[^\n]*note[^\n]*done/);` 줄 다음에:

```js
    assert.match(dev, /types in this pane about a task goes on the board[^\n]*board-note[^\n]*new conversation that knows only the board/);
```

`test/api/doc-format.test.js` 첫 테스트의 `assert.notEqual(...)` 줄 다음에:

```js
    for (const kind of ['report', 'document']) assert.match(run({ kind }).json.format, /\| \| 이어받을 사람에게 \|/, kind);
```

- [ ] **Step 2: 실패 확인**

Run: `node --test test/lib/worker-bootstrap-board.test.js test/api/doc-format.test.js`
Expected: 새 단언 두 곳 FAIL

- [ ] **Step 3: 워커 규칙 문장 추가**

`src/lib/worker-bootstrap.js` `boardGuidance`의 `` `- Leave progress on the board each time …` `` 줄 다음에:

```js
        `- An instruction or decision the user types in this pane about a task goes on the board before you act on it: ${api('board-note', { id: '<task>', body: '<what the user asked, in their words>' })}. After you idle for an hour, a message may wake you in a new conversation that knows only the board.`,
```

`docs/worker-bootstrap.md` 77행 문단(`` `board-land`로 기록하고, 진행은 `board-progress`로 남긴다. ``로 시작하는 문단)의 첫 문장 뒤에 다음 문장을 넣는다:

```markdown
사용자가 pane에서 task에 대해 준 지시와 결정은 행동하기 전에 `board-note`로 남긴다. 1시간 넘게 쉰 뒤 메시지를 받으면 board만 아는 새 대화로 깨어날 수 있기 때문이다.
```

- [ ] **Step 4: 보고서 형식 칸 추가**

`src/formats/report.md` 표에서 `| | 주의할 점 | … |` 행 바로 다음에:

```markdown
| | 이어받을 사람에게 | 이 task를 새 대화에서 이어받는 사람이 알아야 하는데 커밋에 드러나지 않는 것을 쓴다: 시도했다가 버린 방법과 그 이유, 코드에 없는 제약, 사용자가 pane에서 준 지시, 다음에 할 일 |
```

`src/formats/document.md` 표에서 `| | 트레이드오프 | … |` 행(`간단히` 단계의 마지막 칸) 바로 다음에 같은 행을 넣는다.

- [ ] **Step 5: 크기 상한 확인과 조정**

Run: `node --test test/lib/worker-bootstrap-size.test.js`
Expected: board가 있는 다섯 조합(peer+board, worker+board, orchestrator+board, solo dev, solo reviewer)이 `<name>: <size> bytes > <bound>`로 실패할 수 있다.

실패한 조합마다 `COMBOS`의 상한을 `<size>` + 150으로 바꾼다. `COMBOS` 위 주석 블록 끝에 실제 크기를 넣어 한 문단을 더한다:

```js
// A user's instruction typed in a worker's pane goes on the board with board-note: one line every board overlay
// carries (peer+board <size>, worker+board and solo reviewer <size>, orchestrator+board <size>, solo dev <size>):
// the five bounds rose to keep about 150 to spare.
```

(`<size>`는 위 실행이 출력한 바이트 수로 채운다. 실패하지 않은 조합은 상한을 그대로 두고 주석에서 뺀다.)

- [ ] **Step 6: config 스킬 수정**

`plugins/workflow/skills/my-team-config/SKILL.md`의 111행("리뷰 역할 워커(사용자가 처음부터 넣은 워커 포함)는 config에 `"deny": ["push", "repo-write"]`를 넣는다.") 문단 바로 다음 줄에 추가한다:

```markdown
- 리뷰 역할 워커는 config에 `"long_lived": true`도 넣는다. 이 값이 없는 `role: worker`는 1시간 넘게 쉰 뒤 메시지를 받으면 새 대화로 깨어나 이전 판정의 맥락을 잃는다(`tools/my-team/docs/fresh-wake-design.md`). 실행 중인 팀에 리뷰 워커를 더할 때는 `add-worker --long-lived`를 쓴다.
```

- [ ] **Step 7: 전체 테스트 통과 확인**

Run: `npm test`
Expected: 전부 PASS

- [ ] **Step 8: Commit**

```bash
git add src/lib/worker-bootstrap.js docs/worker-bootstrap.md src/formats/report.md src/formats/document.md test/lib/worker-bootstrap-board.test.js test/lib/worker-bootstrap-size.test.js test/api/doc-format.test.js ../../plugins/workflow/skills/my-team-config/SKILL.md
git commit -m "my-team: 작업 워커가 pane에서 받은 지시를 board-note로 남기고, 보고서에 이어받을 사람에게 남길 칸을 둔다"
```

---

### Task 5: 실제 팀으로 확인

자동 테스트가 덮지 못하는 두 가지를 실제 Claude Code 워커로 확인한다. API 호출이 들어가므로 짧게 끝낸다.

1. tmux에 입력한 `/workflow:my-team-resume`이 스킬을 실행하는가 (자동완성 메뉴에서 Enter가 다른 항목을 고르지 않는가)
2. 실제 sessions 파일과 transcript로 판단이 맞게 내려지는가

- [ ] **Step 1: 시험 팀 띄우기**

임시 디렉토리에 config를 만든다. `pm`(orchestrator)과 `dev`(worker) 둘, board 사용. 이 레포의 다른 팀과 겹치지 않는 `team_name`과 `state_root`를 쓰고, 현재 tmux 세션을 쪼개지 않도록 `--detached`로 띄운다:

```bash
my-team start --config <임시 config 경로> --detached
```

- [ ] **Step 2: 1시간 기준을 짧게 바꿔 확인**

1시간을 기다리지 않도록 이 단계에서만 `src/lib/fresh-wake.js`의 `IDLE_LIMIT_MS`를 `60 * 1000`(1분)으로 바꾼다. 이 변경은 commit하지 않는다.

`dev` pane이 idle인 채로 1분 넘게 기다린 뒤, `pm`으로 메시지를 보낸다:

```bash
MY_TEAM_WORKER=<team>/pm my-team api send-message --input '{"to_worker":"dev","kind":"notice","body":"fresh-wake 확인"}' --json
```

Expected:
- `dev` pane에 `/clear`가 입력되고, 이어서 `/workflow:my-team-resume`이 실행된다.
- `dev`가 AGENTS.md를 읽고 `mailbox-list`로 "fresh-wake 확인" 메시지를 처리한다.
- `my-team monitor <team>`에 `pm → dev: 새 대화로 깨움 (pane %N)` 줄이 보인다.

- [ ] **Step 3: pane 입력 보호 확인**

`dev` pane에 사람이 직접 한 줄을 입력해 응답을 받는다(예: "현재 디렉토리만 알려줘"). 1분 넘게 기다린 뒤 Step 2의 메시지를 다시 보낸다.

Expected: `/clear` 없이 `new-message:pm`만 입력된다. monitor에 `알림만 입력 (pane %N, the user typed in its pane after its last board-land)`이 보인다.

- [ ] **Step 4: 정리**

`IDLE_LIMIT_MS`를 `60 * 60 * 1000`으로 되돌리고 `git diff src/lib/fresh-wake.js`가 비어 있는지 확인한다. 시험 팀을 내리고 state_root를 지운다:

```bash
my-team shutdown <team>
rm -rf <임시 state_root>
```

- [ ] **Step 5: 결과 기록**

Step 2와 3의 결과(monitor 줄, pane 화면 요약)를 PR 설명에 적는다. Step 2에서 `/workflow:my-team-resume`이 실행되지 않았으면 Task 3의 `RESUME` 값을 고쳐야 하므로 구현을 멈추고 결과를 보고한다.
