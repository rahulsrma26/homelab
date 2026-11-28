#!/usr/bin/env python3
"""report: the facts for n8n's daily report, read-only from Prometheus, Loki and Forgejo.

GET  /healthz                 ok
GET  /report?hours=24         {facts, text, prompt, must_mention, empty}: the facts, the plain
                              report, the model's prompt, what a reworded report must still name
POST /archive {date, text}    keeps a sent report as REPORTS_DIR/<date>.md
GET  /reports, /reports/<date>.md
Standard library only. Every source is optional: one that doesn't answer becomes a line in the
report instead of a failure.
"""
import datetime as dt
import http.server
import json
import os
import pathlib
import re
import time
import urllib.parse
import urllib.request

PROM = os.environ.get('PROMETHEUS_URL', '').rstrip('/')
LOKI = os.environ.get('LOKI_URL', '').rstrip('/')
FORGEJO = os.environ.get('FORGEJO_URL', '').rstrip('/')
REPOS = os.environ.get('FORGEJO_REPOS', '').split()
REPORTS = pathlib.Path(os.environ.get('REPORTS_DIR', '/data/reports'))
TITLE = os.environ.get('REPORT_TITLE', 'Homelab')
CAPS = {'Needs you': None, 'Done': 6, 'FYI': 10}  # lines per section (≤ ~20 in all); Needs you never cut
ERRORISH = r'(?i)\b(error|errors|failed|failure|fatal|panic|segfault|oom[- ]?kill\w*|critical|exception)\b'
# lines that say they're only info or debug don't count, whatever words they contain (e.g. Loki's
# own log of a query that searches for "error")
NOT_ERROR = r'(?i)(level=(info|debug|trace)\b|"level":"(info|debug|trace)"|\[(INF|DBG|VRB)\]|\b(INFO|DEBUG):)'
SPIKE_FACTOR, SPIKE_MIN = 3, 50   # a host's error-like lines: ≥ 3× its daily average and ≥ 50 lines


def get(url, params=None, timeout=90):
    if params:
        url += ('&' if '?' in url else '?') + urllib.parse.urlencode(params)
    with urllib.request.urlopen(urllib.request.Request(url, headers={'Accept': 'application/json'}),
                                timeout=timeout) as r:
        return json.loads(r.read())


def prom(query, at):
    return get(PROM + '/api/v1/query', {'query': query, 'time': at})['data']['result']


def prom_range(query, start, end, step=60):
    return get(PROM + '/api/v1/query_range', {'query': query, 'start': start, 'end': end, 'step': step})['data']['result']


def loki(query, at):
    return get(LOKI + '/loki/api/v1/query', {'query': query, 'time': int(at * 1e9)})['data']['result']


def loki_lines(query, start, end, limit):
    r = get(LOKI + '/loki/api/v1/query_range', {'query': query, 'start': int(start * 1e9), 'end': int(end * 1e9),
                                                'limit': limit, 'direction': 'backward'}, timeout=60)
    return [(s['stream'], v[1]) for s in r['data']['result'] for v in s['values']]


def loki_log(query, start, end, limit):
    """[(ts, host, line)], oldest first (a host's lines come in several streams)"""
    r = get(LOKI + '/loki/api/v1/query_range', {'query': query, 'start': int(start * 1e9), 'end': int(end * 1e9),
                                                'limit': limit, 'direction': 'backward'}, timeout=60)
    return sorted((int(v[0]) / 1e9, s['stream'].get('host', '?'), v[1]) for s in r['data']['result'] for v in s['values'])


# vzdump's lines in the hosts' journal (pvescheduler for the nightly jobs)
BACKUP_LOG = '{job="journal"} |~ `starting new backup job|Backup of VM [0-9]+|Backup job (finished|failed)`'
BACKUP_RE = re.compile(r'(starting new backup job)|Starting Backup of VM (\d+)|Finished Backup of VM (\d+)|'
                       r'Backup of VM (\d+) failed - (.*)|Backup job (finished with errors|finished successfully|failed - (.*))')


