# 오래 쉰 작업 워커의 fresh-wake 설계

## 문제

작업 워커는 오래 살아 있어 context가 크다. 1시간 넘게 쉬다가 메시지 trigger를 받고 깨어나면, prompt cache가 만료된 상태라 그 context 전체를 cache에 다시 쓴다. cache TTL은 최대 1시간이라 TTL 설정으로는 해결할 수 없다.

### 근거 (2026-12-09 ~ 12-16, `~/.claude/projects` transcript, subagent 제외)

| 항목 | 값 |
|---|---|
| cache 생성 합계 | 93.5M (전부 1h TTL) |
| 1시간 넘게 쉰 뒤의 cold 재생성 | 57.2M |
| 그중 `new-message` trigger로 깨어난 것 | 104건, 38.4M |
| 그중 작업 워커가 받은 것 | 약 28M (73%) |
| 깨어날 때 context 크기 | 중앙값 294k token |
| 작업 워커의 호출당 평균 context (cache read 기준) | 318k token |

작업 워커를 깨운 메시지는 다음과 같다. 새 task 배정(`board:add`) 10.0M, shutdown 전 상태 수집(`team-handoff`) 5.6M, 사용자 결정 전달(`board:answer`) 4.5M, PM 직접 메시지(`notice`) 4.4M, 기타 board 알림. `changes` verdict는 3% 이하다. 그래서 장치는 특정 알림이 아니라 모든 메시지 trigger에 둔다.

reviewer가 받은 리뷰 요청(`board:land`)은 9.1M(24%)이다. reviewer는 판정 일관성을 위해 장수를 유지하므로 이 설계의 대상이 아니다.

### board만으로 이어받을 수 있는가 (2026-11 ~ 12 실측)

팀을 재기동하면 워커는 새 conversation에서 `board-status`, handoff 파일(있을 때), `mailbox-list`만 보고 이어간다 (`src/lib/startup-notice.js` `recoverNotice`). fresh-wake와 같은 조건이다.

| 항목 | 값 |
|---|---|
| 새 conversation으로 시작한 작업 워커 세션 | 129개, 그중 실제 작업까지 간 것 62개 |
| 작업 시작까지 API 호출 / 그 시점 context | 중앙값 11회 / 95k |
| landing approve 비율: 같은 context로 계속 | 78% (666건) |
| landing approve 비율: 새 conversation에서 새 task | 82% (305건) |
| landing approve 비율: 새 conversation에서 진행 중이던 task를 이어받음 | 65% (17건, 대부분 handoff 없이 board만) |

마지막 행의 차이는 기준 비율(changes 21.6%)에서 17건 중 6건 이상이 나올 확률이 14%라 우연과 구분되지 않는다. 그 `changes` 6건의 지적 31개 가운데, 맥락 손실 때문으로 볼 지적은 확인되지 않았다. 애매한 것은 1건이다.

board에 남지 않는 맥락은 사용자가 작업 워커 pane에 직접 입력한 지시와 결정이다. 최근 7일 작업 워커 세션 73개 중 21개(29%)에서 136건이 있었다. 이 경로는 규칙(pane 지시를 board에 기록)과 제외 조건(마지막 land 이후 pane 입력이 있으면 fresh-wake하지 않음)으로 다룬다. 제외 조건 때문에 대상 wake 중 약 19%가 절감에서 빠진다.

## 목표

- 1시간 넘게 쉰 작업 워커에게 메시지가 오면, 옛 context로 깨우지 않고 같은 pane에서 새 context로 깨운다.
- 작업 맥락은 워커 대화가 아니라 board 기록(ticket, landing 보고서, finding, note, 리뷰 보고서)에 남고, 새 context는 거기서 이어간다.

## 비목표

- reviewer, orchestrator(PM)의 context 관리
- board 상태 전이, PM 규칙, mailbox 형식 변경
- 쉬는 워커를 미리 종료하거나 cache를 keep-alive하는 장치. 쉬는 pane은 token을 쓰지 않으므로, 깨어나는 순간만 다룬다.

## 결정

