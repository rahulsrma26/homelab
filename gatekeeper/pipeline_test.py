#!/usr/bin/env python3
"""Offline tests of the gatekeeper's pipeline metrics (the Pipeline dashboard), on local git repos.
Run: python3 gatekeeper/pipeline_test.py"""
import os, re, subprocess, sys, tempfile, unittest
os.environ['GATEKEEPER_CONF'] = '/nonexistent'
sys.path.insert(0, os.path.dirname(__file__))
import gatekeeper as g  # noqa: E402

def git(cwd, *a):
    return subprocess.run(['git', '-C', cwd, '-c', 'user.name=t', '-c', 'user.email=t@t', *a],
                          check=True, capture_output=True, text=True).stdout.strip()

def merge(w, n, title, into='dev'):
    """a PR merged the way Forgejo merges it: a merge commit on <into>"""
    git(w, 'checkout', '-q', '-b', f'pr{n}', into)
    git(w, 'commit', '-q', '--allow-empty', '-m', f'work for {n}')
    git(w, 'checkout', '-q', into)
    git(w, 'merge', '-q', '--no-ff', '-m', f"Merge pull request '{title}' (#{n}) from pr{n} into {into}", f'pr{n}')

def make(tmp, name, build):
    w = os.path.join(tmp, name)
    os.makedirs(w); git(w, 'init', '-q', '-b', 'main'); git(w, 'commit', '-q', '--allow-empty', '-m', 'start')
    git(w, 'branch', 'canary'); git(w, 'branch', 'dev'); git(w, 'checkout', '-q', 'dev')
    build(w)
    bare = os.path.join(tmp, name + '.git')
    subprocess.run(['git', 'clone', '-q', '--bare', w, bare], check=True)
    return bare

def homelab(w):
    merge(w, 1, 'first change')
    git(w, 'branch', '-f', 'canary', 'dev')                       # the canary has #1
    merge(w, 2, 'second "quoted" change')
    git(w, 'commit', '-q', '--allow-empty', '-m', 'a direct commit')

def config(w):
    merge(w, 5, 'a route')
    git(w, 'branch', '-f', 'main', 'dev')                         # the config lane: straight to main, not the canary

class Pipeline(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.repos = {'homelab': make(cls.tmp.name, 'homelab', homelab), 'config': make(cls.tmp.name, 'config', config)}

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_metrics(self, ci=1, dev=''):
        g.C = {'evidence_window': '2h', 'forgejo': 'http://forgejo.invalid'}   # local repos only: no login
        g.token = lambda: 'none'
        g.STATUS['dev'] = dev
        g.clone = lambda r: self.repos[r]
        g.head = lambda r, b: git(self.repos[r], 'rev-parse', b)
        g.ci_state = lambda r, sha: ci
        return g.pipeline_metrics()

    def value(self, lines, prefix):
        return [l.rsplit(' ', 1)[1] for l in lines if l.startswith(prefix)]

    def test_what_each_stage_holds(self):
        m = self.run_metrics()
        self.assertEqual(self.value(m, 'gatekeeper_changes{repo="homelab",stage="dev"}'), ['2'])
        self.assertEqual(self.value(m, 'gatekeeper_changes{repo="homelab",stage="canary"}'), ['1'])
        info = [l for l in m if l.startswith('gatekeeper_change_info{repo="homelab",stage="canary"')]
        self.assertEqual(len(info), 1)
        self.assertIn('pr="1",title="first change"}', info[0])
        dev = ' '.join(l for l in m if 'stage="dev"' in l and 'change_info' in l)
        self.assertIn('pr="2",title="second  quoted  change"}', dev, 'a quote in a title would break the label')
        self.assertIn('pr="",title="a direct commit"}', dev, 'a commit without a PR: its subject')
        self.assertEqual(self.value(m, 'gatekeeper_evidence_window_seconds'), ['7200'])

    def test_the_config_lane_is_not_waiting_anywhere(self):
        m = self.run_metrics()
        self.assertEqual(self.value(m, 'gatekeeper_changes{repo="config",stage="dev"}'), ['0'],
                         'on main already (the lane), though the canary lacks it')
        self.assertEqual(self.value(m, 'gatekeeper_changes{repo="config",stage="canary"}'), ['0'])
        self.assertFalse([l for l in m if l.startswith('gatekeeper_dev_ci{repo="config"')])

    def test_what_moves_dev_next(self):
        status = lambda m: re.search(r'gatekeeper_dev_status\{why="([^"]*)"\}', '\n'.join(m))[1]
        self.assertTrue(status(self.run_metrics(ci=-1)).startswith('CI failed on dev'))
        self.assertTrue(status(self.run_metrics(ci=0)).startswith('CI is running on dev'))
        self.assertEqual(status(self.run_metrics(ci=1)), 'moves at the next run (every 2 min)')
        held = 'only dashboards, docs or by-hand templates: they reach main with the release under test'
        self.assertEqual(status(self.run_metrics(ci=1, dev=held)), held, "promote()'s reason wins")
        self.assertEqual(self.value(self.run_metrics(ci=0), 'gatekeeper_dev_ci{repo="homelab"}'), ['0'])

if __name__ == '__main__':
    unittest.main()
