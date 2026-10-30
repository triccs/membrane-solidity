#!/usr/bin/env python3
"""Create or stream-verify the pinned evidence archive; never extract members."""
import argparse
import contextlib
import gzip
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import tarfile
import time

LIMIT = 128 * 1024 * 1024
BLOCK = 1024 * 1024


def check_time(deadline):
    if time.monotonic() > deadline:
        raise ValueError('60-second operation deadline exceeded')


def identity(s):
    return (s.st_dev, s.st_ino, s.st_mode, s.st_nlink, s.st_size,
            s.st_mtime_ns, s.st_ctime_ns)


@contextlib.contextmanager
def safe_open(path):
    """Walk physical ancestors with directory FDs; reject links and special files."""
    p = Path(path)
    if not p.is_absolute() or any(x in ('.', '..') for x in p.parts):
        raise ValueError('absolute physical origin required')
    fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in p.parts[1:-1]:
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                          dir_fd=fd)
            os.close(fd)
            fd = nxt
        leaf = os.open(p.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                       dir_fd=fd)
        try:
            s = os.fstat(leaf)
            if not stat.S_ISREG(s.st_mode) or s.st_nlink != 1:
                raise ValueError('origin must be a unique regular file')
            with os.fdopen(leaf, 'rb', closefd=False) as stream:
                yield stream, s
        finally:
            os.close(leaf)
    finally:
        os.close(fd)


def digest(stream, size, deadline):
    h = hashlib.sha256()
    left = size
    while left:
        check_time(deadline)
        data = stream.read(min(BLOCK, left))
        if not data:
            raise ValueError('short input')
        h.update(data)
        left -= len(data)
    if stream.read(1):
        raise ValueError('input exceeds planned size')
    return h.hexdigest()


def load_plan(path):
    # Read the plan itself without following links or opening FIFOs.
    with safe_open(path) as (stream, s):
        if s.st_size > 16 * 1024 * 1024:
            raise ValueError('plan too large')
        plan = json.load(stream)
        if identity(os.fstat(stream.fileno())) != identity(s):
            raise ValueError('plan changed during read')
    if (plan['format'] != 'carry-binding-review-publication-two-part-archive-v1'
            or plan['input_limit_bytes'] != LIMIT
            or plan['creation_deadline_seconds'] != 60):
        raise ValueError('unexpected plan policy')
    entries = plan['entries']
    names = [e['member'] for e in entries]
    if names != sorted(set(names)):
        raise ValueError('members must be unique and sorted')
    if len(plan['parts']) != 2:
        raise ValueError('exactly two archive parts required')
    by_name = {e['member']: e for e in entries}
    assigned = []
    part_names, archive_names = set(), set()
    for part in plan['parts']:
        if (part['name'] in part_names or part['archive'] in archive_names
                or part['archive'] not in ('binding-review-part1.tar.gz', 'binding-review-part2.tar.gz')
                or part['members'] != sorted(set(part['members']))):
            raise ValueError('invalid archive part identity')
        part_names.add(part['name'])
        archive_names.add(part['archive'])
        size = 0
        for name in part['members']:
            e = by_name.get(name)
            if e is None or e['archive'] != part['archive']:
                raise ValueError('invalid object-to-archive map')
            size += e['bytes']
        if size != part['input_bytes'] or size > LIMIT:
            raise ValueError('per-archive input cap exceeded')
        assigned.extend(part['members'])
    if sorted(assigned) != names:
        raise ValueError('archive parts must cover all objects exactly once')
    for e in entries:
        p = PurePosixPath(e['member'])
        if (p.is_absolute() or '..' in p.parts or str(p) != e['member']
                or not p.parts or e['bytes'] < 0
                or len(e['sha256']) != 64):
            raise ValueError('invalid member')
        int(e['sha256'], 16)
    by_name = {e['member']: e for e in entries}
    for case in plan['case_maps'].values():
        seen = set()
        for row in case:
            rel = PurePosixPath(row['relative_path'])
            obj = by_name.get(row['object'])
            if (obj is None or row['object'] != 'objects/' + row['sha256']
                    or row['bytes'] != obj['bytes']
                    or row['sha256'] != obj['sha256']
                    or row['archive'] != obj['archive']
                    or rel.is_absolute() or '..' in rel.parts
                    or str(rel) != row['relative_path']
                    or row['relative_path'] in seen):
                raise ValueError('invalid case-to-object mapping')
            seen.add(row['relative_path'])
    return plan


