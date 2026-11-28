#!/usr/bin/env python3
"""Offline tests of the companion check (gatekeeper/companions.py, used by the hold check).
Run: python3 -W error tests/ci/companions_test.py"""
import importlib.util, os, sys, tempfile, unittest
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, '..', '..', 'gatekeeper'))
import companions as c  # noqa: E402
spec = importlib.util.spec_from_file_location('hold', os.path.join(here, '..', '..', '.forgejo', 'hold-check.py'))
hold = importlib.util.module_from_spec(spec); spec.loader.exec_module(hold)

D = '@sha256:' + '0' * 64
COMPOSE = f'''services:
  webserver:
    image: ghcr.io/example/app:${{APP_VERSION:-3.4.2{D}}}
  gotenberg:
    image: docker.io/gotenberg/gotenberg:${{GOTENBERG_VERSION:-8.40{D}}}
  broker:
    image: docker.io/library/redis:${{REDIS_VERSION:-8{D}}}
  ml:
    image: ghcr.io/example/app-ml:${{ML_VERSION:-3.4.2{D}}}
'''
LABBER = '''# a comment
state: [./data]
images:
  gotenberg: {follows: webserver, upstream: "docker/compose.yml"}   # pinned upstream
  broker: {follows: webserver}
  ml: {follows: webserver, same: true}
health: http://localhost:8000/
'''
UPSTREAM = '''services:
  gotenberg:
    image: docker.io/gotenberg/gotenberg:8.38
  broker:
    image: "redis:${REDIS_TAG:-8-alpine}@sha256:abc"
'''
LAB = {'ghcr.io/example/app': {'org.opencontainers.image.source': 'https://github.com/example/app',
                               'org.opencontainers.image.version': '3.4.2', 'org.opencontainers.image.revision': 'abc123'},
       'ghcr.io/example/app-ml': {'org.opencontainers.image.revision': 'abc123', 'org.opencontainers.image.version': '3.4.2'}}

def labels(name, ref): return LAB.get(name, {})
def upstream(files):
    return lambda repo, ref, path: files.get((repo, ref, path))
UP = upstream({('example/app', 'abc123', 'docker/compose.yml'): UPSTREAM})


class Read(unittest.TestCase):
    def test_images_block(self):
        im = c.read_images(LABBER)
        self.assertEqual(im['gotenberg'], {'follows': 'webserver', 'upstream': 'docker/compose.yml'})
        self.assertEqual(im['broker'], {'follows': 'webserver'})
        self.assertEqual(im['ml'], {'follows': 'webserver', 'same': 'true'})
        self.assertEqual(set(im), {'gotenberg', 'broker', 'ml'})       # health: ends the block
        self.assertEqual(c.read_images('state: [./x]\n'), {})
    def test_typos_are_errors(self):
        for bad in ('images:\n  a: {follow: b}\n', 'images:\n  a: {upstream: x}\n', 'images:\n  a: {follows: b, match: patch}\n',
                    'images:\n  a: {follows: b, same: true, upstream: x}\n', 'images:\n  a: follows b\n', 'images:\n  a: {follows: b, same: yes}\n'):
            with self.assertRaises(ValueError, msg=bad): c.read_images(bad)
    def test_compose_images(self):
        ci = c.compose_images([COMPOSE])
        self.assertEqual(ci['gotenberg'], {'name': 'docker.io/gotenberg/gotenberg', 'var': 'GOTENBERG_VERSION', 'tag': '8.40', 'digest': D[1:]})
        self.assertEqual(ci['webserver']['tag'], '3.4.2')
    def test_upstream_pins(self):
        self.assertEqual(c.pinned_in(UPSTREAM, 'gotenberg/gotenberg'), '8.38')
        self.assertEqual(c.pinned_in(UPSTREAM, 'docker.io/library/redis'), '8-alpine')    # ${X:-default}, digest, quotes
        self.assertIsNone(c.pinned_in(UPSTREAM, 'valkey/valkey'))
        self.assertEqual(c.pinned_in('    image: ghcr.io/x/y\n', 'ghcr.io/x/y'), 'latest')
    def test_fits(self):
        self.assertTrue(c.fits('8.40', '8.38', 'major'))
        self.assertFalse(c.fits('9.5', '8.38', 'major'))
        self.assertFalse(c.fits('1.36.0', 'v1.35.1', 'minor'))
        self.assertTrue(c.fits('16-alpine', '16', 'major'))
        self.assertFalse(c.fits('14-vectorchord0.5.0', '14-vectorchord0.4.3', 'exact'))
        self.assertIsNone(c.fits('8', 'latest', 'major'))