| 항목 | 결정 | 이유 |
|---|---|---|
| 대상 | `role: worker`이고 `long_lived`가 아닌 워커 | reviewer는 장수 유지. orchestrator와 role 없는 팀(peer 모드)은 제외 |
| 장수 워커 표시 | config 워커별 `long_lived: true` (기본 false) | 판단 기준을 role이나 board 상태에 묶지 않는다 |
| 장치 위치 | `queueDirectMessage`의 trigger 단계 | board와 직접 메시지를 함께 덮는다 |
| 쉰 시간 판단 | `~/.claude/sessions/<pid>.json`의 `status`, `statusUpdatedAt` | harness가 기록해 정확하다. 워커 `status.json`은 모델이 갱신을 빼먹는다 |
| pane의 세션 찾기 | `tmux` 칸이 그 pane인 세션. 없으면 `tmux` 칸이 없는 세션 가운데 부모 프로세스가 `#{pane_pid}`인 것. 한 번 찾은 뒤에는 그 pid의 파일만 다시 읽는다 | Claude Code가 `tmux` 칸을 쓰지 않는 세션이 있다. 2026-12-24에 떠 있던 interactive 세션 20개 중 6개에 칸이 없었고, 칸이 있는 14개는 두 방법의 답이 같았다 |
| background로 옮긴 대화 | 세션 파일에 `parkedJobId`가 있으면 fresh-wake하지 않는다 | pane의 `status`는 옮긴 때의 `idle`에 멈추고, 대화는 다른 프로세스에서 이어진다 |
| 판단 불가 시 | 기존 trigger + events 기록 | 장치가 오작동해도 메시지는 처리된다 |
| 새 context 만드는 법 | 같은 pane에 `/clear` → 재개 줄. 재개 줄은 팀 재기동이 새 conversation의 워커에게 주는 줄(`src/lib/startup-notice.js`의 `recoverNotice`)이다: AGENTS.md를 따르고, board가 있으면 `board-status`, 그다음 `mailbox-list` | 워커 이름, worktree, board 담당자, mailbox가 그대로이고 PM 개입이 없다. `/my-team-resume` 스킬은 board를 읽지 않아 쓰지 않는다 |
| 동시에 깨우기 | pane별 잠금(`~/.my-team/locks/fresh-wake/<pane id>`를 `mkdir`). 잠금을 못 잡은 보낸 쪽은 아무것도 입력하지 않는다. 5분 넘은 잠금은 넘겨받는다. 이미 잡혀 있는 것 말고 다른 이유로 잠금을 못 만들면 잠금 없이 진행한다. 보낸 쪽마다 TMPDIR이 다를 수 있어 임시 디렉토리에 두지 않는다 | 두 보낸 쪽이 모두 `/clear`를 치는 것을 막는다. 잠금을 잡은 쪽의 재개 줄이 `mailbox-list`를 돌려 나중 메시지도 처리한다 |
| `/clear` 완료 확인 | sessions 파일의 `sessionId`가 바뀌었는지 | 2026-12-16 Claude Code 2.1.348에서 `/clear` 뒤 `sessionId`가 바뀌는 것을 확인했다. 화면 파싱보다 확실하다 |
| pane 입력 보호 | 마지막 `board-land` 이후 사람이 pane에 입력한 메시지가 transcript에 있으면 fresh-wake하지 않는다. land 기록이 없으면 conversation 전체를 본다 | board에 없는 맥락을 지우지 않는다 |
| pane 입력 기록 규칙 | 작업 워커는 pane에서 받은 task 관련 지시와 결정을 `board-note`(id: task)로 남긴 뒤 행동한다 | 제외 조건이 놓치는 경우와, 다음 land 뒤의 이어받기를 board로 모은다 |
| 기준 시간 | 1시간 상수 | cache 최대 TTL이 고정값이다 |

## 흐름

```
queueDirectMessage
  1~3. sent_pending, sender archive, spool 기록 (기존 그대로)
  4. trigger
     pane 소유 검사 실패 → 기존처럼 trigger 없음 (refused)
     수신자가 role: worker가 아니거나 long_lived → 기존 trigger
     세션 조회(pane id) 실패 또는 형식 불일치 → 기존 trigger + fresh-wake(skipped)
     대화를 background로 옮김(`parkedJobId`) → 기존 trigger + fresh-wake(skipped)
     busy, 또는 idle 1시간 미만 → 기존 trigger
     transcript에 마지막 board-land 이후 pane 입력 있음 (또는 transcript 못 읽음) → 기존 trigger + fresh-wake(skipped)
     그 외 → fresh-wake
        pane 잠금을 못 잡음 → 아무것도 입력하지 않음 + fresh-wake(skipped)
        입력 직전 세션 재조회: busy가 됐거나 background로 옮겼으면 기존 trigger
        /clear 입력 → sessionId가 바뀔 때까지 최대 10초 대기 → 재개 줄 입력 (어느 경우든)
          바뀜, 재개 줄 입력됨 → fresh-wake(fresh)
          안 바뀜, /clear 입력 실패, 재개 줄 입력 실패 → fresh-wake(failed)
```

