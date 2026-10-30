#!/usr/bin/env python3
"""REVIEW diagnostics for six SHA256-pinned saved files. Never compiles or executes bytecode."""
import argparse
from collections import Counter
import hashlib
import json
import re
import sys
from pathlib import Path

MAX_FILE = 16 * 1024 * 1024
MAX_CODE = 256 * 1024
MAX_ABI = 4096
LEDGER_SOURCE = 'contracts/vaults/CuratorCarryLedger.sol'


class Inconclusive(ValueError):
    pass


def need(ok, message):
    if not ok:
        raise Inconclusive(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def unique_object(items):
    result = {}
    for key, value in items:
        need(key not in result, 'duplicate JSON object key')
        result[key] = value
    return result


def json_bytes(data):
    need(len(data) <= MAX_FILE, 'JSON exceeds byte bound')
    try:
        return json.loads(data, object_pairs_hook=unique_object,
                          parse_constant=lambda x: (_ for _ in ()).throw(Inconclusive('nonfinite JSON')))
    except (UnicodeError, json.JSONDecodeError, RecursionError) as exc:
        raise Inconclusive('invalid JSON') from exc


def read_file(path):
    need(path.is_file() and not path.is_symlink(), 'non-regular/symlink input')
    need(path.stat().st_size <= MAX_FILE, 'file exceeds byte bound')
    with path.open('rb') as stream:
        data = stream.read(MAX_FILE + 1)
    need(len(data) <= MAX_FILE, 'file grew beyond byte bound')
    return data


def crypto_provider():
    try:
        import Crypto
        from Crypto.Hash import keccak
    except ImportError as exc:
        raise Inconclusive('existing PyCryptodome Crypto.Hash.keccak unavailable; no SHA3 substitution') from exc
    def digest(data):
        return keccak.new(digest_bits=256, data=data).digest()
    need(digest(b'').hex() == 'c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470', 'Keccak empty vector fails')
    need(digest(b'transfer(address,uint256)').hex()[:8] == 'a9059cbb', 'Keccak selector vector fails')
    provider = {'name': 'existing PyCryptodome Crypto.Hash.keccak', 'version': Crypto.__version__,
                'python_module': keccak.__file__, 'python_module_sha256': sha(read_file(Path(keccak.__file__))),
                'qualification': 'Python wrapper hash only; native implementation/build not independently authenticated',
                'known_vectors': ['empty Keccak-256', 'transfer(address,uint256)=a9059cbb']}
    return digest, provider


def canonical_type(item, depth=0):
    need(isinstance(item, dict) and depth <= 16, 'ABI component/depth invalid')
    value = item.get('type')
    need(isinstance(value, str) and len(value) <= 256, 'ABI type invalid')
    match = re.fullmatch(r'([A-Za-z0-9]+)((?:\[(?:[1-9][0-9]*)?\])*)', value)
    need(match is not None, 'unsupported ABI type syntax')
    base, suffix = match.groups()
    need(suffix.count('[') <= 16, 'array dimensions exceed bound')
    if base == 'tuple':
        parts = item.get('components')
        need(isinstance(parts, list) and len(parts) <= MAX_ABI, 'tuple components invalid')
        return '(' + ','.join(canonical_type(p, depth+1) for p in parts) + ')' + suffix
    need('components' not in item, 'non-tuple with components')
    if base in ('uint', 'int'):
        base += '256'
    if base in ('fixed', 'ufixed'):
        base += '128x18'
    valid = base in ('address', 'bool', 'string', 'bytes', 'function')
    if re.fullmatch(r'u?int[1-9][0-9]*', base):
        n = int(re.search(r'[0-9]+', base).group())
        valid = n in range(8, 257, 8)
    if re.fullmatch(r'bytes[1-9][0-9]*', base):
        valid = int(base[5:]) in range(1, 33)
    if re.fullmatch(r'u?fixed[1-9][0-9]*x[1-9][0-9]*', base):
        m, n = map(int, re.search(r'([0-9]+)x([0-9]+)', base).groups())
        valid = m in range(8, 257, 8) and n in range(1, 81)
    need(valid, 'unsupported/noncanonical ABI elementary type')
    return base + suffix


def selector_map(abi, keccak):
    need(isinstance(abi, list) and len(abi) <= MAX_ABI, 'ABI list invalid')
    result = {}
    for entry in abi:
        need(isinstance(entry, dict), 'ABI entry invalid')
        kind = entry.get('type')
        need(kind in ('function', 'constructor', 'event', 'error', 'fallback', 'receive'), 'unknown ABI entry kind')
        for key in ('inputs', 'outputs'):
            if key in entry:
                need(isinstance(entry[key], list) and len(entry[key]) <= MAX_ABI, 'ABI parameters invalid')
                for p in entry[key]:
                    canonical_type(p)
        if kind != 'function':
            continue
        name = entry.get('name')
        need(isinstance(name, str) and re.fullmatch(r'[A-Za-z_$][A-Za-z0-9_$]*', name), 'ABI function name invalid')
        need(isinstance(entry.get('inputs'), list) and isinstance(entry.get('outputs'), list), 'function inputs/outputs missing')
        signature = name + '(' + ','.join(canonical_type(p) for p in entry['inputs']) + ')'
        need(signature not in result, 'duplicate function ABI signature')
        result[signature] = keccak(signature.encode('ascii')).hex()[:8]
    need(len(set(result.values())) == len(result), 'function selector collision')
    return result


def coherence(artifact, metadata, keccak):
    need(isinstance(artifact.get('abi'), list), 'missing artifact ABI')
    need(isinstance(metadata.get('output'), dict) and isinstance(metadata['output'].get('abi'), list), 'missing metadata ABI')
    own_abi = artifact['abi'] == metadata['output']['abi']
    def entries(abi):
        return Counter(json.dumps(x, sort_keys=True, separators=(',', ':'), ensure_ascii=True) for x in abi)
    artifact_entries, metadata_entries = entries(artifact['abi']), entries(metadata['output']['abi'])
    derived = selector_map(artifact['abi'], keccak)
    metadata_derived = selector_map(metadata['output']['abi'], keccak)
    methods = artifact.get('methodIdentifiers')
    need(isinstance(methods, dict) and all(isinstance(k, str) and isinstance(v, str) and re.fullmatch('[0-9a-f]{8}', v) for k, v in methods.items()), 'methodIdentifiers malformed')
    return {'ordered_abi_list_equal': own_abi,
            'exact_full_entry_multiset_equal': artifact_entries == metadata_entries,
            'artifact_abi_entry_count': len(artifact['abi']),
            'metadata_abi_entry_count': len(metadata['output']['abi']),
            'artifact_only_full_entry_count': sum((artifact_entries-metadata_entries).values()),
            'metadata_only_full_entry_count': sum((metadata_entries-artifact_entries).values()),
            'qualification': 'entry order ignored only; every full ABI entry field and duplicate multiplicity retained',
            'derived_function_count': len(derived), 'derived_selectors_equal_method_identifiers': derived == methods,
            'metadata_derived_selectors_equal_method_identifiers': metadata_derived == methods,
            'missing_signatures': sorted(set(derived)-set(methods)),
            'extra_signatures': sorted(set(methods)-set(derived)),
            'wrong_selectors': sorted(k for k in set(derived) & set(methods) if derived[k] != methods[k])}


def decode_code(artifact, field):
    need(isinstance(artifact.get(field), dict), 'missing bytecode field')
    obj = artifact[field].get('object')
    need(isinstance(obj, str), 'bytecode object non-string')
    value = obj[2:] if obj.startswith('0x') else obj
    need(len(value) <= MAX_CODE*2 and len(value) % 2 == 0 and re.fullmatch('[0-9a-fA-F]*', value) is not None, 'nonhex/unresolved/oversize bytecode')
    return bytes.fromhex(value)


class CborSubset:
    """Definite maps, text, bytes, small unsigned integers and bools only."""
    def __init__(self, data):
        self.data, self.pos, self.nodes = data, 0, 0

    def take(self, n):
        need(n >= 0 and self.pos+n <= len(self.data), 'CBOR truncated')
        out = self.data[self.pos:self.pos+n]
        self.pos += n
        return out

    def item(self, depth=0):
        self.nodes += 1
        need(depth <= 4 and self.nodes <= 64, 'CBOR depth/node bound')
        initial = self.take(1)[0]
        major, arg = initial >> 5, initial & 31
        if major == 7 and arg in (20, 21):
            return arg == 21
        need(major in (0, 2, 3, 5), 'unsupported CBOR major type')
        if arg < 24:
            n = arg
        else:
            need(arg in (24, 25, 26, 27), 'indefinite/reserved CBOR length')
            n = int.from_bytes(self.take(1 << (arg-24)), 'big')
            need(n >= {24:24, 25:256, 26:65536, 27:4294967296}[arg], 'nonminimal CBOR integer/length')
        if major == 0:
            return n
        need(n <= 4096, 'CBOR length bound')
        if major in (2, 3):
            raw = self.take(n)
            if major == 2:
                return raw
            try:
                return raw.decode('utf8')
            except UnicodeDecodeError as exc:
                raise Inconclusive('CBOR invalid UTF8') from exc
        result = {}
        need(n <= 16, 'CBOR map bound')
        for _ in range(n):
            key = self.item(depth+1)
            need(isinstance(key, str) and key not in result, 'CBOR key nontext/duplicate')
            result[key] = self.item(depth+1)
        return result


def trailer(code):
    need(len(code) >= 3, 'runtime too short for CBOR trailer')
    n = int.from_bytes(code[-2:], 'big')
    need(0 < n <= 4096 and n+2 < len(code), 'runtime CBOR length invalid')
    payload = code[-n-2:-2]
    parser = CborSubset(payload)
    values = parser.item()
    need(parser.pos == len(payload) and isinstance(values, dict), 'CBOR incomplete/map required')
    need(set(values) <= {'ipfs', 'bzzr0', 'bzzr1', 'solc', 'experimental'}, 'unknown CBOR schema key')
    need(isinstance(values.get('solc'), bytes) and len(values['solc']) == 3, 'CBOR solc bytes3 required')
    need(sum(k in values for k in ('ipfs', 'bzzr0', 'bzzr1')) <= 1, 'multiple metadata digest keys')
    if 'ipfs' in values:
        need(isinstance(values['ipfs'], bytes) and len(values['ipfs']) == 34 and values['ipfs'][:2] == b'\x12\x20', 'CBOR IPFS multihash schema invalid')
    for key in ('bzzr0', 'bzzr1'):
        if key in values:
            need(isinstance(values[key], bytes) and len(values[key]) == 32, 'CBOR swarm digest invalid')
    if 'experimental' in values:
        need(type(values['experimental']) is bool, 'CBOR experimental bool required')
    start = len(code)-n-2
    return {'start': start, 'payload_bytes': n, 'trailer_bytes': n+2,
            'trailer_sha256': sha(code[start:]), 'keys': sorted(values),
            'values': {k: v.hex() if isinstance(v, bytes) else v for k, v in values.items()},
            'binding': 'parsed auxiliary bytes only; no IPFS/Swarm metadata binding authenticated'}, code[:start], code[start:]


def instructions(code):
    result, pc = [], 0
    while pc < len(code):
        op = code[pc]
        size = 1 + (op-0x5f if 0x60 <= op <= 0x7f else 0)
        if pc+size > len(code):
            return result, {'status': 'INCONCLUSIVE', 'offset': pc,
                'remaining_bytes': len(code)-pc, 'requested_instruction_bytes': size,
                'remaining_sha256': sha(code[pc:]),
                'reason': 'linear scan ends in incomplete PUSH; prefix may contain embedded data'}
        result.append((pc, code[pc:pc+size]))
        need(len(result) <= MAX_CODE, 'instruction count exceeds byte bound')
        pc += size
    return result, {'status': 'PASS', 'offset': pc, 'remaining_bytes': 0}


def instruction_diff(left, right):
    # Linear time: common lexical instruction prefix/suffix, one bounded middle.
    # This deliberately does not claim a minimum edit script or reachable code.
    a, atail = instructions(left)
    b, btail = instructions(right)
    first = 0
    while first < min(len(a), len(b)) and a[first][1] == b[first][1]:
        first += 1
    suffix = 0
    while suffix < min(len(a), len(b))-first and a[-suffix-1][1] == b[-suffix-1][1]:
        suffix += 1
    ae, be = len(a)-suffix, len(b)-suffix
    def span(items, i, j, end):
        return [items[i][0] if i < len(items) else end,
                items[j][0] if j < len(items) else end]
    counts = []
    ac = Counter(x[1][0] for x in a[first:ae])
    bc = Counter(x[1][0] for x in b[first:be])
    for op in sorted(set(ac) | set(bc)):
        if ac[op] != bc[op]:
            counts.append({'opcode_hex': format(op, '02x'), 'original': ac[op], 'candidate': bc[op], 'delta': bc[op]-ac[op]})
    return {'status': 'PASS' if atail['status'] == btail['status'] == 'PASS' else 'INCONCLUSIVE',
        'method': 'linear-time common lexical instruction prefix/suffix and middle opcode histograms',
        'original_complete_instruction_count': len(a), 'candidate_complete_instruction_count': len(b),
        'common_prefix_instruction_count': first, 'common_suffix_instruction_count': suffix,
        'original_middle_byte_range': span(a, first, ae, atail['offset']),
        'candidate_middle_byte_range': span(b, first, be, btail['offset']),
        'original_middle_instruction_count': ae-first, 'candidate_middle_instruction_count': be-first,
        'middle_opcode_count_differences': counts,
        'original_tail': atail, 'candidate_tail': btail,
        'qualification': 'PUSH-aligned lexical comparison only; middle can contain equal interior sequences; embedded data may decode as opcodes; no CFG/source-map attribution'}


def references(artifact, field, size, metadata_start=None):
    obj = artifact[field]
    out = []
    for kind in ('linkReferences', 'immutableReferences'):
        tree = obj.get(kind, {})
        need(isinstance(tree, dict), 'reference map malformed')
        def visit(node, names, depth=0):
            need(depth <= 3, 'reference nesting invalid')
            if isinstance(node, dict):
                for key, value in node.items():
                    need(isinstance(key, str), 'reference key invalid')
                    visit(value, names+[key], depth+1)
            else:
                need(isinstance(node, list), 'reference list malformed')
                for r in node:
                    need(isinstance(r, dict) and set(r) == {'start', 'length'}, 'reference range malformed')
                    start, length = r['start'], r['length']
                    need(type(start) is int and type(length) is int and start >= 0 and length > 0 and start+length <= size, 'reference range out of bounds')
                    need(metadata_start is None or start+length <= metadata_start, 'reference overlaps CBOR auxiliary bytes')
                    out.append({'kind': kind, 'identity': '/'.join(names), 'start': start, 'length': length})
                    need(len(out) <= 4096, 'reference count bound')
        visit(tree, [])
    return sorted(out, key=lambda x: (x['start'], x['kind'], x['identity']))


def embedding(creation, runtime):
    hits, pos = [], 0
    while True:
        pos = creation.find(runtime, pos)
        if pos < 0:
            break
        hits.append(pos)
        need(len(hits) <= 16, 'runtime embedding count bound')
        pos += 1
    if len(hits) != 1:
        return {'status': 'INCONCLUSIVE', 'exact_occurrence_count': len(hits), 'reason': 'full runtime template not uniquely embedded'}
    offset = hits[0]
    return {'status': 'PASS', 'runtime_offset': offset,
            'prefix_bytes': offset, 'runtime_bytes': len(runtime),
            'suffix_bytes': len(creation)-offset-len(runtime),
            'prefix_sha256': sha(creation[:offset]), 'suffix_sha256': sha(creation[offset+len(runtime):]),
            'qualification': 'suffix is uninterpreted; child-template identities not authenticated by these six inputs'}


def source_binding(source, metadata, keccak):
    expected = metadata.get('sources', {}).get(LEDGER_SOURCE, {}).get('keccak256')
    need(isinstance(expected, str) and re.fullmatch('0x[0-9a-fA-F]{64}', expected), 'Ledger metadata source keccak missing/malformed')
    observed = '0x'+keccak(source).hex()
    return {'source_sha256': sha(source), 'source_bytes': len(source),
        'observed_keccak256': observed, 'metadata_keccak256': expected,
        'matches': expected.lower() == observed,
        'qualification': 'one source file bytes only; remaining metadata sources unauthenticated'}


def analyze(manifest_path, expected_manifest_sha256):
    need(isinstance(expected_manifest_sha256, str) and re.fullmatch('[0-9a-f]{64}', expected_manifest_sha256), 'expected manifest SHA256 malformed')
    manifest_raw = read_file(manifest_path)
    need(sha(manifest_raw) == expected_manifest_sha256, 'expected manifest SHA256 mismatch; manifest not parsed')
    root = manifest_path.resolve().parent
    manifest = json_bytes(manifest_raw)
    need(isinstance(manifest, dict) and set(manifest) == {'original', 'candidate'}, 'manifest variant set invalid')
    keccak, provider = crypto_provider()
    loaded, report = {}, {'scope': 'six pinned saved files only; pre-CBOR prefix may contain data; no executed-instruction, optimizer-cause, source-map region, metadata CID, compiler, source closure, installed-runtime or whole-project authenticity claim',
                           'manifest_sha256': sha(manifest_raw), 'expected_manifest_sha256': expected_manifest_sha256,
                           'manifest_pin_verified_before_parsing': True, 'keccak_provider': provider,
                           'python_version': sys.version,
                           'input_authentication_limit': 'manifest and six file hashes checked locally; manifest provenance relies on parent selection receipt',
                           'script_sha256': sha(read_file(Path(__file__))), 'artifacts': {}}
    for variant in ('original', 'candidate'):
        items = manifest[variant]
        need(isinstance(items, dict) and set(items) == {'ledger_artifact', 'facet_artifact', 'ledger_source'}, 'manifest file set invalid')
        loaded[variant] = {}
        for kind, entry in items.items():
            need(isinstance(entry, dict) and set(entry) == {'path', 'sha256'}, 'manifest pin malformed')
            need(isinstance(entry['path'], str) and isinstance(entry['sha256'], str) and re.fullmatch('[0-9a-f]{64}', entry['sha256']), 'manifest pin invalid')
            path = root / entry['path']
            need(all(not part.is_symlink() for part in [path] + list(path.parents) if part != root and root in part.parents), 'manifest path includes symlink')
            need(not Path(entry['path']).is_absolute() and root in path.resolve().parents, 'manifest path outside input directory')
            raw = read_file(path)
            need(sha(raw) == entry['sha256'], 'pinned SHA256 mismatch: '+variant+'/'+kind)
            loaded[variant][kind] = raw if kind == 'ledger_source' else json_bytes(raw)
        report['artifacts'][variant] = {}
        for kind in ('ledger_artifact', 'facet_artifact'):
            artifact = loaded[variant][kind]
            need(isinstance(artifact, dict) and isinstance(artifact.get('rawMetadata'), str), 'artifact/rawMetadata invalid')
            rawmeta = artifact['rawMetadata'].encode('utf8')
            metadata = json_bytes(rawmeta)
            need(isinstance(metadata, dict), 'metadata object required')
            name = 'CuratorCarryLedger' if kind == 'ledger_artifact' else 'CuratorIncentiveFacet'
            target = 'contracts/vaults/'+name+'.sol'
            need(metadata.get('settings', {}).get('compilationTarget') == {target: name}, 'unexpected compilationTarget')
            item = {'artifact_sha256': items[kind]['sha256'], 'raw_metadata_sha256': sha(rawmeta),
                    'coherence': coherence(artifact, metadata, keccak)}
            for field in ('bytecode', 'deployedBytecode'):
                code = decode_code(artifact, field)
                item[field] = {'bytes': len(code), 'sha256': sha(code)}
            if kind == 'ledger_artifact':
                source = loaded[variant]['ledger_source']
                item['own_ledger_source'] = source_binding(source, metadata, keccak)
            report['artifacts'][variant][kind] = item
    fac = [loaded[v]['facet_artifact'] for v in ('original', 'candidate')]
    runtime = [decode_code(a, 'deployedBytecode') for a in fac]
    creation = [decode_code(a, 'bytecode') for a in fac]
    parsed = [trailer(c) for c in runtime]
    report['facet_pair'] = {'raw_metadata_byte_equal': fac[0]['rawMetadata'] == fac[1]['rawMetadata'],
        'runtime_cbor_trailer_byte_equal': parsed[0][2] == parsed[1][2],
        'runtime_delta_bytes': len(runtime[1])-len(runtime[0]),
        'auxiliary_trailer_delta_bytes': len(parsed[1][2])-len(parsed[0][2]),
        'pre_cbor_prefix_delta_bytes': len(parsed[1][1])-len(parsed[0][1]),
        'pre_cbor_prefix_byte_equal': parsed[0][1] == parsed[1][1],
        'original': {}, 'candidate': {}, 'instruction_comparison': instruction_diff(parsed[0][1], parsed[1][1])}
    for i, v in enumerate(('original', 'candidate')):
        report['facet_pair'][v] = {'runtime_cbor': parsed[i][0],
            'pre_cbor_prefix_bytes': len(parsed[i][1]), 'pre_cbor_prefix_sha256': sha(parsed[i][1]),
            'creation_runtime_embedding': embedding(creation[i], runtime[i]),
            'creation_references': references(fac[i], 'bytecode', len(creation[i])),
            'runtime_references': references(fac[i], 'deployedBytecode', len(runtime[i]), parsed[i][0]['start'])}
    em = [report['facet_pair'][v]['creation_runtime_embedding'] for v in ('original', 'candidate')]
    if all(x['status'] == 'PASS' for x in em):
        report['facet_pair']['embedding_pair'] = {'prefix_delta_bytes': em[1]['prefix_bytes']-em[0]['prefix_bytes'],
            'suffix_delta_bytes': em[1]['suffix_bytes']-em[0]['suffix_bytes'],
            'creation_delta_bytes': len(creation[1])-len(creation[0]),
            'prefix_byte_equal': creation[0][:em[0]['runtime_offset']] == creation[1][:em[1]['runtime_offset']],
            'suffix_byte_equal': creation[0][em[0]['runtime_offset']+len(runtime[0]):] == creation[1][em[1]['runtime_offset']+len(runtime[1]):]}
    coherent = all(x['coherence']['exact_full_entry_multiset_equal'] and x['coherence']['derived_selectors_equal_method_identifiers'] and x['coherence']['metadata_derived_selectors_equal_method_identifiers'] for v in report['artifacts'].values() for x in v.values())
    source_ok = all(report['artifacts'][v]['ledger_artifact']['own_ledger_source']['matches'] for v in ('original','candidate'))
    report['strict_ordered_abi_comparison_status'] = 'PASS' if all(x['coherence']['ordered_abi_list_equal'] for v in report['artifacts'].values() for x in v.values()) else 'FAIL'
    report['full_entry_multiset_selectors_and_ledger_source_status'] = 'PASS' if coherent and source_ok else 'FAIL'
    instruction_status = report['facet_pair']['instruction_comparison']['status']
    report['status'] = 'FAIL' if not (coherent and source_ok) else ('INCONCLUSIVE' if instruction_status != 'PASS' or any(x['status'] != 'PASS' for x in em) else 'PASS')
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', required=True, type=Path)
    parser.add_argument('--manifest-sha256', required=True, help='parent-authenticated lowercase SHA256; checked before manifest parsing')
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    try:
        result = analyze(args.manifest, args.manifest_sha256)
    except (ValueError, KeyError, TypeError, AttributeError, UnicodeError, OSError, RecursionError) as exc:
        result = {'status': 'INCONCLUSIVE', 'reason': str(exc), 'scope': 'diagnostic refusal; no authenticity or equality success inferred'}
    with args.output.open('x') as stream:
        json.dump(result, stream, indent=2)
        stream.write('\n')
    return {'PASS':0, 'FAIL':1, 'INCONCLUSIVE':2}[result['status']]


if __name__ == '__main__':
    raise SystemExit(main())
