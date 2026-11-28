#!/usr/bin/env python3
"""Offline tests of services/paperless-ngx/ai-proxy/ai_proxy.py against a fake upstream server.
Run: python3 -W error tests/paperless-ngx/ai_proxy_test.py"""
import http.client, importlib.util, json, os, threading, unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("ai_proxy", os.path.join(here, "..", "..", "services", "paperless-ngx", "ai-proxy", "ai_proxy.py"))
ap = importlib.util.module_from_spec(spec); spec.loader.exec_module(ap)

TOOL = {"type": "function", "function": {"name": "DocumentClassifierSchema", "parameters": {
    "type": "object", "properties": {"title": {"type": "string"}}, "required": ["title"]}}}
OTHER = {"type": "function", "function": {"name": "Other", "parameters": {"type": "object"}}}
MSGS = [{"role": "user", "content": "classify"}]


class Upstream(BaseHTTPRequestHandler):
    """Records each request; answers by what the test set in Upstream.answer."""
    protocol_version = "HTTP/1.1"
    seen, answer = [], None

    def log_message(self, *a): pass

    def do_GET(self): self.handle_any(None)

    def do_POST(self):
        self.handle_any(self.rfile.read(int(self.headers.get("Content-Length") or 0)))

    def handle_any(self, raw):
        Upstream.seen.append({"path": self.path, "body": json.loads(raw) if raw else None, "auth": self.headers.get("Authorization")})
        code, ctype, data = Upstream.answer
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)


def chat(content):
    return (200, "application/json", json.dumps({"choices": [{"index": 0, "finish_reason": "stop",
            "message": {"role": "assistant", "content": content}}]}).encode())


class Proxy(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.up = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        threading.Thread(target=cls.up.serve_forever, daemon=True).start()
        cls.px = ThreadingHTTPServer(("127.0.0.1", 0), ap.Handler)
        threading.Thread(target=cls.px.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        for s in (cls.up, cls.px): s.shutdown(); s.server_close()

    def setUp(self):
        Upstream.seen.clear()
        ap.UPSTREAM, ap.MODE = f"http://127.0.0.1:{self.up.server_port}/v1", "schema"

    def post(self, body, path="/v1/chat/completions"):
        c = http.client.HTTPConnection("127.0.0.1", self.px.server_port, timeout=10)
        c.request("POST", path, body=json.dumps(body), headers={"Content-Type": "application/json", "Authorization": "Bearer k"})
        r = c.getresponse(); data = r.read(); c.close()
        return r.status, data

    def test_a_forced_tool_becomes_a_schema_request_and_comes_back_as_its_call(self):
        Upstream.answer = chat('{"title": "Receipt"}')
        code, data = self.post({"model": "m", "messages": MSGS, "tools": [TOOL], "tool_choice": "required", "parallel_tool_calls": True})
        self.assertEqual(code, 200)
        sent = Upstream.seen[0]
        self.assertEqual(sent["path"], "/v1/chat/completions"); self.assertEqual(sent["auth"], "Bearer k")
        for k in ("tools", "tool_choice", "parallel_tool_calls"): self.assertNotIn(k, sent["body"])
        rf = sent["body"]["response_format"]
        self.assertEqual(rf["type"], "json_schema"); self.assertEqual(rf["json_schema"]["name"], "DocumentClassifierSchema")
        self.assertEqual(rf["json_schema"]["schema"], TOOL["function"]["parameters"])
        c = json.loads(data)["choices"][0]
        self.assertEqual(c["finish_reason"], "tool_calls"); self.assertIsNone(c["message"]["content"])
        call = c["message"]["tool_calls"][0]
        self.assertEqual(call["function"], {"name": "DocumentClassifierSchema", "arguments": '{"title": "Receipt"}'})
        self.assertEqual(call["type"], "function"); self.assertTrue(call["id"].startswith("call_"))

    def test_a_named_tool_picks_that_tool(self):
        Upstream.answer = chat("{}")
        self.post({"model": "m", "messages": MSGS, "tools": [OTHER, TOOL],
                   "tool_choice": {"type": "function", "function": {"name": "DocumentClassifierSchema"}}})
        self.assertEqual(Upstream.seen[0]["body"]["response_format"]["json_schema"]["name"], "DocumentClassifierSchema")

    def test_what_is_not_a_single_forced_tool_passes_unchanged(self):
        Upstream.answer = chat("hi")
        for body in ({"model": "m", "messages": MSGS},
                     {"model": "m", "messages": MSGS, "tools": [TOOL], "tool_choice": "auto"},
                     {"model": "m", "messages": MSGS, "tools": [TOOL, OTHER], "tool_choice": "required"}):
            Upstream.seen.clear()
            code, data = self.post(body)
            self.assertEqual((code, Upstream.seen[0]["body"]), (200, body))
            self.assertEqual(json.loads(data)["choices"][0]["message"]["content"], "hi")

    def test_native_mode_passes_a_forced_tool_unchanged(self):
        ap.MODE = "native"; Upstream.answer = chat("x")
        body = {"model": "m", "messages": MSGS, "tools": [TOOL], "tool_choice": "required"}
        self.post(body)
        self.assertEqual(Upstream.seen[0]["body"], body)

    def test_streaming_passes_through_whole(self):
        sse = b"".join(b'data: {"choices":[{"delta":{"content":"%d"}}]}\n\n' % i for i in range(200)) + b"data: [DONE]\n\n"
        Upstream.answer = (200, "text/event-stream", sse)
        code, data = self.post({"model": "m", "messages": MSGS, "stream": True, "tools": [TOOL], "tool_choice": "required"})
        self.assertEqual((code, data), (200, sse))
        self.assertIn("tools", Upstream.seen[0]["body"])          # streamed: never translated

    def test_upstream_errors_keep_their_status(self):
        Upstream.answer = (400, "application/json", b'{"error":{"code":"bad"}}')
        self.assertEqual(self.post({"model": "m", "messages": MSGS, "tools": [TOOL], "tool_choice": "required"}),
                         (400, b'{"error":{"code":"bad"}}'))

    def test_a_schema_answer_that_is_not_json_is_a_502(self):
        Upstream.answer = chat("not json")
        code, data = self.post({"model": "m", "messages": MSGS, "tools": [TOOL], "tool_choice": "required"})
        self.assertEqual(code, 502); self.assertIn(b"no JSON", data)

    def test_get_paths_map_onto_the_upstream_endpoint(self):
        Upstream.answer = (200, "application/json", b'{"data":[]}')
        c = http.client.HTTPConnection("127.0.0.1", self.px.server_port, timeout=10)
        c.request("GET", "/v1/models"); r = c.getresponse(); r.read(); c.close()
        self.assertEqual((r.status, Upstream.seen[0]["path"]), (200, "/v1/models"))

    def test_health_and_no_upstream(self):
        ap.UPSTREAM = ""
        c = http.client.HTTPConnection("127.0.0.1", self.px.server_port, timeout=10)
        c.request("GET", "/healthz"); r = c.getresponse(); r.read()
        self.assertEqual(r.status, 200)
        c.request("POST", "/v1/chat/completions", body="{}"); r = c.getresponse(); body = r.read(); c.close()
        self.assertEqual(r.status, 503); self.assertIn(b"no AI server set", body)
        self.assertEqual(Upstream.seen, [])

    def test_an_unreachable_upstream_is_a_502(self):
        ap.UPSTREAM = "http://127.0.0.1:1/v1"
        code, data = self.post({"model": "m", "messages": MSGS})
        self.assertEqual(code, 502); self.assertIn(b"upstream", data)


if __name__ == "__main__":
    unittest.main(verbosity=1)
