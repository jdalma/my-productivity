"""python3 -I test_closeout_context.py — 조사 대상 워커의 메일을 보이는지, 그 메일을 바꾸지 않는지 확인 (설치된 my-team 불필요)."""
import json
import os
import subprocess
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "closeout-context.sh"


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value if isinstance(value, str) else json.dumps(value))


def mailbox(worker, inbox=(), pending=()):
    return {"schema_version": 3, "worker": worker,
            "inbox": {i: {"message_id": i, "kind": "notice", "body": "b"} for i in inbox},
            "sent_pending": {i: {"message_id": i, "kind": "question", "to_worker": "pm", "sent_at": i} for i in pending}}


def run(root, *args):
    stub = root.parent / "bin"
    write(stub / "my-team", '#!/bin/sh\n[ "$2" = roster ] && echo \'{"roster":[{"name":"pm","role":"orchestrator"},{"name":"dev","role":"worker"}]}\'\n')
    (stub / "my-team").chmod(0o755)
    env = {"PATH": f"{stub}:{os.environ['PATH']}", "HOME": str(root.parent), "MY_TEAM_WORKER": "demo/pm", "MY_TEAM_STATE_ROOT": str(root)}
    out = subprocess.run(["bash", str(SCRIPT), *args], env=env, capture_output=True, text=True)
    return json.loads(out.stdout)


def files(root):
    return {str(p): p.read_text() for p in root.rglob("*") if p.is_file()}


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp).resolve() / "state"
    write(root / "manifest.json", {"workers": [{"name": "pm", "cwd": tmp}, {"name": "dev", "cwd": tmp}]})
    write(root / "mailbox/pm.json", mailbox("pm", inbox=["p1", "p2", "p3"], pending=["pm-asked"]))
    write(root / "mailbox/dev.json", mailbox("dev", inbox=["d1"], pending=["q1", "q2"]))
    # not read by dev yet: an answer to q1, and a message that its mailbox holds already
    write(root / "incoming-spool/dev/a1.json", {"message_id": "a1", "kind": "answer", "reply_to": "q1", "body": "b"})
    write(root / "incoming-spool/dev/d1.json", {"message_id": "d1", "kind": "notice", "reply_to": None, "body": "b"})
    before = files(root)

    dev = run(root, "dev")
    assert dev["worker"] == "dev" and dev["mode"] == "receiver", dev
    assert [m["message_id"] for m in dev["sent_pending"]] == ["q2"], dev["sent_pending"]
    assert dev["unread"] == 2, dev["unread"]

    me = run(root)
    assert me["mode"] == "reporter" and [m["message_id"] for m in me["sent_pending"]] == ["pm-asked"] and me["unread"] == 3, me
    assert files(root) == before, "읽기 전용"

    (root / "mailbox/dev.json").unlink()
    assert run(root, "dev")["sent_pending"] == []
    write(root / "mailbox/dev.json", "{ torn")
    broken = run(root, "dev")
    assert broken["ok"] is False and "mailbox/dev.json" in broken["error"], broken

print("ok")
