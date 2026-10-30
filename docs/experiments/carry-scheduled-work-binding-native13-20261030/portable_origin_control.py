#!/usr/bin/env python3
"""Parent post-build control: a real plan must verify without surviving origins."""
import argparse
import importlib.util
from pathlib import Path
import time

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--packager', required=True, type=Path)
p.add_argument('--plan', required=True, type=Path)
p.add_argument('--archive', required=True, type=Path)
a = p.parse_args()
spec = importlib.util.spec_from_file_location('native13_packager', a.packager)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
plan = m.load_plan(a.plan)
for index, entry in enumerate(plan['entries']):
    entry['origin'] = '/nonexistent-native13-portability-control/' + str(index)
    assert not Path(entry['origin']).exists()
def forbidden(*args, **kwargs):
    raise AssertionError('portable verification attempted an origin check')
m.check_origin = forbidden
m.verify(plan, a.archive, time.monotonic() + 60)
print('PASS: all members verified with nonexistent origins; no origin check attempted')
