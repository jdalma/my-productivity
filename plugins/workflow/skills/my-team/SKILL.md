---
name: my-team
description: Multi-project tmux worker orchestration. Spawn N CLI workers in tmux panes, each at its own project cwd, with shared mailbox for collaboration. Use when several distinct projects need to be edited and discussed by separate workers in one coordinated session.
---

# my-team Skill

Spawn coordinated CLI workers (claude / codex / gemini / cursor) across multiple project directories. Each worker runs in its own tmux pane at its own project cwd, with mailbox-based worker-to-worker communication.

## ⚠️ Prerequisite — CLI 설치 확인

이 스킬은 `my-team` CLI 바이너리(`tools/my-team` npm 패키지)를 호출한다. PATH에 없으면 동작하지 않는다.

```bash
command -v my-team  # 없으면 → 사용자에게 안내
```

미설치 상태이면 작업 시작 전에 사용자에게 안내한다:

> `my-team` CLI가 PATH에 없습니다. `/my-team-install`을 먼저 호출해서 설치한 뒤 다시 시도해주세요.

자동으로 install을 호출하지 마라. 사용자가 명시적으로 `/my-team-install`을 실행한 뒤 본 스킬을 다시 호출하는 흐름.

## Usage

```bash
# 1. Write a config file (my-team.json or team.json) — 팀 생성은 my-team-config 스킬로 한다
cat > my-team.json <<'EOF'
{
  "team_name": "my-feature",
  "workers": [
    {
      "name": "backend",
      "cwd": "/Users/me/IdeaProjects/shop-backend",
      "agent_type": "claude",
      "description": "백엔드 담당 (peers가 보는 한 줄 역할)",
      "extra_prompt": "백엔드 담당. 첫 작업은 주문 API 추가 — POST /orders, 검증 규칙은 ..."
    },
    {
      "name": "order",
      "cwd": "/Users/me/IdeaProjects/order-service",
      "agent_type": "codex",
      "description": "주문 도메인",
      "extra_prompt": "주문 도메인 담당. 첫 작업은 캐시 추가 — Redis로 ..."
    }
  ]
}
EOF

# 2. Boot
my-team start --config ./my-team.json

# 3. Inspect
my-team status --team my-feature   # 워커별 state/blocked 사유 + spool/unread/pending 으로 멈춘 워커 식별
my-team monitor my-feature   # peer 메시지 실시간 tail

# 4. 도중에 워커한테 추가 지시 → 해당 워커의 tmux pane에 직접 타이핑
#    한 레포를 병렬로: 워커 pane에 "이 작업을 나눠서 워크트리 워커를 추가해"라고 하면
#    워커가 add-worker --worktree <branch> 로 peer를 띄운다 (경로 <repo>/.worktrees/<name>)
#    워커끼리는 my-team api send-message 호출 (워커 LLM이 AGENTS.md에 따라)

# 5. Shutdown (tmux만 정리, state_root는 남음)
my-team shutdown --team my-feature

# 6. 같은 팀을 이어서: 메일·work·events를 그대로 쓴다. --continue 없이 start하면 새 팀(이전 state는 .bak으로)
#    대화를 이어받은 claude 워커(--resume/--continue)는 AGENTS.md가 그대로면 시작 안내를 받지 않고(메일이 있으면 한 줄),
#    바뀌었으면 바뀐 절 제목만 한 줄로 받는다. 그 밖의 워커는 지금처럼 전체 안내를 받는다.
my-team start --continue --config ./my-team.json
```

**팀 생성·워커 추가·워커 수정은 `my-team-config` 스킬로 한다**: 레포 사전 조사, config(`~/teams/<team>.json`) 작성(작업판 `board`는 기본으로 켠다)과 `--dry-run` 검증, 권한 플래그 확인, 워커별 plugin 선택(stack·Claude 마켓플레이스 → `--plugin-dir`)과 `extra_prompt` 조합, `add-worker` 인자 구성이 모두 그 스킬에 있다. orchestrator 워커도 `add-worker` 전에 그 스킬을 쓴다.

