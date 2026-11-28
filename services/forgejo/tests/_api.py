# Shared by seed and check: Forgejo's API as a test admin (run from the service folder).
import base64, json, os, secrets, subprocess, time, urllib.request

def env():
    e = {}
    for line in open('.env'):
        if '=' in line and not line.lstrip().startswith('#'):
            k, v = line.rstrip('\n').split('=', 1); e[k] = v.strip().strip("'\"")
    return e

E = env()
BASE = f"http://localhost:{E.get('HTTP_PORT', '3002')}/api/v1"
STATE = 'tests/.seed.json'     # the test admin's login, written by seed for check (test data only)
USER = 'labseed'

def login():
    if not os.path.exists(STATE):
        pw = 'Ls-' + secrets.token_hex(12)
        subprocess.run(['docker', 'compose', 'exec', '-T', '-u', 'git', 'forgejo', 'forgejo', 'admin', 'user', 'create',
                        '--admin', '--username', USER, '--password', pw, '--email', 'labseed@example.invalid',
                        '--must-change-password=false'], check=True, capture_output=True)
        json.dump({'password': pw}, open(STATE, 'w'))
    return json.load(open(STATE))['password']

def call(path, data=None, method=None):
    auth = 'Basic ' + base64.b64encode(f"{USER}:{login()}".encode()).decode()
    h = {'Authorization': auth, 'Accept': 'application/json', 'Content-Type': 'application/json'}
    req = urllib.request.Request(BASE + path, data=json.dumps(data).encode() if data is not None else None,
                                 headers=h, method=method)
    with urllib.request.urlopen(req, timeout=30) as r:
        body = r.read()
        try: return json.loads(body) if body else None
        except ValueError: return body.decode()

def wait_ready(timeout=300):
    end = time.time() + timeout
    while time.time() < end:
        try:
            with urllib.request.urlopen(BASE.rsplit('/api', 1)[0] + '/api/healthz', timeout=5): return
        except Exception: time.sleep(5)
    raise SystemExit('forgejo not ready')