def backups(entries):
    """Per host: the guests backed up and failed (a guest's last attempt counts), jobs that failed outright, a job still running."""
    hosts = {}
    for _, host, line in sorted(entries):
        m = BACKUP_RE.search(line)
        if not m:
            continue
        b = hosts.setdefault(host, {'host': host, 'guests': set(), 'ok': set(), 'failed': {}, 'job_failed': [], 'running': False})
        if m[1]:
            b['running'] = True
        elif m[2]:
            b['guests'].add(m[2])
        elif m[3]:
            b['guests'].add(m[3]); b['ok'].add(m[3]); b['failed'].pop(m[3], None)
        elif m[4]:
            b['guests'].add(m[4]); b['ok'].discard(m[4]); b['failed'][m[4]] = m[5].strip()[:120]
        else:
            b['running'] = False
            if m[7] is not None:
                b['job_failed'].append(m[7].strip()[:120])
    return [{**b, 'guests': len(b['guests']), 'ok': len(b['ok'])} for _, b in sorted(hosts.items())]


def hhmm(ts):
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime('%H:%M')


def duration(minutes):
    minutes = int(round(minutes))
    if minutes < 60:
        return f'{minutes} min'
    if minutes < 48 * 60:
        return f'{minutes / 60:.1f} h'.replace('.0 h', ' h')
    return f'{minutes / 1440:.0f} d'


PATTERN_RULES = [
    (re.compile(r'\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b', re.I), '<uuid>'),
    (re.compile(r'\b\d{1,3}(\.\d{1,3}){3}(:\d+)?\b'), '<ip>'),
    (re.compile(r'\b\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:?\d\d)?\b'), '<time>'),
    (re.compile(r'\b(0x)?[0-9a-f]{12,}\b', re.I), '<hex>'),
    (re.compile(r'/dev/(sd[a-z]+|nvme\d+n\d+|nvme\d+|vd[a-z]+|md\d+|dm-\d+)(p?\d+)?\b'), '/dev/<disk>'),
    (re.compile(r'\d+(\.\d+)?'), '#'),
]


def pattern(line):
    """A log line with what varies (ids, addresses, times, numbers) folded, so repeats group."""
    p = line.strip()
    for rx, sub in PATTERN_RULES:
        p = rx.sub(sub, p)
    return re.sub(r'\s+', ' ', p)[:160]


