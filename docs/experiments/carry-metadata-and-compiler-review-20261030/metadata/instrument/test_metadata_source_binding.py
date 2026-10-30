#!/usr/bin/env python3
"""Focused detector controls. Synthetic cases qualify instrument behavior only."""
import argparse
import json
from pathlib import Path
import tempfile
import metadata_source_binding as m


def controls(root):
    digest, _ = m.provider(root)
    cases = []
    def reject(name, action, text):
        try:
            action()
        except m.Inconclusive as exc:
            assert text in str(exc), (name, str(exc))
            cases.append({'control': name, 'status': 'PASS', 'observed': str(exc)})
        else:
            raise AssertionError(name + ': unexpected acceptance')
    data = b'contract DetectorControl {}\n'
    path = 'contracts/DetectorControl.sol'
    pin = {'bytes': len(data), 'sha256': m.sha(data)}
    metadata = {'keccak256': '0x' + digest(data).hex()}
    assert m.bind_entry(path, metadata, pin, data, {path}, digest)['metadata_keccak_match']
    cases.append({'control': 'positive_source_binding', 'status': 'PASS'})
    reject('source_byte_length_mismatch', lambda: m.bind_entry(path, metadata, pin, data+b'x', {path}, digest), 'byte mismatch')
    changed = data[:-2]+b'X\n'
    reject('same_length_source_sha_mismatch', lambda: m.bind_entry(path, metadata, pin, changed, {path}, digest), 'SHA256 mismatch')
    reject('wrong_metadata_digest', lambda: m.bind_entry(path, {'keccak256': '0x'+'00'*32}, pin, data, {path}, digest), 'Keccak mismatch')
    reject('missing_closure_member', lambda: m.bind_entry(path, metadata, pin, data, set(), digest), 'declared closure')
    reject('missing_frozen_pin', lambda: m.bind_entry(path, metadata, None, data, {path}, digest), 'missing frozen source pin')
    reject('oversized_integer_5000_digits', lambda: m.strict_json(b'9' * 5000), 'invalid JSON')
    reject('boolean_source_byte_count', lambda: m.bind_entry(path, metadata, dict(pin, bytes=True), data, {path}, digest), 'byte mismatch')
    reject('float_source_byte_count', lambda: m.bind_entry(path, metadata, dict(pin, bytes=float(len(data))), data, {path}, digest), 'byte mismatch')
    reject('duplicate_json_key', lambda: m.strict_json(b'{"a":1,"a":2}'), 'duplicate JSON')
    reject('nested_duplicate_json_path', lambda: m.strict_json(b'{"sources":{"a":{},"a":{}}}'), 'duplicate JSON')
    for value in (b'NaN', b'Infinity', b'-Infinity', b'1e999'):
        reject('nonfinite_'+value.decode(), lambda v=value: m.strict_json(v), 'nonfinite')
    for bad in ('../escape.sol', '/absolute.sol', 'x/../../escape.sol', 'x//file.sol', 'x/./file.sol', 'x\\file.sol'):
        reject('invalid_path_'+bad, lambda p=bad: m.path_key(p), 'path')
    with tempfile.TemporaryDirectory(prefix='binding-controls-') as tmp:
        t = Path(tmp)
        (t/'source.sol').write_bytes(data)
        assert m.authenticate(t, 'source.sol', m.sha(data)) == data
        reject('wrong_authentication_pin', lambda: m.authenticate(t, 'source.sol', '00'*32), 'SHA256 mismatch')
        (t/'bad.json').write_bytes(b'not JSON')
        reject('manifest_digest_before_parse', lambda: m.strict_json(m.authenticate(t, 'bad.json', '00'*32)), 'SHA256 mismatch')
        reject('missing_file', lambda: m.read_file(t/'absent.sol'), 'missing/unreadable')
        (t/'linked.sol').symlink_to(t/'source.sol')
        reject('symlink_file', lambda: m.contained(t, 'linked.sol'), 'symlink')
        (t/'linked-dir').symlink_to(t, target_is_directory=True)
        reject('symlink_parent', lambda: m.contained(t, 'linked-dir/source.sol'), 'symlink')
        with (t/'large.sol').open('wb') as stream:
            stream.truncate(m.MAX_FILE+1)
        reject('stat_before_read_bound', lambda: m.read_file(t/'large.sol'), 'stat byte bound')
        growth_path = t/'post-stat-growth.sol'
        growth_path.write_bytes(data)
        class GrowAfterStat:
            # Controlled file growth between lstat and open; exercises read(limit+1).
            def lstat(self):
                return growth_path.lstat()
            def open(self, mode):
                with growth_path.open('r+b') as stream:
                    stream.truncate(m.MAX_FILE+1)
                return growth_path.open(mode)
        reject('post_stat_growth_read_bound', lambda: m.read_file(GrowAfterStat()), 'read byte bound')
    inputs = m.contained(root, m.PACKET+'/inputs')
    manifest = m.strict_json(m.authenticate(inputs, 'manifest.json', m.MANIFEST_SHA))
    prep = m.strict_json(m.authenticate(root, m.PREPARATION, m.PREPARATION_SHA))
    original, original_selection = m.select_source(root, inputs, manifest, 'original', m.LEDGER)
    candidate, candidate_selection = m.select_source(root, inputs, manifest, 'candidate', m.LEDGER)
    assert m.sha(original) == 'fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8'
    assert m.sha(candidate) == '49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13'
    assert original_selection == 'selected_packet:original/CuratorCarryLedger.sol'
    assert candidate_selection == 'selected_packet:candidate/CuratorCarryLedger.sol'
    cases.append({'control': 'candidate_original_packet_selection', 'status': 'PASS'})
    reject('candidate_replaced_by_original', lambda: m.bind_entry(m.LEDGER, {'keccak256': '0x'+digest(candidate).hex()}, prep['candidate_files'][m.LEDGER], original, {m.LEDGER}, digest), 'byte mismatch')
    return {'status': 'PASS', 'control_count': len(cases), 'controls': cases,
            'limits': ['Synthetic controls qualify detector only.', 'Variant selection control reads both authenticated real packet Ledger blobs.']}

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--source-root', required=True, type=Path)
    args = parser.parse_args()
    print(json.dumps(controls(args.source_root), indent=2, sort_keys=True))
