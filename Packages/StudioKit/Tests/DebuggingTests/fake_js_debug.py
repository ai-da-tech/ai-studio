"""A stand-in for js-debug's DAP server, for tests: the first connection's launch asks the client to start a
child session with startDebugging; the child gets the breakpoints, stops at the first one and answers the
stack, variables and evaluation. The root session refuses those, so a test sees they reach the child."""
import json
import socket
import sys
import threading

state = {"root_type": None}


def serve(conn):
    buffer = b""
    seq = [0]
    lock = threading.Lock()
    lines = []

    def send(message):
        with lock:
            seq[0] += 1
            message["seq"] = seq[0]
            body = json.dumps(message).encode()
            conn.sendall(b"Content-Length: %d\r\n\r\n" % len(body) + body)

    def reply(request, body=None, success=True, message=None):
        response = {"type": "response", "request_seq": request["seq"], "command": request["command"], "success": success}
        if body is not None:
            response["body"] = body
        if message:
            response["message"] = message
        send(response)

    child = False
    while True:
        while b"\r\n\r\n" not in buffer:
            data = conn.recv(65536)
            if not data:
                return
            buffer += data
        header, buffer = buffer.split(b"\r\n\r\n", 1)
        length = int(header.split(b":")[1])
        while len(buffer) < length:
            buffer += conn.recv(65536)
        message, buffer = json.loads(buffer[:length]), buffer[length:]
        if message["type"] != "request":
            continue
        command, arguments = message["command"], message.get("arguments", {})
        if command == "initialize":
            reply(message, {"supportsConfigurationDoneRequest": True})
        elif command == "launch":
            if arguments.get("holdLaunch"):
                print("launch pending", flush=True)
                continue
            child = "__pendingTargetId" in arguments
            if not child:
                state["root_type"] = arguments.get("type")
                send({"type": "request", "command": "startDebugging",
                      "arguments": {"request": "launch", "configuration": {"type": "pwa-node", "__pendingTargetId": "t1"}}})
            send({"type": "event", "event": "initialized"})
            reply(message)
        elif command == "setBreakpoints":
            if child:
                lines[:] = arguments.get("lines", [])
            reply(message, {"breakpoints": [{"verified": child, "line": line} for line in arguments.get("lines", [])]})
        elif command == "configurationDone":
            reply(message)
            if child:
                send({"type": "event", "event": "stopped", "body": {"reason": "breakpoint", "threadId": 1}})
        elif command == "disconnect":
            reply(message)
            send({"type": "event", "event": "terminated"})
            return
        elif not child:
            reply(message, success=False, message="the root session has no program")
        elif command == "threads":
            reply(message, {"threads": [{"id": 1, "name": "main"}]})
        elif command == "stackTrace":
            reply(message, {"stackFrames": [{"id": 10, "name": "handler", "source": {"path": "/app/index.ts"},
                                             "line": lines[0] if lines else 0, "column": 1}]})
        elif command == "scopes":
            reply(message, {"scopes": [{"name": "Local", "variablesReference": 5, "expensive": False}]})
        elif command == "variables":
            reply(message, {"variables": [{"name": "total", "value": "42", "type": "number", "variablesReference": 0}]})
        elif command == "evaluate":
            expression = arguments.get("expression")
            reply(message, {"result": state["root_type"] if expression == "rootType" else "84", "variablesReference": 0})
        elif command == "continue":
            reply(message, {"allThreadsContinued": True})
            send({"type": "event", "event": "terminated"})
        else:
            reply(message, success=False, message="unknown " + command)


server = socket.socket()
server.bind(("127.0.0.1", 0))
server.listen()
print("Debug server listening at 127.0.0.1:%d" % server.getsockname()[1], flush=True)
while True:
    connection, _ = server.accept()
    threading.Thread(target=serve, args=(connection,), daemon=True).start()