def collect(hours, now):
    start = now - hours * 3600
    f = {'window': {'hours': hours, 'start': start, 'end': now}, 'unreachable': []}

    if PROM:
        try:
            alerts = {}
            for s in prom_range('ALERTS{alertstate="firing",alertname!="Watchdog"}', start, now, 60):
                m = s['metric']
                key = (m.get('alertname', '?'), m.get('instance') or m.get('name') or m.get('host') or m.get('vmid') or '')
                ts = [float(t) for t, _ in s['values']]
                a = alerts.setdefault(key, {'alertname': key[0], 'instance': key[1], 'severity': m.get('severity', ''),
                                            'first': ts[0], 'last': ts[-1], 'minutes': 0})
                a['first'], a['last'] = min(a['first'], ts[0]), max(a['last'], ts[-1])
                a['minutes'] += len(ts)
            for a in alerts.values():
                a['now'] = a['last'] >= now - 120
            f['alerts'] = sorted(alerts.values(), key=lambda a: (a['severity'] != 'critical', a['alertname'], a['instance']))
            boots = prom(f'max by (instance, job) (node_boot_time_seconds) and on (instance) '
                         f'(max by (instance) (changes(node_boot_time_seconds[{hours}h])) > 0)', now)
            f['reboots'] = sorted(({'instance': r['metric'].get('instance', '?'), 'at': float(r['value'][1]),
                                    'host': r['metric'].get('job') == 'proxmox-node-exporters'} for r in boots),
                                  key=lambda r: (r['at'], not r['host']))
            # gpu-switch: a GPU VM parked while a spare had its GPUs (its restart isn't a reboot)
            f['parks'] = []
            for s in prom_range('gpu_switch_parked', start, now, 60):
                m, ts = s['metric'], sorted(float(t) for t, _ in s['values'])
                spare = m.get('spare', '?')
                info = prom(f'pve_guest_info{{id=~"(qemu|lxc)/{spare}"}}', now)
                spare_name = (info[0]['metric'].get('name') if info else '') or f'VM {spare}'
                begin = prev = ts[0]
                for t in ts[1:] + [None]:
                    if t is None or t - prev > 180:      # a gap: one park ended
                        f['parks'].append({'instance': m.get('name') or m.get('vmid', '?'), 'spare': spare_name,
                                           'from': begin, 'to': prev, 'now': prev >= now - 120})
                        if t is not None: begin = t
                    if t is not None: prev = t
            f['parks'].sort(key=lambda p: p['from'])
            fill = prom('topk(1, max by (instance, mountpoint) (100 * (1 - node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs|fuse.*|nfs.*"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs|fuse.*|nfs.*"})))', now)
            f['fullest'] = [{'instance': r['metric'].get('instance'), 'mountpoint': r['metric'].get('mountpoint'),
                             'percent': round(float(r['value'][1]))} for r in fill]
            hot = prom(f'topk(1, max by (instance, device) (max_over_time(smartctl_device_temperature{{temperature_type="current"}}[{hours}h])))', now)
            f['hottest'] = [{'instance': r['metric'].get('instance'), 'device': r['metric'].get('device'),
                             'celsius': round(float(r['value'][1]))} for r in hot]
            promo = prom(f'max(changes(gatekeeper_record_seq{{stage="main"}}[{hours}h]))', now)
            f['promotions'] = int(float(promo[0]['value'][1])) if promo else 0
            f['updates_available'] = sorted({r['metric'].get('service') or r['metric'].get('instance', '?')
                                             for r in prom('labber_service_update_available == 1', now)})
            f['security_pending'] = sorted({r['metric'].get('instance', '?') for r in prom('labber_security_updates_pending > 0', now)})
            f['reboot_required'] = sorted({r['metric'].get('instance', '?') for r in prom('labber_reboot_required == 1', now)})
            # the maintenance queue: prepared updates ready for you, and what sync waits on
            f['ready'] = sorted(({'service': r['metric'].get('service', '?'), 'guest': r['metric'].get('instance', '?'),
                                  'since': float(r['metric'].get('since') or 0)} for r in prom('labber_sync_ready == 1', now)),
                                key=lambda r: r['since'])
            f['waiting'] = sorted(({'service': r['metric'].get('service', '?'), 'guest': r['metric'].get('instance', '?'),
                                    'why': r['metric'].get('why', '')} for r in prom('labber_sync_waiting == 1', now)),
                                  key=lambda w: (w['guest'], w['service']))
        except Exception as e:  # noqa: BLE001 (any failure of a source is reported, not raised)
            f['unreachable'].append(f'Prometheus ({type(e).__name__})')

    if LOKI:
        try:
            sel = f'{{job=~"journal|docker"}} |~ `{ERRORISH}` !~ `{NOT_ERROR}`'
            today = {r['metric'].get('host', '?'): float(r['value'][1])
                     for r in loki(f'sum by (host) (count_over_time({sel} [{hours}h]))', now)}
            # the usual: the average of the 7 days before, one day per query (one 7-day query is too
            # heavy for Loki behind its proxy's 60 s limit; a day takes ~6 s)
            days, before = 0, {}
            for d in range(1, 8):
                try:
                    rows = loki(f'sum by (host) (count_over_time({sel} [24h] offset {d * 24}h))', now - (hours - 24) * 3600)
                except Exception:  # noqa: BLE001 (a missing day only makes the average rougher)
                    continue
                days += 1
                for r in rows:
                    before[r['metric'].get('host', '?')] = before.get(r['metric'].get('host', '?'), 0) + float(r['value'][1])
            before = {h: n / max(days, 1) for h, n in before.items()}
            f['log_spikes'] = sorted(
                ({'host': h, 'today': int(n), 'usual': int(before.get(h, 0))} for h, n in today.items()
                 if n >= SPIKE_MIN and n >= SPIKE_FACTOR * max(before.get(h, 0), 1)),
                key=lambda s: -s['today'])
            groups, per_host = {}, {}
            for stream, line in loki_lines(sel, start, now, 3000):
                p, host = pattern(line), stream.get('host', '?')
                g = groups.setdefault(p, {'count': 0, 'hosts': set(), 'example': line.strip()[:200]})
                g['count'] += 1
                g['hosts'].add(host)
                per_host.setdefault(host, {}).setdefault(p, [0, line.strip()[:200]])[0] += 1
            for s in f['log_spikes']:              # each spike with its host's most frequent error line
                top = max(per_host.get(s['host'], {}).values(), default=None, key=lambda v: v[0])
                if top:
                    s['top'], s['example'] = top[0], top[1]
            f['log_patterns'] = [{'pattern': p, 'count': g['count'], 'hosts': sorted(g['hosts']), 'example': g['example']}
                                 for p, g in sorted(groups.items(), key=lambda kv: -kv[1]['count'])[:5]]
        except Exception as e:  # noqa: BLE001
            f['unreachable'].append(f'Loki ({type(e).__name__})')
        try:
            f['backups'] = backups(loki_log(BACKUP_LOG, start, now, 5000))
            failed = sorted({i for b in f['backups'] for i in b['failed']})
            names = {}
            if failed and PROM:
                for r in prom(f'pve_guest_info{{id=~"(qemu|lxc)/({"|".join(failed)})"}}', now):
                    names[r['metric'].get('id', '/').split('/')[-1]] = r['metric'].get('name', '')
            for b in f['backups']:
                b['failed'] = [{'vmid': i, 'name': names.get(i, ''), 'why': w} for i, w in sorted(b['failed'].items())]
        except Exception as e:  # noqa: BLE001
            f['unreachable'].append(f'Loki backups ({type(e).__name__})')

    if FORGEJO and REPOS:
        f['prs'] = {'merged': [], 'opened': []}
        for repo in REPOS:
            try:
                for p in get(f'{FORGEJO}/api/v1/repos/{repo}/pulls', {'state': 'all', 'sort': 'recentupdate', 'limit': 50}):
                    name = repo.split('/')[-1]
                    merged = p.get('merged_at')
                    if merged and _ts(merged) >= start:
                        f['prs']['merged'].append(f"{name} #{p['number']}")
                    elif _ts(p['created_at']) >= start and p['state'] == 'open':
                        f['prs']['opened'].append(f"{name} #{p['number']}")
            except Exception as e:  # noqa: BLE001
                f['unreachable'].append(f'Forgejo {repo} ({type(e).__name__})')
    return f


