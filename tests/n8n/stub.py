"""A stand-in for everything the daily report talks to (tests/n8n/run-daily-report.sh): Prometheus,
Loki and Forgejo with canned facts, an OpenAI-style model, and Telegram's Bot API, which records
what it was sent. POST /mode {"model": "good|drop|down", "facts": "busy|quiet"} switches behaviour;
GET /sent returns the recorded Telegram messages."""
import http.server
import json
import time

MODE = {'model': 'good', 'facts': 'busy'}
SENT = []


def prom(path, q):
    if MODE['facts'] == 'quiet':
        return []
    now = time.time()
    if 'ALERTS' in q:
        return [{'metric': {'alertname': 'HostDown', 'instance': 'stubhost', 'severity': 'critical'},
                 'values': [[now - 600 + 60 * i, '1'] for i in range(11)]}]
    if 'gatekeeper_record_seq' in q:
        return [{'metric': {}, 'value': [now, '2']}]
    return []


class H(http.server.BaseHTTPRequestHandler):
    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        return json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))) or b'{}')

    def do_GET(self):  # noqa: N802
        from urllib.parse import parse_qs, urlparse
        u = urlparse(self.path)
        q = parse_qs(u.query).get('query', [''])[0]
        if u.path.startswith('/api/v1/query'):
            return self.reply(200, {'status': 'success', 'data': {'resultType': 'matrix', 'result': prom(u.path, q)}})
        if u.path.startswith('/loki/api/v1/'):
            return self.reply(200, {'status': 'success', 'data': {'result': []}})
        if u.path.endswith('/pulls'):
            return self.reply(200, [])
        if u.path == '/sent':
            return self.reply(200, SENT)
        self.reply(404, {})

    def do_POST(self):  # noqa: N802
        b = self.body()
        if self.path == '/mode':
            MODE.update(b); SENT.clear(); return self.reply(200, MODE)
        if self.path == '/v1/chat/completions':
            if MODE['model'] == 'down':
                return self.reply(500, {'error': 'down'})
            text = b['messages'][-1]['content']
            if MODE['model'] == 'good':
                text += '\n• (worded by the model)'
            else:                                  # drops what needs you: must not be used
                text = text.split('\n')[0] + '\nAll quiet.'
            return self.reply(200, {'choices': [{'message': {'role': 'assistant', 'content': text}}]})
        if '/sendMessage' in self.path:
            SENT.append({'path': self.path, 'chat_id': b.get('chat_id'), 'text': b.get('text', '')})
            return self.reply(200, {'ok': True, 'result': {'message_id': len(SENT), 'chat': {'id': b.get('chat_id')}, 'text': b.get('text')}})
        self.reply(404, {})

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(('', 8000), H).serve_forever()
