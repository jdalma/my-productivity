# my-team

Multi-project tmux worker orchestration. Spawn N CLI workers (claude / codex / gemini / cursor) in tmux panes, **each at its own project directory**, with shared mailbox-based communication.

Adapted from [`oh-my-claude-sisyphus`](https://github.com/Yeachan-Heo/oh-my-claudecode) (MIT) — lifts its single-cwd constraint so a single team can span multiple unrelated repos.

## Status

In use. The commands, the mailbox protocol and the board (`board.db`, needs Node 22.13+ for `node:sqlite`) below are implemented and covered by `npm test`. `PLAN.md` is the original design record and is no longer kept in step with the code; `docs/architecture.md` and `docs/board.md` describe the current behaviour.

## Install

```bash
# from this directory: installs the committed HEAD (not your working tree) into npm's global prefix
sh scripts/deploy.sh             # or: sh scripts/deploy.sh <commit>
my-team --version                # 0.1.0 (<commit>)

# run the working tree without installing it
npm install && ./bin/my-team --help
```

The installed copy is a snapshot of one commit, so editing or committing here does not change the teams
that are running until you deploy again. First install and update are the same command. `--prefix <dir>`
installs somewhere else (for a trial). Do not `npm link`: it makes every saved edit live for every team.

Requires:
- Node.js ≥ 22.13 (the board needs `node:sqlite`; on Node 20 or 22 before 22.13 only the board commands fail)
- `tmux`
- At least one of: `claude`, `codex`, `gemini`, `cursor-agent` on PATH

## Quick start

```bash
cat > my-team.json <<'EOF'
{
  "team_name": "demo",
  "workers": [
    {
      "name": "alpha",
      "cwd": "~/work/project-a",
      "agent_type": "claude",
      "launch_args": ["--dangerously-skip-permissions"],
      "description": "Backend API owner — DB schema and endpoint design.",
      "extra_prompt": "Project A is the backend. First job: sketch the API — POST /orders, /users; validation rules in section 3 of the spec."
    },
    {
      "name": "beta",
      "cwd": "~/work/project-b",
      "agent_type": "codex",
      "launch_args": ["--dangerously-bypass-approvals-and-sandbox"],
      "description": "Frontend client of A — consumes alpha's API.",
      "extra_prompt": "Project B is the client of A. First job: bump SDK to v3 and adapt call sites."
    }
  ]
}
EOF

my-team start                    # auto-discovers ./my-team.json
my-team status --team demo
my-team monitor demo             # tail peer messages in real-time

# Mid-session: add a worker to the live team (new pane + registered as a peer).
my-team add-worker --team demo --name gamma --agent-type gemini --cwd ~/work/project-c \
  --description "Infra owner" --extra-prompt "Project C is the infra repo. First job: ..."

# Mid-session: retire a worker whose task is done (off the roster, pane closed).
my-team remove-worker --team demo --name gamma

# To give an EXISTING worker a new task, type into its tmux pane directly.
# Workers reach each other via `my-team api send-message` (called from inside
# their AGENTS.md protocol).

my-team shutdown --team demo     # ends the tmux side; state_root stays

# Later: the same team again, with its mail, work files and events
my-team start --continue --config ./my-team.json
```

> **`start` is a new team; `start --continue` picks the last run up.** A plain
> `start` moves an existing state_root to `<state_root>.<timestamp>.bak` and begins empty;
> `--continue` keeps it, including mail not yet delivered (see "State across
> runs" below).

> **`description` vs `extra_prompt`** — both optional. `description` is a
> one-liner shown to *other* workers in the Team Roster, so a worker can
> judge whom to ask for help. `extra_prompt` carries the worker's own
> work brief (initial task plus any context) and renders into the
> `## Role Context` section of its AGENTS.md. If `description` is
> omitted, the roster falls back to the first line of `extra_prompt`.
>
> **There is no `task` field and no task lifecycle.** my-team used to track
> tasks via `add-task` / `claim-task` / `transition-task-status`; those were
> removed because the user observes every pane directly. Configs that still
> carry `workers[].task` are rejected with an explicit error — move the
> subject/description into `extra_prompt`.
>
> **A name `start` does not know is an error**, in the team config and in a
> worker: a misspelled `deny` would otherwise boot a worker without its rules.
> The error lists the names it takes. `--dry-run` prints each worker's `deny`.

## Worker roles (orchestrator / worker)

Optionally declare a `role` per worker to switch a team from the default
peer-symmetric model to a hub-and-spoke topology:

```jsonc
{
  "team_name": "shop",
  "workers": [
    { "name": "pm",  "agent_type": "claude", "cwd": "~/work/shop-docs",
      "role": "orchestrator" },          // initiates, delegates, cross-team gateway
    { "name": "dev", "agent_type": "claude", "cwd": "~/work/shop-api" }
    // role omitted → defaults to "worker" once any role is declared
  ]
}
```

Semantics (config-declared, **enforced by `api send-message`**, and rendered
into each worker's AGENTS.md so the LLM knows its lane):

- **orchestrator** — holds the initiative: delegates work, integrates results,
  and is the only role allowed to message other teams. Inbound cross-team
  messages must address an orchestrator (the team's gateway). Its AGENTS.md
  carries a delegation discipline (ticket-form delegation, topic batching,
  RFC-file escalation, `sent_pending` review).
- **worker** — takes tickets from its orchestrator(s) and reports back, but
  may message **any worker in its own team** directly (workers sharing a repo
  must be able to check whether their changes collide). Only cross-team sends
  are rejected for this role.
- Declaring roles requires **at least one orchestrator**; multiple
  orchestrators are fine (two-hub teams). A config with no `role` fields keeps
  the original peer-symmetric behaviour, guard-free.

## Cross-team addressing (`to_team`)

`api send-message` reaches another running team by **team name**:
`{"to_team": "payments", "to_worker": "pm", ...}`. The recipient team's
manifest (keyed by team name) supplies its state root and current tmux
session; tmux stays authoritative for liveness, so a dead team fails loudly.
Team names are stable across restarts, so tmux session names are not part of
the contract (the old `to_session` field is rejected). Replies to a cross-team
message pass the incoming `from_team` back as `to_team` (plus `reply_to`).

## Worker launch flags

Each worker's `launch_args` (optional `string[]`) is appended verbatim to the
CLI binary invocation. my-team does not interpret the flags — it forwards them
as-is to the underlying CLI.

### ⚠️ Each token is a separate array element

JSON array semantics: every argv token (flag name, flag value, option) **must
be its own string in the array**. A single string containing spaces is passed
as a single argv element, which most CLIs will reject as "unknown argument".

```jsonc
// ✅ correct — tokens split
"launch_args": ["--ask-for-approval", "never", "-s", "workspace-write"]

// ❌ wrong — codex will fail with "unexpected argument"
"launch_args": ["--ask-for-approval never -s workspace-write"]
```

### Common configurations

| agent_type | launch_args (JSON array) | effect |
|---|---|---|
| `claude` | `["--dangerously-skip-permissions"]` | bypass all permission checks |
| `claude` | `["--permission-mode", "bypassPermissions"]` | same effect via mode selector |
| `codex` | `["--dangerously-bypass-approvals-and-sandbox"]` | skip both approval prompts AND sandbox boundary (extreme) |
| `codex` | `["--ask-for-approval", "never", "-s", "workspace-write"]` | skip approval prompts but keep sandbox at workspace-write (moderate) |

`start` prints a stderr warning when any `--dangerously-*` flag is detected,
but does **not** block the launch. The user owns the risk.

Full example:

```jsonc
{
  "name": "alpha",
  "agent_type": "claude",
  "launch_args": ["--dangerously-skip-permissions"]
}
```

### Role-based recommended configurations

Workers communicate via mailbox files (`my-team api send-message`) and may
need to read peer workers' project files. Permission prompts on each Bash
or file-access tool call are the single most common cause of "worker can't
send message" or "worker can't read peer's file". Pick a configuration
based on the worker's role:

#### A. Autonomous collaboration (user observes panes, does not intervene)

Workers freely message each other and read/write peer cwd files. User
watches panes but does not respond to prompts.

```jsonc
// claude worker — full bypass
{ "name": "writer", "agent_type": "claude",
  "launch_args": ["--dangerously-skip-permissions"] }

// codex worker — both approval prompts AND sandbox disabled
{ "name": "builder", "agent_type": "codex",
  "launch_args": ["--dangerously-bypass-approvals-and-sandbox"] }
```

When to pick: long autonomous work, model-to-model handoff, you trust
the workers and want minimum friction.

Risk: a worker may accidentally damage another worker's files or run a
destructive command. The user owns the risk.

#### B. Reviewer + autonomous writer (role separation)

Writer workers run fully autonomous; reviewer/critic workers are
read-only so they cannot accidentally edit code.

```jsonc
// writer — autonomous
{ "name": "writer", "agent_type": "claude",
  "launch_args": ["--dangerously-skip-permissions"] }

// reviewer — read-only sandbox: can read every peer cwd, cannot write
// anywhere. Use codex; claude has no clean single-flag equivalent.
{ "name": "reviewer", "agent_type": "codex",
  "launch_args": ["-s", "read-only"] }
```

When to pick: code review, security audit, fact-checking — you want a
worker that physically cannot edit files but can still inspect peer
output and reply via mailbox.

#### C. Supervised mode (user reviews every risky operation)

No bypass flags. The CLI's native permission prompt fires for every
Bash call, file edit, and cross-cwd access. The user must respond in
the pane.

```jsonc
{ "name": "alpha", "agent_type": "claude", "launch_args": [] }
{ "name": "beta",  "agent_type": "codex",
  "launch_args": ["-s", "workspace-write"] }
```

When to pick: production-touching work, irreversible operations
(database migrations, deploys), or while learning what a new worker
will actually do. High user attention required.

> **How a worker receives messages**: a peer's `send-message` writes to
> your `mailbox/<you>.json` and fires a best-effort tmux trigger. The
> trigger can be lost (busy pane, confirm prompt). So workers also
> **self-poll** their mailbox with `api mailbox-list` at the end of each
> work cycle, and mark consumed messages with `api mailbox-mark-delivered`
> — a lost trigger no longer means a lost message.
>
> The remaining friction is **cross-cwd file access** for the file-sharing
> pattern (write big content to a file, send the path via mailbox). For
> that pattern, mode A or B is required; mode C will prompt every single
> peer read.
>
> Known limitation (see `PLAN.md` §6 K1): a busy-pane trigger may be
> falsely reported as delivered. The message still reaches the mailbox
> file, so self-poll recovers it — only immediacy is lost.
>
> Mailbox files use an unlocked read-modify-write. This is safe under the
> current model (a single human drives commands serially — no concurrent
> writers). It only becomes a race once workers orchestrate each other;
> harden it (atomic write / JSONL) before reaching that stage.

## Commands

| Command | Purpose |
|---------|---------|
| `start` | Boot a **new** team from config (or inline `--worker name:agent:cwd`); an existing `state_root` moves to `<state_root>.<timestamp>.bak` first. `--continue` keeps it instead, so the team picks up its previous mail, work files and events |
| `solo` | Boot a board team of two in the current folder without a config file: `dev` (orchestrator, you talk to it) and `reviewer` (read-only). `--purpose` tells `dev` what the session is for. Arguments after `--` go to both claude workers. See "One terminal: `solo`" below |
| `status` | Per worker: tmux liveness, self-reported `state` (+ `reason` when blocked), and stuck mail — `spool` (never absorbed), `unread` (absorbed, not consumed), `pending` (questions awaiting a reply, with the oldest age). A worker that stalled without saying so shows up here without opening its pane. A worker is alive only if its team's tmux session exists and holds a pane whose `@worker_name` and pane id both match the manifest (pane ids get reused across teams). A team is alive while one of its workers is: a split-pane team's session is the user's and outlives it. A worker alive with only a shell left in its pane shows `no CLI` (`cli_running: false` in `--json`): nothing is typed into it. `start` refuses a team that is alive by this rule, `add-worker` joins only a team alive by it, and `remove-worker` and `shutdown` kill or type into only live panes of it (a stopped team's pane ids may belong to other panes after a tmux restart). `--all --json` (`--all` requires `--json`) reports every team under the state base as `{teams: [...]}` with `team_alive` per team, skipping `*.bak` and `.omc` |
| `add-worker` | Add one worker to a **running** team mid-session (`--team --name --agent-type --cwd`, optional `--role orchestrator\|worker` — defaults to `worker` in a role-declaring team, optional `--description` for the roster one-liner, optional `--worktree <branch>` to create `<repo>/.worktrees/<name>` from the repo at `--cwd` and boot the worker there) — splits a new pane, registers it in `manifest.workers`, and notifies existing workers. Pass `--launch-arg` (repeatable) for permission-bypass flags; when a worker runs this command itself and passes none, a new worker of the same agent type inherits the caller's flags. The end of its brief then names that worker and says when to message it. Every argument is checked before anything is made, and the roster is checked again right before the save: a team that stopped meanwhile, or a name or folder another `add-worker` took, is refused and the new pane closed |
| `remove-worker` | Remove one worker from a **running** team mid-session (`--team --name`) — the inverse of `add-worker`: takes it off `manifest.workers` (so peers can no longer address it), kills its pane, re-tiles, and tells the remaining workers to stop waiting on it. Its mailbox/archive/`AGENTS.md` and any `--worktree` dir are left on disk — `state_root` outlives the run. `--remove-worktree` deletes the worktree too, when that loses nothing (see "Parallel work on one repo"). If tmux does not answer, it stops before the roster changes |
| `monitor` | Tail peer messages in real-time |
| `shutdown` | Terminate a team's tmux session (or its worker panes in split-pane mode) immediately, with any session that shows the same windows (Control Tower's terminal). If something of the team is still open afterwards — a shutdown run inside the team's own session does not close it — it says so and what to do, and exits with 1. `state_root` and the manifest stay, so `status` reads the team as stopped and `start --continue` can pick it up (see "State across runs" below) |
| `api send-message` | **[mutating]** Peer message — drops a spool file, appends sender archive, records `sent_pending`. `to_team` reaches another team by name (role guard applies) |
| `api mailbox-list` | **[mutating]** List unread inbox plus the team's current `roster` — *absorbs the incoming-spool into the mailbox first*. This absorption is the polling side effect: the name says "list" but it writes. Skip the poll and new messages are never absorbed |
| `api mailbox-mark-delivered` | **[mutating]** Mark consumed — moves the entry to the archive jsonl, removes it from the inbox |
| `api archive-lookup` | **[pure]** Look up an archived message by id — read-only |
| `api roster` | **[pure]** Current workers of a team by team name (`{"team_name":"<team>"}`) — name, agent_type, role, description. The manifest is the registry; this is how an orchestrator reads another team's roster before addressing it |
| `api review-copy` | **[mutating]** A commit's files in a new temporary folder (`{"commit":"<commit>"}`; `repo`, `install`), for a reviewer's rerun away from every working tree: `mktemp -d`, `git archive` and, with `install`, `npm ci` in the folders that have a `package-lock.json` (`true` for all of them, or a list). The copy has no `.git`, and the result says so (`git: false`, `note`) |
| `api goal-order` | **[pure]** Each goal's task order (`{"team_name":"<team>"}`; `goal` for one): waves from the `## 순서` section of `~/.my-team/docs/<team>/goals/G<n>-*.md` with each task's board state, `ready_now`, `cycle`. See "Goal order" in `docs/board.md` |
| `api board-*` | The team board, for a team whose config has `board` (see "Team board" below): **[mutating]** `board-add`, `-assign`, `-take`, `-land`, `-verdict`, `-finding`, `-cancel`, `-note`, `-announce`, `-wait`, `-answer`, `-ask`, `-progress`, `-edit`; **[pure]** `board-inbox`, `board-review-queue`, `board-status`. Full table in `docs/board.md` |

> Internal peer-messaging API called by worker LLMs (do not call manually). The
> `[mutating]` / `[pure]` tag marks whether a call has a file-write side effect —
> `mailbox-list` is the subtle one: it *looks* read-only but absorbs the spool,
> which is exactly why the self-poll discipline works (and why skipping it loses
> messages). `status` and `monitor` are also pure (read / watch only).
> From a worker pane (`MY_TEAM_WORKER` set), `send-message`, `mailbox-list`,
> `mailbox-mark-delivered` and `archive-lookup` act only as that worker of its own
> team; naming another is refused (`forbidden`). The user's shell names any worker.

Run `my-team <cmd> --help` for full options.

**Mid-session messaging** has no user→worker CLI command, by design. To give a
worker a new instruction, type into its tmux pane directly. The old `my-team
msg` / `my-team add-task` commands were removed when task lifecycle was dropped.

**Mid-session worker add**, by contrast, *is* a supported command: `my-team
add-worker` splits a new pane into the running team and registers the worker in
`manifest.workers` (which is all that's needed for peers to message it — `api
send-message` enforces roster membership per call). In a team with roles
the new worker reports in with one message of kind `notice` to the
orchestrator(s); in a peer team it stays silent. Existing workers' `AGENTS.md` rosters
are a boot snapshot and are **not** rewritten (a running worker CLI already
loaded its `AGENTS.md` at launch, so a disk rewrite would not reach it). Instead
every `api mailbox-list` response carries the current `roster` from the
manifest, so a running worker learns the newcomer's name, role and description
on its next self-poll. `start` and `add-worker` both persist `description` in
the manifest for that purpose.

## Team board

A team whose config has a `board` item keeps its work on a board instead of in message bodies: tasks,
review requests, verdicts and findings, notes and announcements. It is a SQLite file in the team's state
(`<state_root>/board.db`).

```json
{ "team_name": "shop", "board": { "store": "sqlite" }, "workers": [ … ] }
```

- pm puts a task on the board with `api board-add` (ticket path, constraints, base commit, reviewer), and
  corrects what it says afterwards with `board-edit`. A task with no parent names its goal (`"goal":"G<n>"`,
  listed in that goal file's `## 순서`) or says it is the whole request (`"single":true`); board-add refuses it
  otherwise. A request of two or more tasks gets its goal file and order first, then its tasks.
- The assignee runs `board-take`, then `board-land` with the commit when it is done. Its check, and the reviewer's
  rerun, run the tests of the changed files and of the code that uses them; the whole suite runs in one place, which
  pm announces (`docs/board.md`, "Which tests").
- A task whose result is a report and no commit is a document task (`deliverable` `document`): it lands with
  its report alone, and an approve makes it done.
- The reviewer takes requests from `board-review-queue` and judges them with `board-verdict`.
- After a `changes` verdict, the assignee starts again with `board-take`, with no step through pm.
- A task that needs the user's decision goes to `waiting` with `board-wait` and a decision brief: the question,
  its context, two options or more with pros and cons, a recommendation, the impact and references. pm records
  the answer with `board-answer`, and the task goes back to the state it came from.
- A decision that stops no task goes on with `board-ask` (ids `D#1`, `D#2`, …), naming the tasks it serves in
  `tasks`. Every decision asked of the user goes on the board before it is asked in a pane, and `board-status`
  lists them all in `decisions`, waits and asks together.
- When talk changes an open decision, pm or the worker who asked corrects it in place with `board-decision-edit`
  (only the fields that changed). The list shows it as it stands now, how often it was edited and by whom last.
- While working, the assignee leaves progress with `board-progress`: which of the ticket's numbered items, what
  was done and what is left, and whether the item is done. `board-status` shows it per task.
- Each change sends the workers it concerns a one-line mailbox notice of kind `board`, `<ref> <action>`, and adds a
  `board` line to `events.jsonl`.
- Workers of such a team get a `## Team Board` section in their AGENTS.md. A team without `board` gets the
  overlay it always had.
- The board needs Node 22.13 or later. On an older Node, only the board commands fail.
- No worker approves its own task, or a commit it landed.
- `api board-pushable` tells whether every commit of a push has an approved review (or lies within the
  repository's baseline). A repository's pre-push hook can refuse the push on it: `git config my-team.board
  <team>` turns that on (see "Push gate" in `docs/board.md`).

Commands, inputs, error codes, states and a full cycle: `docs/board.md`.

### One terminal: `solo`

To keep working in one terminal as with a plain `claude` and still follow the work on the board, run `solo`
in the folder you work in. It boots a board team of two, with no config file:

- `dev` (orchestrator): you give it instructions in its pane. For each change to code or documents it writes a
  short ticket under `~/.my-team/docs/<team>/`, adds the task with itself as assignee and `reviewer` as
  reviewer, leaves progress per numbered item, and submits the commit with `board-land`. Questions and reads
  stay off the board.
- `reviewer` (worker): judges the review requests. Its `deny` rules keep it from editing the repository and
  pushing, so it reruns a check on a copy of the submitted commit: `git archive` into the folder `mktemp -d`
  printed, written out. The rules let that through; a folder held in a shell variable is not known to be outside
  the repository, so a git command on it is refused.

The team config `solo` builds carries `"solo": true`: its orchestrator gets a short role section that does the
work itself instead of the delegation rules other orchestrators get.

```bash
my-team solo -- --dangerously-skip-permissions                  # team solo-<folder name>
my-team solo --name night-shift -- --plugin-dir <plugin folder>
my-team solo --purpose "Find out why search is slow"           # dev knows the purpose from the start
my-team solo --dry-run                                         # print the plan; claude gets no arguments
```

Everything after `--` is passed to both claude workers as it is. Wrap the line in an alias as you would
`claude` itself:

```bash
alias claude-yolo-team='my-team solo -- --dangerously-skip-permissions'
```

`--purpose` is written to `dev`'s `AGENTS.md`, not to `reviewer`'s, and may hold line breaks and quotes. `dev` looks
at it and at the folder, writes what it understood and what it would start with, and waits for your first
instruction: before that it edits nothing and adds nothing to the board. `--continue` does not bring back the purpose
of the last run (`purpose` in its `manifest.json`); pass it again to keep it.

The team name is `solo-` and the folder name in lower case, with every run of other characters made one
hyphen. A folder name with no letter or digit in it needs `--name`. A team of that name that still runs is
refused, as with `start`. `--continue`, `--dry-run`, `--new-window` and `--detached` work as for `start`.

## Team group

A team made for one feature can name the team it belongs to with `group` (optional, the characters of a team
name):

```json
{ "team_name": "shop-payment", "group": "shop", "workers": [ … ] }
```

- `start` keeps it in the manifest; `status --json` (and `--all --json`) reports it per team as `group` (null
  when the config names none).
- Control Tower shows it on the team's line in the 실행 menu and in its running team's tooltip, and a search for it finds
  the team.
- Each feature team keeps its own `team_name`, and so its own board, goals and handoffs. Two configs with one
  `team_name` share one state_root: give each feature its own name and put what they share in `group`.

## Team knowledge

A team config may list documents every worker should know, such as how to look things up in the team's cloud
and databases:

```json
{ "team_name": "shop", "knowledge": [{ "path": "~/docs/example.com/cloud-guide.md", "about": "cloud lookups and the protection policy; read before any cloud CLI" }], "workers": [ … ] }
```

- Every worker's AGENTS.md gets a `## Team Knowledge` section with each path and its `about`. This holds on
  `start`, on `start --continue`, and for a worker added later with `add-worker`.
- The documents are not copied in, so a document that changes is never stale there.
- `path` is absolute or starts with `~/`, and `about` is one line. A missing file is a warning at start.
- Put in these documents how to reach things (profile names, endpoints, lookup steps, protection policy).
  Never put in keys, tokens or passwords.
- Knowing how is not being allowed to: limit what workers may change with `deny` rules or their instructions.
- Keep these documents in one folder, `~/.my-team/knowledge/` (outside any repository). Each starts with
  a front matter line `about: <one line>`, and needs no other index:

  ```markdown
  ---
  about: database lookups on db.example.com; read before any database query
  ---
  ```

  The `my-team-config` skill lists the folder (`plugins.py knowledge`: path and `about`, no body) and
  suggests documents per worker, as it does plugins. A document two or more workers need goes in the team's
  `knowledge`. A document only one worker needs goes in that worker's `extra_prompt`, under
  `## Worker Knowledge`, one line per document. The CLI has no per-worker knowledge field.

## Parallel work on one repo (`--worktree`)

Any worker (or the user) can split a task across several workers on the same
repo, each on its own git worktree:

```bash
my-team add-worker --team shop --name api-cart --agent-type claude \
  --cwd ~/work/shop-api --worktree feat/cart --description "cart endpoints"
```

This runs `git worktree add` for `~/work/shop-api/.worktrees/api-cart` on
`feat/cart` (created if the branch does not exist), adds `.worktrees/` to the
repo's local `.git/info/exclude`, and boots the worker there. Every worker sees
the newcomer in the `roster` of its next `mailbox-list`, and same-team workers
may message each other directly to check for collisions. If a later step fails
the worktree is removed again, and so is a branch that was created for it;
**after the work is merged, removing the worktree (`git worktree remove`) is the
user's job** — `shutdown` only kills panes, and `remove-worker` leaves the folder
unless it gets `--remove-worktree`. That option deletes the folder only when

- the branch's last commit is in the default branch (`origin`'s as last fetched,
  or the local `main`/`master`), so a squash merge is not recognised, and
- the worktree has no uncommitted and no untracked files, and no other worker of
  the team works in it.

If one of these is not so, or git cannot tell, the folder stays and the reason is
printed with the command that deletes it once the reason is settled. The branch always stays; files
git ignores (`.env`, build output) go with the folder. Each worker's AGENTS.md carries this recipe so a worker can spawn a
peer for itself when its own task splits.

## State layout

```
~/.my-team/sessions/<team>/
├── manifest.json             # the run: tmux session, and each worker's pane, brief, `deny`, `env` and launch args, a solo session's purpose
├── events.jsonl              # team timeline: messages, refusals and board changes (docs/events-format.md)
├── board.db                  # the team board, when the config has `board` (docs/board.md)
├── workers/<name>/
│   ├── AGENTS.md             # per-worker system prompt overlay
│   ├── guard-settings.json   # claude workers: hooks passed with --settings (deny rules; AGENTS.md again after a compaction; status.json writes)
│   └── status.json           # {state, reason}: claude workers' hooks write working/idle/blocked (turn_error: the turn ended on an API error), the worker done/failed; shown by `status`
├── mailbox/<name>.json       # peer mailbox (read by recipient)
├── incoming-spool/<name>/    # one file per inbound message (sender writes)
└── archive/<name>.jsonl      # processed messages, append-only
```

The state dir is keyed **only** by `team_name` (`~/.my-team/sessions/<team>`).
Two runs with the same `team_name` therefore share this directory. To keep teams
elsewhere, set `MY_TEAM_STATE_ROOT_BASE` to the folder that holds them: `start`,
every other command and Control Tower look there. A `state_root` in the config
can only be the team's folder there; `start` refuses any other, which no other
command would find.

### State across runs

`my-team shutdown` ends the tmux side only; `state_root` stays as it was. What
the next `start` does with it is the caller's choice:

- `my-team start --config <file>` is a **new team**. An existing `state_root` is
  renamed to `<state_root>.<timestamp>.bak` (every earlier backup is kept; the unfinished board state is printed to stderr first) and the
  run begins empty. If the rename fails (e.g. across filesystems, or a path too
  shallow to move safely), `start` stops with the state untouched. The tmux panes
  are made first, so a tmux that fails leaves the state where it is too.
- `my-team start --continue --config <file>` **continues** the team: mailbox,
  archive, incoming-spool, `work/`, events and docs are used as they are, so mail
  not yet delivered reaches the workers of the new run. The manifest and each
  worker's `AGENTS.md` are written afresh. With no previous run in `state_root`,
  it starts a new team, says so, and names the `.bak` to go back to: the newest
  with a message or a board change, or else the newest that holds a run. It names
  it too when the last run has neither, as after a new `start` that was stopped
  halfway. A worker the last run had and the config does not name (one added
  mid-run) is not started: one line names each, with its unread mail.
- The startup notice under `--continue` depends on the worker. A claude worker
  that resumes its conversation (`--resume` or `--continue` in its launch args)
  gets nothing when its `AGENTS.md` is unchanged, one line when mail waits, and
  one line naming the changed `## ` sections when it changed. Any other worker
  starts a new conversation and is told to read its `AGENTS.md`, then pick up the
  last run: the board's open work (`board-status` with `"open":true`, for a board
  team), its file in the newest handoff made since the last run started
  (`~/.my-team/handoffs/<team>/`, by the `my-team-handoff` skill), and its mailbox.
  Starting a new conversation keeps the prompt cache cost of a restart to that,
  instead of writing the whole old conversation again.
- In a folder claude has not been told to trust, claude asks "Trust this folder?"
  (or "Trust this repository?") in the pane of each worker there. my-team presses no key in it: the answer is
  yours, and an answer in one pane does not close the question in another.
  `start`, `solo` and `add-worker` name each worker that waits, with its pane, and
  end without waiting. The worker gets its startup notice once you have trusted
  the folder in its pane, however late.
- Killing the tmux session directly (`tmux kill-session`) leaves the same state
  behind as `shutdown`.
- **Known limitation:** `<state_root>.<timestamp>.bak` for a team you never re-run lingers
  until you delete it manually. Backups accumulate, one per restart; delete old ones yourself.
- This handles *sequential* reuse (shut down, then start again). Running two
  teams from one config **concurrently** is still unsupported — they would
  share one `state_root`; give each a distinct `team_name` for that. Of two
  starts of one team at the same moment, the second is refused
  (`<team>.start.lock` next to the state dir names the process that holds it).

## Attribution

Adapted modules are listed in `PLAN.md` Appendix A. Briefly:

- **Borrowed verbatim** — `tmux-utils.js`, `tmux-comm.js` (low-level), `fs-utils.js`, `team-name.js`
- **Modified** — `tmux-session.js` (per-worker cwd in `createTeamSession`), `worker-bootstrap.js` (task lifecycle / inbox.md removed), `state-paths.js` (slimmed to mailbox/archive/spool only)
- **Stubbed** — `prompt-helpers.js`, `cli-rendering.js`, `state-root.js`
- **Dropped** — `dispatch-queue.js`, `mcp-comm.js` (high-level), `git-worktree.js`, `task-ops.js`, `inbox-outbox.js`, OMC governance modules

## License

MIT. See `LICENSE` for the OMC attribution.
