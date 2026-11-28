"""Unit tests of services/n8n/report/report.py: the facts it derives and the report it writes, with
Prometheus, Loki and Forgejo replaced by canned answers. Run: python3 -m unittest tests/n8n/test_report.py"""
import os
import re
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), '../../services/n8n/report'))
os.environ.update(PROMETHEUS_URL='http://prom', LOKI_URL='http://loki', FORGEJO_URL='http://git',
                  FORGEJO_REPOS='o/homelab')
import report  # noqa: E402

NOW = 1_800_000_000.0           # a fixed "now" (UTC)
H = 3600


def series(metric, values):
    return {'metric': metric, 'values': [[t, '1'] for t in values]}


PARK = series({'name': 'gpu-w680', 'vmid': '1064', 'spare': '2064'}, [NOW - 4 * H, NOW - 4 * H + 60])


def fake_prom_range(query, start, end, step=60):
    if 'gpu_switch_parked' in query:            # parked 2 min, 4 h ago, while VM 2064 had the GPUs
        return [PARK]
    assert 'ALERTS' in query
    return [
        # firing now for 2 h, critical
        series({'alertname': 'HostDown', 'instance': 'od01', 'severity': 'critical'},
               [NOW - 2 * H + 60 * i for i in range(121)]),
        # came and went: 10 min, 6 h ago
        series({'alertname': 'HostNotReporting', 'instance': 'gpu-w680', 'severity': 'warning'},
               [NOW - 6 * H + 60 * i for i in range(10)]),
        # an info note firing now (twice)
        series({'alertname': 'ServiceUpdateAvailable', 'instance': 'Apps', 'severity': 'info'}, [NOW - 60, NOW]),
        series({'alertname': 'ServiceUpdateAvailable', 'instance': 'Docs', 'severity': 'info'}, [NOW - 60, NOW]),
    ]


def fake_prom(query, at):
    if 'node_boot_time_seconds' in query:
        return [{'metric': {'instance': 'ms01', 'job': 'proxmox-node-exporters'}, 'value': [at, str(NOW - 3 * H)]},
                {'metric': {'instance': 'Frigate', 'job': 'guest-node-exporters'}, 'value': [at, str(NOW - 3 * H + 90)]},
                {'metric': {'instance': 'Apps', 'job': 'guest-node-exporters'}, 'value': [at, str(NOW - 20 * H)]},
                # back from its park: started again, not rebooted
                {'metric': {'instance': 'gpu-w680', 'job': 'guest-node-exporters'}, 'value': [at, str(NOW - 4 * H + 150)]}]
    if 'pve_guest_info' in query:
        ids = re.search(r'id=~"([^"]+)"', query)[1]
        return [{'metric': {'id': i, 'name': n}, 'value': [at, '1']}
                for i, n in (('qemu/2064', 'bazzite'), ('lxc/1012', 'docs')) if re.fullmatch(ids, i)]
    if 'node_filesystem' in query:
        return [{'metric': {'instance': 'od01', 'mountpoint': '/spool'}, 'value': [at, '71.4']}]
    if 'smartctl_device_temperature' in query:
        return [{'metric': {'instance': 'w680', 'device': 'sdl'}, 'value': [at, '41']}]
    if 'gatekeeper_record_seq' in query:
        return [{'metric': {}, 'value': [at, '3']}]
    if 'labber_sync_ready' in query:
        return [{'metric': {'instance': 'Traefik', 'service': 'traefik', 'since': str(NOW - 5 * 24 * H)}, 'value': [at, '1']}]
    if 'labber_sync_waiting' in query:
        why = 'not installed (sync never installs: a new service needs its settings from you)'
        return [{'metric': {'instance': 'Apps', 'service': 'homepage', 'why': why}, 'value': [at, '1']},
                {'metric': {'instance': 'Traefik', 'service': 'base-utils', 'why': why}, 'value': [at, '1']}]
    if 'labber_security_updates_pending' in query:
        return [{'metric': {'instance': 'FilesMs01'}, 'value': [at, '4']}]
    return []


def fake_loki(query, at):
    if 'offset' in query:                       # each of the 7 days before: w680 ~30, od01 ~100
        return [{'metric': {'host': 'w680'}, 'value': [at, '30']}, {'metric': {'host': 'od01'}, 'value': [at, '100']}]
    return [{'metric': {'host': 'w680'}, 'value': [at, '300']}, {'metric': {'host': 'od01'}, 'value': [at, '120']}]


def fake_loki_lines(query, start, end, limit):
    lines = [({'host': 'w680'}, f'Device: /dev/sd{c} [SAT], open() of ATA device failed: No such device') for c in 'abcdefgh']
    lines += [({'host': 'w680'}, f'job {n} failed after {n * 3}s') for n in range(3)]
    return lines


def vzdump(host, t, *lines):     # vzdump's journal lines, one a second from t
    return [(t + i, host, f'INFO: {l}' if not l.startswith('ERROR') else l) for i, l in enumerate(lines)]