def _ts(iso):
    return dt.datetime.fromisoformat(iso.replace('Z', '+00:00')).timestamp()


def sections(f):
    """The report as three lists of lines (Needs you · Done · FYI), facts only."""
    need, done, fyi = [], [], []
    for a in f.get('alerts', []):
        if a['now'] and a['severity'] in ('critical', 'warning'):
            need.append(f"{a['alertname']}: {a['instance']} (firing {duration(a['minutes'])})")
    for s in f.get('log_spikes', []):
        line = f"Logs: {s['host']} logged {s['today'] // max(s['usual'], 1)}× its usual errors ({s['today']} vs ~{s['usual']}/day)"
        if s.get('example'):
            line += f", most often ({s['top']}×): {s['example'][:90]}"
        need.append(line)
    for r in f.get('ready', []):
        age = f" for {duration((f['window']['end'] - r['since']) / 60)}" if r['since'] else ''
        need.append(f"Ready to deploy: {r['service']} on {r['guest']} (prepared, waiting{age})")
    if f.get('security_pending'):
        need.append('Security updates waiting: ' + ', '.join(f['security_pending']))
    for b in f.get('backups', []):
        if b['failed']:
            need.append(f"Backups failed on {b['host']}: " + '; '.join(
                f"{g['name'] + ' (' + g['vmid'] + ')' if g['name'] else 'VM ' + g['vmid']}: {g['why']}" for g in b['failed']))
        for why in b['job_failed']:
            need.append(f"Backup job failed on {b['host']}: {why}")
    for u in f.get('unreachable', []):
        need.append(f"The report couldn't read {u}")
    if f.get('promotions'):
        done.append(f"{f['promotions']} release{'s' * (f['promotions'] != 1)} promoted to main")
    merged = f.get('prs', {}).get('merged', [])
    if merged:
        done.append(f"{len(merged)} PR{'s' * (len(merged) != 1)} merged ({', '.join(merged[:6])}{', …' if len(merged) > 6 else ''})")
    ran = [b for b in f.get('backups', []) if b['guests']]
    if ran:
        done.append('Backups: ' + ', '.join(f"{b['host']} {b['ok']}/{b['guests']}" + (' (running)' if b['running'] else '')
                                            for b in ran))
    # a host's reboot takes its guests with it: one line for the host and the guests that came up
    # within 15 minutes after it
    reboots, folded = f.get('reboots', []), set()
    parks = f.get('parks', [])
    def parked_then(r):   # a GPU VM coming back from a park (within 15 min of its end) didn't reboot
        return any(p['instance'] == r['instance'] and p['from'] <= r['at'] <= p['to'] + 900 for p in parks)
    reboots = [r for r in reboots if not parked_then(r)]
    for h in (r for r in reboots if r['host']):
        guests = [g for g in reboots if not g['host'] and h['at'] - 60 <= g['at'] <= h['at'] + 900]
        folded.update(g['instance'] for g in guests)
        done.append(f"{h['instance']} rebooted {hhmm(h['at'])}" + (f" ({len(guests)} guests with it)" if guests else ''))
    for g in reboots:
        if not g['host'] and g['instance'] not in folded:
            done.append(f"{g['instance']} rebooted {hhmm(g['at'])}")
    went = {}
    for a in f.get('alerts', []):
        if not a['now'] and a['severity'] in ('critical', 'warning'):
            went.setdefault(a['alertname'], []).append(a)
    for name, items in sorted(went.items(), key=lambda kv: -len(kv[1])):
        fyi.append(f"{name} came and went: " + ', '.join(
            f"{a['instance']} {duration(a['minutes'])} at {hhmm(a['first'])}" for a in items[:4])
            + (f', +{len(items) - 4} more' if len(items) > 4 else ''))
    infos = [a for a in f.get('alerts', []) if a['now'] and a['severity'] not in ('critical', 'warning')]
    if infos:
        names = {}
        for a in infos:
            names[a['alertname']] = names.get(a['alertname'], 0) + 1
        fyi.append('Notes: ' + ', '.join(f'{n} ×{c}' if c > 1 else n for n, c in sorted(names.items())))
    for p in parks:
        span = f"since {hhmm(p['from'])}" if p['now'] else \
            f"{hhmm(p['from'])}–{hhmm(p['to'] + 60)} ({duration((p['to'] + 60 - p['from']) / 60)})"
        fyi.append(f"{p['instance']} parked for {p['spare']} {span}")
    waits = {}
    for w in f.get('waiting', []):                  # one line per reason (it's the same text each time)
        waits.setdefault(w['why'].split(' (')[0] or 'waiting', []).append(f"{w['service']} on {w['guest']}")
    for why, items in waits.items():
        fyi.append(f"Sync waits ({why}): {', '.join(items)}")
    opened = f.get('prs', {}).get('opened', [])
    if opened:
        fyi.append(f"Open PRs from today: {', '.join(opened[:6])}")
    for p in f.get('log_patterns', [])[:1]:        # a spiking host shows its own top line above
        fyi.append(f"Top error line ({p['count']}×, {', '.join(p['hosts'][:3])}): {p['example'][:120]}")
    extra = []
    if f.get('hottest'):
        h = f['hottest'][0]; extra.append(f"hottest disk {h['instance']} {h['device']} {h['celsius']} °C")
    if f.get('fullest'):
        d = f['fullest'][0]; extra.append(f"fullest {d['instance']} {d['mountpoint']} {d['percent']} %")
    if extra:
        line = ' · '.join(extra)
        fyi.append(line[0].upper() + line[1:])
    return need, done, fyi