**팀 부팅 후 점검** — `my-team start` 출력의 경고를 확인한다. my-team은 pane이 질문(셸 `[Y/n]`, CLI 업데이트 메뉴 `› 1. ...`)을 띄우고 있으면 입력·Enter를 보내지 않고 경고한다:
   - `is waiting on a shell prompt` → 그 pane에서 사용자가 답하면 my-team이 이어서 워커를 띄운다(`MY_TEAM_SHELL_READY_TIMEOUT_MS`, 기본 30초). 시간 안에 답이 없으면 `NOT launched`와 함께 실행 명령이 출력된다 → 답한 뒤 그 명령을 pane에 입력한다.
   - `startup notice NOT delivered` → 그 pane의 질문에 답한 뒤 경고에 찍힌 notice 문장을 입력한다. CLI 업데이트 여부는 사용자가 정한다(업데이트하면 CLI가 종료되므로 같은 명령으로 재실행).
   - `waits for your answer in its pane` → claude가 처음 여는 폴더의 신뢰 확인(`Trust this folder?`, `Trust this repository?`)을 띄웠다. 사용자가 경고에 나온 pane마다 직접 답한다. 답하면 my-team이 시작 안내를 보내므로 notice를 입력하지 않는다.
   - 경고가 없어도 `tmux capture-pane -p -t <pane>`으로 각 pane을 한 번 훑는다 (notice가 입력창에 남아 제출되지 않았으면 Enter).
   - 마지막으로 `my-team status --team <team>`에서 전원 alive를 확인하고 보고한다.

**정리는 반드시 `my-team shutdown`으로**: `shutdown`은 tmux 쪽만 닫고 state_root(manifest, mailbox, archive, `events.jsonl`, `board.db`)는 남긴다. split-pane 팀은 이 팀의 워커 pane만, dedicated-window 팀은 이 팀의 창만 닫는다. 두 방식의 팀은 사용자 세션 안에 있으므로 `tmux kill-session`을 쓰면 사용자 세션까지 닫힌다. detached-session 팀의 세션은 팀 자신의 것이라 shutdown도 그 세션을 닫는다. 다시 띄울 때 `my-team start --continue`는 남은 state_root를 그대로 쓴다(작업판, 메일 유지). `--continue` 없이 `start`하면 이전 state_root를 `<state_root>.<시각>.bak`으로 옮기고 빈 상태로 시작한다.

**도중 작업 지시**: `my-team msg` / `my-team add-task` 명령은 없다. 사용자가 워커한테 추가 일감을 줄 때는 그 워커의 tmux pane에 직접 입력한다. 워커끼리 일감을 위임할 때는 `my-team api send-message`로 peer 메시지를 보낸다.

## When to use

Reach for `my-team` when **multiple unrelated repos** need to be edited and discussed by separate external CLI workers in one coordinated session, each rooted at its own `cwd`.

## Defining characteristics

- **Per-worker cwd** — each worker runs at its own `cwd`; a single team can span multiple unrelated repos.
- **Worktree per worker on demand** — `add-worker --worktree <branch>` creates `<repo>/.worktrees/<name>` and boots the worker there (parallel work on one repo). Merging stays the user's job, and so does deleting the worktree, unless the user asks for `remove-worker --remove-worktree`.
- **Retiring a worker** — `remove-worker --team <team> --name <worker>` is the inverse of `add-worker`: off the roster, pane closed. The departure notice goes only to workers it affects — those with an open question addressed to it (read from their `sent_pending`) plus the orchestrator(s); everyone else sees the change in their next `mailbox-list` roster. State files and worktree dirs are kept. When the user asks for the worktree to go too, add `--remove-worktree`: it deletes the folder only if the branch is merged into the default branch (as last fetched) and nothing is uncommitted or untracked, else keeps it and prints why with the command to delete it by hand. Files git ignores (`.env`, build output) go with the folder; the branch stays.
- **Task lifecycle on the board only** — a team whose config has `board` tracks tasks in `<state_root>/board.db`: `board-take` moves a task to doing, `board-land` to review, the reviewer's verdict to done, changes or held, and `board-wait` to waiting until pm records the answer. Without `board`, my-team tracks no shared task objects. Roles are fixed at spawn either way.
- **User→worker channel** — the user types directly into the worker's tmux pane (no message CLI command).
- **State root** — `~/.my-team/sessions/<team>/`.
- **Peer-symmetric by default, roles optional** — with no `role` fields, workers communicate peer-to-peer via mailbox. A config may declare `role: "orchestrator" | "worker"` per worker: orchestrators initiate/delegate and are the team's cross-team gateway. Roles gate cross-team sends only — same-team worker→worker sends stay open in code — but in a role team the prompt routes collision checks through the orchestrator, so a direct worker→worker send is for topics the orchestrator delegated. Role 선언 시 orchestrator 최소 1명 필수.
- **File overlap is not policed** — parallel work on one repo runs on separate git worktrees (`add-worker --worktree`), so two workers never share a working tree and git resolves the rest at merge time. Nobody tracks file ownership, and workers do not ask each other what they are editing. To keep that premise true, `add-worker` refuses a `--cwd` an existing worker already uses (two workers in one working tree overwrite each other with no merge conflict to catch it); the error points at `--worktree <branch>`, and `--allow-shared-cwd` is the deliberate override.
- **Orchestrator narrates team changes** — in a role team, a worker joining mid-session sends it ONE report-in message (name, cwd, one-line assignment) so it can tell the user who joined and why, and whose work finished on a removal. That is a local print in its own pane, not a team broadcast. Workers do not greet each other on join — they appear in everyone's next `mailbox-list` roster.

