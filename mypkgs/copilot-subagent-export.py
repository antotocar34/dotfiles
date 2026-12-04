"""Export unfinished subagents of a Copilot CLI session as importable session transcripts.

Usage:
  copilot-subagent-export.py open <events.jsonl>
      -> <agentId>\t<display name> for each subagent still running
  copilot-subagent-export.py export <events.jsonl> <out_dir> <agentId>...
      -> <jsonl path>\t<display name>\t<cwd> for each exported subagent
"""
import json
import sys
import uuid
from pathlib import Path


def agent_id(e):
    return e.get("agentId") or e.get("data", {}).get("agentId")


def text(s):
    return [{"type": "text", "text": s if s and s.strip() else "(no text)"}]


def convert(events, aid, name, cwd, created):
    recs = [{
        "type": "session", "version": 1, "externalId": str(uuid.uuid4()),
        "createdAt": created, "title": f"[resumed subagent] {name}",
        "workspace": {"workingDirectory": cwd},
    }]
    pending = {}  # tool calls of the current assistant message still awaiting results

    def close_pending(ts):
        for cid in list(pending):
            recs.append({"type": "tool-result", "id": f"{cid}:result", "timestamp": ts,
                         "toolCallId": cid, "success": False,
                         "error": {"message": "Interrupted: the CLI was restarted before this tool finished."}})
        pending.clear()

    for e in events:
        if agent_id(e) != aid:
            continue
        d, ts, t = e["data"], e["timestamp"], e["type"]
        if t == "user.message":
            close_pending(ts)
            recs.append({"type": "message", "id": e["id"], "timestamp": ts, "role": "user",
                         "content": text(d.get("content"))})
        elif t == "assistant.message":
            close_pending(ts)
            recs.append({"type": "message", "id": e["id"], "timestamp": ts, "role": "assistant",
                         "content": text(d.get("content")), **({"model": d["model"]} if d.get("model") else {})})
            for req in d.get("toolRequests") or []:
                cid = req["toolCallId"]
                recs.append({"type": "tool-call", "id": cid, "timestamp": ts, "name": req["name"],
                             "arguments": req.get("arguments", {})})
                pending[cid] = True
        elif t == "tool.execution_complete":
            cid = d.get("toolCallId")
            if cid not in pending:
                continue
            del pending[cid]
            res = d.get("result") or {}
            content = res.get("content") if isinstance(res, dict) else str(res)
            rec = {"type": "tool-result", "id": f"{cid}:result", "timestamp": ts, "toolCallId": cid}
            if d.get("success"):
                rec.update(success=True, content=content or "")
            else:
                err = d.get("error") or {}
                msg = (err.get("message") if isinstance(err, dict) else str(err)) or content or "Tool failed."
                rec.update(success=False, error={"message": msg})
            recs.append(rec)
    if pending:
        close_pending(recs[-1]["timestamp"])
    return recs


def load(events_path):
    return [json.loads(line) for line in open(events_path) if line.strip()]


def open_subagents(events):
    started = {agent_id(e): e for e in events if e["type"] == "subagent.started"}
    finished = {agent_id(e) for e in events if e["type"] in ("subagent.completed", "subagent.failed")}
    return {aid: e for aid, e in started.items() if aid not in finished}


def cmd_open(events_path):
    for aid, ev in open_subagents(load(events_path)).items():
        print(f"{aid}\t{ev['data'].get('agentDisplayName') or aid[:8]}")


def cmd_export(events_path, out_dir, *agent_ids):
    events = load(events_path)
    cwd = events[0]["data"].get("context", {}).get("cwd") or str(Path.home())
    started = {agent_id(e): e for e in events if e["type"] == "subagent.started"}
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    for aid in agent_ids:
        ev = started.get(aid)
        if not ev:
            continue
        name = ev["data"].get("agentDisplayName") or aid[:8]
        recs = convert(events, aid, name, cwd, ev["timestamp"])
        if len(recs) < 2:
            continue
        path = out / f"{name}-{aid[:8]}.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in recs))
        print(f"{path}\t{name}\t{cwd}")


if __name__ == "__main__":
    cmd, *rest = sys.argv[1:]
    {"open": cmd_open, "export": cmd_export}[cmd](*rest)
