"""Companion images (homelab-private: plans/automation-design.md → Hold check): which images of a
service go with another (labber.yml `images:`), and whether their versions still fit.

A follower names the compose service it goes with (`follows`) and either
  upstream: the file in the app's repo that pins it (owner/repo:path, or a path in the leader's
            own repo), read at the exact commit our leader image was built from; `match` says how
            close ours must be: major (default), minor or exact
  same:     true: released together with the leader (built from the same commit)
or neither: then a major step of it waits for you.
Pure functions here; the network reads (image labels, upstream files) are passed in, so the
tests run offline. Standard library only.
"""
import os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rules  # noqa: E402

KEYS = {'follows', 'upstream', 'match', 'same'}
MATCHES = ('major', 'minor', 'exact')
SERVICE_RE = re.compile(r'^  ([A-Za-z0-9_.-]+):\s*(#.*)?$')
ENTRY_RE = re.compile(r'^\s+([A-Za-z0-9_.-]+):\s*\{(.*)\}\s*(#.*)?$')


def read_images(text):
    """labber.yml → {compose service: {follows, upstream, match, same}}; ValueError on a typo
    (an unknown key would silently switch a check off)."""
    out, inside = {}, False
    for n, line in enumerate(text.splitlines(), 1):
        if re.match(r'^images:\s*(#.*)?$', line): inside = True; continue
        if not inside: continue
        if not line.strip() or line.lstrip().startswith('#'): continue
        if not line.startswith(' '): inside = False; continue
        m = ENTRY_RE.match(line)
        if not m: raise ValueError(f'line {n}: expected "  <service>: {{follows: <service>, ...}}"')
        e = {}
        for item in re.findall(r'(?:[^,"\']|"[^"]*"|\'[^\']*\')+', m.group(2)):
            k, colon, v = item.partition(':')
            k, v = k.strip(), v.strip().strip('"\'')
            if not colon or k not in KEYS: raise ValueError(f'line {n}: unknown key {k!r} (known: {", ".join(sorted(KEYS))})')
            e[k] = v
        if 'follows' not in e: raise ValueError(f'line {n}: {m.group(1)} has no follows')
        if e.get('match', 'major') not in MATCHES: raise ValueError(f'line {n}: match is one of {", ".join(MATCHES)}')
        if 'same' in e:
            if e['same'] != 'true': raise ValueError(f'line {n}: same is true or left out')
            if 'upstream' in e: raise ValueError(f'line {n}: same and upstream exclude each other')
        out[m.group(1)] = e
    return out


def compose_images(texts):
    """Compose files → {service: {name, var, tag, digest}} for the services whose image is pinned
    the templates' way (${X_VERSION:-tag@digest})."""
    out = {}
    for text in texts:
        cur, inside = None, False
        for line in text.splitlines():
            if re.match(r'^services:\s*$', line): inside = True; continue
            if inside and line and not line.startswith((' ', '#')): inside = False
            if not inside: continue
            m = SERVICE_RE.match(line)
            if m: cur = m.group(1); continue
            m = rules.IMAGE_RE.match(line)
            if m and cur:
                name, rest = rules.image_name(m.group(4))
                name = name or m.group(2).rstrip(':')
                tag, _, digest = (rest or m.group(4)).partition('@')
                out[cur] = {'name': name, 'var': m.group(3), 'tag': tag, 'digest': digest}
    return out


def canonical(name):
    """An image name the same way however it's written: docker.io/library/redis = redis."""
    name = name.lower()
    for p in ('docker.io/', 'index.docker.io/', 'registry-1.docker.io/'):
        if name.startswith(p): name = name[len(p):]
    first = name.split('/')[0]
    if '.' in first or ':' in first or first == 'localhost': return name
    return name if '/' in name else 'library/' + name


def pinned_in(text, name):
    """The tag a compose file pins for an image (its ${X:-default} resolved), or None."""
    for line in text.splitlines():
        m = re.match(r'^\s*image:\s*["\']?([^\s"\'#]+)', line)
        if not m: continue
        ref = re.sub(r'\$\{[A-Za-z0-9_]+:-([^}]*)\}', r'\1', m.group(1)).split('@')[0]
        n, colon, tag = ref.rpartition(':')
        if not colon or '/' in tag: n, tag = ref, 'latest'
        if canonical(n) == canonical(name): return tag
    return None


def numbers(tag):
    return [int(x) for x in re.findall(r'\d+', tag)]


def fits(ours, pinned, match):
    """Is our tag close enough to upstream's? None when upstream pins no version (latest, release)."""
    if match == 'exact': return ours == pinned
    p = numbers(pinned)
    if not p: return None
    n = {'major': 1, 'minor': 2}[match]
    return numbers(ours)[:n] == p[:n]


