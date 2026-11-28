# Shared by seed and check: Termix's API with a test user (test data only).
import http.cookiejar, json, time, urllib.request

BASE = 'http://localhost:8080'
STATE = 'tests/.seed.json'

def call(path, data=None, opener=None):
    req = urllib.request.Request(BASE + path, data=json.dumps(data).encode() if data is not None else None,
                                 headers={'Content-Type': 'application/json', 'Accept': 'application/json'})
    with (opener or urllib.request.build_opener()).open(req, timeout=30) as r:
        return json.loads(r.read() or b'null')

def login(user, password):
    jar = http.cookiejar.CookieJar(); o = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    r = call('/users/login', {'username': user, 'password': password}, o)
    assert r.get('success') and any(c.name == 'jwt' for c in jar), f'login: {r}'
    return r

def wait_ready(timeout=300):
    end = time.time() + timeout
    while time.time() < end:
        try:
            if call('/health').get('status') == 'ok': return
        except Exception: pass
        time.sleep(3)
    raise SystemExit('termix not ready')