BACKUPS_OK = (vzdump('od01', NOW - 18 * H, 'starting new backup job: vzdump --mode snapshot',
                     'Starting Backup of VM 1006 (lxc)', 'Finished Backup of VM 1006 (00:00:18)',
                     'Starting Backup of VM 1011 (lxc)', 'Finished Backup of VM 1011 (00:01:27)',
                     'Starting Backup of VM 1012 (lxc)', 'Finished Backup of VM 1012 (00:03:43)',
                     'Backup job finished successfully')
              + vzdump('ms01', NOW - 17 * H, 'starting new backup job: vzdump 1051 1054 --mode snapshot',
                       'Starting Backup of VM 1051 (lxc)', 'Finished Backup of VM 1051 (00:00:07)',
                       'Starting Backup of VM 1054 (qemu)', 'Finished Backup of VM 1054 (00:00:48)',
                       'Backup job finished successfully'))


def fake_loki_log(query, start, end, limit):
    return BACKUPS_OK


def fake_get(url, params=None, timeout=90):
    assert url == 'http://git/api/v1/repos/o/homelab/pulls'
    return [{'number': 7, 'state': 'closed', 'merged_at': '2027-01-15T07:00:00Z', 'created_at': '2027-01-14T07:00:00Z'},
            {'number': 8, 'state': 'open', 'merged_at': None, 'created_at': '2027-01-15T06:00:00Z'},
            {'number': 3, 'state': 'closed', 'merged_at': '2026-12-01T00:00:00Z', 'created_at': '2026-11-30T00:00:00Z'}]


def patched(**over):
    p = dict(prom_range=fake_prom_range, prom=fake_prom, loki=fake_loki, loki_lines=fake_loki_lines,
             loki_log=fake_loki_log, get=fake_get)
    p.update(over)
    return mock.patch.multiple(report, **p)