새로 깬 워커는 재개 줄대로 AGENTS.md를 다시 읽고, board에서 자기 task를 찾고, `mailbox-list`로 밀린 메시지를 처리한다. 진행 중인 task는 board의 task, landing 보고서, finding, note를 읽어 이어간다.

### pane 입력 판정

transcript는 sessions 파일의 `cwd`와 `sessionId`로 찾는다: `~/.claude/projects/<cwd에서 영문자와 숫자가 아닌 UTF-16 단위를 모두 - 로 바꾼 이름>/<sessionId>.jsonl`. 없으면 `~/.claude/projects` 아래 모든 디렉토리에서 `<sessionId>.jsonl`을 찾는다. control-tower의 `transcriptDirName`, `findTranscript`와 같은 규칙이다.

사람의 pane 입력은 `type: user`이고 `isSidechain`, `isMeta`가 아니며, 내용이 tool_result가 아닌 줄이다. 그중 다음으로 시작하는 것은 사람의 입력으로 보지 않는다.

- `new-message` (my-team trigger)
- `Team is live` (my-team startup notice)
- `Worker '<이름>' finished its assignment and has LEFT team` (`remove-worker` 안내문)
- `<` (harness가 넣는 태그: 명령, 작업 알림 등)
- `[Request interrupted`
- `Another Claude session`
- conversation의 첫 user 줄 (bootstrap)

`isCompactSummary`인 줄(대화 압축 요약)도 사람의 입력이 아니다. 요약 앞의 대화는 같은 파일에 남아 있어 따로 센다.

land는 assistant의 `Bash` tool_use 중 명령에 `api board-land`가 들어 있는 줄로 판정한다. `board-land`라는 말만 나오는 grep, 문서 읽기는 land가 아니다. 거절된 land 호출도 land로 센다.

## 구성 요소

| 구성 요소 | 변경 | 위치 |
|---|---|---|
| config | 워커별 `long_lived` (boolean, 기본 false). boolean이 아니면 parser 오류. manifest의 워커 항목에 싣는다. `add-worker`는 `--long-lived`로 받는다 | `src/config/parser.js`, `src/commands/start.js`, `src/commands/add-worker.js`, `src/cli.js` |
| 세션 조회, transcript 판정, 분기 판단 | `readPaneSession`, `paneInputSinceLand`, `decideWake` | 새 모듈 `src/lib/fresh-wake.js` |
| fresh-wake 실행 | pane 잠금, `/clear` 입력, `sessionId` 변경 대기, 재개 줄 입력. 입력은 기존 `sendToWorker`. 수신자 정보와 재개 줄은 `wakeTarget(manifest 항목, board)`이 만든다 | 같은 모듈의 `wakeRecipient`, `wakeTarget`, `lockPane` |
| trigger 연결 | `queueDirectMessage`가 수신자 정보(`role`, `long_lived`)를 받아 `wakeRecipient`를 부른다. 결과는 반환값의 `trigger.wake`에 싣는다 | `src/lib/tmux-comm.js`, `src/commands/api/send-message.js`, `src/board/compose.js` |
| events | `fresh-wake` 한 종류. `to`, `pane`, `result`(`fresh`/`failed`/`skipped`), `reason`(선택) | `src/lib/events.js`, `docs/events-format.md` |
| 보고서 형식 | 커밋 보고서와 문서 보고서에 "이어받을 사람에게" 칸: 버린 방법, 숨은 제약, pane에서 받은 지시, 다음 단계 | `src/formats/report.md`, `src/formats/document.md` |
| 워커 규칙 | pane에서 받은 task 관련 지시와 결정은 `board-note`로 남긴 뒤 행동한다 (한 문장) | `src/lib/worker-bootstrap.js` 작업 워커 board 안내, `docs/worker-bootstrap.md` |
| `my-team-config` 스킬 | 리뷰 역할 워커에 `long_lived: true`를 넣는다 | `plugins/workflow/skills/my-team-config/SKILL.md` |

## 오류 처리

