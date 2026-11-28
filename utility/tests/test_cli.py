"""Exercise the CLI entry point in a subprocess with a simulated display."""
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest

TEST_MAIN = Path(os.environ.get('G32X_TEST_MAIN',
                                Path(__file__).resolve().parents[1] / 'build/test_main'))


def run_cli(*args):
    cmd = [os.fsencode(TEST_MAIN), b'--cli',
           *(a if isinstance(a, bytes) else a.encode() for a in args)]
    return subprocess.run(cmd, capture_output=True, timeout=10)


class TestCLI(unittest.TestCase):
    def test_help_and_version(self):
        for args in [(), ('--help',), ('help',)]:
            res = run_cli(*args)
            self.assertEqual(res.returncode, 0, args)
            self.assertIn(b'g32x-dump', res.stdout)
        res = run_cli('--version')
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout.strip(), b'g32x-dump 0.1')

    def test_rejects_invalid_and_forbidden_arguments_before_device_access(self):
        cases = [
            ('write',),
            ('erase',),
            ('dump',),
            ('dump', '--output', 'unused.bin', '--chunk', '0'),
            ('dump', '--output', 'unused.bin', '--chunk', '257'),
            ('id', '--output', 'unused.bin'),
            ('dump', '--output', 'unused.bin', '--delay-us', '-1'),
            ('dump', '--output', 'unused.bin', '--delay-us', ' -0'),
            ('dump', '--output', 'unused.bin', '--delay-us', '100001'),
            ('dump', '--output', 'unused.bin', '--chunk', ' +16'),
            ('probe', '--service', '0'),
            ('probe', '--service', 'blah'),
            ('probe', '--service', ' -1'),
            ('dump', '--output', 'unused.bin', '--chunk', '16', '--chunk', '16'),
            ('probe', '--unknown', '1'),
            ('probe', '--service'),
            ('list', '--service', '0x1'),
            ('list', '--delay-us', '100'),
            ('list', '--trace', 'unused.jsonl'),
            ('list', '--output', 'unused.bin'),
            ('list', '--chunk', '16'),
            ('dump', '--output', ''),
            ('dump', '--output', 'unused.bin/'),
            ('dump', '--output', '.'),
            ('dump', '--output', '..'),
            ('probe', '--report', ''),
            ('dump', '--output', 'unused.bin', '--report', 'unused.bin'),
            ('dump', '--output', 'unused.bin', '--report', './unused.bin'),
            ('dump', '--output', 'unused.bin', '--report', 'unused.bin.partial'),
            ('dump', '--output', 'unused.bin', '--trace', 'unused.bin.json'),
            (b'probe', b'--service', b'\xff'),
            (b'dump', b'--output', b'\xff'),
            (b'probe', b'--trace', b'\xff'),
            (b'\xff',),
        ]
        for args in cases:
            with self.subTest(args=args):
                res = run_cli(*args)
                self.assertEqual(res.returncode, 2, (args, res.stdout, res.stderr))

    def test_list_report_json_booleans_permissions_and_no_overwrite(self):
        with tempfile.TemporaryDirectory() as tmp:
            report_path = Path(tmp) / 'list.json'
            res = run_cli('list', '--report', str(report_path))
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertTrue(report_path.exists())
            mode = stat.S_IMODE(report_path.stat().st_mode)
            self.assertEqual(mode, 0o600)

            data = json.loads(report_path.read_text(encoding='utf-8'))
            self.assertEqual(data['command'], 'list')
            self.assertEqual(data['exit_code'], 0)
            for key in ('success', 'entry_attempted', 'reset_attempted',
                        'reset_confirmed', 'flash_mutation_commands_available'):
                self.assertIsInstance(data[key], bool, f'{key} must be JSON bool')
            self.assertIs(data['success'], True)
            self.assertIs(data['flash_mutation_commands_available'], False)
            self.assertEqual(len(data['displays']), 1)
            self.assertEqual(data['displays'][0]['name'], 'Kuycon G32X')
            for disp in data['displays']:
                self.assertIsInstance(disp['ioav_openable'], bool)

            # Re-running with the same report path must fail with exit 6 and never overwrite.
            before = report_path.read_bytes()
            res2 = run_cli('list', '--report', str(report_path))
            self.assertEqual(res2.returncode, 6)
            self.assertEqual(report_path.read_bytes(), before)

    def test_dump_and_report_follow_volume_case_rules(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            (parent / 'case-probe').touch()
            ignores_case = (parent / 'CASE-PROBE').exists()
            output = parent / 'backup.bin'
            report = parent / 'BACKUP.BIN'
            result = run_cli('dump', '--output', str(output), '--report', str(report))
            if ignores_case:
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertFalse(output.exists())
                self.assertFalse(Path(str(output) + '.partial').exists())
            else:
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output.stat().st_size, 2 * 1024 * 1024)
                self.assertTrue(json.loads(report.read_text())['dump_verified'])

    def test_symlinked_directory_cannot_alias_another_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            files = parent / 'files'
            alias = parent / 'alias'
            files.mkdir()
            alias.symlink_to(files, target_is_directory=True)
            for option, name in [('--report', 'backup.bin'), ('--trace', 'backup.bin.partial'),
                                 ('--trace', 'backup.bin.json')]:
                with self.subTest(option=option, name=name):
                    result = run_cli('dump', '--output', str(files / 'backup.bin'), option, str(alias / name))
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertEqual(list(files.iterdir()), [])


if __name__ == '__main__':
    unittest.main(verbosity=2)