def render(f, need, done, fyi):
    day = dt.datetime.fromtimestamp(f['window']['end'], dt.timezone.utc).strftime('%a %d %b')
    out = [f"{TITLE}, {day} (last {f['window']['hours']} h)"]
    for title, lines in (('Needs you', need), ('Done', done), ('FYI', fyi)):
        if not lines:
            continue
        cap = CAPS[title]
        keep = lines if cap is None or len(lines) <= cap else lines[:cap - 1]
        out.append(title)
        out += [f'• {line}' for line in keep]
        if len(keep) < len(lines):
            out.append(f'• … and {len(lines) - len(keep)} more')
    return '\n'.join(out)[:3900]                      # Telegram's limit is 4096


def report(hours=24, now=None):
    now = now or time.time()
    f = collect(hours, now)
    need, done, fyi = sections(f)
    text = render(f, need, done, fyi)
    must = [a['alertname'] for a in f.get('alerts', []) if a['now'] and a['severity'] in ('critical', 'warning')]
    must += [s['host'] for s in f.get('log_spikes', [])]
    must += [r['service'] for r in f.get('ready', [])]
    must += [b['host'] for b in f.get('backups', []) if b['failed'] or b['job_failed']]
    must += f.get('security_pending', [])
    must += [g['name'] or f"VM {g['vmid']}" for b in f.get('backups', []) for g in b['failed']]   # never a bare number
    prompt = [
        {'role': 'system', 'content': (
            'You rewrite a homelab status report for a Telegram chat. Keep its exact shape: the title line, '
            'then the sections "Needs you", "Done", "FYI" (only those present), each item one line starting "• ". '
            'Plain text, no Markdown. Keep every name, number and time exactly. Add nothing, drop nothing from '
            '"Needs you"; you may merge or shorten FYI lines. At most 20 item lines. Answer with the report only.')},
        {'role': 'user', 'content': text},
    ]
    return {'facts': f, 'text': text, 'prompt': prompt, 'must_mention': sorted(set(must)),
            'empty': not (need or done or fyi)}


