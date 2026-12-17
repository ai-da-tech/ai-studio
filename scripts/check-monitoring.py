"""Exercise the built-in MCP servers over stdio with a loopback HTTP fixture."""
import json
import os
from pathlib import Path
import select
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlsplit

root = Path(__file__).resolve().parents[1]
binary = root / os.getenv("STUDIO_BUILD_DIR", "build") / "Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio"
query = 'a+b & tag="пример"'


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        valid = (url.path == self.server.route and
                 parse_qs(url.query).get("query") == [query] and
                 self.headers.get("Authorization") == "Bearer fixture")
        self.send_response(200 if valid else 400)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"marker":"fixture-ok"}' if valid else b'{"error":"bad request"}')


def check(server, tool, route):
    service = tool.split("_")[0]
    server.route = route
    env = dict(os.environ, SENTRY_ORGANIZATION="test-org")
    env[service.upper() + "_URL"] = f"http://127.0.0.1:{server.server_port}"
    env[service.upper() + "_TOKEN"] = "fixture"
    with subprocess.Popen([binary, "mcp", service], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, bufsize=0) as process:
        def request(number, method, params):
            message = dict(jsonrpc="2.0", method=method, params=params)
            if number:
                message["id"] = number
            process.stdin.write((json.dumps(message) + "\n").encode())
            if not number:
                return
            if not select.select([process.stdout], [], [], 10)[0]:
                raise TimeoutError(method)
            reply = json.loads(process.stdout.readline())
            if reply.get("id") != number or "result" not in reply:
                raise RuntimeError(reply)
            return reply["result"]

        try:
            request(1, "initialize", dict(protocolVersion="2025-06-18", capabilities={},
                                          clientInfo=dict(name="check", version="1")))
            request(None, "notifications/initialized", {})
            tools = request(2, "tools/list", {})["tools"]
            if not any(t["name"] == tool and t["annotations"]["readOnlyHint"] for t in tools):
                raise RuntimeError(tool)
            result = request(3, "tools/call", dict(name=tool, arguments=dict(query=query)))
            if result.get("isError") or "fixture-ok" not in json.dumps(result["content"]):
                raise RuntimeError(result)
            print(tool, "OK")
        finally:
            process.kill()


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            check(server, "prometheus_query", "/api/v1/query")
            check(server, "grafana_dashboards", "/api/search")
            check(server, "sentry_issues", "/api/0/organizations/test-org/issues/")
        finally:
            server.shutdown()
