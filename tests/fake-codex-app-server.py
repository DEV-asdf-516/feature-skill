#!/usr/bin/env python3
# =============================================================
# 가짜 codex (Node.js 없는 스모크 전용) — tests/smoke-node-free.sh 가 CODEX_BIN 으로 쓴다. 표준 라이브러리만 쓴다.
# 파일 경로: tests/fake-codex-app-server.py
# 사례에 필요한 것만 흉내 낸다(시나리오·동기화는 tests/fake-codex-app-server.mjs 가 맡는다):
#   --version · app-server --help · app-server generate-json-schema --out DIR · app-server --print-startup-config
#   app-server (stdio JSONL): initialize · initialized · thread/start · thread/resume · thread/archive · thread/unarchive · turn/start
#     · config/read · experimentalFeature/list · hooks/list(건강한 worker_guard 훅) · thread/read · thread/turns/list · thread/items/list
# 환경 변수:
#   FAKE_LOG       호출 로그(한 줄 하나): "spawn <argv>", "rpc <method> ..."
#   FAKE_STATE     상태 디렉터리 — threads.json, reply-default.txt(최종 메시지, 없으면 {"ok":true})
#                  wire.jsonl — 받은 것 그대로 한 줄에 JSON 하나: {"pid","argv"}(모든 실행) · {"pid","request"}(서버가 받은 method 있는 메시지). FAKE_STATE 가 없으면 쓰지 않는다
#   FAKE_SCENARIO  settings_tier(serviceTier 를 flex 로 답한다) · settings_tier_none(그 키를 내지 않는다) · settings_tier_null(null 로 답한다). 기본은 -c service_tier 로 받은 값, 없으면 키 없음
#                  crash_after_turn_started: turn/start 응답과 turn/started 뒤 turn 을 완료로 기록하고 종료한다(호출은 불명, reconcile 로 복구)
# =============================================================
import json
import os
import sys

argv = sys.argv[1:]
LOG = os.environ.get("FAKE_LOG", "/dev/null")
STATE = os.environ.get("FAKE_STATE", ".")
SCENARIO = {s.strip() for s in os.environ.get("FAKE_SCENARIO", "").split(",") if s.strip()}

REQUESTS = ["initialize", "thread/start", "thread/resume", "turn/start", "turn/interrupt", "thread/read", "thread/turns/list",
            "thread/items/list", "config/read", "experimentalFeature/list", "hooks/list", "thread/archive", "thread/unarchive"]
NOTIFICATIONS = ["thread/started", "turn/started", "turn/completed", "item/started", "item/completed", "item/agentMessage/delta",
                 "thread/tokenUsage/updated", "error", "configWarning", "thread/compacted"]
FIELDS = {
    "v2/TurnStartParams.json": ["threadId", "input", "outputSchema", "effort", "model", "serviceTier", "clientUserMessageId", "cwd", "approvalPolicy"],
    "v2/ThreadStartParams.json": ["ephemeral", "sandbox", "approvalPolicy", "cwd", "model", "serviceTier"],
    "v2/ThreadResumeParams.json": ["threadId", "excludeTurns", "sandbox", "approvalPolicy", "cwd", "model", "serviceTier"],
}
SANDBOX = {"read-only": {"type": "readOnly", "networkAccess": False},
           "workspace-write": {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False}}