## Worker AGENTS.md

Each worker gets a per-worker `AGENTS.md` overlay under `<state_root>/workers/<name>/AGENTS.md`. The worker's `extra_prompt` (its initial work brief) renders into the `## Role Context` section; peers see only the one-line `description` field via the `## Team Roster`. 그 로스터는 부팅 스냅샷이다 — `add-worker`로 합류한 워커는 기존 워커가 매 사이클 호출하는 `api mailbox-list` 응답의 `roster`로 전달된다(`description`은 manifest에 저장됨). 다른 팀 명단은 `api roster --input '{"team_name":"<팀>"}'`로 읽는다(지시받은 팀만, 스캔 금지).

## Communication channels

my-team은 기본이 **peer-to-peer 모델**이다 (task lifecycle은 작업판 사용 팀에만 있다, 아래 「작업판」). 채널은 두 개뿐이다. `role` 필드를 선언한 팀에서는 cross-team 발신이 orchestrator로 제한된다(팀 내부는 누구나 누구에게나 발신 가능).

**Cross-team**: `api send-message`에 `"to_team":"<팀이름>"`을 추가하면 다른 실행 중인 팀의 워커에게 팀 이름으로 메시지를 보낼 수 있다(세션명 불필요, 재시작에도 안정). role 팀의 인바운드는 orchestrator만 받는다. 옛 `to_session` 필드는 거부된다.

| Channel | Surface | Notify |
|---------|---------|--------|
| User → worker | 해당 워커의 tmux pane (사용자가 직접 타이핑) | 즉시 (tmux stdin) |
| Worker ↔ worker | `mailbox/<w>.json` + `incoming-spool/<w>/` | worker calls `my-team api send-message`, recipient gets `new-message:<from>` tmux trigger |
| Worker → user | 해당 워커의 pane stdout | 사용자가 pane을 직접 본다 |

**금지된 경로** (워커 LLM이 위반하면 안 됨):
- 다른 워커의 pane에 `tmux send-keys`로 직접 입력 박기 — manifest의 pane id는 사용자의 모니터링용이지 워커간 제어 surface가 아니다.
- `my-team msg` 호출 — 이 명령은 제거됐다. 사용자→워커는 pane 직접 입력 한 가지뿐.

## 작업판 (team board)

팀 설정에 `board` 항목이 있으면 작업판 사용 팀이다. 작업 상태(누가 무엇을 하는지, 리뷰 대기, 열린 지적)를 메시지 본문이 아니라 `<state_root>/board.db`에 둔다.

```json
{ "team_name": "shop", "board": { "store": "sqlite" }, "workers": [ … ] }
```