class Handler(http.server.BaseHTTPRequestHandler):
    def _send(self, code, body, ctype='application/json'):
        data = body if isinstance(body, bytes) else (json.dumps(body, default=list) if ctype == 'application/json' else body).encode()
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):  # noqa: N802
        u = urllib.parse.urlparse(self.path)
        if u.path == '/healthz':
            return self._send(200, {'ok': True})
        if u.path == '/report':
            hours = int(urllib.parse.parse_qs(u.query).get('hours', ['24'])[0])
            return self._send(200, report(max(1, min(hours, 24 * 7))))
        if u.path == '/reports':
            return self._send(200, sorted(p.name for p in REPORTS.glob('*.md')))
        m = re.fullmatch(r'/reports/(\d{4}-\d\d-\d\d)\.md', u.path)
        if m and (REPORTS / f'{m[1]}.md').is_file():
            return self._send(200, (REPORTS / f'{m[1]}.md').read_bytes(), 'text/markdown; charset=utf-8')
        self._send(404, {'error': 'not found'})

    def do_POST(self):  # noqa: N802
        if self.path != '/archive':
            return self._send(404, {'error': 'not found'})
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))) or b'{}')
        date = str(body.get('date', ''))
        if not re.fullmatch(r'\d{4}-\d\d-\d\d', date) or not isinstance(body.get('text'), str):
            return self._send(400, {'error': 'date (YYYY-MM-DD) and text required'})
        REPORTS.mkdir(parents=True, exist_ok=True)
        (REPORTS / f'{date}.md').write_text(body['text'] + '\n')
        self._send(200, {'saved': f'{date}.md'})

    def log_message(self, fmt, *args):  # one short line per request, no bodies
        print(f'{self.command} {self.path.split("?")[0]} {args[1] if len(args) > 1 else ""}', flush=True)


if __name__ == '__main__':
    port = int(os.environ.get('PORT', '8099'))
    print(f'report: listening on :{port}', flush=True)
    http.server.ThreadingHTTPServer(('', port), Handler).serve_forever()
