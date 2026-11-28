"""Argument validation only. Every case must exit before opening IOAVService."""
from pathlib import Path
import subprocess

exe = Path(__file__).resolve().parents[1] / 'build/g32x-dump'
cases = [
    ['write'],
    ['erase'],
    ['dump'],
    ['dump', '--output', 'unused.bin', '--chunk', '0'],
    ['dump', '--output', 'unused.bin', '--chunk', '257'],
    ['id', '--output', 'unused.bin'],
    ['dump', '--output', 'unused.bin', '--delay-us', '-1'],
    ['probe', '--service', '0'],
    ['probe', '--service', 'blah'],
    ['dump', '--output', 'unused.bin', '--chunk', '16', '--chunk', '16'],
]
for args in cases:
    result = subprocess.run([str(exe), *args], capture_output=True, text=True, timeout=5)
    assert result.returncode == 2, (args, result.returncode, result.stdout, result.stderr)
print(f'PASS CLI rejects {len(cases)} invalid/forbidden operations before device access')
