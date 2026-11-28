"""A stand-in for Telegram's Bot API (tests/monitoring/run-telegram-format.sh): sendMessage with
parse_mode Markdown is refused like Telegram refuses it (400 "can't parse entities") when an
entity (_ * ` [) isn't closed; escaped ones (\\_) are plain text. GET /sent: what it accepted."""
import http.server, json, urllib.parse

SENT = []

def markdown_ok(text):
    i, open_ = 0, None
    while i < len(text):
        c = text[i]
        if c == '\\' and i + 1 < len(text) and text[i + 1] in '_*`[':
            i += 2; continue
        if open_ is None and c in '_*`':
            open_ = c
        elif open_ is not None and c == open_:
            open_ = None
        i += 1
    return open_ is None

class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        try: b = json.loads(raw)
        except ValueError: b = {k: v[0] for k, v in urllib.parse.parse_qs(raw.decode()).items()}
        text, mode = b.get('text', ''), b.get('parse_mode', '')
        if mode == 'Markdown' and not markdown_ok(text):
            out, code = {'ok': False, 'error_code': 400, 'description': "Bad Request: can't parse entities"}, 400
        else:
            SENT.append(text); out, code = {'ok': True, 'result': {'message_id': len(SENT)}}, 200
        data = json.dumps(out).encode()
        self.send_response(code); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        data = json.dumps(SENT).encode()
        self.send_response(200); self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
    def log_message(self, *a): pass

http.server.ThreadingHTTPServer(('', 8000), H).serve_forever()
