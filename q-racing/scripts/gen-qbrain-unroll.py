# Generates the unrolled learner kernel blocks (forwardPU, _tdUpdPU) and splices
# them into src/QBrainLib.sol between the GEN marker comments (idempotent:
# re-running it on the committed file is a no-op). Usage: python3 scripts/gen-qbrain-unroll.py
import sys
import os
P = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'src', 'QBrainLib.sol')

def unit_all(j):
    sh = 16 * (j - (j & 1))  # 32 * (j // 2): the unit's 32-bit lane in sE / sO
    tgt = 'sE' if j % 2 == 0 else 'sO'
    return f'''                {{ // unit {j}
                    let w2 := mload(w2p)
                    let hj := mload(add(h, {32 * j}))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) {{ v := 32767 }}
                    if slt(v, sub(0, 32768)) {{ v := sub(0, 32768) }}
                    if iszero(eq(v, w2)) {{
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }}
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) {{ g := sdiv(g, 8) }}
                    g := clampS(g, 1024)
                    if g {{ any := 1 }}
                    {tgt} := or({tgt}, shl({sh}, add(g, 65536)))
                }}
                w2p := add(w2p, stride)
                spp := add(spp, spStride)'''

td = '\n'.join(unit_all(j) for j in range(16))

def fwd_out(g):
    lines = []
    for j in range(16):
        lines.append(f'''                {{ // unit {j}
                    let hj := mload(add(h, {32 * j}))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)''')
        for k in range(g):
            lines.append(f'''                    a{k} := add(a{k}, mul(mload(add(sp, {32 * (j * g + k)})), hb))''')
        lines.append('                }')
    return '\n'.join(lines)

unpack = []
for k in range(8):
    unpack.append(f'''            {{
                let e := sub(and(shr({32 * k}, accE), 0xffffffff), bias)
                if slt(e, 0) {{ e := sdiv(e, 8) }}
                mstore(add(h, {64 * k}), e)
                let o := sub(and(shr({32 * k}, accO), 0xffffffff), bias)
                if slt(o, 0) {{ o := sdiv(o, 8) }}
                mstore(add(h, {64 * k + 32}), o)
            }}''')
unpack = '\n'.join(unpack)

fw = f'''{unpack}
            let sp := add(wData, 2336) // word 73: the spread W2
            let hsum := 0
            let a0 := 0
            let a1 := 0
            let a2 := 0
            switch out
            case 4 {{
{fwd_out(1)}
                sp := add(sp, 512)
            }}
            default {{
{fwd_out(3)}
                sp := add(sp, 1536)
            }}'''

s = open(P).read()
def splice(s, tag, body):
    a = s.index(f'// <<{tag}>>')
    b = s.index(f'// <</{tag}>>')
    a = s.index('\n', a) + 1
    b = s.rindex('\n', 0, b) + 1
    return s[:a] + body + '\n' + s[b:]
s = splice(s, 'GEN-TDUPD', td)
s = splice(s, 'GEN-FWD', fw)
open(P, 'w').write(s)
print('spliced')