- sessions 파일이 없거나(Codex 워커 등) 깨졌거나 필드가 없으면 기존 trigger를 보내고 `fresh-wake`(skipped, 사유)를 남긴다.
- transcript를 찾지 못하거나 읽지 못하면 pane 입력이 있는 것으로 보고 fresh-wake하지 않는다.
- `/clear`를 입력한 뒤에는 pane이 my-team을 모르는 새 conversation일 수 있어 trigger가 뜻이 없다. 그래서 `/clear` 입력이 실패했다고 나와도, 10초 안에 `sessionId`가 바뀌지 않아도 재개 줄을 입력한다. 재개 줄은 옛 conversation에서도 동작한다. 이런 경우와 재개 줄 입력이 실패한 경우는 `fresh-wake`(failed)로 남긴다.
- sessions 파일 중 pid가 살아 있지 않은 것은 무시한다. tmux가 pane id를 다시 쓰면 죽은 세션의 파일이 같은 pane을 가리킬 수 있다.
- pane 소유 검사(`paneOwnedBy`)가 거부하면 지금처럼 trigger를 보내지 않는다. 메시지는 mailbox에서 다음 poll을 기다린다.
- 조회와 입력 사이에 워커가 busy가 되면 `/clear`를 보내지 않는다.
- 사용자가 pane에 글을 쓰거나 메뉴를 고르거나 화면을 올려 두어 `/clear`가 pane에 들어가지 못하면, 재개 줄도 입력하지 않는다. `trigger-refused`와 `fresh-wake`(failed)를 남기고, 메시지는 mailbox에서 다음 poll을 기다린다.

## 테스트

`npm test`에 추가한다. 실패하는 테스트를 먼저 쓴다.

- 세션 조회: fixture 디렉토리로 pane 매칭, 다른 pane 무시, 없음, 깨진 JSON, 필드 누락 → `null`. `tmux` 칸이 없는 세션은 실제 tmux pane의 자식 프로세스로 찾기
- pane 입력 판정: fixture transcript로 land 뒤 입력 있음, land 뒤 trigger만 있음, 압축 요약, `remove-worker` 안내문, land 없이 입력 있음, 첫 줄 bootstrap만 있음, 파일 없음
- 분기 판단 표: orchestrator, role 없음, `long_lived`, 세션 `null`, background로 옮김, busy, idle 59분, idle 61분, pane 입력 있음
- fresh-wake 실행: 입력 함수, 세션 조회, 잠금을 주입해 `/clear` → `sessionId` 변경 → 재개 줄 순서, `/clear` 뒤 모든 경로가 재개 줄을 입력하는지, 재개 줄 입력 실패, 잠금을 못 잡은 경우, 직전 busy
- 잠금: 같은 pane 두 번째 요청 거절, 다른 pane 허용, 해제, 1분 넘은 잠금 넘겨받기
- config: `long_lived` 기본값 false, boolean이 아닌 값은 오류, manifest에 실림, `add-worker --long-lived`
- events: `fresh-wake` 줄의 필수 키와 선택 키
- 보고서 형식과 bootstrap 문구: `doc-format` 출력에 새 칸, 작업 워커 overlay에 board-note 문장. overlay 크기 상한 테스트의 상한을 새 문장 크기만큼 올린다

## 성공 기준

- 위 테스트가 통과한다.
- 배포 후 1주 동안 같은 집계에서 작업 워커가 받은 "1시간 초과 cold 재생성"이 기준선 약 28M보다 크게 줄어든다.
- `fresh-wake`(skipped) 중 sessions 파일 문제로 인한 Claude 워커 건이 0이다. 0이 아니면 sessions 파일 형식 변화를 의심한다.
- fresh-wake 뒤 landing의 approve 비율이 같은 기간 같은 context로 계속한 landing과 비슷하다(기준 78%). 크게 낮으면 `changes` 지적을 읽어 맥락 손실 여부를 본다.

## 가정

- `~/.claude/sessions/<pid>.json`의 `pid`, `tmux`, `status`, `statusUpdatedAt`, `sessionId`, `cwd`, `parkedJobId`와 transcript jsonl의 줄 형식은 공개 문서가 없는 Claude Code 내부 형식이다. `pid`와 `parkedJobId`는 2026-12-24 Claude Code 2.1.355~2.1.358에서, 나머지는 2026-12-16 Claude Code 2.1.348에서 확인했다. 형식이 바뀌면 판단 불가로 떨어져 기존 동작으로 돌아간다.
- `statusUpdatedAt`은 마지막 상태 변경 시각이다. idle 상태에서는 idle이 된 시각, 곧 마지막 응답이 끝난 시각으로 본다. 실측에서 워커 `status.json` 기록과 4초 차이였다.