class Report(unittest.TestCase):
    def run_report(self, **over):
        with patched(**over):
            return report.report(24, now=NOW)

    def test_needs_you(self):
        r = self.run_report()
        need = r['text'].split('Needs you\n')[1].split('\nDone')[0]
        self.assertIn('• HostDown: od01 (firing 2 h)', need)
        self.assertIn('Logs: w680 logged 10× its usual errors (300 vs ~30/day)', need)
        self.assertIn('most often (8×): Device: /dev/sda [SAT], open() of ATA device failed', need)
        self.assertNotIn('od01 logged', need, 'od01 is only 1.2× its usual: no spike')
        self.assertIn('Security updates waiting: FilesMs01', need)
        self.assertIn('• Ready to deploy: traefik on Traefik (prepared, waiting for 5 d)', need)
        self.assertEqual(r['must_mention'], ['FilesMs01', 'HostDown', 'traefik', 'w680'], 'security updates name their guests too')
        self.assertFalse(r['empty'])

    def test_done_and_fyi(self):
        t = self.run_report()['text']
        self.assertIn('• 3 releases promoted to main', t)
        self.assertIn('• 1 PR merged (homelab #7)', t)
        self.assertIn('• ms01 rebooted 05:00 (1 guests with it)', t)
        self.assertIn('• Apps rebooted 12:00', t, 'a guest rebooting on its own stays its own line')
        self.assertNotIn('Frigate rebooted', t, 'a guest that rebooted with its host is folded into its line')
        self.assertIn('HostNotReporting came and went: gpu-w680 10 min at 02:00', t)
        self.assertIn('Notes: ServiceUpdateAvailable ×2', t)
        self.assertIn('Open PRs from today: homelab #8', t)
        self.assertIn('• Sync waits (not installed): homepage on Apps, base-utils on Traefik', t,
                      'one line per reason, without the explanation each one repeats')
        self.assertIn('• Backups: ms01 2/2, od01 3/3', t)
        self.assertIn('Hottest disk w680 sdl 41 °C · fullest od01 /spool 71 %', t)

    def test_a_park_is_not_a_reboot(self):
        t = self.run_report()['text']
        self.assertIn('• gpu-w680 parked for bazzite 04:00–04:02 (2 min)', t)
        self.assertNotIn('gpu-w680 rebooted', t, 'its start after the park is no reboot')
        still = series({'name': 'gpu-w680', 'vmid': '1064', 'spare': '2064'}, [NOW - 30 * 60 + 60 * i for i in range(31)])
        t = self.run_report(prom_range=lambda q, *a, **k: [still] if 'gpu_switch_parked' in q else fake_prom_range(q, *a))['text']
        self.assertIn('• gpu-w680 parked for bazzite since 07:30', t)

    def test_backups(self):
        log = (vzdump('od01', NOW - 18 * H, 'starting new backup job: vzdump --mode snapshot',
                      'Starting Backup of VM 1011 (lxc)', 'Finished Backup of VM 1011 (00:01:27)',
                      'Starting Backup of VM 1012 (lxc)',
                      "ERROR: Backup of VM 1012 failed - unable to open file '/x/1012.tmp' - Input/output error",
                      'Starting Backup of VM 1013 (lxc)', 'ERROR: Backup of VM 1013 failed - interrupted by signal',
                      'Backup job finished with errors')
               # 1013 again by hand later, fine now: backed up
               + vzdump('od01', NOW - 10 * H, 'starting new backup job: vzdump 1013', 'Starting Backup of VM 1013 (lxc)',
                        'Finished Backup of VM 1013 (00:00:40)', 'Backup job finished successfully')
               + vzdump('ms01', NOW - 17 * H, 'starting new backup job: vzdump 1051', 'Starting Backup of VM 1051 (lxc)',
                        'Finished Backup of VM 1051 (00:00:07)', 'Backup job finished successfully')
               # a later job that couldn't start any guest
               + vzdump('ms01', NOW - 9 * H, 'starting new backup job: vzdump 1051',
                        "ERROR: Backup job failed - could not activate storage 'pbs': no route to host"))
        r = self.run_report(loki_log=lambda *a, **k: sorted(log, key=lambda e: -e[0]))   # Loki answers newest first
        need = r['text'].split('Needs you\n')[1].split('\nDone')[0]
        self.assertIn("• Backups failed on od01: docs (1012): unable to open file '/x/1012.tmp' - Input/output error", need)
        self.assertNotIn('1013', need, 'failed, then backed up later: fine')
        self.assertIn("• Backup job failed on ms01: could not activate storage 'pbs': no route to host", need)
        self.assertIn('• Backups: ms01 1/1, od01 2/3', r['text'])
        self.assertIn('od01', r['must_mention'])
        self.assertIn('ms01', r['must_mention'], 'a job that failed outright is named too')
        self.assertIn('docs', r['must_mention'], 'a failed guest by its name')
        self.assertNotIn('1012', r['must_mention'], 'a bare number would match anything (a disk named after the guest)')
        nameless = [(t, h, l.replace('1012', '1099')) for t, h, l in log]
        self.assertIn('VM 1099', self.run_report(loki_log=lambda *a, **k: nameless)['must_mention'])
        running = vzdump('ms01', NOW - 600, 'starting new backup job: vzdump 1051 1054', 'Starting Backup of VM 1051 (lxc)',
                         'Finished Backup of VM 1051 (00:00:07)', 'Starting Backup of VM 1054 (qemu)')
        t = self.run_report(loki_log=lambda *a, **k: running)['text']
        self.assertIn('• Backups: ms01 1/2 (running)', t)
        self.assertNotIn('Backups failed', t)

    def test_shape(self):
        lines = self.run_report()['text'].split('\n')
        self.assertEqual(lines[0], 'Homelab, Fri 15 Jan (last 24 h)')
        self.assertEqual([l for l in lines if not l.startswith('•')][1:], ['Needs you', 'Done', 'FYI'])

    def test_a_source_down_is_a_line_not_a_failure(self):
        def down(*a, **k):
            raise TimeoutError('no answer')
        r = self.run_report(loki=down)
        self.assertIn("• The report couldn't read Loki (TimeoutError)", r['text'])
        self.assertIn('HostDown: od01', r['text'], 'the other sources still report')

    def test_quiet_day_is_empty(self):
        r = self.run_report(prom_range=lambda *a, **k: [], prom=lambda *a, **k: [], loki=lambda *a, **k: [],
                            loki_lines=lambda *a, **k: [], loki_log=lambda *a, **k: [], get=lambda *a, **k: [])
        self.assertTrue(r['empty'])

    def test_caps_but_never_on_needs_you(self):
        many = [series({'alertname': f'A{i}', 'instance': 'x', 'severity': 'warning'}, [NOW - 60, NOW]) for i in range(20)]
        many += [series({'alertname': f'B{i}', 'instance': 'y', 'severity': 'warning'}, [NOW - 9 * H]) for i in range(20)]
        t = self.run_report(prom_range=lambda *a, **k: many)['text']
        self.assertEqual(sum(bool(re.match(r'• A\d+:', l)) for l in t.split('\n')), 20, 'every "needs you" item stays')
        fyi = t.split('FYI\n')[1].split('\n')
        self.assertLessEqual(len(fyi), 10)
        self.assertTrue(fyi[-1].startswith('• … and '))

    def test_pattern_folds_what_varies(self):
        a = report.pattern('2026-11-21T15:54:52Z conn 192.0.2.5:443 id 5f1c3e2a-0d4b-4e7a-9a1c-1234567890ab took 35ms')
        b = report.pattern('2026-11-22T01:02:03Z conn 198.51.100.9:80 id 0a1b2c3d-4e5f-4a7b-8c9d-0e1f2a3b4c5d took 7ms')
        self.assertEqual(a, b)
        self.assertEqual(a, '<time> conn <ip> id <uuid> took #ms')
        self.assertEqual(report.pattern('Device: /dev/sdh [SAT], open() failed'), report.pattern('Device: /dev/sda [SAT], open() failed'))


if __name__ == '__main__':
    unittest.main()