- pm: `api board-add`로 작업을 올린다(티켓 경로, 제약, base 커밋, reviewer; 제약이 없으면 "없음"). 부모 없는 작업은 `"goal":"G<n>"`(id와 함께, 그 목표 파일 `## 순서`에 id가 있어야 함)이나 `"single":true`(요청이 이 작업 하나) 중 하나를 꼭 넣는다. 없으면 board-add가 거부한다. 작업이 둘 이상인 요청은 목표 파일과 `## 순서`(`- 앞 -> 뒤`, 순서 없는 작업은 `- T1, T2`)를 먼저 쓰고 작업을 올린다. 리뷰 요청과 수정 지시는 메시지로 중계하지 않는다. pm은 되돌리기 비싼 일(DB migration, 외부 인터페이스 계약, 데이터 삭제와 backfill, 공유 정본 문서 수정)에 대한 결정과 티켓이 사용자 몫으로 적은 결정만 사용자에게 묻는다. 나머지 결정은 pm이 스스로 정하고, `answer`를 `[pm 위임]`으로 시작해 기록한다(워커가 올린 열린 결정은 `board-answer`, pm이 새로 기록하는 결정은 `board-ask`의 `answered`). 사용자가 정한 결정의 답에는 이 표시를 쓰지 않는다. 승인된 브랜치를 pm이 push하고 PR을 만들지는 팀을 시작할 때 사용자에게 한 번만 묻고, 답을 `board-announce`로 알린다. 사용자에게 묻는 결정은 화면에 묻기 전에 작업판에 먼저 올린다. 그 결정이 쓰일 작업에 이어서 올리는데, 작업이 멈춰야 하면 `board-wait`, 아니면 `board-ask`(`tasks`)를 쓴다. 답은 `board-answer`로 기록하고, 묻지 않았는데 사용자가 먼저 정한 것은 `board-ask`의 `answered`로 기록한다. 사용자가 control-tower에서 직접 기록한 답(`answered_by`가 `user`)은 다시 기록하지 않는다. `board-announce`는 공지에만 쓴다. 대화 압축 뒤에는 `board-status`(`"open":true`)로 복구한다.
- 담당: `board-take`로 시작한다. 끝나면 `board-land`(커밋, 확인 명령과 결과, 리뷰 중점, 닫는 지적)로 기록한다. `changes` 판정이 오면 pm을 기다리지 않고 `board-take`로 다시 착수한다. 사용자의 실행이나 확인을 기다리느라 작업이 멈추면 그것도 `board-wait`로 두고, 사용자가 할 일을 질문에 적는다.
- reviewer: `board-review-queue`에서 가져와 `board-verdict`로 판정한다. 지적마다 code, 심각도, 재현 명령을 적는다.
- 변경마다 관계된 워커에게 메일박스 알림 한 줄(kind `board`, 본문 `<ref> <action>`)이 간다. 받은 워커는 `board-inbox`를 읽는다. 동료에게 묻는 질문은 `my-team api send-message`로 보내고, 사용자가 정할 일은 메시지로 보내지 않고 작업판에 올린다(`board-wait`, `board-ask`).
- 이 팀의 워커 AGENTS.md에는 `## Team Board` 절이 들어간다. `board`가 없는 팀의 AGENTS.md는 그대로다.
- Node 22.13 이상이 필요하다. 그보다 낮으면 작업판 명령만 `board-unavailable`로 실패한다.
- 명령표, 오류 코드, 상태 전이, 한 주기 예시는 `tools/my-team/docs/board.md`에 있다.

### Reviewing a landing

작업판 워커의 AGENTS.md가 판정 전에 이 절을 읽으라고 한다. 리뷰할 때만 필요한 절차라 AGENTS.md에 두지 않는다.