def log(line):
    with open(LOG, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def wire(entry):
    if os.environ.get("FAKE_STATE") and os.path.isdir(STATE):
        with open(os.path.join(STATE, "wire.jsonl"), "a", encoding="utf-8") as f:
            f.write(json.dumps({"pid": os.getpid(), **entry}, ensure_ascii=False) + "\n")


wire({"argv": argv})
if argv[:1] == ["--version"]:
    print("codex-cli 9.9.9-fake-py")
    sys.exit(0)
if argv[:1] == ["exec"]:
    log("EXEC " + " ".join(argv))
    sys.exit(99)
if argv[:1] != ["app-server"]:
    print("fake codex: unexpected argv " + " ".join(argv), file=sys.stderr)
    sys.exit(9)
if "--help" in argv:
    print("fake codex app-server")
    sys.exit(0)
if argv[1:2] == ["generate-json-schema"]:
    out = argv[argv.index("--out") + 1]
    os.makedirs(os.path.join(out, "v2"), exist_ok=True)

    def methods(names):
        return {"oneOf": [{"properties": {"method": {"enum": [m]}}} for m in names]}

    with open(os.path.join(out, "ClientRequest.json"), "w") as f:
        json.dump(methods(REQUESTS), f)
    with open(os.path.join(out, "ServerNotification.json"), "w") as f:
        json.dump(methods(NOTIFICATIONS), f)
    for name, props in FIELDS.items():
        with open(os.path.join(out, name), "w") as f:
            json.dump({"properties": {p: {} for p in props}}, f)
    sys.exit(0)
if "--print-startup-config" in argv:
    print('{"appServerVersion":"9.9.9-fake-py"}')
    sys.exit(0)

# ---------------- 서버 본체 ----------------
log("spawn " + " ".join(argv))
conf = {}
for i, a in enumerate(argv):
    if a == "-c" and i + 1 < len(argv):
        k, _, v = argv[i + 1].partition("=")
        conf[k] = v.strip('"')
STATE_FILE = os.path.join(STATE, "threads.json")
opt_out = set()


def load():
    try:
        with open(STATE_FILE, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {"seq": 0, "turnSeq": 0, "threads": {}}


def save(s):
    with open(STATE_FILE, "w", encoding="utf-8") as f:
        json.dump(s, f)


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def notify(method, params):
    if method not in opt_out:
        send({"method": method, "params": params})


def thread_view(tid, t):
    return {"id": tid, "ephemeral": False, "cliVersion": "9.9.9-fake-py", "cwd": t["cwd"], "createdAt": 0, "updatedAt": 0,
            "modelProvider": "openai", "preview": "", "projectId": "p", "sessionId": tid, "source": "appServer",
            "status": {"type": "idle"}, "turns": []}


def thread_response(tid, t, p):
    response = {"thread": thread_view(tid, t), "model": p.get("model"), "modelProvider": "openai", "approvalPolicy": p.get("approvalPolicy"),
            "approvalsReviewer": "user", "cwd": p.get("cwd"), "sandbox": SANDBOX.get(p.get("sandbox")),
            "reasoningEffort": conf.get("model_reasoning_effort")}
    if "settings_tier" in SCENARIO:
        response["serviceTier"] = "flex"
    elif "settings_tier_null" in SCENARIO:
        response["serviceTier"] = None
    elif "settings_tier_none" not in SCENARIO and "service_tier" in conf:
        response["serviceTier"] = conf["service_tier"]
    return response


def effective():
    def flag(k, default):
        return default if k not in conf else conf[k] == "true"
    agents = None if "agents.enabled" not in conf else conf["agents.enabled"] == "true"
    return {"agents": agents, "multi_agent": flag("features.multi_agent", True), "multi_agent_v2": flag("features.multi_agent_v2", False)}


def run_turn(rid, p):
    s = load()
    s["turnSeq"] += 1
    n = s["turnSeq"]
    turn_id = "turn-%d" % n
    tid = p["threadId"]
    reply_file = os.path.join(STATE, "reply-default.txt")
    reply = open(reply_file, encoding="utf-8").read() if os.path.exists(reply_file) else '{"ok":true}'
    text = "".join(i.get("text", "") for i in p.get("input", []))
    user_item = {"type": "userMessage", "id": "u-%d" % n, "clientId": p.get("clientUserMessageId"), "content": [{"type": "text", "text": text}]}
    agent_item = {"type": "agentMessage", "id": "m-%d" % n, "text": reply, "phase": "final_answer"}
    s["threads"][tid]["turns"].append({"id": turn_id, "status": "inProgress", "items": [user_item]})
    save(s)
    log("rpc turn/start thread=%s turn=%s model=%s" % (tid, turn_id, p.get("model")))

    def record(status):
        cur = load()
        th = cur["threads"][tid]
        th["turns"][-1] = {"id": turn_id, "status": status, "items": [user_item, agent_item]}
        save(cur)

    def turn(status):
        return {"id": turn_id, "status": status, "items": [], "itemsView": "notLoaded"}

    send({"id": rid, "result": {"turn": turn("inProgress")}})
    notify("turn/started", {"threadId": tid, "turn": turn("inProgress")})
    if "crash_after_turn_started" in SCENARIO:
        record("completed")
        sys.exit(7)
    usage = {"inputTokens": 600, "cachedInputTokens": 100, "cacheWriteInputTokens": 0, "outputTokens": 20,
             "reasoningOutputTokens": 5, "totalTokens": 620}
    cur = load()
    th = cur["threads"][tid]
    total = {k: th["total"].get(k, 0) + v for k, v in usage.items()}
    th["total"] = total
    save(cur)
    notify("thread/tokenUsage/updated", {"threadId": tid, "turnId": turn_id, "tokenUsage": {"total": total, "last": usage, "modelContextWindow": 400000}})
    notify("item/completed", {"threadId": tid, "turnId": turn_id, "completedAtMs": 1, "item": agent_item})
    record("completed")
    notify("turn/completed", {"threadId": tid, "turn": turn("completed")})


def hooks_data(cwds):
    data = []
    for cwd in cwds:
        src = os.path.join(cwd, ".codex", "hooks.json")
        data.append({"cwd": cwd, "warnings": [], "errors": [], "hooks": [{
            "key": src + ":pre_tool_use:0:0", "eventName": "preToolUse", "command": "bash .codex/hooks/worker_guard.sh", "matcher": None,
            "timeoutSec": 10, "statusMessage": None, "additionalContextLimit": None, "pluginId": None, "environmentId": None,
            "isManaged": False, "handlerType": "command", "async": False, "sourcePath": src, "source": "project", "displayOrder": 1,
            "enabled": True, "currentHash": "sha256:fake", "trustStatus": "trusted"}]})
    return data


for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    p = msg.get("params") or {}
    method = msg.get("method")
    mid = msg.get("id")
    if method is None:
        log("approval-response " + json.dumps(msg.get("result", msg.get("error"))))
        continue
    wire({"request": msg})
    if method == "initialize":
        opt_out = set((p.get("capabilities") or {}).get("optOutNotificationMethods") or [])
        log("rpc initialize client=%s" % (p.get("clientInfo") or {}).get("name"))
        send({"id": mid, "result": {"userAgent": "fake-py", "codexHome": "/nonexistent", "platformFamily": "unix", "platformOs": "macos"}})
    elif method == "initialized":
        log("rpc initialized")
    elif method == "thread/start":
        s = load()
        s["seq"] += 1
        tid = "thr-%d" % s["seq"]
        s["threads"][tid] = {"cwd": p.get("cwd"), "model": p.get("model"), "turns": [], "total": {}, "archived": False}
        save(s)
        log("rpc thread/start thread=%s cwd=%s" % (tid, p.get("cwd")))
        notify("thread/started", {"thread": thread_view(tid, s["threads"][tid])})
        send({"id": mid, "result": thread_response(tid, s["threads"][tid], p)})
    elif method == "thread/resume":
        s = load()
        t = s["threads"].get(p.get("threadId"))
        log("rpc thread/resume thread=%s" % p.get("threadId"))
        if not t or t.get("archived"):
            send({"id": mid, "error": {"code": -32600, "message": "thread not resumable: %s" % p.get("threadId")}})
        else:
            send({"id": mid, "result": thread_response(p["threadId"], t, p)})
    elif method in ("thread/archive", "thread/unarchive"):
        s = load()
        t = s["threads"].get(p.get("threadId"))
        want = method == "thread/archive"
        log("rpc %s thread=%s" % (method, p.get("threadId")))
        if not t or bool(t.get("archived")) == want:
            send({"id": mid, "error": {"code": -32600, "message": "no rollout found for thread id %s" % p.get("threadId")}})
        else:
            t["archived"] = want
            save(s)
            send({"id": mid, "result": {} if want else {"thread": thread_view(p["threadId"], t)}})
    elif method == "turn/start":
        run_turn(mid, p)
    elif method == "turn/interrupt":
        log("rpc turn/interrupt thread=%s turn=%s" % (p.get("threadId"), p.get("turnId")))
        send({"id": mid, "result": {}})
    elif method == "config/read":
        log("rpc config/read cwd=%s" % p.get("cwd"))
        e = effective()
        send({"id": mid, "result": {"config": {"agents": {"enabled": e["agents"], "max_depth": 2},
                                               "features": {"multi_agent": e["multi_agent"], "multi_agent_v2": e["multi_agent_v2"]}}}})
    elif method == "experimentalFeature/list":
        log("rpc experimentalFeature/list thread=%s" % p.get("threadId", "-"))
        e = effective()
        send({"id": mid, "result": {"nextCursor": None, "data": [
            {"name": "multi_agent", "stage": "deprecated", "enabled": e["multi_agent"], "defaultEnabled": True},
            {"name": "multi_agent_v2", "stage": "stable", "enabled": e["multi_agent_v2"], "defaultEnabled": False}]}})
    elif method == "hooks/list":
        log("rpc hooks/list thread=%s cwds=%s" % (p.get("threadId", "-"), ",".join(p.get("cwds") or []) or "-"))
        if p.get("threadId"):
            cwds = [load()["threads"].get(p["threadId"], {}).get("cwd") or os.getcwd()]
        else:
            cwds = p.get("cwds") or [os.getcwd()]
        send({"id": mid, "result": {"data": hooks_data(cwds)}})
    elif method == "thread/read":
        s = load()
        log("rpc thread/read thread=%s" % p.get("threadId"))
        t = s["threads"].get(p.get("threadId"))
        if t:
            send({"id": mid, "result": {"thread": thread_view(p["threadId"], t)}})
        else:
            send({"id": mid, "error": {"code": -32600, "message": "thread not found"}})
    elif method == "thread/turns/list":
        s = load()
        log("rpc thread/turns/list thread=%s" % p.get("threadId"))
        turns = [{"id": t["id"], "status": t["status"], "items": [], "itemsView": "notLoaded"}
                 for t in (s["threads"].get(p.get("threadId")) or {}).get("turns", [])]
        send({"id": mid, "result": {"data": list(reversed(turns)), "nextCursor": None}})
    elif method == "thread/items/list":
        s = load()
        log("rpc thread/items/list thread=%s turn=%s" % (p.get("threadId"), p.get("turnId")))
        turn = next((t for t in (s["threads"].get(p.get("threadId")) or {}).get("turns", []) if t["id"] == p.get("turnId")), None)
        items = [{"turnId": p.get("turnId"), "item": item} for item in (turn or {}).get("items", [])]
        send({"id": mid, "result": {"data": items, "nextCursor": None}})
    else:
        log("rpc %s (unsupported)" % method)
        if mid is not None:
            send({"id": mid, "error": {"code": -32601, "message": "method not found: %s" % method}})
