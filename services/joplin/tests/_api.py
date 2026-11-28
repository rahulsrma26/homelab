# Shared by seed and check: Joplin Server's API as its default admin of a fresh install (test data only).
import json, time, urllib.request

def env():
    e = {}
    for line in open('.env'):
        if '=' in line and not line.lstrip().startswith('#'):
            k, v = line.rstrip('\n').split('=', 1); e[k] = v.strip().strip("'\"")
    return e

E = env()
BASE = f"http://localhost:{E.get('PORT', '22300')}"
ITEM = '/api/items/root:/labseed-note.md:/content'
BODY = b'labseed quokka: a note written before the upgrade\n'

def request(path, data=None, method=None, headers=None):
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=headers or {})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read()

def session():
    body = json.dumps({'email': 'admin@localhost', 'password': 'admin'}).encode()
    sid = json.loads(request('/api/sessions', body, 'POST', {'Content-Type': 'application/json'}))['id']
    return {'X-API-AUTH': sid}

def wait_ready(timeout=300):
    end = time.time() + timeout
    while time.time() < end:
        try: request('/api/ping'); return
        except Exception: time.sleep(5)
    raise SystemExit('joplin not ready')
