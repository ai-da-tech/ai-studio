#!/usr/bin/env python3
"""A stand-in for `codex app-server`, speaking its protocol as codex-rs/app-server-protocol's schema has it:
one JSON-RPC message per line, no "jsonrpc" member needed, server requests for approvals. It checks what the
client sends and tells in its answers what it got."""
import json
import sys
import threading
import time

lock = threading.Lock()
pending = {}
logged_in = False
routing_failures = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 0
thread_settings = {}


def send(message):
    with lock:
        sys.stdout.write(json.dumps(message) + "\n")
        sys.stdout.flush()


def notify(method, params):
    send({"method": method, "params": params})


def ask(request_id, method, params):
    """A server request; its answer comes back on the main loop."""
    event = threading.Event()
    pending[request_id] = [event, None]
    send({"id": request_id, "method": method, "params": params})
    event.wait(10)
    return pending.pop(request_id)[1]


interrupted = threading.Event()


def run_turn(thread_id, turn_id, text):
    turn = {"id": turn_id, "items": [], "status": "inProgress"}
    notify("turn/started", {"threadId": thread_id, "turn": turn})
    base = {"threadId": thread_id, "turnId": turn_id}
    if text == "usage after resume":
        last = {"inputTokens": 100, "cachedInputTokens": 80, "outputTokens": 5}
        for n in (1, 1, 2):
            total = {"inputTokens": 900000 + n * 100, "cachedInputTokens": 800000 + n * 80, "outputTokens": 5000 + n * 5}
            notify("thread/tokenUsage/updated", dict(base, tokenUsage={"total": total, "last": last}))
        notify("turn/completed", {"threadId": thread_id, "turn": dict(turn, status="completed")})
        return
    if text == "wait":
        interrupted.wait(10)
        notify("turn/completed", {"threadId": thread_id, "turn": dict(turn, status="interrupted")})
        return
    if text == "fail":
        notify("error", dict(base, error={"message": "Boom"}, willRetry=False))
        notify("turn/completed", {"threadId": thread_id, "turn": dict(turn, status="failed", error={"message": "Boom"})})
        return
    notify("item/reasoning/summaryTextDelta", dict(base, itemId="r1", summaryIndex=0, delta="thinking"))
    notify("turn/plan/updated", dict(base, plan=[{"step": "look", "status": "completed"}, {"step": "fix", "status": "inProgress"}]))
    command = {"type": "commandExecution", "id": "c1", "command": "make test", "commandActions": [], "cwd": "/w", "status": "inProgress"}
    notify("item/started", dict(base, item=command, startedAtMs=1))
    answer = ask("approve-1", "item/commandExecution/requestApproval",
                 dict(base, itemId="c1", startedAtMs=1, command="make test", cwd="/w", reason="runs the tests"))
    command_decision = answer["result"]["decision"]
    notify("item/commandExecution/outputDelta", dict(base, itemId="c1", delta="PASS\n"))
    notify("item/completed", dict(base, item=dict(command, status="completed" if command_decision == "accept" else "declined"), completedAtMs=2))
    change = {"type": "fileChange", "id": "f1", "status": "inProgress",
              "changes": [{"path": "/w/a.txt", "kind": {"type": "update"}, "diff": "-old\n+new"}]}
    notify("item/started", dict(base, item=change, startedAtMs=3))
    answer = ask(7, "item/fileChange/requestApproval", dict(base, itemId="f1", startedAtMs=3))
    file_decision = answer["result"]["decision"]
    notify("item/completed", dict(base, item=dict(change, status="completed" if file_decision == "accept" else "declined"), completedAtMs=4))
    for piece in ["command ", command_decision, ", file ", file_decision, ", ", json.dumps(thread_settings, sort_keys=True)]:
        notify("item/agentMessage/delta", dict(base, itemId="m1", delta=piece))
    notify("turn/completed", {"threadId": thread_id, "turn": dict(turn, status="completed")})


def main():
    global logged_in, thread_settings, routing_failures
    initialized = False
    for line in sys.stdin:
        message = json.loads(line)
        method = message.get("method")
        if method is None:
            entry = pending.get(message.get("id"))
            if entry:
                entry[1] = message
                entry[0].set()
            continue
        request_id = message.get("id")
        params = message.get("params") or {}
        if method == "initialize":
            assert params["clientInfo"]["name"], params
            send({"id": request_id, "result": {"userAgent": "fake_codex/0.174.0"}})
        elif method == "initialized":
            initialized = True
        elif not initialized:
            send({"id": request_id, "error": {"code": -32600, "message": "Not initialized"}})
        elif method == "account/read":
            if routing_failures:
                routing_failures -= 1
                send({"id": request_id, "error": {"code": -32603, "message": "workspace routing discovery failed"}})
                continue
            account = {"type": "apiKey"} if logged_in else None
            send({"id": request_id, "result": {"account": account, "requiresOpenaiAuth": True}})
        elif method == "account/login/start":
            logged_in = params.get("type") == "apiKey" and params.get("apiKey") == "sk-test"
            send({"id": request_id, "result": {"type": "apiKey"}})
        elif method == "thread/start":
            thread_settings = {k: params.get(k) for k in ("approvalPolicy", "sandbox", "cwd")}
            send({"id": request_id, "result": {"thread": {"id": "thread-1"}, "model": "gpt-5", "cwd": params.get("cwd")}})
        elif method == "thread/resume":
            if params.get("threadId") == "thread-1":
                thread_settings = {k: params.get(k) for k in ("approvalPolicy", "sandbox", "cwd")}
                send({"id": request_id, "result": {"thread": {"id": "thread-1"}, "model": "gpt-5", "cwd": params.get("cwd")}})
            else:
                send({"id": request_id, "error": {"code": -32600, "message": "no rollout found for thread id " + str(params.get("threadId"))}})
        elif method == "turn/start":
            text = params["input"][0]["text"]
            if text == "slow wait":
                # The turn's id comes late: Stop in the meantime has to wait for it.
                def late(request_id=request_id, thread_id=params["threadId"]):
                    time.sleep(0.6)
                    send({"id": request_id, "result": {"turn": {"id": "turn-wait", "items": [], "status": "inProgress"}}})
                    run_turn(thread_id, "turn-wait", "wait")
                threading.Thread(target=late, daemon=True).start()
                continue
            turn_id = "turn-wait" if text == "wait" else "turn-1"
            send({"id": request_id, "result": {"turn": {"id": turn_id, "items": [], "status": "inProgress"}}})
            threading.Thread(target=run_turn, args=(params["threadId"], turn_id, text), daemon=True).start()
        elif method == "turn/interrupt":
            assert params["turnId"] == "turn-wait", params
            interrupted.set()
            send({"id": request_id, "result": {}})
        else:
            send({"id": request_id, "error": {"code": -32601, "message": "Unknown " + method}})


main()
