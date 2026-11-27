#!/usr/bin/env python3
"""Offline regression tests: python3 test_docker_tags.py (no Docker/network needed)."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().with_name('docker-tags.sh')
BASE = 'https://registry.hub.docker.com/v2/repositories/library/demo/tags'


def tag(name, date=None, arch='amd64', variant=None):
    return dict(name=name, last_updated=date, full_size=1048576,
                images=[dict(os='linux', architecture=arch, variant=variant)])


class QueryTests(unittest.TestCase):
    def run_query(self, args=(), pages=None):
        if pages is None:
            pages = [dict(count=4, next=BASE + '?page=2&page_size=100', results=[
                tag('new', '2026-01-01T00:00:00.9Z'),
                tag('arm', '2026-01-01T00:00:00.1Z', 'arm64', 'v8')]),
                dict(count=4, next=None, results=[
                    tag('old', '2020-01-01T00:00:00Z'), tag('undated')])]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'pages.json').write_text(json.dumps(pages))
            curl = root / 'curl'
            curl.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
root = pathlib.Path(os.environ['MOCK_ROOT'])
state = root / 'state'
i = int(state.read_text()) if state.exists() else 0
if i == 0:
    assert 'ordering=last_updated' in sys.argv[-1]
state.write_text(str(i + 1))
pages = json.loads((root / 'pages.json').read_text())
p = pages[min(i, len(pages)-1)]
out = sys.argv[sys.argv.index('--output')+1]
pathlib.Path(out).write_text(p.get('_raw', json.dumps(p)))
print(p.get('_http', '200'), end='')
sys.exit(p.get('_exit', 0))
''')
            curl.chmod(0o755)
            env = dict(os.environ, PATH=temp + os.pathsep + os.environ['PATH'], MOCK_ROOT=temp)
            return subprocess.run(['bash', str(SCRIPT), 'demo', '-q', *args],
                                  env=env, text=True, capture_output=True)

    def test_global_sort_limit_and_fraction(self):
        p = self.run_query(['-n', '2', '-f', 'names'])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout, 'new\narm\n')

    def test_all_and_missing_date(self):
        p = self.run_query(['--all', '-f', 'names'])
        self.assertEqual(p.stdout, 'new\narm\nold\nundated\n')

    def test_literal_prefix(self):
        self.assertEqual(self.run_query(['--prefix', '.', '-f', 'json']).stdout.strip(), '[]')

    def test_platform_with_variant(self):
        p = self.run_query(['--platform', 'linux/arm64', '-f', 'names'])
        self.assertEqual(p.stdout, 'arm\n')

    def test_json(self):
        p = self.run_query(['-f', 'json', '-n', '1'])
        data = json.loads(p.stdout)
        self.assertEqual(data[0]['platforms'], ['linux/amd64'])
        self.assertNotIn('_updated', data[0])

    def test_table(self):
        p = self.run_query(['-n', '1'])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('UPDATE_DATE', p.stdout)
        self.assertIn('linux/amd64', p.stdout)

    def test_tsv(self):
        p = self.run_query(['-f', 'tsv', '-n', '1'])
        self.assertEqual(len(p.stdout.splitlines()), 2)
        self.assertEqual(len(p.stdout.splitlines()[1].split('\t')), 4)

    def test_dedup_latest(self):
        p = self.run_query(['--all', '-f', 'json'], [dict(count=1, next=None, results=[
            tag('same', '2020-01-01T00:00:00Z'), tag('same', '2026-01-01T00:00:00Z')])])
        self.assertEqual(len(json.loads(p.stdout)), 1)
        self.assertIn('2026', p.stdout)
        self.assertIn('Warning:', p.stderr)

    def test_failures_never_emit_partial_stdout(self):
        first = dict(count=2, next=BASE+'?page=2', results=[tag('ok')])
        cases = [dict(_http='404'), dict(_http='429'), dict(_http='503'),
                 dict(_exit=6), dict(_raw='<html>bad gateway</html>'),
                 dict(count=1, next=None, results=[dict(name='bad\nname')]),
                 dict(count=2, next='https://evil.example/?page=3', results=[]),
                 dict(count=2, next=BASE+'?page=2', results=[])]
        for second in cases:
            with self.subTest(second=second):
                p = self.run_query(pages=[first, second])
                self.assertNotEqual(p.returncode, 0)
                self.assertEqual(p.stdout, '')

    def test_max_pages(self):
        p = self.run_query(['--max-pages', '1'])
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, '')

    def test_limit_stops_before_forbidden_page(self):
        first = dict(count=1437, next=BASE+'?page=2', results=[
            tag('new', '2026-01-01T00:00:00Z')])
        second = dict(_http='403', message='pagination offset too large for anonymous requests; sign in to page further')
        p = self.run_query(['-n', '1', '-f', 'names'], [first, second])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout, 'new\n')
        self.assertNotIn('Warning:', p.stderr)

    def test_anonymous_limit_explained(self):
        p = self.run_query(['--all'], [dict(_http='403', message=
            'pagination offset too large for anonymous requests; sign in to page further')])
        self.assertNotEqual(p.returncode, 0)
        self.assertIn('anonymous pagination depth limit', p.stderr)
        self.assertEqual(p.stdout, '')

    def test_unordered_response_rejected_for_limit(self):
        p = self.run_query(['-n', '1'], [dict(count=2, next=None, results=[
            tag('old', '2020-01-01T00:00:00Z'), tag('new', '2026-01-01T00:00:00Z')])])
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, '')

    def test_full_scan_sorts_unordered(self):
        p = self.run_query(['--all', '-f', 'names'], [dict(count=2, next=None, results=[
            tag('old', '2020-01-01T00:00:00Z'), tag('new', '2026-01-01T00:00:00Z')])])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout, 'new\nold\n')

    def test_argument_errors(self):
        for args in [['-n', '0'], ['-n', '-1'], ['-n', '01'], ['-n'],
                     ['--all', '-n', '2'], ['-f', 'csv'], ['--bogus'],
                     ['--retries', '11'], ['--platform', 'amd64']]:
            with self.subTest(args=args):
                p = self.run_query(args)
                self.assertNotEqual(p.returncode, 0)
                self.assertEqual(p.stdout, '')


if __name__ == '__main__':
    unittest.main(verbosity=2)
