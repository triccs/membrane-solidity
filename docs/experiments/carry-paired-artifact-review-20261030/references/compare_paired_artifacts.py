#!/usr/bin/env python3
"""Saved artifact comparison only; no compiler/source/runtime authentication."""
import argparse
import hashlib
import json
from pathlib import Path

FIVE = {'CuratorCarryLedger', 'CuratorRateIndex', 'CarryLens', 'CuratorVaultFactory', 'CuratorVault'}
ROOT = Path(__file__).resolve().parent
INVENTORY_SHA = 'b609140f244ce7307e6f055f96706809f4956a055f003af8b274b6312155d30f'


def load(path):
    if path.stat().st_size > 16 * 1024 * 1024:
        raise ValueError('JSON size bound: ' + str(path))
    return json.loads(path.read_bytes())


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def compare_layout(left, right):
    """Only astId and graph-reference identities may differ; retain both explicitly."""
    forward, reverse, ids, ast = {}, {}, [], []
    lt, rt = left['types'], right['types']

    def node(a, b, where):
        require(type(a) is type(b), where + ': JSON type differs')
        if isinstance(a, list):
            require(len(a) == len(b), where + ': list length differs')
            for i, (x, y) in enumerate(zip(a, b)):
                node(x, y, where + '/' + str(i))
        elif isinstance(a, dict):
            require(set(a) == set(b), where + ': fields differ')
            for k in a:
                if k == 'astId':
                    require(type(a[k]) is int and type(b[k]) is int, where + ': invalid astId')
                    if a[k] != b[k]:
                        ast.append({'path': where + '/' + k, 'original': a[k], 'candidate': b[k]})
                elif k in ('type', 'base', 'key', 'value'):
                    reference(a[k], b[k], where + '/' + k)
                else:
                    node(a[k], b[k], where + '/' + k)
        else:
            require(a == b, where + ': value differs: ' + repr(a) + ' != ' + repr(b))

    def reference(a, b, where):
        require(isinstance(a, str) and isinstance(b, str) and a in lt and b in rt,
                where + ': invalid type reference')
        if a in forward:
            require(forward[a] == b, where + ': conflicting forward type mapping')
            return
        require(b not in reverse, where + ': conflicting reverse type mapping')
        forward[a], reverse[b] = b, a
        if a != b:
            ids.append({'original': a, 'candidate': b})
        node(lt[a], rt[b], where + '/definition')

    require(set(left) == set(right), 'layout top-level fields differ')
    for key in left:
        if key != 'types':
            node(left[key], right[key], 'layout/' + key)
    require(set(forward) == set(lt) and set(reverse) == set(rt), 'unreachable/unmatched type definitions')
    return {'equal_except_recorded_ids': True, 'type_bijection': forward,
            'compiler_type_id_differences': ids, 'ast_id_differences': ast}


def artifacts(run, closure):
    result = {}
    project = run / 'project'
    for path in sorted((project / 'out').glob('*/*.json')):
        if path.parent.name == 'build-info':
            continue
        artifact = load(path)
        raw = artifact.get('rawMetadata')
        require(isinstance(raw, str), 'missing metadata: ' + str(path))
        metadata = json.loads(raw)
        targets = metadata['settings']['compilationTarget']
        require(len(targets) == 1, 'non-single compilation target: ' + str(path))
        source, name = next(iter(targets.items()))
        if not source.startswith('contracts/'):
            continue
        require(source in closure, 'production target outside frozen closure: ' + source)
        require(path.name == name + '.json' and path.parent.name == Path(source).name,
                'artifact filename/metadata target mismatch: ' + str(path))
        identity = source + ':' + name
        require(identity not in result, 'duplicate target: ' + identity)
        result[identity] = (artifact, metadata, path)
    expected_sources = {p for p in closure if p.startswith('contracts/')}
    require({k.split(':')[0] for k in result} == expected_sources, 'missing production source artifact')
    return result


def decoded_size(artifact, field):
    value = artifact[field]['object']
    require(isinstance(value, str), field + ': non-string bytecode')
    value = value.removeprefix('0x')
    require(len(value) % 2 == 0, field + ': odd hex length')
    try:
        decoded = bytes.fromhex(value)
    except ValueError as exc:
        raise ValueError(field + ': unresolved/nonhex template') from exc
    require(len(decoded) * 2 == len(value), field + ': noncanonical whitespace')
    return len(decoded)


