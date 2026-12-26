"""Exercise both CLI entry points with a simulated display and transport."""
from contextlib import contextmanager
from copy import deepcopy
import fcntl
import hashlib
import json
import os
import pty
from pathlib import Path
import resource
import select
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import tty
import unittest

BUILD = Path(__file__).resolve().parents[1] / 'build'
TEST_MAIN = Path(os.environ.get('G32X_TEST_MAIN', BUILD / 'test_main')).resolve()
TEST_FLASH = Path(os.environ.get('G32X_TEST_FLASH_MAIN', BUILD / 'test_flash_main')).resolve()
VERSION = (BUILD.parent / 'VERSION').read_text().strip()
if (BUILD.parent.parent / '.git').exists():
    revision = subprocess.check_output(['git', 'rev-parse', '--short=12', 'HEAD'],
                                       cwd=BUILD.parent, text=True).strip()
    VERSION += '+' + revision


def run_bin(binary, *args, env=None, cwd=None):
    cmd = [os.fsencode(binary),
           *(a if isinstance(a, bytes) else a.encode() for a in args)]
    return subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, timeout=10, env=env, cwd=cwd)


@contextmanager
def managed_process(args, **kwargs):
    with subprocess.Popen(args, **kwargs) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait()


def respond_at_prompt(proc, respond, timeout=10):
    deadline = time.monotonic() + timeout
    seen = bytearray()
    while b'[y/N]' not in seen:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([proc.stderr], [], [], remaining)[0]:
            raise AssertionError(f'Timed out waiting for the prompt. Stderr: {bytes(seen)!r}')
        chunk = os.read(proc.stderr.fileno(), 4096)
        if not chunk:
            raise AssertionError(f'Process exited before the prompt. Stderr: {bytes(seen)!r}')
        seen.extend(chunk)
    respond()
    try:
        out, err = proc.communicate(timeout=max(0, deadline - time.monotonic()))
    except subprocess.TimeoutExpired as exc:
        raise AssertionError(f'Timed out after the prompt. Stderr: {bytes(seen) + (exc.stderr or b"")!r}') from exc
    return out, bytes(seen) + err


@contextmanager
def pipe_ends():
    reader, writer = os.pipe()
    try:
        yield reader, writer
    finally:
        os.close(reader)
        os.close(writer)


@contextmanager
def closed_output():
    reader, writer = os.pipe()
    os.close(reader)
    try:
        yield writer
    finally:
        os.close(writer)


def fill_pipe(writer):
    blocking = os.get_blocking(writer)
    os.set_blocking(writer, False)
    filled = 0
    try:
        for chunk in (b'x' * 4096, b'x'):
            try:
                while True:
                    filled += os.write(writer, chunk)
            except BlockingIOError:
                pass
    finally:
        os.set_blocking(writer, blocking)
    return filled


def wait_for_write_event(channel, expected):
    event = channel.recv(1)
    if event != expected:
        raise AssertionError(f'Expected console event {expected!r}, got {event!r}')


@contextmanager
def observe_write(args, stream, *, gate=False, env=None, **outputs):
    parent, child = socket.socketpair()
    with parent, child:
        parent.settimeout(10)
        settings = dict(os.environ if env is None else env, G32X_TEST_CONSOLE_SYNC_FD=str(child.fileno()))
        if stream == 'stderr':
            settings['G32X_TEST_WATCH_STDERR'] = '1'
        if gate:
            settings['G32X_TEST_GATE_WRITE'] = '1'
        with managed_process(args, stdin=subprocess.DEVNULL, env=settings,
                             pass_fds=(child.fileno(),), **outputs) as proc:
            child.close()
            wait_for_write_event(parent, b'R' if gate else b'W')
            yield proc, parent


