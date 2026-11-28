# Shared by seed and check: Immich's API as the admin of a fresh test install (test data only).
import json, os, secrets, struct, time, urllib.request, uuid, zlib

BASE = 'http://localhost:2283/api'
STATE = 'tests/.seed.json'        # the test admin's login and the seeded asset (for check)
EMAIL = 'labseed@example.invalid'

def call(path, data=None, method=None, headers=None, raw=False):
    h = {'Accept': 'application/json', **(headers or {})}
    if isinstance(data, (dict, list)):
        data = json.dumps(data).encode(); h['Content-Type'] = 'application/json'
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=h)
    with urllib.request.urlopen(req, timeout=60) as r:
        body = r.read()
        return body if raw else (json.loads(body) if body else None)

def token(password):
    return {'Authorization': 'Bearer ' + call('/auth/login', {'email': EMAIL, 'password': password})['accessToken']}

def png(seed):
    """A small, valid 16x16 PNG whose pixels depend on the seed (test data)."""
    rows = b''.join(b'\x00' + bytes((seed * 7 + x * 13 + y * 29) % 256 for x in range(48)) for y in range(16))
    chunk = lambda t, d: struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 16, 16, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b''))

def wait_ready(timeout=300):
    end = time.time() + timeout
    while time.time() < end:
        try:
            if call('/server/ping').get('res') == 'pong': return
        except Exception: pass
        time.sleep(5)
    raise SystemExit('immich not ready')
