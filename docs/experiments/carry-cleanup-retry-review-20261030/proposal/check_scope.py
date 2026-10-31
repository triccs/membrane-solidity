#!/usr/bin/env python3
"""Parent-run static gate for this isolated proposal; no subprocesses or imports of guard."""
import ast
import hashlib
import json
from pathlib import Path
ROOT=Path(__file__).resolve().parent
OLD="        except ProcessLookupError:\n            return\n        time.sleep(0.1)"
NEW="        except ProcessLookupError:\n            return\n        except PermissionError:\n            pass\n        time.sleep(0.1)"
def inspect():
    manifest=json.loads((ROOT/'MANIFEST.json').read_text())
    for name,pin in manifest['files'].items():
        data=(ROOT/name).read_bytes()
        assert len(data)==pin['bytes'] and hashlib.sha256(data).hexdigest()==pin['sha256'],name
    before=(ROOT/'baseline/monitor.py').read_text();after=(ROOT/'candidate/monitor.py').read_text()
    assert before.count(OLD)==1
    assert after==before.replace(OLD,NEW,1),'guard text scope'
    before_ast=ast.parse(before);after_ast=ast.parse(after)
    expected_ast=ast.parse(before.replace(OLD,NEW,1))
    assert ast.dump(after_ast)==ast.dump(expected_ast),'guard AST expected shape'
    b=[node for node in before_ast.body if isinstance(node,ast.FunctionDef) and node.name=='stop_group'][0]
    a=[node for node in after_ast.body if isinstance(node,ast.FunctionDef) and node.name=='stop_group'][0]
    loops=[node for node in ast.walk(a) if isinstance(node,ast.While)]
    assert len(loops)==1
    handler=loops[0].body[1].handlers[-1]
    assert isinstance(handler.type,ast.Name) and handler.type.id=='PermissionError'
    assert len(handler.body)==1 and isinstance(handler.body[0],ast.Pass)
    del loops[0].body[1].handlers[-1]
    assert ast.dump(a)==ast.dump(b),'other stop_group AST change'
    before_ast.body.remove(b);after_ast.body.remove(a)
    assert ast.dump(before_ast)==ast.dump(after_ast),'other guard AST change'
    for name in ('test_controls.py','historical-helper.py','keccak.py'):
        assert (ROOT/'baseline'/name).read_bytes()==(ROOT/'candidate'/name).read_bytes(),name
    old_hash=manifest['files']['baseline/monitor.py']['sha256'];new_hash=manifest['files']['candidate/monitor.py']['sha256']
    driver=(ROOT/'baseline/run_pair.py').read_text()
    assert driver.count(old_hash)==1
    assert (ROOT/'candidate/run_pair.py').read_text()==driver.replace(old_hash,new_hash,1),'driver hash-only change'
    return {'status':'PASS','scope':'exact two-line null-probe handler addition; all other guard AST and bytes unchanged; driver hash literal only; other fixture files identical','native_cases_run':0}
if __name__=='__main__': print(json.dumps(inspect(),indent=2))