def select_part(plan, name):
    matches = [part for part in plan['parts'] if part['name'] == name]
    if len(matches) != 1:
        raise ValueError('unknown archive part')
    part = matches[0]
    selected = dict(plan)
    selected['entries'] = [e for e in plan['entries']
                           if e['archive'] == part['archive']]
    selected['case_maps'] = {
        case: [row for row in rows if row['archive'] == part['archive']]
        for case, rows in plan['case_maps'].items()}
    selected['selected_part'] = part
    return selected


def check_origin(e, deadline):
    with safe_open(e['origin']) as (stream, before):
        if before.st_size != e['bytes']:
            raise ValueError('origin size changed: ' + e['member'])
        if digest(stream, e['bytes'], deadline) != e['sha256']:
            raise ValueError('origin hash changed: ' + e['member'])
        if identity(os.fstat(stream.fileno())) != identity(before):
            raise ValueError('origin changed during hash')
        return identity(before)


class MeasuredReader:
    def __init__(self, stream, deadline):
        self.stream, self.deadline = stream, deadline
        self.hash = hashlib.sha256()
        self.count = 0

    def read(self, size):
        check_time(self.deadline)
        data = self.stream.read(min(size, BLOCK))
        self.hash.update(data)
        self.count += len(data)
        return data


class DiskBudgetWriter:
    """Check the fixed floor plus reserve before every compressed write."""
    def __init__(self, raw, directory, deadline):
        self.raw, self.directory, self.deadline = raw, directory, deadline

    def write(self, data):
        view = memoryview(data)
        offset = 0
        while offset < len(view):
            check_time(self.deadline)
            chunk = view[offset:offset + BLOCK]
            fs = os.statvfs(self.directory)
            free = fs.f_bavail * fs.f_frsize
            # Preserve 1.5 GiB floor plus 512 MiB reserve AFTER this write.
            if free < (1536 + 512) * 1024 * 1024 + len(chunk):
                raise ValueError('disk floor plus reserve admission refused')
            written = self.raw.write(chunk)
            if written is None or written <= 0:
                raise ValueError('short compressed output write')
            offset += written
        return len(data)

    def flush(self):
        return self.raw.flush()


class BoundedReader:
    def __init__(self, stream, limit, deadline):
        self.stream, self.limit, self.deadline = stream, limit, deadline
        self.count = 0

    def read(self, size=-1):
        check_time(self.deadline)
        if size < 0:
            size = BLOCK
        data = self.stream.read(min(size, BLOCK, self.limit - self.count + 1))
        self.count += len(data)
        if self.count > self.limit:
            raise ValueError('decompressed archive exceeds bound')
        return data


def create(plan, archive, deadline):
    aliases = origin_aliases(plan)
    alias_before = [check_origin(e, deadline) for e in aliases]
    # Exclusive creation: existing outputs are never overwritten or deleted.
    # The caller must choose an existing physical destination directory.
    parent = Path(archive).parent
    if not parent.is_absolute() or parent.resolve() != parent:
        raise ValueError('physical absolute output parent required')
    fd = os.open(archive, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                 0o600)
    with os.fdopen(fd, 'wb') as raw:
        with gzip.GzipFile(filename='', mode='wb',
                           fileobj=DiskBudgetWriter(raw, parent, deadline), mtime=0,
                           compresslevel=6) as gz:
            with tarfile.open(fileobj=gz, mode='w|', format=tarfile.USTAR_FORMAT) as tar:
                for e in plan['entries']:
                    before = check_origin(e, deadline)
                    with safe_open(e['origin']) as (stream, s):
                        if identity(s) != before:
                            raise ValueError('origin replaced before archive read')
                        info = tarfile.TarInfo(e['member'])
                        info.size, info.mode, info.mtime = e['bytes'], 0o644, 0
                        info.uid = info.gid = 0
                        info.uname = info.gname = ''
                        measured = MeasuredReader(stream, deadline)
                        tar.addfile(info, measured)
                        if (measured.count != e['bytes']
                                or measured.hash.hexdigest() != e['sha256']
                                or identity(os.fstat(stream.fileno())) != before):
                            raise ValueError('archive read changed')
                    if check_origin(e, deadline) != before:
                        raise ValueError('origin replaced after archive read')
        raw.flush()
        os.fsync(raw.fileno())
    for e, before in zip(aliases, alias_before):
        if check_origin(e, deadline) != before:
            raise ValueError('mapped origin replaced during creation')
    check_time(deadline)