def interrupt_blocked_output(args, stream, sig):
    with pipe_ends() as (_, writer):
        fill_pipe(writer)
        outputs = dict(stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        outputs[stream] = writer
        with observe_write(args, stream, **outputs) as (proc, _):
            if not os.get_blocking(writer):
                raise AssertionError(f'Child mutated {stream} to nonblocking')
            proc.send_signal(sig)
            out, err = proc.communicate(timeout=5)
            if not os.get_blocking(writer):
                raise AssertionError(f'Child left {stream} nonblocking')
            return subprocess.CompletedProcess(args, proc.returncode, out, err)


class TestDumpCLI(unittest.TestCase):
    def test_help_and_version(self):
        for args in [('--help',), ('help',)]:
            res = run_bin(TEST_MAIN, '--cli', *args)
            self.assertEqual(res.returncode, 0, args)
            self.assertIn(b'g32x-dump', res.stdout)
        res = run_bin(TEST_MAIN, '--cli', '--version')
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout.strip(), f'g32x-dump {VERSION}'.encode())

    def test_rejects_invalid_and_forbidden_arguments_before_device_access(self):
        cases = [
            ('write',),
            ('erase',),
            ('flash',),
            ('dump', '--output', 'unused.bin', '--chunk', '0'),
            ('dump', '--output', 'unused.bin', '--chunk', '257'),
            ('dump', '--output', 'unused.bin', '--chunk', '0x10'),
            ('id', '--output', 'unused.bin'),
            ('id', '--fast'),
            ('dump', '--fast', '--fast'),
            ('dump', '--output', 'unused.bin', '--delay-us', '-1'),
            ('dump', '--output', 'unused.bin', '--delay-us', ' -0'),
            ('dump', '--output', 'unused.bin', '--delay-us', '100001'),
            ('dump', '--output', 'unused.bin', '--chunk', ' +16'),
            ('probe', '--service', '0'),
            ('probe', '--service', '0x'),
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
            ('dump', '--output', '~'),
            ('dump', '--output', '~/unused.bin'),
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
                res = run_bin(TEST_MAIN, '--cli', *args)
                self.assertEqual(res.returncode, 2, (args, res.stdout, res.stderr))

    def test_list_report_json_booleans_and_no_overwrite(self):
        with tempfile.TemporaryDirectory() as tmp:
            report_path = Path(tmp) / 'list.json'
            res = run_bin(TEST_MAIN, '--cli', 'list', '--report', str(report_path))
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(stat.S_IMODE(report_path.stat().st_mode), 0o600)
            data = json.loads(report_path.read_text(encoding='utf-8'))
            self.assertEqual(data['displays'][0]['name'], 'Kuycon G32X')
            for key in ('success', 'entry_attempted', 'reset_attempted',
                        'reset_confirmed', 'flash_mutation_commands_available'):
                self.assertIsInstance(data[key], bool)
            self.assertIs(data['success'], True)
            self.assertIs(data['flash_mutation_commands_available'], False)
            before = report_path.read_bytes()
            res2 = run_bin(TEST_MAIN, '--cli', 'list', '--report', str(report_path))
            self.assertEqual(res2.returncode, 6)
            self.assertEqual(report_path.read_bytes(), before)


class TestFlashCLI(unittest.TestCase):
    def test_help_version_and_safety_interlocks(self):
        self.assertEqual(run_bin(TEST_FLASH, '--cli', '--help').returncode, 0)
        res = run_bin(TEST_FLASH, '--cli', '--version')
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout.strip(), f'g32x-flash {VERSION}'.encode())
        for args in [
            ('flash',),
            ('flash', '--image', 'a.bin', '--backup', 'b.bin'),
            ('flash', '--image', 'a.bin', '--confirm-flash', '--from-dump', 'b.bin'),
            ('flash', '--image', 'a.bin', '--backup', 'b.bin', '--confirm-flash', '--write-chunk', '0x10'),
            ('flash', '--image', 'a.bin', '--backup', 'b.bin', '--confirm-flash', '--fast'),
            ('plan',),
            ('plan', '--image', 'a.bin', '--confirm-flash'),
            ('plan', 'a.bin', '--from-dump', 'b.bin', '--trace', 'unused.jsonl'),
            ('plan', '--image', 'a.bin', '--preserve-range', '0x1001:0x1000'),
        ]:
            with self.subTest(args=args):
                self.assertEqual(run_bin(TEST_FLASH, '--cli', *args).returncode, 2)

    def test_automatic_backup_and_offline_plan(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for args in [(), ('dump',)]:
                run = run_bin(TEST_MAIN, '--cli', *args, cwd=root)
                self.assertEqual(run.returncode, 0, run.stderr)
            backups = sorted(root.glob('G32X-backup-*.bin'))
            self.assertEqual(len(backups), 2)
            dump = backups[0]
            sidecar = Path(str(dump) + '.json')
            meta = json.loads(sidecar.read_text())
            self.assertTrue(meta['dump_verified'])
            self.assertEqual(meta['sfdp_header_count'], 2)
            self.assertEqual(meta['sfdp_erase_types'][1]['size_bytes'], 32768)
            self.assertFalse(meta['flash_mutation_commands_available'])
            fw = bytearray(dump.read_bytes())
            for offset in [0x1ab000, 0x1ac000]:
                fw[offset] ^= 0xff
            image = root / 'candidate.bin'
            image.write_bytes(fw)
            for label, opts, n in [('default', [], 0), ('settings', ['--overwrite-settings'], 8192)]:
                path = root / (label + '.json')
                run = run_bin(TEST_FLASH, '--cli', 'plan', str(image), '--from-dump', str(dump),
                              '--report', str(path), *opts)
                self.assertEqual(run.returncode, 0, run.stderr)
                report = json.loads(path.read_text())
                self.assertEqual(report['geometry_source'], 'backup_report')
                self.assertEqual(report['erase_bytes_planned'], n)
                self.assertEqual(report['erase_offsets'], [0x1ab000, 0x1ac000] if n else [])
                self.assertFalse(report['entry_attempted'])
            # Older dumps have a bound identity and hash, but lack SFDP.
            legacy = {k: v for k, v in meta.items() if not k.startswith('sfdp_')}
            sidecar.write_text(json.dumps(legacy))
            status = dict(meta, command='status')
            status_file = root / 'status.json'
            status_file.write_text(json.dumps(status))
            path = root / 'old-dump-plan.json'
            args = ('--cli', 'plan', str(image), '--from-dump', str(dump),
                    '--overwrite-settings', '--status-report', str(status_file))
            via_status = run_bin(TEST_FLASH, *args, '--report', str(path))
            self.assertEqual(via_status.returncode, 0, via_status.stderr)
            saved_plan = json.loads(path.read_text())
            self.assertEqual(saved_plan['erase_bytes_if_4k'], 8192)
            self.assertEqual(saved_plan['erase_bytes_if_64k'], 65536)
            self.assertNotIn('erase_offsets', saved_plan)
            self.assertNotIn('status_identity_matched', saved_plan)
            self.assertTrue(saved_plan['status_metadata_consistent'])
            sidecar.unlink()
            bare_report = root / 'unlinked-plan.json'
            bare = run_bin(TEST_FLASH, *args, '--report', str(bare_report))
            self.assertEqual(bare.returncode, 0, bare.stderr)
            bare_plan = json.loads(bare_report.read_text())
            self.assertNotIn('status_identity_matched', bare_plan)
            self.assertFalse(bare_plan['status_metadata_consistent'])
            self.assertNotIn('erase_unit_bytes', bare_plan)
            sidecar.write_text(json.dumps(legacy))
            status['display'] = dict(meta['display'], edid_sha256='a' * 64)
            status_file.write_text(json.dumps(status))
            self.assertIn(b'identity differs', run_bin(TEST_FLASH, *args).stderr)
            status['display'] = meta['display']
            status['sfdp_bfpt_hex'] = 'not hex'
            status_file.write_text(json.dumps(status))
            self.assertIn(b'SFDP table is invalid', run_bin(TEST_FLASH, *args).stderr)
            sidecar.write_text(json.dumps(meta))
            status.update(sfdp_bfpt_hex='00' + meta['sfdp_bfpt_hex'][2:])
            status_file.write_text(json.dumps(status))
            self.assertIn(b'SFDP differs', run_bin(TEST_FLASH, *args).stderr)
            # Differing second (vendor) SFDP table between dump and status is rejected.
            status.update(sfdp_bfpt_hex=meta['sfdp_bfpt_hex'])
            bad_tables = json.loads(json.dumps(meta['sfdp_tables']))
            bad_tables[1]['data_hex'] = '00360027' + bad_tables[1]['data_hex'][8:]
            status['sfdp_tables'] = bad_tables
            status_file.write_text(json.dumps(status))
            self.assertIn(b'SFDP differs', run_bin(TEST_FLASH, *args).stderr)
            # Explicit sfdp_supported=false in dump conflicts with sfdp_supported=true in status.
            no_sfdp_meta = dict(legacy, sfdp_supported=False, sfdp_header_hex='ff' * 16)
            sidecar.write_text(json.dumps(no_sfdp_meta))
            status['sfdp_tables'] = meta['sfdp_tables']
            status_file.write_text(json.dumps(status))
            self.assertIn(b'SFDP differs', run_bin(TEST_FLASH, *args).stderr)
            # SFDP-requiring --chip-model MX25V1606F conflicts with sfdp_supported=false dump.
            bad_model = run_bin(TEST_FLASH, '--cli', 'plan', str(image), '--from-dump', str(dump),
                                '--chip-model', 'MX25V1606F')
            self.assertEqual(bad_model.returncode, 2)
            self.assertIn(b'conflicts with the saved SFDP', bad_model.stderr)
            meta['sha256'] = '1' * 64
            sidecar.write_text(json.dumps(meta))
            bad = run_bin(TEST_FLASH, '--cli', 'plan', str(image), '--from-dump', str(dump))
            self.assertEqual(bad.returncode, 2)
            self.assertIn(b'does not match', bad.stderr)

    def test_automatic_writer_backs_up_without_filename_or_model(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fw = root / 'candidate.bin'
            # Match the writer simulator except for one byte in a code sector.
            data = bytearray(((i * 29) ^ (i >> 8) ^ (i >> 16) ^ 0x33) & 255
                             for i in range(2 * 1024 * 1024))
            data[0x1000:0x100b] = b'Kuycon G32X'
            data[0x2000:0x2007] = b'RTD2738'
            data[0x1ab000:0x1ac000] = bytes([0xaa]) * 4096
            data[0x1d0000:0x1d1000] = bytes([0xbb]) * 4096
            data[0x8000] ^= 0xff
            fw.write_bytes(data)
            run = run_bin(TEST_FLASH, '--cli', str(fw), '--confirm-flash', cwd=root)
            self.assertEqual(run.returncode, 0, run.stderr)
            backup, = root.glob('G32X-backup-*.bin')
            report = json.loads(Path(str(backup) + '.flash.json').read_text())
            self.assertEqual(report['profile_source'], 'live_sfdp')
            self.assertTrue(report['backup_verified'])
            self.assertTrue(report['final_verify_matched'])
            self.assertEqual(report['sectors_erased'], 1)
            self.assertEqual(hashlib.sha256(backup.read_bytes()).hexdigest(), report['backup_sha256'])

    def test_interactive_confirmation_precedes_isp(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fw = root / 'candidate.bin'
            data = bytearray(0x200000)
            data[12:23] = b'Kuycon G32X'
            data[32:39] = b'RTD2738'
            fw.write_bytes(data)
            for action in ('no', 'sigint', 'partial', 'partial-nonblocking', 'eof', 'pending', 'accepted'):
                with self.subTest(action=action):
                    report = root / f'{action}.json'
                    backup = root / f'{action}.bin'
                    args = [TEST_FLASH, '--cli', fw, '--backup', backup, '--report', report]
                    env = os.environ.copy()
                    if action == 'pending':
                        env['G32X_TEST_FAULT'] = 'interrupt_during_discovery'
                    if action == 'accepted':
                        backup.write_bytes(b'existing backup')
                    master, slave = pty.openpty()
                    try:
                        if action.startswith('partial'):
                            tty.setcbreak(slave)
                            os.set_blocking(slave, action == 'partial')
                        with managed_process(args, cwd=root, env=env, stdin=slave,
                                             stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                            if action == 'pending':
                                _, err = proc.communicate(timeout=5)  # No input or second signal.
                            else:
                                def respond():
                                    if action.startswith('partial'):
                                        os.write(master, b'y')
                                        proc.send_signal(signal.SIGHUP)
                                    elif action == 'sigint':
                                        proc.send_signal(signal.SIGINT)
                                    else:
                                        os.write(master, {'accepted': b'YeS\n', 'no': b'n\n', 'eof': b'\x04'}[action])
                                _, err = respond_at_prompt(proc, respond)
                                self.assertIn(b'[y/N]', err)
                            expected = 6 if action == 'accepted' else 130
                            self.assertEqual(proc.returncode, expected, err)
                            self.assertEqual(os.get_blocking(slave), action != 'partial-nonblocking')
                    finally:
                        os.close(slave)
                        os.close(master)
                    self.assertFalse(Path(str(report) + '.partial').exists())
                    self.assertFalse(Path(str(backup) + '.partial').exists())
                    result = json.loads(report.read_text())
                    self.assertFalse(result['entry_attempted'])
                    self.assertEqual(result['exit_code'], expected)
                    self.assertEqual(result['i2c_writes'], 0)
                    if action == 'accepted':
                        self.assertIn('Backup file already exists', result['error'])
                        self.assertEqual(backup.read_bytes(), b'existing backup')
                    else:
                        self.assertFalse(backup.exists())

    def test_prompt_timeout_reaps_a_stalled_subprocess(self):
        for message, stage in [(b'unexpected prompt', 'waiting for'), (b'[y/N]', 'after')]:
            with self.subTest(stage=stage):
                child = f'import os, signal; os.write(2, {message!r}); signal.pause()'
                with self.assertRaisesRegex(AssertionError, f'Timed out {stage}') as error:
                    with managed_process([sys.executable, '-c', child], stdout=subprocess.PIPE,
                                         stderr=subprocess.PIPE) as proc:
                        respond_at_prompt(proc, lambda: None, timeout=1)
                self.assertIn(str(message), str(error.exception))
                self.assertEqual(proc.returncode, -signal.SIGKILL)

    def test_offline_plan_on_synthetic_2mib_images(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)
            cur = bytearray(b'\xaa' * (2 * 1024 * 1024))
            cur[0x1000:0x100b] = b'Kuycon G32X'
            cur[0x2000:0x2007] = b'RTD2738'
            fw = bytearray(cur)
            fw[0x5000:0x6000] = b'\x55' * 4096      # 1 code sector changed
            fw[0x1ab000:0x1ac000] = b'\xff' * 4096  # bank 1A differs

            cur_path = p / 'cur.bin'
            fw_path = p / 'fw.bin'
            cur_path.write_bytes(cur)
            fw_path.write_bytes(fw)

            rep1 = p / 'plan1.json'
            r1 = run_bin(TEST_FLASH, '--cli', 'plan', '--image', str(fw_path),
                         '--from-dump', str(cur_path), '--report', str(rep1))
            self.assertEqual(r1.returncode, 0, r1.stderr)
            d1 = json.loads(rep1.read_text())
            self.assertIs(d1['success'], True)
            self.assertIs(d1['offline_plan'], True)
            self.assertIs(d1['flash_modified'], False)
            self.assertEqual(d1['sectors_changed'], 1)
            self.assertEqual(d1['erase_bytes_if_4k'], 4096)
            self.assertEqual(d1['erase_bytes_if_64k'], 65536)
            self.assertNotIn('erase_bytes_planned', d1)

            rep2 = p / 'plan2.json'
            r2 = run_bin(TEST_FLASH, '--cli', 'plan', '--image', str(fw_path),
                         '--from-dump', str(cur_path), '--overwrite-settings',
                         '--report', str(rep2))
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(json.loads(rep2.read_text())['sectors_changed'], 2)
            for model, amount in [('MX25L1605', 65536), ('MX25L1605D', 4096)]:
                rep = p / (model + '.json')
                result = run_bin(TEST_FLASH, '--cli', 'plan', '--image', str(fw_path),
                                 '--from-dump', str(cur_path), '--chip-model', model, '--report', str(rep))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(rep.read_text())['erase_bytes_planned'], amount)

    def test_rcdtool_checksum_and_settings_only_bank_comparison(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dump, image = root / 'dump.bin', root / 'image.bin'
            data = bytearray(0x200000)
            data[-256:] = b'\xff' * 256
            dump.write_bytes(data)
            data[0x1a0000:0x1a0002] = b'\xff\x03'  # 257 * 255 + 3 = 0x00010002
            image.write_bytes(data)
            for name, options, kept in [('default', [], 2), ('overwrite', ['--overwrite-settings'], 0)]:
                with self.subTest(name=name):
                    path = root / f'{name}.json'
                    result = run_bin(TEST_FLASH, '--cli', 'plan', str(image), '--from-dump', str(dump),
                                     '--allow-missing-markers', '--report', str(path), *options)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    report = json.loads(path.read_bytes())
                    self.assertEqual(report['image_sum16'], '0x0002')
                    self.assertEqual(report['image_sum32'], '0x00010002')
                    self.assertEqual(report['rcdtool_big_bin_checksum'], '0001 0002')
                    self.assertIn(b'Big Bin CheckSum(0x) 0001 0002', result.stdout)
                    self.assertIn(b'Raw image matches 31 of 32 banks', result.stdout)
                    self.assertIn(f'Bank 0x1A  2 differing bytes, {kept} preserved, {2 - kept} after preservation'
                                  .encode(), result.stdout)
                    self.assertNotIn(b'Bank 0x00', result.stdout)
                    comparison = report['bank_comparison']
                    self.assertEqual(comparison['bank_size_bytes'], 65536)
                    self.assertEqual(comparison['raw_differing_bytes'], 2)
                    self.assertEqual(comparison['preserved_differing_bytes'], kept)
                    self.assertEqual(comparison['effective_differing_bytes'], 2 - kept)
                    self.assertEqual(len(comparison['banks']), 32)
                    for index, bank in enumerate(comparison['banks']):
                        self.assertEqual(bank, {'bank': index, 'length_bytes': 65536,
                                               'raw_differing_bytes': 2 if index == 0x1a else 0,
                                               'preserved_differing_bytes': kept if index == 0x1a else 0,
                                               'effective_differing_bytes': 2 - kept if index == 0x1a else 0})
                    self.assertEqual(report['erase_bytes_if_4k'], 0 if kept else 4096)
                    self.assertEqual(report['i2c_writes'], 0)

    def test_overlapping_preserves_and_partial_final_bank(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dump, image = root / 'dump.bin', root / 'image.bin'
            data = bytearray(0x201000)
            data[0xffff] = 5  # Both files sum to five despite differing in five places.
            dump.write_bytes(data)
            for offset in (0xffff, 0x10000, 0x10001, 0x11000, len(data) - 1):
                data[offset] = 1
            image.write_bytes(data)
            path = root / 'plan.json'
            args = ['--cli', 'plan', str(image), '--from-dump', str(dump), '--allow-missing-markers',
                    '--preserve-range', '0xf000:0x2000', '--preserve-range', '0x10000:0x1000']
            result = run_bin(TEST_FLASH, *args, '--report', str(path))
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads(path.read_bytes())
            comparison = report['bank_comparison']
            self.assertEqual(report['image_sum32'], '0x00000005')
            self.assertNotEqual(report['image_sha256'], report['current_sha256'])
            self.assertEqual(comparison['raw_differing_bytes'], 5)
            self.assertEqual(comparison['preserved_differing_bytes'], 3)
            self.assertEqual(comparison['effective_differing_bytes'], 2)
            banks = comparison['banks']
            self.assertEqual(len(banks), 33)
            self.assertEqual([(b['bank'], b['raw_differing_bytes'], b['effective_differing_bytes'])
                              for b in banks if b['raw_differing_bytes']], [(0, 1, 0), (1, 3, 1), (32, 1, 1)])
            self.assertEqual(banks[-1]['length_bytes'], 4096)
            self.assertEqual(report['erase_bytes_if_4k'], 8192)
            self.assertIn(b'Raw image matches 30 of 33 banks', result.stdout)
            self.assertIn(b'Bank 0x00  1 differing byte, 1 preserved, 0 after preservation.', result.stdout)
            # Closed stdout on offline plan reports exit 6 while retaining computed plan metadata.
            broken = root / 'broken_plan.json'
            with closed_output() as fd:
                res = subprocess.run([TEST_FLASH, *args, '--report', broken], stdout=fd, stderr=subprocess.PIPE, timeout=10)
            self.assertEqual(res.returncode, 6, res.stderr)
            broken_report = json.loads(broken.read_bytes())
            self.assertNotIn('offline_plan', broken_report)
            self.assertEqual(broken_report['current_sha256'], report['current_sha256'])
            self.assertEqual(broken_report['merged_sha256'], report['merged_sha256'])
            self.assertFalse(broken_report['flash_modified'])


class TestSavedSFDP(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.dump = self.root / 'dump.bin'
        result = run_bin(TEST_MAIN, '--cli', 'dump', '--output', str(self.dump))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.sidecar = self.root / 'dump.bin.json'
        self.manifest = json.loads(self.sidecar.read_bytes())
        self.image = self.root / 'candidate.bin'
        self.image.write_bytes(self.dump.read_bytes())

    def plan(self, manifest, model=None, status=None):
        self.sidecar.write_text(json.dumps(manifest))
        path = self.root / 'plan.json'
        path.unlink(missing_ok=True)
        args = ['--cli', 'plan', str(self.image), '--from-dump', str(self.dump), '--report', str(path)]
        if model:
            args.extend(['--chip-model', model])
        if status is not None:
            status_file = self.root / 'status.json'
            status_file.write_text(json.dumps(dict(status, command='status')))
            args.extend(['--status-report', str(status_file)])
        result = run_bin(TEST_FLASH, *args)
        report = json.loads(path.read_bytes())
        self.assertFalse(report['entry_attempted'])
        self.assertEqual(report['i2c_writes'], 0)
        return result, report

    def test_offline_plan_checks_both_backup_reports_and_status(self):
        second = self.root / 'dump.bin.flash.json'
        writer = dict(self.manifest, command='flash', backup_verified=True,
                      backup_sha256=self.manifest['sha256'])
        second.write_text(json.dumps(writer))
        legacy = {key: value for key, value in self.manifest.items() if not key.startswith('sfdp_')}
        for first in (legacy, self.manifest):
            result, report = self.plan(first, status=self.manifest)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(report['source_dump_verified'])
            self.assertTrue(report['status_metadata_consistent'])
            self.assertEqual(report['erase_unit_bytes'], 4096)

        old_chip = dict(legacy, sfdp_supported=False, sfdp_header_hex='ff' * 16)
        result, report = self.plan(old_chip, model='MX25L1605')
        self.assertEqual(result.returncode, 2)
        self.assertIn('SFDP differs', report['error'])
        self.assertNotIn('erase_offsets', report)

        # A legacy first sidecar cannot mask a disagreement between the other two.
        status = deepcopy(self.manifest)
        status['sfdp_tables'][1]['data_hex'] = '00' * 16
        result, report = self.plan(legacy, status=status)
        self.assertEqual(result.returncode, 2)
        self.assertIn('SFDP differs', report['error'])
        self.assertFalse(report['status_metadata_consistent'])

        other = dict(writer['display'], edid_sha256='a' * 64)
        for bad in (dict(writer, display=other), dict(writer, backup_sha256='0' * 64),
                    dict(writer, backup_verified=False), dict(writer, sfdp_tables=[])):
            second.write_text(json.dumps(bad))
            result, report = self.plan(self.manifest)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertNotIn('erase_offsets', report)

    def test_malformed_parameter_tables_fail_offline_planning(self):
        tables = self.manifest['sfdp_tables']
        for label, bad in [
            ('invalid hex', [tables[0], dict(tables[1], data_hex='zz' * 16)]),
            ('short data', [tables[0], dict(tables[1], data_hex='00')]),
            ('bad header', [tables[0], dict(tables[1], header_hex='bad')]),
            ('out-of-range table', [tables[0], dict(tables[1], header_hex='c2000104ffffffff')]),
            ('zero-length table', [tables[0], dict(tables[1], header_hex='c2000100600000ff', data_hex='')]),
            ('invalid entry', [tables[0], None]),
            ('missing entry', [tables[0]]),
            ('wrong type', {}),
            ('wrong basic table', [dict(tables[0], data_hex='00' * 36), tables[1]]),
        ]:
            with self.subTest(label):
                damaged = dict(self.manifest, sfdp_tables=bad)
                for backup, status in [(damaged, None), (self.manifest, damaged), (damaged, self.manifest)]:
                    result, report = self.plan(backup, status=status)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn('SFDP', report['error'])
        for support_flag in [False, 'invalid', None]:
            with self.subTest(support_flag=support_flag):
                result, report = self.plan(dict(self.manifest, sfdp_supported=support_flag))
                self.assertEqual(result.returncode, 2)
                self.assertIn('SFDP', report['error'])

    def test_legacy_and_full_reports_cross_check_the_dump_geometry(self):
        full = self.manifest
        legacy = {k: v for k, v in full.items() if k not in ('sfdp_tables', 'sfdp_header_count')}
        for backup, status in [(full, legacy), (legacy, full)]:
            with self.subTest(backup_has_vendor_table='sfdp_tables' in backup):
                result, report = self.plan(backup, 'MX25V1606F', status)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(b'Raw image matches 32 of 32 banks', result.stdout)
                self.assertEqual(report['bank_comparison']['raw_differing_bytes'], 0)
                self.assertEqual(report['bank_comparison']['effective_differing_bytes'], 0)
                self.assertEqual(report['erase_unit_bytes'], 4096)
                self.assertEqual(report['geometry_source'], 'backup_report')
                self.assertNotIn('status_identity_matched', report)
                self.assertTrue(report['status_metadata_consistent'])
                result, report = self.plan(backup, 'MX25V16066', status)
                self.assertEqual(result.returncode, 2)
                self.assertIn('conflicts with the saved SFDP', report['error'])
        # A lone legacy BFPT provides erase geometry without confirming a live write profile.
        for model in (None, 'MX25V1606F'):
            result, report = self.plan(legacy, model)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(report['erase_unit_bytes'], 4096)
            self.assertEqual(report['geometry_source'], 'backup_report')
        result, report = self.plan(legacy, 'MX25L1605')
        self.assertEqual(result.returncode, 2)
        self.assertIn('conflicts with the saved SFDP', report['error'])
        # A complete 1-table SFDP with no vendor table conflicts with SFDP Macronix models.
        one_table = deepcopy(full)
        one_table['sfdp_header_hex'] = full['sfdp_header_hex'][:12] + '00' + full['sfdp_header_hex'][14:]
        one_table['sfdp_header_count'] = 1
        one_table['sfdp_tables'] = [full['sfdp_tables'][0]]
        result, report = self.plan(one_table, 'MX25V1606F')
        self.assertEqual(result.returncode, 2)
        self.assertIn('conflicts with the saved SFDP', report['error'])
        # JSON integers must not pass for booleans, nor booleans for integer counts.
        for bad_name, bad_manifest, bad_status in [
            ('sfdp_supported_int', dict(full, sfdp_supported=1), None),
            ('dump_verified_int', dict(full, dump_verified=1), None),
            ('status_success_int', full, dict(full, command='status', success=1)),
            ('header_count_bool', dict(one_table, sfdp_header_count=True), None),
            ('header_count_float', dict(one_table, sfdp_header_count=1.0), None),
        ]:
            with self.subTest(bad_json_type=bad_name):
                result, report = self.plan(bad_manifest, status=bad_status)
                self.assertEqual(result.returncode, 2, report)
        # Displays of the same raw bytes may use different hex case or annotations.
        equivalent = deepcopy(full)
        equivalent['sfdp_tables'][1]['data_hex'] = full['sfdp_tables'][1]['data_hex'].upper()
        equivalent['sfdp_tables'][1].pop('offset_hex')
        result, _ = self.plan(full, 'MX25V1606F', equivalent)
        self.assertEqual(result.returncode, 0, result.stderr)
        # The basic table is present in both formats and must agree byte for byte.
        different = dict(legacy, sfdp_bfpt_hex=legacy['sfdp_bfpt_hex'][:-2] + 'fe')
        for backup, status in [(full, different), (different, full)]:
            result, report = self.plan(backup, status=status)
            self.assertEqual(result.returncode, 2)
            self.assertIn('SFDP differs', report['error'])
        without_sfdp = {k: v for k, v in full.items() if not k.startswith('sfdp_')}
        result, report = self.plan(full, status=without_sfdp)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(report['geometry_source'], 'backup_report')

    def test_unsupported_sfdp_checks_each_raw_header_independently(self):
        absent = {k: v for k, v in self.manifest.items() if not k.startswith('sfdp_')}
        absent['sfdp_supported'] = False
        corrupt = dict(absent, sfdp_header_hex='dead' + 'ff' * 14)
        for backup, status in [(absent, corrupt), (corrupt, absent), (corrupt, None)]:
            for model in (None, 'MX25L1605D'):
                with self.subTest(backup=backup.get('sfdp_header_hex'), model=model):
                    result, report = self.plan(backup, model, status)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn('SFDP', report['error'])
                    self.assertNotIn('erase_unit_bytes', report)
        for fill in ('00', 'ff'):
            blank = dict(absent, sfdp_header_hex=fill * 16)
            for backup, status in [(absent, blank), (blank, absent)]:
                result, report = self.plan(backup, 'MX25L1605D', status)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(report['erase_unit_bytes'], 4096)

    def test_saved_header_count_requires_consistent_sfdp_evidence(self):
        legacy = {k: v for k, v in self.manifest.items() if not k.startswith('sfdp_')}
        unsupported = dict(legacy, sfdp_supported=False)
        cases = [(legacy, 0), (legacy, True), (unsupported, True), (unsupported, False),
                 (unsupported, 2), (unsupported, -1), (unsupported, '0'), (unsupported, None),
                 (unsupported, 0.0), (self.manifest, 0), (self.manifest, 2.0)]
        for base, count in cases:
            bad = dict(base, sfdp_header_count=count)
            for source in ('backup', 'status'):
                with self.subTest(supported=base.get('sfdp_supported'), count=repr(count), source=source):
                    backup, status = (bad, None) if source == 'backup' else (legacy, bad)
                    result, report = self.plan(backup, 'MX25L1605', status)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn('Invalid saved SFDP', report['error'])
                    self.assertNotIn('erase_offsets', report)
        # A legacy sidecar or an explicitly empty capture can use the marking.
        for empty in (legacy, unsupported, dict(unsupported, sfdp_header_count=0)):
            result, report = self.plan(empty, 'MX25L1605', empty)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(report['erase_unit_bytes'], 65536)

    def test_capacity_is_compared_by_value_in_both_reports(self):
        size = self.dump.stat().st_size
        for capacity, expected in [(float(size), 0), (size + 0.5, 2), (True, 2), (str(size), 2)]:
            altered = dict(self.manifest, capacity_bytes=capacity)
            for source, backup, status in [('backup', altered, None), ('status', self.manifest, altered)]:
                with self.subTest(source=source, capacity=capacity):
                    result, report = self.plan(backup, status=status)
                    self.assertEqual(result.returncode, expected, report)
                    if expected == 0:
                        self.assertTrue(report['offline_plan'])
                        self.assertEqual(report['erase_unit_bytes'], 4096)

    def test_offline_plan_cancels_during_metadata_and_output(self):
        self.sidecar.unlink()
        status = self.root / 'status.json'
        status.write_text(json.dumps(dict(self.manifest, command='status')))
        for stream in ('stderr', 'stdout'):
            with self.subTest(stream=stream):
                report_path = self.root / f'cancel-{stream}.json'
                args = [TEST_FLASH, '--cli', 'plan', self.image, '--from-dump', self.dump,
                        '--status-report', status, '--report', report_path]
                result = interrupt_blocked_output(args, stream, signal.SIGINT)
                self.assertEqual(result.returncode, 130, result.stderr)
                report = json.loads(report_path.read_bytes())
                self.assertEqual(report['exit_code'], 130)
                self.assertFalse(report['success'])
                self.assertIn('Interrupted', report['error'])
                self.assertNotIn('interrupted_during_cleanup', report)
                self.assertNotIn('offline_plan', report)
                self.assertFalse(report['entry_attempted'])
                self.assertEqual(report['i2c_writes'], 0)
                if stream == 'stderr':
                    self.assertEqual(result.stdout, b'')
                    self.assertNotIn('sectors_changed', report)
                    self.assertNotIn('merged_sha256', report)
                else:
                    self.assertEqual(report['current_sha256'], self.manifest['sha256'])
                    self.assertEqual(report['merged_sha256'], self.manifest['sha256'])
                    self.assertFalse(report['flash_modified'])

    def test_fast_capture_can_inform_an_offline_plan(self):
        self.dump = self.root / 'fast.bin'
        self.sidecar = self.root / 'fast.bin.json'
        result = run_bin(TEST_MAIN, '--cli', '--fast', '--output', str(self.dump))
        self.assertEqual(result.returncode, 0, result.stderr)
        quick = json.loads(self.sidecar.read_bytes())
        self.assertIs(quick['dump_verified'], False)
        self.assertEqual(quick['backup_read_chunks'], [128, 64])
        result, report = self.plan(quick)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(b'fast capture', result.stderr)
        self.assertIs(report['source_dump_verified'], False)
        self.assertEqual(report['geometry_source'], 'backup_report')
        self.assertEqual(report['erase_unit_bytes'], 4096)
        for key in ('dump_file', 'verification_sha256', 'two_full_reads_identical',
                    'g32x_firmware_markers_found', 'backup_verification_method'):
            incomplete = quick.copy()
            incomplete.pop(key)
            with self.subTest(missing=key):
                result, report = self.plan(incomplete)
                self.assertEqual(result.returncode, 2)
                self.assertIn('completed capture', report['error'])
                self.assertNotIn('erase_offsets', report)

    def test_identical_edids_and_jedec_do_not_bind_a_separate_status(self):
        old = {k: v for k, v in self.manifest.items() if not k.startswith('sfdp_')}
        foreign = deepcopy(self.manifest)
        foreign['display']['registry_path'] += '/other'
        result, report = self.plan(old, status=foreign)
        self.assertEqual(result.returncode, 2)
        self.assertIn('connector differs', report['error'])
        for port in (self.manifest['display']['registry_path'], None):
            with self.subTest(port=port):
                foreign['display']['registry_id'] += 1
                if port is None:
                    del foreign['display']['registry_path']
                else:
                    foreign['display']['registry_path'] = port
                result, report = self.plan(old, status=foreign)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn('status_identity_matched', report)
                self.assertTrue(report['status_metadata_consistent'])
                self.assertNotIn('erase_offsets', report)
                self.assertIn('erase_bytes_if_64k', report)
                result, report = self.plan(self.manifest, status=foreign)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(report['geometry_source'], 'backup_report')

    def test_reserved_density_exponent_is_rejected_in_each_saved_input(self):
        bad = deepcopy(self.manifest)
        data = bytearray.fromhex(bad['sfdp_bfpt_hex'])
        data[4:8] = (0x80000018).to_bytes(4, 'little')
        bad['sfdp_bfpt_hex'] = bad['sfdp_tables'][0]['data_hex'] = data.hex()
        for manifest, status in [(bad, None), (self.manifest, bad)]:
            result, report = self.plan(manifest, 'MX25V1606F', status)
            self.assertEqual(result.returncode, 2)
            self.assertIn('exponent N', report['error'])
            self.assertNotIn('erase_unit_bytes', report)


class TestHostFailures(unittest.TestCase):
    def test_help_and_reports_use_the_build_version(self):
        self.assertRegex(VERSION, r'^\d+\.\d+\.\d+(?:\+[a-f0-9]{12,40})?$')
        for binary, name in [(TEST_MAIN, 'g32x-dump'), (TEST_FLASH, 'g32x-flash')]:
            with self.subTest(tool=name), tempfile.TemporaryDirectory() as tmp:
                usage = run_bin(binary, '--cli', '--help')
                self.assertTrue(usage.stdout.startswith(f'{name} {VERSION} '.encode()))
                path = Path(tmp) / 'report.json'
                result = run_bin(binary, '--cli', 'list', '--report', str(path))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(path.read_bytes())['tool_version'], VERSION)

    def test_short_trace_fails_after_isp_cleanup_and_records_the_error(self):
        for binary, command in [(TEST_MAIN, 'id'), (TEST_FLASH, 'status')]:
            with self.subTest(command=command), tempfile.TemporaryDirectory() as tmp:
                complete = Path(tmp) / 'complete.jsonl'
                control = run_bin(binary, '--cli', command, '--trace', str(complete))
                self.assertEqual(control.returncode, 0, control.stderr)
                limit = complete.stat().st_size - 10

                def limit_trace_size():
                    signal.signal(signal.SIGXFSZ, signal.SIG_DFL)
                    resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

                trace = Path(tmp) / 'short.jsonl'
                path = Path(tmp) / 'report.json'
                result = subprocess.run([binary, '--cli', command, '--trace', trace, '--report', path],
                                        capture_output=True, timeout=10, preexec_fn=limit_trace_size,
                                        env=dict(os.environ, LLVM_PROFILE_FILE=os.devnull))
                self.assertEqual(result.returncode, 6, result.stderr)
                self.assertLess(trace.stat().st_size, complete.stat().st_size)
                report = json.loads(path.read_bytes())
                self.assertTrue(report['reset_confirmed'])
                self.assertFalse(report['success'])
                self.assertEqual(report['exit_code'], 6)
                self.assertIn('trace', report['trace_error'])
                self.assertIn(report['trace_error'].encode(), result.stderr)

    def test_interrupt_after_report_reservation_publishes_cancellation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            image = root / 'candidate.bin'
            data = bytearray(0x200000)
            data[:11] = b'Kuycon G32X'
            data[32:39] = b'RTD2738'
            image.write_bytes(data)
            for binary, args in [(TEST_MAIN, ['dump', '--output']),
                                 (TEST_FLASH, ['flash', str(image), '--confirm-flash', '--backup'])]:
                with self.subTest(binary=binary.name):
                    backup = root / f'{binary.name}.bin'
                    path = root / f'{binary.name}.json'
                    result = run_bin(binary, '--cli', *args, str(backup), '--report', str(path),
                                     env=dict(os.environ, G32X_TEST_FAULT='interrupt_after_reservation'))
                    self.assertEqual(result.returncode, 130, result.stderr)
                    report = json.loads(path.read_bytes())
                    self.assertEqual(report['exit_code'], 130)
                    self.assertFalse(report['success'])
                    self.assertIn('Interrupted', report['error'])
                    self.assertNotIn('displays', report)
                    self.assertFalse(report['entry_attempted'])
                    self.assertEqual(report['i2c_reads'], 0)
                    self.assertFalse(backup.exists())
                    self.assertEqual(list(root.glob('*.partial')), [])

    def test_list_cancels_while_stdout_stays_full(self):
        for binary, sig in [(TEST_MAIN, signal.SIGINT), (TEST_FLASH, signal.SIGTERM)]:
            with self.subTest(binary=binary.name), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / 'list.json'
                result = interrupt_blocked_output([binary, '--cli', 'list', '--report', path], 'stdout', sig)
                self.assertEqual(result.returncode, 130, result.stderr)
                report = json.loads(path.read_bytes())
                self.assertFalse(report['success'])
                self.assertEqual(report['exit_code'], 130)
                self.assertIn('Interrupted', report['error'])
                self.assertNotIn('interrupted_during_cleanup', report)
                self.assertFalse(report['entry_attempted'])
                self.assertFalse(Path(str(path) + '.partial').exists())

    def test_probe_id_and_status_require_delivery_of_the_result(self):
        for binary, command in [(TEST_MAIN, 'probe'), (TEST_MAIN, 'id'), (TEST_FLASH, 'status')]:
            for cancel in (False, True):
                with self.subTest(command=command, cancel=cancel), tempfile.TemporaryDirectory() as tmp:
                    path = Path(tmp) / 'result.json'
                    args = [binary, '--cli', command, '--report', path]
                    if cancel:
                        result = interrupt_blocked_output(args, 'stdout', signal.SIGINT)
                    else:
                        with closed_output() as writer:
                            result = subprocess.run(args, stdout=writer, stderr=subprocess.PIPE, timeout=5)
                    report = json.loads(path.read_bytes())
                    self.assertEqual(result.returncode, 130 if cancel else 6, report)
                    self.assertEqual(report['exit_code'], result.returncode)
                    self.assertFalse(report['success'])
                    self.assertIn('Interrupted' if cancel else 'stdout', report['error'])
                    self.assertNotIn('interrupted_during_cleanup', report)
                    self.assertEqual(report['entry_attempted'], command != 'probe')
                    self.assertEqual(report['reset_confirmed'], command != 'probe')

    def test_isp_cleanup_completes_with_both_output_pipes_full(self):
        for binary, command in [(TEST_MAIN, 'id'), (TEST_FLASH, 'status')]:
            with self.subTest(command=command), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / 'session.json'
                args = [binary, '--cli', command, '--report', path]
                with pipe_ends() as (_, out), pipe_ends() as (_, err):
                    fill_pipe(out)
                    with observe_write(args, 'stdout', stdout=out, stderr=err) as (proc, _):
                        fill_pipe(err)  # Active ISP session; neither consumer will drain.
                        proc.send_signal(signal.SIGINT)
                        self.assertEqual(proc.wait(timeout=5), 130)
                report = json.loads(path.read_bytes())
                self.assertTrue(report['entry_attempted'])
                self.assertTrue(report['reset_confirmed'])
                self.assertEqual(report['exit_code'], 130)
                self.assertFalse(report['success'])

    def test_competing_writer_can_fill_stdout_immediately_before_write(self):
        for blocking in (True, False):
            with self.subTest(blocking=blocking), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / 'list.json'
                args = [TEST_MAIN, '--cli', 'list', '--report', path]
                with pipe_ends() as (_, writer):
                    os.set_blocking(writer, blocking)
                    with observe_write(args, 'stdout', gate=True, stdout=writer, stderr=subprocess.PIPE) as (proc, sync):
                        self.assertEqual(os.get_blocking(writer), blocking)
                        self.assertGreater(fill_pipe(writer), 0)
                        sync.sendall(b'G')
                        wait_for_write_event(sync, b'W')
                        proc.send_signal(signal.SIGINT)
                        _, err = proc.communicate(timeout=5)
                        self.assertEqual(proc.returncode, 130, err)
                        self.assertEqual(os.get_blocking(writer), blocking)
                self.assertEqual(json.loads(path.read_bytes())['error'], 'Interrupted.')

    def test_killing_blocked_output_preserves_the_inherited_descriptor_flags(self):
        for blocking in (True, False):
            with self.subTest(blocking=blocking), tempfile.TemporaryDirectory() as tmp, pipe_ends() as (_, writer):
                os.set_blocking(writer, blocking)
                fill_pipe(writer)
                env = dict(os.environ, G32X_TEST_LOCK_DIR=tmp)
                with observe_write([TEST_MAIN, '--cli', 'list'], 'stdout', env=env, stdout=writer,
                                   stderr=subprocess.PIPE) as (proc, _):
                    proc.kill()
                    self.assertEqual(proc.wait(timeout=5), -signal.SIGKILL)
                    self.assertEqual(os.get_blocking(writer), blocking)

    def test_completed_backup_survives_a_closed_stdout(self):
        with tempfile.TemporaryDirectory() as tmp, closed_output() as writer:
            backup = Path(tmp) / 'backup.bin'
            result = subprocess.run([TEST_MAIN, '--cli', 'dump', '--output', backup],
                                    stdout=writer, stderr=subprocess.PIPE, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads(Path(str(backup) + '.json').read_bytes())
            self.assertTrue(report['dump_verified'])
            self.assertTrue(report['reset_confirmed'])
            self.assertEqual(report['sha256'], hashlib.sha256(backup.read_bytes()).hexdigest())

    def test_error_diagnostic_waits_briefly_for_its_reader_after_publishing(self):
        for drain in (True, False):
            with self.subTest(drain=drain), tempfile.TemporaryDirectory() as tmp, pipe_ends() as (reader, writer):
                filled = fill_pipe(writer)
                path = Path(tmp) / 'error.json'
                args = [TEST_MAIN, '--cli', 'list', '--report', path]
                env = dict(os.environ, G32X_TEST_FAULT='enumeration')
                with observe_write(args, 'stderr', env=env, stdout=subprocess.PIPE, stderr=writer) as (proc, _):
                    report = json.loads(path.read_bytes())
                    self.assertEqual(report['exit_code'], 3)
                    if drain:
                        while filled:
                            filled -= len(os.read(reader, min(filled, 65536)))
                    self.assertEqual(proc.wait(timeout=5), 3)
                    if drain:
                        os.set_blocking(reader, False)
                        self.assertIn(report['error'].encode(), os.read(reader, 4096))

    def test_status_resets_and_publishes_before_its_first_diagnostic(self):
        with tempfile.TemporaryDirectory() as tmp, closed_output() as out, pipe_ends() as (reader, writer):
            filled = fill_pipe(writer)
            path = Path(tmp) / 'status.json'
            args = [TEST_FLASH, '--cli', 'status', '--report', path]
            with observe_write(args, 'stderr', stdout=out, stderr=writer) as (proc, _):
                report = json.loads(path.read_bytes())
                self.assertTrue(report['reset_confirmed'])
                self.assertEqual(report['exit_code'], 6)
                while filled:
                    filled -= len(os.read(reader, min(filled, 65536)))
                self.assertEqual(proc.wait(timeout=5), 6)
                os.set_blocking(reader, False)
                diagnostic = os.read(reader, 4096)
                self.assertIn(report['error'].encode(), diagnostic)
                self.assertIn(b'Normal mode confirmed.', diagnostic)

    def test_enumeration_failure_is_distinct_from_an_empty_list(self):
        for binary in (TEST_MAIN, TEST_FLASH):
            for fault, expected in [('empty_inventory', 0), ('enumeration', 3)]:
                with self.subTest(binary=binary.name, fault=fault), tempfile.TemporaryDirectory() as tmp:
                    path = Path(tmp) / 'list.json'
                    result = run_bin(binary, '--cli', 'list', '--report', str(path),
                                     env=dict(os.environ, G32X_TEST_FAULT=fault))
                    self.assertEqual(result.returncode, expected, result.stderr)
                    report = json.loads(path.read_bytes())
                    self.assertEqual(report['exit_code'], expected)
                    if expected:
                        self.assertIn('enumerate', report['error'])
                        self.assertEqual(result.stdout, b'')
                    else:
                        self.assertEqual(json.loads(result.stdout), [])

    def test_list_reports_stdout_errors_including_a_closed_pipe(self):
        for binary in (TEST_MAIN, TEST_FLASH):
            for broken_pipe in (False, True):
                with self.subTest(binary=binary.name, pipe=broken_pipe), tempfile.TemporaryDirectory() as tmp:
                    path = Path(tmp) / 'list.json'
                    if broken_pipe:
                        reader, fd = os.pipe()
                        os.close(reader)
                    else:
                        fd = os.open(os.devnull, os.O_RDONLY)
                    try:
                        result = subprocess.run([binary, '--cli', 'list', '--report', path],
                                                stdout=fd, stderr=subprocess.PIPE, timeout=10)
                    finally:
                        os.close(fd)
                    self.assertEqual(result.returncode, 6, result.stderr)
                    report = json.loads(path.read_bytes())
                    self.assertFalse(report['success'])
                    self.assertEqual(report['exit_code'], 6)

    def test_report_is_only_published_after_a_successful_sync(self):
        for binary in (TEST_MAIN, TEST_FLASH):
            for fault, expected in [('report_fsync', 6), ('report_kill', -signal.SIGKILL),
                                    ('early_kill', -signal.SIGKILL)]:
                with self.subTest(binary=binary.name, fault=fault), tempfile.TemporaryDirectory() as tmp:
                    path = Path(tmp) / 'report.json'
                    result = run_bin(binary, '--cli', 'list', '--report', str(path),
                                     env=dict(os.environ, G32X_TEST_FAULT=fault, G32X_TEST_LOCK_DIR=tmp))
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertFalse(path.exists())
                    partial = Path(str(path) + '.partial')
                    self.assertEqual(partial.exists(), expected == -signal.SIGKILL)
                    if fault == 'early_kill':
                        self.assertEqual(partial.stat().st_size, 0)

    def test_publication_failure_keeps_durable_diagnostics_with_actual_exit_status(self):
        for binary in (TEST_MAIN, TEST_FLASH):
            for fault, operation in [('report_publish', 0), ('final_fsync', 0), ('enumeration_and_publish', 3)]:
                with self.subTest(binary=binary.name, fault=fault), tempfile.TemporaryDirectory() as tmp:
                    path = Path(tmp) / 'report.json'
                    result = run_bin(binary, '--cli', 'list', '--report', str(path),
                                     env=dict(os.environ, G32X_TEST_FAULT=fault))
                    self.assertEqual(result.returncode, operation or 6, result.stderr)
                    self.assertFalse(path.exists())
                    partial = Path(str(path) + '.partial')
                    self.assertIn(os.fsencode(partial), result.stderr)
                    saved = json.loads(partial.read_bytes())
                    self.assertIs(saved['success'], False)
                    self.assertEqual(saved['exit_code'], result.returncode)
                    self.assertEqual(saved['operation_exit_code'], operation)
                    self.assertIn('not published', saved['report_error'])
                    if operation:
                        self.assertIn('enumerate', saved['error'])
                    self.assertEqual(list(Path(tmp).glob('.g32x-report-*.tmp')), [])

    def test_short_report_write_never_exposes_a_truncated_final_file(self):
        def limit_report_size():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (32, 32))

        for binary in (TEST_MAIN, TEST_FLASH):
            with self.subTest(binary=binary.name), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / 'report.json'
                result = subprocess.run([binary, '--cli', 'list', '--report', path], capture_output=True,
                                        preexec_fn=limit_report_size, timeout=10,
                                        env=dict(os.environ, LLVM_PROFILE_FILE=os.devnull))
                self.assertEqual(result.returncode, 6, result.stderr)
                self.assertFalse(path.exists())
                self.assertFalse(Path(str(path) + '.partial').exists())

    def test_missing_connector_blocks_every_command_that_could_reset(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            image = root / 'image.bin'
            data = bytearray(0x200000)
            data[:18] = b'Kuycon G32XRTD2738'
            image.write_bytes(data)
            env = dict(os.environ, G32X_TEST_FAULT='missing_connector')
            cases = [(TEST_MAIN, ['dump', '--output', str(root / 'dump.bin')]),
                     (TEST_MAIN, ['id']), (TEST_MAIN, ['recover']),
                     (TEST_FLASH, ['status']), (TEST_FLASH, ['recover']),
                     (TEST_FLASH, ['plan', str(image)]),
                     (TEST_FLASH, [str(image), '--confirm-flash', '--backup', str(root / 'backup.bin')])]
            for i, (binary, args) in enumerate(cases):
                with self.subTest(binary=binary.name, args=args):
                    report = root / f'report-{i}.json'
                    result = run_bin(binary, '--cli', *args, '--report', str(report), env=env)
                    self.assertEqual(result.returncode, 3, result.stderr)
                    record = json.loads(report.read_bytes())
                    self.assertIn('connector path', record['error'])
                    self.assertFalse(record['entry_attempted'] or record['reset_attempted'])
                    self.assertEqual(record['i2c_reads'], 0)
                    self.assertEqual(record.get('i2c_writes', record.get('i2c_control_writes')), 0)
            self.assertEqual(run_bin(TEST_MAIN, '--cli', 'probe', env=env).returncode, 0)
            for binary in (TEST_MAIN, TEST_FLASH):
                self.assertEqual(run_bin(binary, '--cli', 'list', env=env).returncode, 0)
            self.assertFalse((root / 'backup.bin').exists())


class TestPartialFiles(unittest.TestCase):
    def test_short_first_write_keeps_only_nonempty_partial_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            image = root / 'image.bin'
            result = run_bin(TEST_MAIN, '--cli', 'dump', '--output', str(image))
            self.assertEqual(result.returncode, 0, result.stderr)
            for tool, command in [(TEST_MAIN, ['dump', '--output']),
                                  (TEST_FLASH, [str(image), '--confirm-flash', '--backup'])]:
                for size in (0, 64):
                    with self.subTest(tool=tool.name, size=size):
                        def limit_file_size():
                            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
                            resource.setrlimit(resource.RLIMIT_FSIZE, (size, size))

                        output = root / f'{tool.name}-{size}.bin'
                        result = subprocess.run([tool, '--cli', *command, output], cwd=root,
                                                stdin=subprocess.DEVNULL, capture_output=True,
                                                preexec_fn=limit_file_size, timeout=10,
                                                env=dict(os.environ, LLVM_PROFILE_FILE=os.devnull))
                        self.assertEqual(result.returncode, 6, result.stderr)
                        self.assertIn(b'File write:' if tool == TEST_MAIN else
                                      b'Could not save verified pre-flash backup', result.stderr)
                        self.assertFalse(output.exists())
                        partial = Path(str(output) + '.partial')
                        if size:
                            self.assertEqual(partial.stat().st_size, size)
                        else:
                            self.assertFalse(partial.exists())


class TestSimulatedDisplayCLI(unittest.TestCase):
    def setUp(self):
        if not TEST_MAIN.exists():
            self.skipTest('build/test_main not built; run make test')

    def run_sim(self, *args):
        return run_bin(TEST_MAIN, '--cli', *args)

    def test_cross_tool_lock_and_pending_update_survive_different_tmpdirs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            shared = root / 'locks'
            shared.mkdir()
            clients = []
            for n, binary in enumerate((TEST_MAIN, TEST_FLASH)):
                tmpdir = root / str(n)
                tmpdir.mkdir()
                env = dict(os.environ, TMPDIR=str(tmpdir), G32X_TEST_LOCK_DIR=str(shared))
                result = run_bin(binary, '--cli', 'list', env=env)
                self.assertEqual(result.returncode, 0, result.stderr)
                clients.append((binary, env, json.loads(result.stdout)[0]))
            display = clients[0][2]
            for binary, env, item in clients:
                with self.subTest(binary=binary.name):
                    with (shared / f"g32x-device-{item['registry_id']}.lock").open('a') as lock:
                        fcntl.flock(lock, fcntl.LOCK_EX)
                        res = run_bin(binary, '--cli', 'recover', env=env)
                        self.assertEqual(res.returncode, 3, res.stderr)
                        self.assertIn(b'lock the display service', res.stderr)
            connector = hashlib.sha256(display['registry_path'].encode()).hexdigest()[:16]
            with (shared / f'g32x-device-{connector}.lock').open('w') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                for binary, env, _ in clients:
                    res = run_bin(binary, '--cli', 'recover', env=env)
                    self.assertEqual(res.returncode, 3, res.stderr)
                    self.assertIn(b'Another instance', res.stderr)
            port_key = hashlib.sha256(display['registry_path'].encode()).hexdigest()
            for key in (display['edid_sha256'], 'port-' + port_key):
                guard = shared / f'g32x-device-{key}.pending'
                guard.touch()
                for binary, env, item in clients:
                    self.assertEqual(display['edid_sha256'], item['edid_sha256'])
                    res = run_bin(binary, '--cli', 'recover', env=env)
                    self.assertEqual(res.returncode, 3, res.stderr)
                    self.assertIn(b'unfinished', res.stderr)
                guard.unlink()

    def test_simulated_list_and_volume_case_and_symlink_rules(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            rep = parent / 'list.json'
            res = self.run_sim('list', '--report', str(rep))
            self.assertEqual(res.returncode, 0, res.stderr)
            data = json.loads(rep.read_text())
            self.assertEqual(data['displays'][0]['name'], 'Kuycon G32X')

            (parent / 'case-probe').touch()
            ignores_case = (parent / 'CASE-PROBE').exists()
            output = parent / 'backup.bin'
            report = parent / 'BACKUP.BIN'
            result = self.run_sim('dump', '--output', str(output), '--report', str(report))
            if ignores_case:
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertFalse(output.exists())
            else:
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output.stat().st_size, 2 * 1024 * 1024)

            files = parent / 'files'
            alias = parent / 'alias'
            files.mkdir()
            alias.symlink_to(files, target_is_directory=True)
            for option, name in [('--report', 'backup.bin'), ('--trace', 'backup.bin.partial'),
                                 ('--trace', 'backup.bin.json')]:
                with self.subTest(option=option, name=name):
                    r = self.run_sim('dump', '--output', str(files / 'backup.bin'), option, str(alias / name))
                    self.assertEqual(r.returncode, 2, r.stderr)
                    self.assertEqual(list(files.iterdir()), [])


if __name__ == '__main__':
    unittest.main(verbosity=2)
