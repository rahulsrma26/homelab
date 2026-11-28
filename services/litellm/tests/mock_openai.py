"""CI only: a stand-in OpenAI server. Chat answers name the model asked for; embeddings are fixed."""
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def reply(self, body):
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.reply({"status": "ok"})

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        model = req.get("model", "")
        if self.path.endswith("/embeddings"):
            self.reply({"object": "list", "model": model, "usage": {"prompt_tokens": 1, "total_tokens": 1},
                        "data": [{"object": "embedding", "index": 0, "embedding": [0.1, 0.2, 0.3]}]})
            return
        self.reply({"id": "mock", "object": "chat.completion", "created": 0, "model": model,
                    "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
                    "choices": [{"index": 0, "finish_reason": "stop",
                                 "message": {"role": "assistant", "content": f"mock answered {model}"}}]})

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("0.0.0.0", 4000), Handler).serve_forever()