def origin_aliases(plan):
    return [{'origin': e['origin'], 'member': e['object'],
             'bytes': e['bytes'], 'sha256': e['sha256']}
            for case in plan['case_maps'].values() for e in case]


def verify(plan, archive, deadline, check_origins=False):
    # Portable by default: the pinned archive needs no surviving original paths.
    # Optional origin checks add independent before/after conservation evidence.
    entries = plan['entries']
    aliases = origin_aliases(plan)
    before = ([check_origin(e, deadline) for e in aliases]
              if check_origins else None)
    max_tar = sum(e['bytes'] + 1024 for e in entries) + 10240
    with safe_open(archive) as (raw, initial):
        if initial.st_size > LIMIT + 2 * 1024 * 1024:
            raise ValueError('compressed archive cap exceeded')
        with gzip.GzipFile(fileobj=raw, mode='rb') as gz:
            bounded = BoundedReader(gz, max_tar, deadline)
            with tarfile.open(fileobj=bounded, mode='r|') as tar:
                for e in entries:
                    m = tar.next()
                    if (m is None or m.name != e['member'] or not m.isfile()
                            or m.type != tarfile.REGTYPE or m.linkname
                            or m.size != e['bytes'] or m.mode != 0o644
                            or m.uid != 0 or m.gid != 0 or m.mtime != 0
                            or m.uname != '' or m.gname != '' or m.pax_headers):
                        raise ValueError('member identity or metadata mismatch')
                    with tar.extractfile(m) as member:
                        if digest(member, e['bytes'], deadline) != e['sha256']:
                            raise ValueError('member hash mismatch')
                if tar.next() is not None:
                    raise ValueError('unexpected archive member')
                # Drain while the tar stream is open: its prefetch buffer can
                # already hold bytes beyond the zero end marker. Reading only
                # bounded afterward would skip those retained bytes.
                while True:
                    tail = tar.fileobj.read(BLOCK)
                    if not tail:
                        break
                    if any(tail):
                        raise ValueError('nonzero trailing archive data')
            # Force gzip CRC/trailer validation; permit only zero tar padding.
            while True:
                tail = bounded.read(BLOCK)
                if not tail:
                    break
                if any(tail):
                    raise ValueError('nonzero trailing archive data')
        if identity(os.fstat(raw.fileno())) != identity(initial):
            raise ValueError('archive changed during verification')
    if check_origins:
        for e, old in zip(aliases, before):
            if check_origin(e, deadline) != old:
                raise ValueError('origin replaced during verification')
    check_time(deadline)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['create', 'verify', 'check-plan'])
    parser.add_argument('--plan', required=True, type=Path)
    parser.add_argument('--archive', type=Path)
    parser.add_argument('--part', choices=['part1', 'part2'],
                        help='required for create/verify; optional for check-plan')
    parser.add_argument('--check-origins', action='store_true',
                        help='verify original physical files before and after archive checks')
    args = parser.parse_args()
    deadline = time.monotonic() + 60
    plan = load_plan(args.plan)
    if args.part is not None:
        plan = select_part(plan, args.part)
    elif args.operation != 'check-plan':
        parser.error('--part is required for create/verify')
    if args.operation == 'check-plan':
        for e in origin_aliases(plan):
            check_origin(e, deadline)
    else:
        if args.archive is None:
            parser.error('--archive is required')
        if args.archive.name != plan['selected_part']['archive']:
            parser.error('--archive basename must match the selected part')
        if args.operation == 'create':
            create(plan, args.archive, deadline)
        else:
            verify(plan, args.archive, deadline, check_origins=args.check_origins)
    print(json.dumps({'operation': args.operation, 'members': len(plan['entries']),
                      'input_bytes': sum(e['bytes'] for e in plan['entries']),
                      'status': 'PASS'}, sort_keys=True))


if __name__ == '__main__':
    main()
