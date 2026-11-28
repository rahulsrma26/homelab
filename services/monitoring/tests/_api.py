# Shared by seed and check: the stack's APIs on the test install (test data only).
import base64, json, time, urllib.parse, urllib.request

def env():
    e = {}
    for line in open('.env'):
        if '=' in line and not line.lstrip().startswith('#'):
            k, v = line.rstrip('\n').split('=', 1); e[k] = v.strip().strip("'\"")
    return e

E = env()
STATE = 'tests/.seed.json'       # when the seed ran (for check)
GRAFANA = 'http://localhost:3000'
PROM = 'http://localhost:9090'
LOKI = 'http://localhost:3100'
INFLUX = 'http://localhost:8086'

def call(url, data=None, method=None, headers=None):
    h = {'Accept': 'application/json', **(headers or {})}
    req = urllib.request.Request(url, data=data, method=method, headers=h)
    with urllib.request.urlopen(req, timeout=30) as r:
        body = r.read()
        try: return json.loads(body) if body else None
        except ValueError: return body.decode()

def grafana(path, data=None, method=None):
    auth = 'Basic ' + base64.b64encode(f"admin:{E['GRAFANA_ADMIN_PASSWORD']}".encode()).decode()
    return call(GRAFANA + path, json.dumps(data).encode() if data is not None else None, method,
                {'Authorization': auth, 'Content-Type': 'application/json'})

def influx(path, data=None, ctype='text/plain; charset=utf-8'):
    return call(INFLUX + path, data, 'POST' if data is not None else None,
                {'Authorization': f"Token {E['INFLUXDB_ADMIN_TOKEN']}", 'Content-Type': ctype, 'Accept': 'application/csv'})

def prom_query(q, at):
    return call(PROM + '/api/v1/query?' + urllib.parse.urlencode({'query': q, 'time': at}))['data']['result']

def wait_ready(timeout=300):
    end = time.time() + timeout
    for url in (GRAFANA + '/api/health', PROM + '/-/ready', LOKI + '/ready', INFLUX + '/health'):
        while True:
            try: call(url); break
            except Exception:
                if time.time() > end: raise SystemExit(f'not ready: {url}')
                time.sleep(5)