class Check(unittest.TestCase):
    def run_check(self, compose=COMPOSE, changed=('GOTENBERG_VERSION',), steps=None, up=UP, labber=LABBER):
        return c.check(c.read_images(labber), c.compose_images([compose]), set(changed), steps or {}, labels, up)

    def test_a_follower_major_that_upstream_does_not_pin_is_held(self):
        h, n = self.run_check(COMPOSE.replace('8.40', '9.5'))
        self.assertEqual(len(h), 1); self.assertIn('gotenberg 9.5: webserver 3.4.2 pins 8.38', h[0])
    def test_a_follower_within_upstreams_major_passes(self):
        h, n = self.run_check()
        self.assertEqual(h, []); self.assertIn('fits webserver 3.4.2, which pins 8.38', n[0])
    def test_a_leader_update_checks_its_followers(self):
        h, n = self.run_check(COMPOSE.replace('8.40', '9.5'), changed=('APP_VERSION',))
        self.assertTrue(any('gotenberg 9.5' in x for x in h))
    def test_untouched_services_are_not_checked(self):
        self.assertEqual(self.run_check(COMPOSE.replace('8.40', '9.5'), changed=('OTHER_VERSION',)), ([], []))
    def test_released_together(self):
        h, n = self.run_check(changed=('ML_VERSION',))
        self.assertEqual(h, []); self.assertIn('both 3.4.2', n[0])
        LAB['ghcr.io/example/app-ml']['org.opencontainers.image.revision'] = 'def456'
        try:
            h, n = self.run_check(changed=('ML_VERSION',))
            self.assertIn('not built from the same commit', h[0])
        finally: LAB['ghcr.io/example/app-ml']['org.opencontainers.image.revision'] = 'abc123'
    def test_no_upstream_pin_majors_wait(self):
        h, _ = self.run_check(changed=('REDIS_VERSION',), steps={'REDIS_VERSION': 'major'})
        self.assertIn('broker: a major step', h[0])
        self.assertEqual(self.run_check(changed=('REDIS_VERSION',), steps={'REDIS_VERSION': 'minor'})[0], [])
    def test_a_missing_upstream_file_holds(self):
        h, _ = self.run_check(up=upstream({}))
        self.assertIn('not found at webserver 3.4.2', h[0])
    def test_tags_tried_when_there_is_no_revision(self):
        lab = LAB['ghcr.io/example/app']; rev = lab.pop('org.opencontainers.image.revision')
        try:
            h, n = self.run_check(up=upstream({('example/app', 'v3.4.2', 'docker/compose.yml'): UPSTREAM}))
            self.assertEqual(h, [])
        finally: lab['org.opencontainers.image.revision'] = rev
    def test_a_label_ref_that_is_not_plain_is_not_used(self):
        lab = LAB['ghcr.io/example/app']; rev = lab['org.opencontainers.image.revision']
        lab['org.opencontainers.image.revision'] = '../../evil/x'
        seen = []
        try:
            self.run_check(up=lambda repo, ref, path: seen.append(ref))
            self.assertNotIn('../../evil/x', seen); self.assertIn('v3.4.2', seen)
        finally: lab['org.opencontainers.image.revision'] = rev
    def test_upstream_uses_another_image(self):
        h, _ = self.run_check(up=upstream({('example/app', 'abc123', 'docker/compose.yml'): 'services:\n  a:\n    image: other/x:1\n'}))
        self.assertIn('has no docker.io/gotenberg/gotenberg', h[0])
    def test_a_name_no_compose_file_pins(self):
        h, _ = self.run_check(labber='images:\n  nope: {follows: webserver}\n')
        self.assertIn('nope: labber.yml names it', h[0])


class HoldCheck(unittest.TestCase):
    def test_the_pr_is_held_through_the_hold_check(self):
        with tempfile.TemporaryDirectory() as root:
            d = os.path.join(root, 'services', 'demo'); os.makedirs(d)
            with open(os.path.join(d, 'docker-compose.yml'), 'w') as f: f.write(COMPOSE.replace('8.40', '9.5'))
            with open(os.path.join(d, 'labber.yml'), 'w') as f: f.write(LABBER)
            hold.image_labels, hold.upstream_file = labels, UP
            changes = [('demo', 'docker.io/gotenberg/gotenberg:{GOTENBERG_VERSION}', '8.40' + D, '9.5' + D)]
            h, n = hold.companion_holds(changes, root)
            self.assertEqual(len(h), 1); self.assertTrue(h[0].startswith('demo: gotenberg 9.5'))
            h, n = hold.companion_holds([('other', 'x:{X}', '1' + D, '2' + D)], root)
            self.assertEqual((h, n), ([], []))

    def test_main_exits_1_on_a_companion_hold(self):
        with tempfile.TemporaryDirectory() as root:
            d = os.path.join(root, 'services', 'demo'); os.makedirs(d)
            with open(os.path.join(d, 'docker-compose.yml'), 'w') as f: f.write(COMPOSE.replace('8.40', '9.5'))
            with open(os.path.join(d, 'labber.yml'), 'w') as f: f.write(LABBER)
            diff = ('diff --git a/services/demo/docker-compose.yml b/services/demo/docker-compose.yml\n'
                    '--- a/services/demo/docker-compose.yml\n+++ b/services/demo/docker-compose.yml\n@@ -6 +6 @@\n'
                    f'-    image: docker.io/gotenberg/gotenberg:${{GOTENBERG_VERSION:-8.40{D}}}\n'
                    f'+    image: docker.io/gotenberg/gotenberg:${{GOTENBERG_VERSION:-9.5{D}}}\n')
            with open(os.path.join(root, 'pr.diff'), 'w') as f: f.write(diff)
            hold.image_labels, hold.upstream_file, hold.source_repo = labels, UP, lambda ref: None
            cwd, argv = os.getcwd(), sys.argv
            try:
                os.chdir(root); sys.argv = ['hold-check.py', 'pr.diff']
                self.assertEqual(hold.main(), 1)
                with open(os.path.join(d, 'docker-compose.yml'), 'w') as f: f.write(COMPOSE)
                self.assertEqual(hold.main(), 0)                       # 8.40 fits upstream's 8.38
            finally: os.chdir(cwd); sys.argv = argv

    def test_the_repos_labber_files_read_and_name_real_services(self):
        self.assertEqual(c.lint(os.path.join(here, '..', '..')), [])


if __name__ == '__main__':
    unittest.main(verbosity=1)
