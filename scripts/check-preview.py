"""Measure six browser panel transitions in the Debug chat demo on macOS."""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer


class Page(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(b"<title>Preview test</title><h1>Preview</h1>")


def check():
    root = Path(__file__).resolve().parents[1]
    app = root / os.getenv("STUDIO_BUILD_DIR", "build") / "Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio"
    with tempfile.TemporaryDirectory() as folder, HTTPServer(("127.0.0.1", 0), Page) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        args = [app, "-StudioDemo", "YES", "-StudioSelectProject", "YES", "-StudioDemoFolder", folder,
                "-StudioMode", "agents", "-StudioOpenTask", "Task sources: GitHub issues",
                "-StudioDemoRun", "live", "-StudioDemoSteps", "8", "-StudioTestPreview", "YES",
                "-StudioPreviewTestPort", str(server.server_port)]
        with tempfile.TemporaryFile() as log, subprocess.Popen(args, stderr=log, stdout=log) as process:
            try:
                for _ in range(60):
                    time.sleep(0.5)
                    result = re.search(rb"^preview-result (.*)\n", os.pread(log.fileno(), 1048576, 0), re.M)
                    if result:
                        print(result[1].decode())
                        if not re.search(rb"frames=[1-9]\d* .*loaded=true closed=true", result[1]):
                            raise RuntimeError("Missing display callbacks, page load or panel close")
                        return
                    if process.poll() is not None:
                        raise RuntimeError("Preview demo exited early")
                raise TimeoutError("Preview demo did not finish")
            finally:
                process.terminate()
                server.shutdown()


if __name__ == "__main__":
    check()