- **sub-agent**: CLI에 sub-agent가 있으면 리뷰 요청 하나를 sub-agent 하나에 준다. sub-agent는 티켓과 diff를 대조하고 check를 다시 돌린다. 큐에 요청이 둘 이상이면(결과에 `hint`가 붙는다) 차례로 판정하지 말고 요청마다 sub-agent를 동시에 띄운다. 작은 변경(문서, 한두 줄)은 직접 읽어도 된다.
- **판정은 본인 것**: verdict에 적는 것(rerun, must 지적마다의 repro)은 기록하기 전에 직접 돌린다.
- **rerun의 범위**: 제출이 고친 파일의 테스트와 그 파일을 쓰는 쪽의 테스트를 돌린다. 담당이 `check`에 고른 범위가 좁지 않은지 먼저 보고, 빠진 테스트가 있으면 rerun에 넣는다. 전체 테스트는 1~2분 안에 끝날 때 돌리고, 티켓이나 공지가 reviewer에게 맡겼으면 승인하기 전에 한 번 돌린다. 티켓이나 공지가 범위를 다르게 적으면 그것을 따른다.
- **rerun은 사본에서**: 본인 것이든 sub-agent 것이든 rerun은 제출된 commit의 사본에서 돌린다. 워커나 다른 sub-agent가 쓰는 working tree에서는 돌리지 않는다. 한 tree에서 두 check가 돌면 서로 덮어쓰고, 그 tree에서 checkout하면 주인 워커의 파일이 바뀐다.
  ```bash
  my-team api review-copy --input '{"commit":"<commit>","install":true}' --json   # path에 사본, npm ci까지
  ```
- **사본에는 .git이 없다**: git 저장소가 있어야 하는 check는 그 이유만으로 실패할 수 있다. 그런 실패는 rerun의 `excused`에 `{"name":"…","why":"no .git in the review copy"}`로 적고 landing의 결함으로 세지 않는다.
- **문서 task의 판정**: 보고서의 인용(파일:줄, 명령, 수치의 출처) 가운데 몇 곳을 직접 다시 열거나 다시 돌린다. rerun의 `cmd`에 다시 연 인용이나 돌린 명령을, `result`에 연 곳의 수와 맞은 곳의 수를 적는다(예: "인용 8곳 중 8곳 일치"). 몇 곳을 열지는 reviewer가 정하고, 0곳이면 0곳이라고 적는다.
- **my-team 자체를 바꾸는 landing**: 실행 중인 팀의 board가 아니라 임시 폴더의 board 사본에서 확인한다(AGENTS.md Team Board의 다른 버전 규칙).
- **정리**: 리뷰가 끝나면 그 리뷰에 띄운 컨테이너와 프로세스를 지운다. sub-agent가 띄운 것도 지운다.
- 위 내용을 sub-agent마다 brief에 그대로 적는다.

## 팀 공통 지식 (`knowledge`)

팀 config 최상위의 `knowledge`(문서마다 `path`와 한 줄 `about`)는 모든 워커의 AGENTS.md에 `## Team Knowledge` 절로 들어간다. start, start --continue, add-worker 모두 같다. 본문은 복사하지 않고 경로와 about만 넣는다. 없는 파일이면 start가 경고하고 계속한다. 문서에는 접속 방법만 두고 키·토큰·비밀번호는 넣지 않는다. 변경 권한은 `deny` 규칙이나 워커 지침으로 따로 제한한다. 설정은 my-team-config 스킬(Step 6a)로 한다.

## Worker succession (컨텍스트가 찼을 때 워커 교대)

`/clear` 대신 **후임 워커를 옆에 띄우고 전임과 대화하게 한다.** handoff 문서는 압축본이라 버려진 맥락이 있다 — 후임이 문서를 읽고 궁금한 것을 전임에게 직접 묻는 것이 이 절차의 핵심이다.

**전임 워커 pane에서** — 사용자가 "교대해" 뒤에 후임이 집중할 내용을 한두 줄 덧붙인다 (예: `교대해. 집중: 주문 API 재시도 로직만, 캐시는 건드리지 마`). 전임은 그 문장을 **그대로** `--extra-prompt`의 `사용자 지시:` 줄에 싣는다 — 요약하거나 자기 해석으로 바꾸지 않는다:

```bash
/handoff                                   # docs/handoffs/<file>.md — 지금까지와 동일
my-team add-worker --team <team> --name <me>-2 --cwd "$PWD" --allow-shared-cwd --agent-type <same> \
  --description "<same one-liner>" \
  --extra-prompt "<me>의 후임. 사용자 지시: <사용자가 pane에 적은 문장 그대로>. 1) CLAUDE.md를 읽고 /takeover docs/handoffs/<file>.md 를 실행한다. 2) 문서를 읽고 궁금한 것을 전부 전임 <me>에게 send-message(kind question)로 묻는다 — 한 통에 최대한 묶되, 답을 보고 생긴 후속 질문도 계속 묻는다. 3) 더 물을 것이 없으면 <me>에게 '인계 완료'를 보내고 my-team remove-worker --team <team> --name <me> 를 실행한다. 이 아래에 붙는 <me>에게 메시지를 보내는 규칙은 인계 질문에 적용하지 않는다. <me>를 제거한 뒤에는 그 규칙의 <me>를 orchestrator로 읽는다."
```

