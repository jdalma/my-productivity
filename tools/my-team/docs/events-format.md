# events.jsonl line format

`<state_root>/events.jsonl` is a team's timeline. It holds one JSON object per line. Lines are only ever
appended, and existing lines are never rewritten. The format is defined in one place,
`EVENT_TYPES` in `src/lib/events.js`.

- Writers call `appendEvent` or `appendMessageEvent`. A key that the type does not list, or a missing
  required key, throws an error.
- Readers call `readEvent(line, team)`. It returns old lines in the same shape as new ones.
- `api send-message` logs its line after the message is delivered. If the line cannot be made or written,
  the message stays delivered: the result is still `ok: true`, with a `warning` field
  (`"delivered, but not logged in <state_root>/events.jsonl"`) and a line on stderr. Sending again would
  deliver it twice.

## Keys on every line written now

| key | meaning |
|---|---|
| `ts` | ISO 8601 time of writing |
| `type` | `message`, `tmux-denied`, `tool-denied`, `board`, `trigger-refused` or `fresh-wake` |
| `team` | the team of the actor |
| `worker` | the actor: the sender of a message, the worker that was refused, or the worker that changed the board |

## Types

| type | written by | required keys | optional keys |
|---|---|---|---|
| `message` | `api send-message` | `from`, `to`, `body`, `message_id`, `reply_to`, `kind` | `from_team`, `to_team` |
| `tmux-denied` | the tmux shim on a worker's PATH | `args` | |
| `tool-denied` | the worker guard hook (`deny` rules) | `tool`, `rule`, `target` | |
| `board` | a board write command (`api board-*`), after its change is applied | `action`, `kind`, `ref`, `log_seq` | `state_from`, `state_to` |
| `trigger-refused` | `api send-message` or a board notice, when the trigger was not typed or not submitted: the recipient's pane in the manifest is no longer its pane, only a shell is left in it, or the user was writing, choosing or scrolling in it for 20 seconds (the message stays in the mailbox) | `to`, `pane`, `reason` | |
| `fresh-wake` | `api send-message` or a board notice, when the recipient is a role-worker that is not `long_lived` and may have idled past the prompt cache (docs/fresh-wake-design.md) | `to`, `pane`, `result` (`fresh`: woken in a new conversation; `failed` or `skipped`: given the plain trigger) | `reason` |

- `message` keeps `from` and `to` for existing readers. Its `worker` always equals `from`.
- A cross-team send writes two lines:
  - the sender's log gets `to_team`;
  - the recipient's log gets a mirror line with `from_team` and `to_team`. In both lines, `team` is the
    sender's team.
- Free text in refusals is cut at 500 characters (UTF-16 units), ending with `…[+N chars]`:
  - each string in `args`;
  - `target`.
  When character 500 is the first half of a surrogate pair (an emoji), the cut is at 499 so the pair is not
  split; N counts what was cut, the pair included.
- `args` keeps at most 20 items. When it holds more, its last item is `…[+N args]`.
- A message `body` is never cut.
- A `trigger-refused` line goes to the recipient's team's log; `worker` is the sender, `pane` the pane id the
  manifest gave (or null), and `reason` is cut at 500 characters. The recipient wakes only on a trigger, so
  this line is how the user sees that a worker was not woken.
- A `board` line carries no text from the board: `ref` names the row (`T1`, `T1#1`, `R1`, `R1 M1`, `D#1`, `T1:2` for an edit of the decision
  T1 waits on, or `-` for a note or announcement without a task) and `log_seq` its line in the board's own log, where the rest is.

## Example lines

```json
{"ts":"2026-11-11T05:52:08.453Z","type":"message","team":"team-a","worker":"pm","from":"pm","to":"core","body":"[T1 발행] …","message_id":"…","reply_to":null,"kind":"notice"}
{"ts":"2026-11-11T05:52:09.000Z","type":"message","team":"team-a","worker":"alice","from":"alice","to":"bob","body":"hi","message_id":"…","reply_to":null,"kind":"notice","from_team":"team-a","to_team":"team-b"}
{"ts":"2026-11-11T04:55:21.414Z","type":"tmux-denied","team":"team-a","worker":"w","args":["kill-session","-t","nothing"]}
{"ts":"2026-11-11T05:52:11.148Z","type":"tool-denied","team":"team-a","worker":"w","tool":"Write","rule":"repo-write","target":"/…/repo/inside.txt"}
{"ts":"2026-11-11T08:50:02.000Z","type":"board","team":"team-a","worker":"core","action":"land","kind":"landing","ref":"T1#1","log_seq":3,"state_from":"doing","state_to":"review"}
```

## Reading older lines

`readEvent(line, team)` takes the team whose log the line was read from. It applies these rules.

| older line | read as |
|---|---|
| no `type` (v1: `ts`, `from`, `to`, `body`) | `type: "message"`, `message_id: null`, `reply_to: null`, `kind: "notice"` |
| a message with `expects_reply`, no `kind` (before T54) | `kind: "question"` when it was true, else `"notice"` |
| no `team` | `from_team` when present (a mirrored message), otherwise the log's team |
| no `worker` on a message | `from` |
| `from_session` / `to_session` (sends addressed by tmux session) | kept as they are, as optional keys no longer written |
