#!/usr/bin/env python3
"""Inspect exports, then write genesis files. No chain or tool binary is run."""
from pathlib import Path
import argparse, json, re
ROOT = Path(__file__).resolve().parent

def number(value): return int(value, 0) if isinstance(value, str) else int(value)

def validate_alloc(meta, raw, fixture):
    alloc = raw.get('alloc', raw.get('allocs', raw))
    assert isinstance(alloc, dict) and all(re.fullmatch(r'(0x)?[a-fA-F0-9]{40}', a) for a in alloc), 'unexpected dumpState schema; stop for review'
    normalized = {'0x'+a.removeprefix('0x').lower(): v for a,v in alloc.items()}
    harness = meta['harness'].lower()
    present = harness in normalized
    removed = normalized.pop(harness) if present else None
    sizes = {}
    for address, account in normalized.items():
        code = account.get('code', '0x'); assert isinstance(code, str) and code.startswith('0x')
        sizes[address] = len(bytes.fromhex(code[2:]))
        assert sizes[address] <= 24576, f'EIP-170: refuse oversized genesis runtime at {address}; no bypass'
        assert not (set(account) - {'balance','nonce','code','storage'}), 'unexpected alloc fields; inspect before changing converter'
    assert normalized[meta['sender'].lower()].get('code', '0x') in ['0x',''], 'sender must be an EOA'
    for key in ['target','carry','factory'] + (['registry','vault','engine','paired','cdt'] if fixture == 'real' else []):
        assert sizes.get(meta[key].lower(), 0) > 0, f'missing fixture dependency {key}'
    removal = {'identified_fixture_harness':harness,
               'fixture_harness_status':'present-removed' if present else 'absent-notremoved',
               'removed_only_fixture_harness':harness if present else None,
               'removed_harness_runtime_bytes':len(bytes.fromhex(removed.get('code','0x')[2:])) if present else None}
    return normalized, sizes, removal

def main():
    p = argparse.ArgumentParser(); p.add_argument('variant', choices=['original','candidate']); args = p.parse_args()
    project = ROOT / 'projects' / args.variant
    report = {}
    for fixture in ['real','unit']:
        meta = json.loads((project / 'exports' / f'{fixture}-meta.json').read_text())
        raw = json.loads((project / 'exports' / f'{fixture}-alloc.json').read_text())
        normalized, sizes, removal = validate_alloc(meta, raw, fixture)
        genesis = {'config': {'chainId':31337}, 'gasLimit':hex(30_000_000),
                   'timestamp':hex(number(meta['timestamp'])), 'difficulty':'0x0',
                   'baseFeePerGas':hex(1_000_000_000), 'alloc':normalized}
        (project / 'exports' / f'{fixture}-genesis.json').write_text(json.dumps(genesis, indent=2)+'\n')
        report[fixture] = {'account_runtime_bytes':sizes, **removal,
                           'block_gas_limit':30_000_000, 'transaction_gas_limit':3_000_000,
                           'timestamp':number(meta['timestamp']), 'deployment_size_claim':False}
    (project / 'exports' / 'GENESIS_REVIEW.json').write_text(json.dumps(report, indent=2)+'\n')
    print('Genesis prepared with runtime-size rejection; parent must inspect before local execution.')

if __name__ == '__main__': main()