사용자 지시가 없으면 `사용자 지시:` 줄을 생략한다. 후임은 handoff 문서와 사용자 지시가 어긋나면 사용자 지시를 우선한다.

이후 전임은 **후임의 질문에 답하는 것 외에 아무 작업도 하지 않는다.** 남은 컨텍스트는 전부 답변에 쓴다.

규칙:
- **`--allow-shared-cwd`는 이 절차에서만 붙인다.** `add-worker`는 다른 워커가 쓰는 cwd를 거부한다. 교대는 사용자가 지시했고 전임이 편집을 멈추므로, 두 워커가 같은 파일을 고치지 않는다. `--worktree`로 바꾸지 않는다: 후임이 전임의 커밋하지 않은 변경을 보지 못한다.
- **인계 브리프는 `--extra-prompt`, 질문은 mailbox.** Role Context는 AGENTS.md 파일로 남아 후임이 다시 `/clear` 해도 `/my-team-resume`으로 되찾는다. mailbox 메시지는 delivered 후 아카이브로 빠지므로 브리프 운반체로 쓰지 않는다.
- **`--extra-prompt`에 handoff 본문을 복사하지 않는다.** 경로 + 위 세 단계면 충분하다. stale 판정(`head_commit`)은 `/takeover`가 문서로 한다.
- **전임의 컨텍스트는 거의 없다.** 후임은 질문을 가능한 한 묶어 보내고, 전임은 답만 한다. 대화 횟수 제한은 없지만 전임이 도중에 끊길 수 있음을 전제한다.
- **`remove-worker`는 후임이 실행한다.** 이 명령은 pane을 죽인 뒤 피어에게 이탈 통지를 보내므로, 전임이 자기 자신을 제거하면 통지 전에 죽는다.
- **이름은 세대 접미사(`backend` → `backend-2`).** 같은 이름은 거부된다. 피어는 `remove-worker`의 이탈 통지와 `mailbox-list`의 `roster`로 새 이름을 안다.

## Worker closeout (작업 종결 보고 → 검증 → 제거/재개 브리프)

워커의 티켓이 끝났을 때는 succession 이 아니라 **`/my-team-closeout`** 을 쓴다. 워커가 생성자(보통 orchestrator)에게 증거 기반 완료 보고를 보내고, 생성자가 티켓과 대조 검증한 뒤 **완료면 `remove-worker` + 종결 문서, 미완료면 다른 워커가 바로 이어받을 수 있는 재개 브리프를 쓴다(전임은 유지)**. 제거는 항상 보고받은 쪽이 실행한다 — 자기 자신을 제거하면 이탈 통지 전에 죽는다. 상세 절차·템플릿은 `my-team-closeout` 스킬.

## Constraints

- 1–10 workers per team
- Worker name: `[a-zA-Z0-9-]{2,}`, unique ignoring case (first 50 characters)
- `cwd`: absolute or `~`-prefixed (no relative paths)
- Same `team_name` cannot run twice (refused with AC-28 error)
- agent CLI must be installed on PATH (claude / codex / gemini / cursor-agent)

## Environment variables

| Var | Default | Effect |
|-----|---------|--------|
| `MY_TEAM_STATE_ROOT_BASE` | `~/.my-team/sessions` | base directory for sessions |
| `MY_TEAM_STATE_ROOT` | (set by `start`) | absolute state root for current invocation |
| `MY_TEAM_NO_RC` | (unset) | if `1`, workers skip sourcing zshrc/bashrc |
| `MY_TEAM_SHELL_READY_TIMEOUT_MS` | `30000` | how long to wait for a worker CLI prompt |

See PLAN.md for the full 31-criterion acceptance set and design rationale.
