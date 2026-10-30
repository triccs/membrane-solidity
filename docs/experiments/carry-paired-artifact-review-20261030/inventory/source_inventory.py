#!/usr/bin/env python3
"""Read-only, compiler-independent lexical inventory for one frozen source closure.

Recognizes lexical source-unit shapes and declaration identities. Inheritance
arguments and bodies receive lexical/delimiter checks, not expression/member
grammar validation. Pragma checks are lexical, not full version-range grammar.
This is not a Solidity parser, AST, ABI, compiler/source binding, or whole-project
inventory.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import sys

PREPARATION_SHA = '38d846129540c5cfe5cd2c36dfb1b3e0f861b3c2694818f5fa02ad120f7a6953'
INVENTORY_SHA = 'b609140f244ce7307e6f055f96706809f4956a055f003af8b274b6312155d30f'
INPUT_LIMIT = 16 * 1024 * 1024
IDENTIFIER = re.compile(r'[A-Za-z_$][A-Za-z0-9_$]*\Z')
DECLARATIONS = {'contract', 'interface', 'library', 'abstract'}
OPEN = {'(': ')', '[': ']', '{': '}'}
RESERVED = set(('abstract address after alias apply as assembly auto bool break byte bytes '
                'calldata case catch constant constructor continue contract copyof default define '
                'delete do else emit enum error event external fallback false final for from '
                'function immutable implements import in indexed inline int interface internal '
                'is let library macro mapping match memory modifier mutable new null of override '
                'partial payable pragma private promise public pure receive reference relocatable '
                'return returns sealed sizeof static storage string struct supports switch this '
                'throw true try tuple type typedef typeof uint unchecked unicode using var view '
                'virtual while').split())


def is_name(token):
    return (token[2] == 'identifier' and IDENTIFIER.fullmatch(token[0])
            and token[0] not in RESERVED and not re.fullmatch(r'(?:u?int|bytes)\d+', token[0]))


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        require(key not in obj, 'duplicate JSON field: ' + key)
        obj[key] = value
    return obj


def bounded_bytes(path, limit):
    """Reject oversized files before open; cap reads even if a file grows."""
    require(path.stat().st_size <= limit, 'file size bound: ' + str(path))
    with path.open('rb') as stream:
        data = stream.read(limit + 1)
    require(len(data) <= limit, 'file size bound after read: ' + str(path))
    return data


def pinned_json(path, expected):
    data = bounded_bytes(path, INPUT_LIMIT)
    require(sha(data) == expected, 'manifest pin mismatch: ' + str(path))
    return json.loads(data, object_pairs_hook=unique_object)


def tokens(text):
    """Return (text, line, kind); quoted text never acts as syntax."""
    out, i, line = [], 0, 1
    while i < len(text):
        c = text[i]
        if c.isspace():
            line += c == '\n'
            i += 1
        elif text.startswith('//', i):
            end = text.find('\n', i + 2)
            i = len(text) if end < 0 else end
        elif text.startswith('/*', i):
            end = text.find('*/', i + 2)
            require(end >= 0, f'unclosed comment at line {line}')
            line += text.count('\n', i, end + 2)
            i = end + 2
        elif text.startswith('*/', i):
            raise ValueError(f'unmatched comment terminator at line {line}')
        elif c in "\"'":
            start, start_line, quote = i, line, c
            i += 1
            while i < len(text) and text[i] != quote:
                require(text[i] not in '\r\n', f'unescaped string newline at line {line}')
                if text[i] == '\\':
                    i += 1
                    require(i < len(text), f'unclosed string at line {start_line}')
                    escape = text[i]
                    if escape in 'xu':
                        width = 2 if escape == 'x' else 4
                        digits = text[i + 1:i + 1 + width]
                        require(len(digits) == width and re.fullmatch('[0-9A-Fa-f]+', digits),
                                f'malformed string escape at line {line}')
                        i += width
                    elif escape == '\r':
                        require(i + 1 < len(text) and text[i + 1] == '\n',
                                f'malformed line continuation at line {line}')
                        i += 1
                        line += 1
                    elif escape == '\n':
                        line += 1
                    else:
                        require(escape in "nrt\\\"'", f'unsupported string escape at line {line}')
                i += 1
            require(i < len(text), f'unclosed string at line {start_line}')
            i += 1
            out.append((text[start:i], start_line, 'string'))
        elif c.isascii() and (c.isalpha() or c in '_$'):
            end = i + 1
            while end < len(text) and text[end].isascii() and (text[end].isalnum() or text[end] in '_$'):
                end += 1
            out.append((text[i:end], line, 'identifier'))
            i = end
        elif c.isascii() and c.isdigit():
            end = i + 1
            while end < len(text) and text[end].isascii() and (text[end].isalnum() or text[end] in '_.'):
                end += 1
            out.append((text[i:end], line, 'number'))
            i = end
        else:
            require(c in '{}()[];,:.=+-*/%&|^!~<>?', f'unsupported token {c!r} at line {line}')
            out.append((c, line, 'symbol'))
            i += 1
    return out


def balanced(ts, index):
    """Consume a balanced group, checking every delimiter and nested declaration."""
    stack = [OPEN[ts[index][0]]]
    index += 1
    while index < len(ts):
        value, line, kind = ts[index]
        if kind != 'string':
            require(value not in DECLARATIONS, f'nested/unsupported declaration at line {line}')
            if value in OPEN:
                stack.append(OPEN[value])
            elif value in ')]}':
                require(stack and stack.pop() == value, f'mismatched delimiter at line {line}')
                if not stack:
                    return index + 1
        index += 1
    raise ValueError('unclosed delimiter group')


def declarations(source, data):
    """Recognize source-qualified identities, not complete Solidity grammar."""
    ts = tokens(data.decode('utf-8', errors='strict'))
    out, seen, i = [], set(), 0
    while i < len(ts):
        value, line, kind = ts[i]
        if value in ('pragma', 'import') and kind == 'identifier':
            start = i
            i += 1
            # Directives cannot hide a source declaration. Import braces are aliases.
            while i < len(ts) and ts[i][0] != ';':
                v, ln, k = ts[i]
                require(k == 'string' or v not in DECLARATIONS,
                        f'declaration hidden in directive at line {ln}')
                require(k == 'string' or v not in '()[]', f'unsupported directive at line {ln}')
                if v == '{' and k != 'string':
                    require(value == 'import', f'unsupported pragma at line {ln}')
                    i = balanced(ts, i)
                else:
                    require(k == 'string' or v != '}', f'unmatched directive brace at line {ln}')
                    i += 1
            require(i < len(ts) and i > start + 1, f'malformed/unclosed directive at line {line}')
            directive = ts[start + 1:i]
            if value == 'import':
                import_directive(directive, line)
            else:
                require(directive[0][0] in {'solidity', 'abicoder', 'experimental'},
                        f'unsupported pragma at line {line}')
                require(len(directive) > 1, f'empty pragma at line {line}')
                if directive[0][0] == 'solidity':
                    version = ''.join(t[0] for t in directive[1:])
                    require(re.fullmatch(r'[0-9xX*.^<>=|~\-]+', version) and re.search('[0-9]', version),
                            f'unsupported solidity pragma at line {line}')
                else:
                    require(len(directive) == 2 and directive[1][0] in {'v1', 'v2', 'ABIEncoderV2'},
                            f'unsupported pragma mode at line {line}')
            i += 1
            continue
        abstract = value == 'abstract' and kind == 'identifier'
        if abstract:
            i += 1
            require(i < len(ts) and ts[i][0] == 'contract', f'malformed abstract declaration at line {line}')
            value = 'contract'
        require(value in {'contract', 'interface', 'library'} and kind == 'identifier',
                f'unsupported source-unit construct {ts[i][0]!r} at line {ts[i][1]}')
        i += 1
        require(i < len(ts) and is_name(ts[i]), f'missing declaration name at line {line}')
        name = ts[i][0]
        i += 1
        if i < len(ts) and ts[i][0] == 'is':
            require(value != 'library', f'unsupported library inheritance at line {line}')
            i += 1
            while True:
                require(i < len(ts) and is_name(ts[i]),
                        f'malformed inheritance at line {line}')
                i += 1
                while i < len(ts) and ts[i][0] == '.':
                    i += 1
                    require(i < len(ts) and is_name(ts[i]), f'malformed base path at line {line}')
                    i += 1
                if i < len(ts) and ts[i][0] == '(':
                    require(value == 'contract', f'unsupported interface base arguments at line {line}')
                    i = balanced(ts, i)
                if i >= len(ts) or ts[i][0] != ',':
                    break
                i += 1
        require(i < len(ts) and ts[i][0] == '{', f'missing declaration body at line {line}')
        i = balanced(ts, i)
        target = source + ':' + name
        require(target not in seen, 'duplicate declaration identity: ' + target)
        seen.add(target)
        out.append({'target': target, 'kind': 'abstract' if abstract else
                    ('concrete' if value == 'contract' else value), 'line': line})
    return out


def import_directive(ts, line):
    """Accept the documented path, namespace and named import forms only."""
    def fail():
        raise ValueError(f'malformed/unsupported import at line {line}')

    if ts[0][2] == 'string':
        if len(ts) == 1 or (len(ts) == 3 and ts[1][0] == 'as' and is_name(ts[2])):
            return
        fail()
    if ts[0][0] == '*':
        if len(ts) == 5 and ts[1][0] == 'as' and is_name(ts[2]) and ts[3][0] == 'from' and ts[4][2] == 'string':
            return
        fail()
    if ts[0][0] != '{' or len(ts) < 5 or ts[-3][0] != '}' or ts[-2][0] != 'from' or ts[-1][2] != 'string':
        fail()
    aliases, i = ts[1:-3], 0
    while i < len(aliases):
        if not is_name(aliases[i]):
            fail()
        i += 1
        if i < len(aliases) and aliases[i][0] == 'as':
            i += 1
            if i >= len(aliases) or not is_name(aliases[i]):
                fail()
            i += 1
        if i < len(aliases):
            if aliases[i][0] != ',' or i + 1 == len(aliases):
                fail()
            i += 1


def compare_targets(declared, frozen):
    require(len(declared) == len(set(declared)), 'duplicate declared identity')
    require(len(frozen) == len(set(frozen)), 'duplicate frozen identity')
    missing, extra = sorted(set(frozen) - set(declared)), sorted(set(declared) - set(frozen))
    require(not missing and not extra, 'declaration/frozen inventory mismatch: ' +
            json.dumps({'missing_declarations': missing, 'extra_declarations': extra}, sort_keys=True))


def pinned_source(root, source, record):
    relative = PurePosixPath(source)
    require(not relative.is_absolute() and str(relative) == source and '..' not in relative.parts
            and source.startswith('contracts/') and source.endswith('.sol'), 'unsafe source identity: ' + source)
    path = (root / source).resolve(strict=True)
    require(path.is_relative_to(root), 'source escapes explicit root: ' + source)
    require(type(record['bytes']) is int and 0 <= record['bytes'] <= INPUT_LIMIT,
            'source declared size bound: ' + source)
    data = bounded_bytes(path, record['bytes'])
    require(len(data) == record['bytes'] and sha(data) == record['sha256'], 'source pin mismatch: ' + source)
    return data


def inventory(preparation, observed, source_root):
    prep = pinned_json(preparation, PREPARATION_SHA)
    frozen = pinned_json(observed, INVENTORY_SHA)
    closure = prep['compiled_import_closure_files']
    require(len(closure) == len(set(closure)) == 126, 'frozen closure count/duplicates')
    counts = dict(Counter(p.split('/')[0] for p in closure))
    require(counts == {'contracts': 45, 'lib': 73, 'test': 8}, 'frozen closure partition mismatch')
    root = source_root.resolve(strict=True)
    records, declared = [], []
    for source in sorted(p for p in closure if p.startswith('contracts/')):
        data = pinned_source(root, source, prep['original_files'][source])
        ds = declarations(source, data)
        declared.extend(ds)
        records.append({'source': source, 'bytes': len(data), 'sha256': sha(data), 'declarations': ds})
    targets = [item['target'] for item in frozen['targets']]
    require(len(targets) == 142, 'frozen observed target count mismatch')
    compare_targets([d['target'] for d in declared], targets)
    kinds = dict(sorted(Counter(d['kind'] for d in declared).items()))
    require(kinds == {'abstract': 3, 'concrete': 21, 'interface': 110, 'library': 8}, 'declaration kind count mismatch')
    return {'status': 'PASS', 'scope': 'lexical production declaration identities within frozen126 closure only',
            'limitations': ['No compiler/AST/ABI/source binding is established.',
                            'No completeness claim outside the 45 contracts/ source paths.',
                            'Bodies and inheritance arguments receive lexical/delimiter checks, not full Solidity expression/member grammar validation.',
                            'Pragma checks are lexical and do not validate complete version-range grammar.',
                            'The 73 lib/ and 8 test/ closure entries are counted, not source-authenticated or enumerated.'],
            'preparation_sha256': PREPARATION_SHA, 'observed_inventory_sha256': INVENTORY_SHA,
            'explicit_source_root': str(root), 'source_location_basis':
            'Explicitly relocated current physical bytes; every selected file matches frozen original_files bytes and SHA-256. Historical origin paths are not read.',
            'instrument_sha256': sha(Path(__file__).read_bytes()), 'python_version': sys.version.split()[0],
            'closure_files': 126, 'closure_partition': counts, 'authenticated_production_sources': len(records),
            'declaration_count': len(declared), 'declaration_kinds': kinds, 'exact_target_set_equal': True,
            'sources': records}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--preparation', required=True, type=Path)
    parser.add_argument('--inventory', required=True, type=Path)
    parser.add_argument('--source-root', required=True, type=Path)
    args = parser.parse_args()
    try:
        result = inventory(args.preparation, args.inventory, args.source_root)
    except (ValueError, OSError, UnicodeError, KeyError, TypeError) as exc:
        print(json.dumps({'status': 'FAIL', 'error': str(exc)}, sort_keys=True))
        return 1
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == '__main__':
    sys.exit(main())