def check(images, compose, changed_vars, steps, labels, upstream_file):
    """The companion facts for one service.
    images: read_images(); compose: compose_images(); changed_vars: the version variables the PR
    changes; steps: {var: rules.step(old, new)}; labels(name, ref) → the image's OCI labels;
    upstream_file(repo, ref, path) → text or None. Returns (holds, notes): lists of sentences."""
    holds, notes = [], []
    for f, e in sorted(images.items()):
        lead = e['follows']
        fi, li = compose.get(f), compose.get(lead)
        if not fi or not li:
            holds.append(f'{f}: labber.yml names {"it" if not fi else lead}, which no compose file pins'); continue
        if fi['var'] not in changed_vars and li['var'] not in changed_vars: continue
        if e.get('same'):
            a, b = labels(li['name'], li['digest'] or li['tag']), labels(fi['name'], fi['digest'] or fi['tag'])
            ra, rb = a.get('org.opencontainers.image.revision'), b.get('org.opencontainers.image.revision')
            va, vb = a.get('org.opencontainers.image.version'), b.get('org.opencontainers.image.version')
            if ra and rb:
                (notes if ra == rb else holds).append(
                    f'{f} {"and" if ra == rb else "is not built from the same commit as"} {lead}'
                    + (f' (both {va})' if ra == rb else f' ({vb} vs {va}): released together, they move together'))
            elif numbers(fi['tag']) == numbers(li['tag']):
                notes.append(f'{f} {fi["tag"]} and {lead} {li["tag"]}: the same version')
            else:
                holds.append(f'{f} {fi["tag"]} vs {lead} {li["tag"]}: released together, they move together')
            continue
        if not e.get('upstream'):
            if fi['var'] in changed_vars and steps.get(fi['var']) == 'major':
                holds.append(f'{f}: a major step ({fi["tag"]}) of an image that goes with {lead}, and nothing upstream to check it against: by hand')
            continue
        lab = labels(li['name'], li['digest'] or li['tag'])
        repo, _, path = e['upstream'].rpartition(':')
        if not repo:
            src = lab.get('org.opencontainers.image.source', '')
            m = re.match(r'https?://github\.com/([^/]+/[^/#?]+?)(?:\.git)?/?$', src)
            if not m: holds.append(f'{f}: {lead} has no GitHub source label to find {path} in'); continue
            repo = m.group(1)
        ver = lab.get('org.opencontainers.image.version') or li['tag']
        refs = [r for r in (lab.get('org.opencontainers.image.revision'), 'v' + ver.lstrip('v'), ver.lstrip('v'), li['tag']) if r]
        if not numbers(ver): refs.append('HEAD')       # a leader on latest follows the default branch
        refs = [r for r in refs if re.fullmatch(r'[A-Za-z0-9._-]+', r)]   # labels are the image's word: a plain ref only
        text = ref = None
        for ref in dict.fromkeys(refs):
            text = upstream_file(repo, ref, path)
            if text is not None: break
        if text is None:
            holds.append(f'{f}: {repo}:{path} not found at {lead} {ver} (moved upstream?)'); continue
        pin = pinned_in(text, fi['name'])
        if pin is None:
            holds.append(f'{f}: {repo}:{path} at {lead} {ver} has no {fi["name"]} (upstream uses another image?)'); continue
        ok = fits(fi['tag'], pin, e.get('match', 'major'))
        if ok is None:
            notes.append(f'{f}: {lead} {ver} names {fi["name"]}:{pin}, no version to check against')
        elif ok:
            notes.append(f'{f} {fi["tag"]}: fits {lead} {ver}, which pins {pin} ({e.get("match", "major")})')
        else:
            holds.append(f'{f} {fi["tag"]}: {lead} {ver} pins {pin} ({repo}:{path}); {e.get("match", "major")} must match')
    return holds, notes


def read(path):
    with open(path) as f: return f.read()


def compose_texts(d):
    """A service folder's compose files (docker-compose.yml, compose.*.yml)."""
    return [read(os.path.join(d, f)) for f in sorted(os.listdir(d)) if f == 'docker-compose.yml' or re.match(r'compose\..+\.yml$', f)]


def lint(root):
    """Every services/*/labber.yml images: block reads, and names services its compose files pin.
    Returns a list of problems."""
    errs = []
    for svc in sorted(os.listdir(os.path.join(root, 'services'))):
        d = os.path.join(root, 'services', svc)
        y = os.path.join(d, 'labber.yml')
        if not os.path.isfile(y): continue
        try: images = read_images(read(y))
        except ValueError as e: errs.append(f'services/{svc}/labber.yml: {e}'); continue
        if not images: continue
        comp = compose_images(compose_texts(d))
        for f, e in images.items():
            for s in (f, e['follows']):
                if s not in comp: errs.append(f'services/{svc}/labber.yml: images: {s} is no pinned compose service')
    return errs


if __name__ == '__main__':
    root = sys.argv[1] if len(sys.argv) > 1 else '.'
    problems = lint(root)
    for p in problems: print(p)
    print(f'companions: {"ok" if not problems else str(len(problems)) + " problem(s)"}')
    sys.exit(1 if problems else 0)
