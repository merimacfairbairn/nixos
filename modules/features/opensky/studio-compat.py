#!/usr/bin/python3 -I
"""studio-compat: let Opensky's "MonstarX Studio" local route use a plain llama-server.

Opensky 0.8.0 has two kinds of local vision routes:
  * Ollama / MonstarX Studio (app/local-vision.js): compact prompts, 120 s timeout, and
    "point to X" can only draw a label -- a guessed position never becomes a click;
  * "OpenAI-compatible API" (custom): the full cloud tool loop, 90 s timeout, and small
    models answer "point to X" with clicks (the approval prompt then has to catch them).
The Studio route speaks plain OpenAI Chat Completions, which llama-server serves, but Opensky
only accepts a server whose /v1/models entry says owned_by "monstarx-studio". This loopback
proxy forwards everything to llama-server and changes two things: it rewrites that owned_by field,
and it adds Opensky's own {answer, steps} JSON schema (the `format` Opensky sends Ollama) as
llama-server's response_format to screen requests, so a 2B model always returns valid steps.

usage: studio-compat.py [LISTEN_PORT [UPSTREAM_PORT]]  (defaults 8094 -> 8093; loopback only)
Opensky then needs OPENSKY_STUDIO_PORT=<LISTEN_PORT> (set by opensky-local).
"""
import http.client
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LISTEN = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("STUDIO_SHIM_PORT", 8094))
UPSTREAM = int(sys.argv[2]) if len(sys.argv) > 2 else int(os.environ.get("VISION_PORT", 8093))
HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade",
       "proxy-authorization", "proxy-authenticate", "host", "content-length"}


SCHEMA_FILE = os.environ.get("STUDIO_SHIM_SCHEMA") or os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "local-format.json")
try:
    with open(SCHEMA_FILE) as f:
        SCHEMA = json.load(f)
except (OSError, ValueError):
    SCHEMA = None


def constrain(body):
    """Opensky sends Ollama its {answer, steps} JSON schema as `format`, but the Studio route
    relies on the model to write valid JSON, which a 2B model often doesn't ("didn't return valid
    JSON"). For screen requests that aren't point requests (those use max_tokens 80 and expect
    "[x,y]"), add the same schema as llama-server's response_format, so output is always valid.
    local-format.json is generated from the installed Opensky's app/commands.js."""
    if SCHEMA is None:
        return body
    try:
        req = json.loads(body)
    except ValueError:
        return body
    msgs = req.get("messages") or []
    last = msgs[-1] if msgs else {}
    has_image = isinstance(last.get("content"), list) and any(
        isinstance(p, dict) and p.get("type") == "image_url" for p in last["content"])
    if has_image and req.get("max_tokens") != 80 and "response_format" not in req:
        req["response_format"] = {"type": "json_schema",
                                  "json_schema": {"name": "opensky_steps", "schema": SCHEMA}}
        return json.dumps(req).encode()
    return body


class Proxy(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # one short line per request in the journal
        sys.stderr.write("%s %s\n" % (self.command, self.path))

    def forward(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        if body and self.command == "POST" and self.path.rstrip("/").endswith("/chat/completions"):
            body = constrain(body)
        up = http.client.HTTPConnection("127.0.0.1", UPSTREAM, timeout=900)
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        try:
            up.request(self.command, self.path, body=body, headers=headers)
            res = up.getresponse()
        except OSError as e:
            msg = json.dumps({"error": "llama-server unreachable: %s" % e}).encode()
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            self.wfile.write(msg)
            return
        if self.command == "GET" and self.path.split("?")[0].rstrip("/") in ("/v1/models", "/models"):
            data = res.read()
            try:
                doc = json.loads(data)
                for m in doc.get("data", []):
                    m["owned_by"] = "monstarx-studio"
                data = json.dumps(doc).encode()
            except ValueError:
                pass
            self.send_response(res.status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        self.send_response(res.status)
        for k, v in res.getheaders():
            if k.lower() not in HOP:
                self.send_header(k, v)
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        while True:
            chunk = res.read1(65536) if hasattr(res, "read1") else res.read(65536)
            if not chunk:
                break
            self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
            self.wfile.flush()
        self.wfile.write(b"0\r\n\r\n")

    do_GET = do_POST = do_DELETE = do_PUT = forward


if __name__ == "__main__":
    ThreadingHTTPServer.daemon_threads = True
    srv = ThreadingHTTPServer(("127.0.0.1", LISTEN), Proxy)
    sys.stderr.write("studio-compat: 127.0.0.1:%d -> llama-server 127.0.0.1:%d\n" % (LISTEN, UPSTREAM))
    srv.serve_forever()
