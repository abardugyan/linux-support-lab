"""Local read-only support queue API."""

import json
import logging
import os
import subprocess
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from uuid import uuid4

logging.basicConfig(format="%(asctime)s %(message)s", level=logging.INFO)


class QueueHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        request_id = uuid4().hex[:12]
        status, message = 200, {"status": "ok"}
        if self.path in ("/ready", "/tickets"):
            try:
                query = Path("queue.sql").read_text()
                result = subprocess.run(
                    ["psql", "-XAtw", "-v", "ON_ERROR_STOP=1", "-c", query],
                    capture_output=True, text=True, timeout=3, check=True,
                )
                tickets = json.loads(result.stdout)
                if self.path == "/tickets":
                    message = tickets
            except PermissionError:
                status, message = 503, {"error": "query_permission_denied"}
            except subprocess.TimeoutExpired:
                status, message = 503, {"error": "database_timeout"}
            except subprocess.CalledProcessError as error:
                reason = "database_unavailable" if error.returncode == 2 else "query_failed"
                status, message = 503, {"error": reason}
        elif self.path != "/live":
            status, message = 404, {"error": "unknown_route"}

        body = json.dumps(message).encode()
        logging.info("request_id=%s path=%s http=%d result=%s",
                     request_id, self.path, status, message.get("error", "ok"))
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("X-Request-ID", request_id)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", int(os.environ["LAB_PORT"])), QueueHandler) as server:
        server.serve_forever()
