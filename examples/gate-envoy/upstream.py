"""A sample API that knows nothing of approvals: it logs and echoes each request that reaches it."""
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self):
        body = self.rfile.read(int(self.headers.get("content-length") or 0))
        seen = {
            "reached": "upstream",
            "method": self.command,
            "path": self.path,
            "body": body.decode("utf-8", "replace"),
            "permitId": self.headers.get("agledger-permit-id"),
            "subject": self.headers.get("x-authenticated-subject"),
            "contentType": self.headers.get("content-type"),
        }
        print("UPSTREAM", json.dumps(seen))
        reply = json.dumps(seen).encode() + b"\n"
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(reply)))
        self.send_header("x-reached", "upstream")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(reply)

    do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = answer

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
