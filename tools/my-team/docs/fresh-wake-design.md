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

## 목표

- 1시간 넘게 쉰 작업 워커에게 메시지가 오면, 옛 context로 깨우지 않고 같은 pane에서 새 context로 깨운다.
- 작업 맥락은 워커 대화가 아니라 board 기록(ticket, landing 보고서, finding, 리뷰 보고서)에 남고, 새 context는 거기서 이어간다.

## 비목표

- reviewer, orchestrator(PM)의 context 관리
- board 상태 전이, PM 규칙, mailbox 형식 변경
- 쉬는 워커를 미리 종료하거나 cache를 keep-alive하는 장치. 쉬는 pane은 token을 쓰지 않으므로, 깨어나는 순간만 다룬다.

## 결정

| 항목 | 결정 | 이유 |
|---|---|---|
| 대상 | `role: worker`이고 `long_lived`가 아닌 워커 | reviewer는 장수 유지. orchestrator는 항상 제외 |
| 장수 워커 표시 | config 워커별 `long_lived: true` (기본 false) | 판단 기준을 role이나 board 상태에 묶지 않는다 |
| 장치 위치 | `queueDirectMessage`의 trigger 단계 | board와 직접 메시지를 함께 덮는다 |
| 쉰 시간 판단 | `~/.claude/sessions/<pid>.json`의 `tmux`, `status`, `statusUpdatedAt` | harness가 기록해 정확하다. 워커 `status.json`은 모델이 갱신을 빼먹는다 |
| 판단 불가 시 | 기존 trigger + events 기록 | 장치가 오작동해도 메시지는 처리된다 |
| 새 context 만드는 법 | 같은 pane에 `/clear` → `/my-team-resume` | 워커 이름, worktree, board 담당자, mailbox가 그대로이고 PM 개입이 없다 |
| 기준 시간 | 1시간 상수 | cache 최대 TTL이 고정값이다 |

## 흐름

```
queueDirectMessage
  1~3. sent_pending, sender archive, spool 기록 (기존 그대로)
  4. trigger
     수신자가 orchestrator이거나 long_lived → 기존 trigger
     세션 조회(pane id) 실패 또는 형식 불일치 → 기존 trigger + fresh-wake-skipped
     busy, 또는 idle 1시간 미만 → 기존 trigger
     idle 1시간 이상 → fresh-wake
        입력 직전 세션 재조회: busy가 됐으면 기존 trigger
        /clear 입력 → pane이 비워졌는지 확인
          확인 실패 → 기존 trigger + fresh-wake 실패 기록
          확인 성공 → /my-team-resume 입력 + fresh-wake 기록
```

새로 깬 워커는 `/my-team-resume` 절차대로 AGENTS.md를 다시 읽고 `mailbox-list`로 밀린 메시지를 처리한다. 진행 중인 task는 board의 task, landing 보고서, finding을 읽어 이어간다.

## 구성 요소

| 구성 요소 | 변경 | 위치 |
|---|---|---|
| config | 워커별 `long_lived` (boolean, 기본 false). boolean이 아니면 parser 오류. manifest의 워커 항목에도 실어 trigger 단계가 읽게 한다. `add-worker`도 받는다 | `src/config/parser.js`, manifest 생성부, `src/commands/add-worker.js` |
| 세션 조회 | pane id를 받아 `~/.claude/sessions/*.json` 중 `tmux`가 `:%<pane>`로 끝나는 항목의 `{status, statusUpdatedAt}`을 돌려준다. 없거나 필드가 없으면 `null`. 디렉토리는 인자로 받아 테스트에서 fixture를 쓴다 | 새 모듈 1개 (`src/lib/`) |
| 분기 판단 | `(role, long_lived, session, now) → 'trigger' \| 'fresh-wake' \| 'skipped'` 순수 함수 | 위 모듈 |
| fresh-wake 입력 | `/clear` 입력, 비워짐 확인, `/my-team-resume` 입력. 기존 입력과 settle 헬퍼를 재사용한다 | `src/lib/tmux-session.js`, `src/lib/tmux-comm.js` |
| events | `fresh-wake`(성공/실패)와 `fresh-wake-skipped`(사유) | `appendEvent`, `docs/events-format.md` |
| landing report 안내 | "이어받는 사람이 알아야 할 것" 절: 버린 방법, 숨은 제약, 다음 단계 | `src/lib/worker-bootstrap.js` land 안내, `docs/worker-bootstrap.md`, `my-team` 스킬 |
| `my-team-config` 스킬 | reviewer 워커를 만들 때 `long_lived: true`를 넣는다 | `plugins/workflow/skills/my-team-config/SKILL.md` |

## 오류 처리

- sessions 파일이 없거나(Codex 워커 등) 깨졌거나 필드가 없으면 기존 trigger를 보낸다. `fresh-wake-skipped`에 사유를 남긴다.
- `/clear` 뒤 pane이 비워진 것을 확인하지 못하면 `/my-team-resume`을 입력하지 않는다. 기존 trigger를 보내고 실패를 기록한다. 옛 context로 깨어나도 메시지는 처리된다.
- pane 소유 검사(`paneOwnedBy`)가 거부하면 지금처럼 trigger를 보내지 않는다. 메시지는 mailbox에서 다음 poll을 기다린다.
- 조회와 입력 사이에 워커가 busy가 되면 `/clear`를 보내지 않는다.

## 테스트

`npm test`에 추가한다. 실패하는 테스트를 먼저 쓴다.

- 세션 조회: fixture 디렉토리로 pane 매칭, 다른 pane 무시, 없음, 깨진 JSON, 필드 누락 → `null`
- 분기 판단 표: orchestrator, `long_lived`, 세션 `null`, busy, idle 59분, idle 61분
- config: `long_lived` 기본값 false, boolean이 아닌 값은 오류, manifest에 실림
- fresh-wake 입력: 실제 tmux pane으로 `/clear` → `/my-team-resume` 순서, 비워짐 확인 실패 시 기존 trigger로 fallback. 기존 tmux 테스트(`test/lib/create-team-session-mode.test.js` 등)의 방식을 따른다
- `queueDirectMessage`: idle 61분 작업 워커 수신 시 spool 기록 후 fresh-wake, 이벤트 한 줄

## 성공 기준

- 위 테스트가 통과한다.
- 배포 후 1주 동안 같은 집계에서 작업 워커가 받은 "1시간 초과 cold 재생성"이 기준선 약 28M보다 크게 줄어든다.
- `fresh-wake-skipped` 중 Claude 워커 건이 0이다. 0이 아니면 sessions 파일 형식 변화를 의심한다.

## 가정

- `~/.claude/sessions/<pid>.json`의 `tmux`, `status`, `statusUpdatedAt`은 공개 문서가 없는 Claude Code 내부 형식이다. 2026-12-16 기준 Claude Code 2.1.348에서 확인했다. 형식이 바뀌면 판단 불가로 떨어져 기존 동작으로 돌아간다.
- `statusUpdatedAt`은 마지막 상태 변경 시각이다. idle 상태에서는 idle이 된 시각, 즉 마지막 API 호출이 끝난 시각과 같다고 본다. 실측에서 워커 `status.json` 기록과 4초 차이였다.
- landing report가 이어받기에 충분하다고 본다. 부족하면 fresh-wake 뒤 작업 품질로 드러나며, 그때 report 절을 보강한다.