def validate_inventory(original_hashes, candidate_targets, inventory):
    frozen = {item['target']: item['sha256'] for item in inventory['targets']}
    require(len(frozen) == len(inventory['targets']) == 142, 'frozen inventory target count/duplicates')
    require(original_hashes == frozen, 'original target/hash map differs from frozen observed inventory')
    require(set(candidate_targets) == set(frozen), 'candidate target set differs from frozen observed inventory')


def compare_pair(original, candidate, prep):
    closure = set(prep['compiled_import_closure_files'])
    left, right = artifacts(original, closure), artifacts(candidate, closure)
    inventory_path = ROOT / 'ORIGINAL_ARTIFACT_INVENTORY.json'
    require(digest(inventory_path) == INVENTORY_SHA, 'frozen observed inventory pin differs')
    inventory = load(inventory_path)
    validate_inventory({target: digest(item[2]) for target, item in left.items()}, right, inventory)
    require(digest(original / 'result.json') == inventory['original_receipt_sha256'], 'frozen original receipt differs')
    require(set(left) == set(right), 'paired production target mismatch')
    records, layouts = [], set()
    for identity in sorted(left):
        a, am, ap = left[identity]
        b, bm, bp = right[identity]
        require(am['compiler'] == bm['compiler'], identity + ': compiler metadata differs')
        require(am['settings'] == bm['settings'], identity + ': settings differ')
        require(a['abi'] == b['abi'], identity + ': ABI differs')
        require(am['output']['abi'] == bm['output']['abi'], identity + ': metadata ABI differs')
        require(a['methodIdentifiers'] == b['methodIdentifiers'], identity + ': selectors differ')
        require(set(am['sources']) == set(bm['sources']), identity + ': metadata source target set differs')
        differences = {s: {'original': am['sources'][s], 'candidate': bm['sources'][s]}
                       for s in am['sources'] if am['sources'][s] != bm['sources'][s]}
        require(set(differences) <= {'contracts/vaults/CuratorCarryLedger.sol'}, identity + ': unexpected metadata source difference')
        sizes = {f: {'original': decoded_size(a, f), 'candidate': decoded_size(b, f)}
                 for f in ('bytecode', 'deployedBytecode')}
        for item in sizes.values():
            item['delta_bytes'] = item['candidate'] - item['original']
        record = {'target': identity, 'original_path': str(ap), 'candidate_path': str(bp),
                  'original_sha256': digest(ap), 'candidate_sha256': digest(bp),
                  'compiler': am['compiler'], 'settings': am['settings'], 'abi_equal': True,
                  'metadata_abi_equal': True, 'method_identifiers_equal': True,
                  'metadata_source_differences': differences, 'decoded_template_bytes': sizes}
        name = identity.split(':')[1]
        if name in FIVE:
            require(name not in layouts, 'ambiguous named layout target: ' + name)
            record['storage_layout'] = compare_layout(a['storageLayout'], b['storageLayout'])
            layouts.add(name)
        records.append(record)
    require(layouts == FIVE, 'five storage targets missing')
    return {'scope': 'saved production artifact/template and five storage-layout comparisons only; '
                     'no source/metadata/compiler-executable authentication or installed-runtime equality',
            'inventory_sha256': INVENTORY_SHA,
            'inventory_scope': 'parent frozen observed original production artifact inventory; '
                               'not independent declaration/AST completeness',
            'production_target_count': len(records), 'storage_target_count': len(layouts), 'artifacts': records}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--original', required=True, type=Path, help='completed original run directory')
    parser.add_argument('--candidate', required=True, type=Path, help='completed candidate run directory')
    parser.add_argument('--output', required=True, type=Path, help='new exclusive JSON receipt')
    args = parser.parse_args()
    prep_path = ROOT / 'PREPARATION.json'
    require(digest(prep_path) == '38d846129540c5cfe5cd2c36dfb1b3e0f861b3c2694818f5fa02ad120f7a6953', 'preparation pin differs')
    for run, variant in [(args.original, 'original'), (args.candidate, 'candidate')]:
        result = load(run / 'result.json')
        require(result['variant'] == variant and result['exit_code'] == 0 and
                result['owned_groups_confirmed_gone'] and result['terminal_cancellation_cutoff_sealed'],
                'completed successful sealed run required: ' + variant)
    result = compare_pair(args.original, args.candidate, load(prep_path))
    result.update(preparation_sha256=digest(prep_path), comparator_sha256=digest(Path(__file__)),
                  original_receipt_sha256=digest(args.original/'result.json'),
                  candidate_receipt_sha256=digest(args.candidate/'result.json'))
    with args.output.open('x') as stream:
        json.dump(result, stream, indent=2)
        stream.write('\n')


if __name__ == '__main__':
    main()
