# An ACP agent for tests: on a prompt it streams a message, reads a file, asks permission, runs a command in a
# terminal, writes a file and reports what it saw. JSON-RPC 2.0, one message per line.
import json, os, sys, time

next_id = 1000

def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()

def call(method, params):
    global next_id
    next_id += 1
    send({"jsonrpc": "2.0", "id": next_id, "method": method, "params": params})
    for line in sys.stdin:
        message = json.loads(line)
        if message.get("id") == next_id and "method" not in message:
            return message.get("result"), message.get("error")
    sys.exit(0)

def update(session, **fields):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session, "update": fields}})

print("a login shell's greeting")
sys.stdout.flush()
cwd = None
# FAKE_CONTINUE=resume or load: the agent can take up an earlier session that way.
can = os.environ.get("FAKE_CONTINUE", "")
for line in sys.stdin:
    message = json.loads(line)
    method, params, ident = message.get("method"), message.get("params", {}), message.get("id")
    if method == "initialize":
        capabilities = {"loadSession": can == "load"}
        if can == "resume":
            capabilities["sessionCapabilities"] = {"resume": {}}
        send({"jsonrpc": "2.0", "id": ident, "result": {"protocolVersion": 1, "agentCapabilities": capabilities,
              "agentInfo": {"name": "fake", "title": "Fake Agent", "version": "1.0"},
              "authMethods": [{"id": "api-key", "name": "API key", "description": "FAKE_API_KEY"}]}})
    elif method == "authenticate":
        send({"jsonrpc": "2.0", "id": ident, "result": {}})
    elif method == "session/new":
        cwd = params["cwd"]
        result = {"sessionId": "sess_1"}
        if os.getenv("FAKE_PROGRAM"):
            config = [{"type": "select", "id": "model", "category": "model", "name": "Model",
                       "currentValue": "one", "options": [{"value": x, "name": x} for x in ("one", "two")]}]
            result["configOptions"] = config
        send({"jsonrpc": "2.0", "id": ident, "result": result})
    elif method == "session/set_config_option":
        config[0]["currentValue"] = params["value"]
        send({"jsonrpc": "2.0", "id": ident, "result": {"configOptions": config}})
    elif method in ("session/resume", "session/load"):
        cwd = params["cwd"]
        if method == "session/load":
            # The history replayed before the answer, as ACP has it.
            update(params["sessionId"], sessionUpdate="agent_message_chunk", content={"type": "text", "text": "old answer"})
        send({"jsonrpc": "2.0", "id": ident, "result": {"modes": {"currentModeId": method, "availableModes": [{"id": method, "name": method}]}}})
    elif method == "session/prompt" and params["prompt"][0]["text"] == "release-running-terminal":
        session = params["sessionId"]
        term, _ = call("terminal/create", {"sessionId": session, "command": "sleep", "args": ["5"], "cwd": cwd})
        args = {"terminalId": term["terminalId"], "sessionId": session}
        send({"jsonrpc": "2.0", "id": 9001, "method": "terminal/wait_for_exit", "params": args})
        # A round trip lets the first request register before the release.
        call("terminal/output", args)
        send({"jsonrpc": "2.0", "id": 9002, "method": "terminal/release", "params": args})
        answers = {}
        for reply in sys.stdin:
            response = json.loads(reply)
            answers[response["id"]] = response.get("result")
            if 9001 in answers and 9002 in answers:
                break
        update(session, sessionUpdate="agent_message_chunk", content={"type": "text", "text": str(answers[9001]["exitCode"])})
        send({"jsonrpc": "2.0", "id": ident, "result": {"stopReason": "end_turn"}})
    elif method == "session/prompt" and params["prompt"][0]["text"] == "background":
        # Claude Code's way: a command left running, the turn ends; its result comes later in a turn of the agent's
        # own, which ends with what it cost.
        session = params["sessionId"]
        update(session, sessionUpdate="tool_call", toolCallId="b1", title="Terminal", kind="execute", status="pending",
               rawInput={"command": "sleep 1", "run_in_background": True}, _meta={"claudeCode": {"toolName": "Bash"}})
        update(session, sessionUpdate="tool_call_update", toolCallId="b1", status="completed", _meta={"claudeCode": {"toolName": "Bash"}})
        update(session, sessionUpdate="agent_message_chunk", content={"type": "text", "text": "started"})
        send({"jsonrpc": "2.0", "id": ident, "result": {"stopReason": "end_turn"}})
        time.sleep(0.3)
        update(session, sessionUpdate="usage_update", used=10, size=100)
        update(session, sessionUpdate="agent_message_chunk", content={"type": "text", "text": "finished"})
        update(session, sessionUpdate="usage_update", used=12, size=100, cost={"amount": 0.1, "currency": "USD"})
    elif method == "session/prompt":
        session = params["sessionId"]
        text = params["prompt"][0]["text"]
        update(session, sessionUpdate="agent_thought_chunk", content={"type": "text", "text": "thinking"})
        update(session, sessionUpdate="plan", entries=[{"content": "read", "priority": "high", "status": "in_progress"}])
        update(session, sessionUpdate="tool_call", toolCallId="t1", title="Read notes.txt", kind="read", status="in_progress")
        read, _ = call("fs/read_text_file", {"sessionId": session, "path": cwd + "/notes.txt", "line": 2, "limit": 1})
        update(session, sessionUpdate="tool_call_update", toolCallId="t1", status="completed")
        permission, _ = call("session/request_permission", {"sessionId": session,
            "toolCall": {"toolCallId": "t2", "title": "Run echo", "kind": "execute", "rawInput": {"command": "echo hi"}},
            "options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"}, {"optionId": "no", "name": "Reject", "kind": "reject_once"}]})
        chosen = permission["outcome"].get("optionId")
        ran = ""
        if chosen == "yes":
            terminal, _ = call("terminal/create", {"sessionId": session, "command": "echo", "args": ["from terminal"], "cwd": cwd})
            update(session, sessionUpdate="tool_call", toolCallId="t2", title="Terminal", kind="execute", status="in_progress",
                   rawInput={"command": "echo 'from terminal'", "description": "Say it"},
                   content=[{"type": "terminal", "terminalId": terminal["terminalId"]}])
            exit_status, _ = call("terminal/wait_for_exit", {"sessionId": session, "terminalId": terminal["terminalId"]})
            update(session, sessionUpdate="tool_call_update", toolCallId="t2", status="completed")
            output, _ = call("terminal/output", {"sessionId": session, "terminalId": terminal["terminalId"]})
            call("terminal/release", {"sessionId": session, "terminalId": terminal["terminalId"]})
            ran = output["output"].strip() + " / " + str(exit_status["exitCode"])
        call("fs/write_text_file", {"sessionId": session, "path": cwd + "/answer.txt", "content": "answered: " + text})
        update(session, sessionUpdate="tool_call", toolCallId="t3", title="Write answer.txt", kind="edit", status="completed",
               rawInput={"file_path": cwd + "/answer.txt", "content": "answered: " + text},
               content=[{"type": "diff", "path": cwd + "/answer.txt", "oldText": None, "newText": "answered: " + text}])
        update(session, sessionUpdate="agent_message_chunk", content={"type": "text", "text": "line2=" + read["content"] + "; "})
        update(session, sessionUpdate="agent_message_chunk", content={"type": "text", "text": "permission=" + str(chosen) + "; ran=" + ran})
        send({"jsonrpc": "2.0", "id": ident, "result": {"stopReason": "end_turn"}})
    elif method is not None and ident is not None:
        send({"jsonrpc": "2.0", "id": ident, "error": {"code": -32601, "message": "unknown"}})
