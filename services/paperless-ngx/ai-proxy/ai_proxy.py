"""Paperless's built-in AI → an OpenAI-compatible server, with one translation.

Paperless forces its classification tool (tool_choice "required" or a named function). Some servers
refuse that but enforce a JSON schema (response_format json_schema). With FORCED_TOOLS=schema, such a
request (one tool, not streamed) is sent as a json_schema request built from the tool's parameters,
and the JSON answer comes back as that tool's call. Everything else passes through unchanged, also
streaming. FORCED_TOOLS=native (the default) passes everything through.

Settings (environment): UPSTREAM (the server's endpoint, e.g. http://host:8123/v1), FORCED_TOOLS
(native | schema), PORT (8080). Standard library only.
"""
import http.client, json, os, sys, urllib.parse, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM = os.environ.get("UPSTREAM", "").rstrip("/")
MODE = os.environ.get("FORCED_TOOLS", "native")
TIMEOUT = 900
HOP = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "te", "trailer", "upgrade", "host", "content-length"}


def forced_tool(body):
    """The tool a request forces, or None: tool_choice required with exactly one tool, or a named function."""
    if not isinstance(body, dict) or body.get("stream"):
        return None
    tools = [t for t in body.get("tools") or [] if isinstance(t, dict) and t.get("type") == "function"]
    tc = body.get("tool_choice")
    if tc == "required" and len(tools) == 1:
        return tools[0]["function"]
    if isinstance(tc, dict) and tc.get("type") == "function":
        name = (tc.get("function") or {}).get("name")
        return next((t["function"] for t in tools if t["function"].get("name") == name), None)
    return None


def to_schema_request(body, fn):
    out = {k: v for k, v in body.items() if k not in ("tools", "tool_choice", "parallel_tool_calls")}
    out["response_format"] = {"type": "json_schema", "json_schema": {
        "name": fn.get("name", "answer"), "schema": fn.get("parameters") or {"type": "object"}, "strict": True}}
    return out


def to_tool_response(resp, fn):
    """The schema answer as the forced tool's call (OpenAI chat completion shape)."""
    for c in resp.get("choices") or []:
        m = c.get("message") or {}
        args = m.get("content") or "{}"
        json.loads(args)                      # the schema guarantees JSON; anything else is an upstream fault
        m["tool_calls"] = [{"id": "call_" + uuid.uuid4().hex[:24], "type": "function",
                            "function": {"name": fn.get("name"), "arguments": args}}]
        m["content"] = None
        c["message"] = m
        c["finish_reason"] = "tool_calls"
    return resp


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("ai-proxy: " + (fmt % args) + "\n")

    def do_GET(self):
        if self.path == "/healthz":
            return self.reply(200, b'{"ok":true}', {"Content-Type": "application/json"})
        self.forward(None)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        self.forward(self.rfile.read(n) if n else b"")

    def reply(self, code, data, headers):
        self.send_response(code)
        for k, v in headers.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def forward(self, raw):
        if not UPSTREAM:
            return self.reply(503, b'{"error":{"message":"ai-proxy: no AI server set (PAPERLESS_AI_LLM_ENDPOINT)","type":"not_configured"}}',
                              {"Content-Type": "application/json"})
        fn = None
        if raw and MODE == "schema" and self.path.rstrip("/").endswith("/chat/completions"):
            try:
                body = json.loads(raw)
                fn = forced_tool(body)
                if fn:
                    raw = json.dumps(to_schema_request(body, fn)).encode()
                    self.log_message("forced tool %s → json_schema", fn.get("name"))
            except ValueError:
                fn = None                      # not JSON: the server answers it as it is
        u = urllib.parse.urlsplit(UPSTREAM)
        path = u.path + self.path[len("/v1"):] if self.path.startswith("/v1") and u.path.endswith("/v1") else u.path + self.path
        conn = (http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection)(u.netloc, timeout=TIMEOUT)
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        if raw is not None:
            headers["Content-Length"] = str(len(raw))
        try:
            conn.request(self.command, path, body=raw, headers=headers)
            r = conn.getresponse()
        except OSError as e:
            return self.reply(502, json.dumps({"error": {"message": f"ai-proxy: upstream {u.netloc}: {e}",
                                                         "type": "upstream_error"}}).encode(), {"Content-Type": "application/json"})
        rh = {k: v for k, v in r.getheaders() if k.lower() not in HOP}
        if fn and r.status == 200:
            data = r.read()
            try:
                data = json.dumps(to_tool_response(json.loads(data), fn)).encode()
            except ValueError as e:
                return self.reply(502, json.dumps({"error": {"message": f"ai-proxy: no JSON from the schema request: {e}",
                                                             "type": "upstream_error"}}).encode(), {"Content-Type": "application/json"})
            return self.reply(200, data, rh)
        # pass through, streamed as it comes (chunked to the client)
        self.send_response(r.status)
        for k, v in rh.items():
            self.send_header(k, v)
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        while True:
            chunk = r.read1(65536)
            if not chunk:
                break
            self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
            self.wfile.flush()
        self.wfile.write(b"0\r\n\r\n")
        conn.close()


def main():
    if MODE not in ("native", "schema"):
        sys.exit(f"ai-proxy: FORCED_TOOLS is native or schema, not {MODE!r}")
    port = int(os.environ.get("PORT", "8080"))
    print(f"ai-proxy: :{port} → {UPSTREAM or 'no AI server set: answers 503'} (forced tools: {MODE})", flush=True)
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()


if __name__ == "__main__":
    main()
