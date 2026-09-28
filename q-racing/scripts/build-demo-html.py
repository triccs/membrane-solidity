#!/usr/bin/env python3
"""Generate demo/index.html from ui/index.html.

The demo is the same page with the chain backend swapped out, so its HTML is
DERIVED, not maintained. Editing ui/index.html by hand used to silently leave
the demo behind (a whole tab went missing that way). Run this after any change
to ui/index.html.
"""
import pathlib
import re
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "ui" / "index.html"
DST = ROOT / "demo" / "index.html"

TOOLBAR_CSS = """  #demoBar { position: fixed; bottom: 0; left: 0; right: 0; background: rgba(11,16,32,.94);
    border-top: 1px solid var(--line); padding: 8px 14px; display: flex; gap: 8px; align-items: center;
    justify-content: center; flex-wrap: wrap; z-index: 40; backdrop-filter: blur(6px); }
  #demoBar .lbl { font-size: 10.5px; letter-spacing: 1.6px; color: var(--ink-dim); font-weight: 800;
    text-transform: uppercase; margin-right: 4px; }
  #demoBar button { background: var(--card2); color: var(--ink-dim); border: 1px solid var(--line);
    border-radius: 8px; padding: 6px 12px; cursor: pointer; font-weight: 700; font-size: 12px; font-family: inherit; }
  #demoBar button:hover { color: var(--ink); border-color: var(--ink-dim); }
  #demoBar button.warn { color: var(--coral); }
  #app { padding-bottom: 70px; }
</style>"""

BANNER_HTML = """</header>

  <div id="demoBanner" style="background:#241f10;border-bottom:1px solid #2a3768;color:#ffc94d;font:700 11px/1.7 ui-monospace,monospace;letter-spacing:.18em;text-transform:uppercase;text-align:center;padding:5px 10px;border-radius:8px;margin-bottom:10px">
    Demo: this world runs in your browser. Bytes and pets here are practice values; the real game mints them on-chain.
  </div>"""

TOOLBAR_HTML = """<div id="demoBar">
  <span class="lbl">Demo tools</span>
  <button id="dWarp">⏩ +30 min (get hungry)</button>
  <button id="dTrain40">\U0001f9e0 Train ×40 (instant)</button>
  <button id="dGrant">\U0001fa99 +500 Bytes</button>
  <button id="dYield" title="Stand-in for Treasury.harvestYield (the yield sink is not live yet)">\U0001f4b5 +5 USDC yield</button>
  <button id="dReset" class="warn">↺ Wipe save</button>
</div>
</body>"""


def main():
    h = SRC.read_text()
    v = str(int(time.time()))

    # ui/index.html loads rpc.js, render3d.js, app.js and campaign.js (2026-09-28:
    # the WORLDS/brackets surfaces). The demo swaps rpc.js for the local engine +
    # the two demo backends (net-local.js, and net-campaign.js with its content
    # snapshot campaign-data.js) and serves the ui/ scripts from ../ui/.
    pat = (r'<script src="rpc\.js(\?v=\d+)?"></script>\s*'
           r'<script src="render3d\.js(\?v=\d+)?"></script>\s*'
           r'<script src="app\.js(\?v=\d+)?"></script>\s*'
           r'<script src="campaign\.js(\?v=\d+)?"></script>')
    scripts = re.sub(pat, "@@SCRIPTS@@", h)
    if "@@SCRIPTS@@" not in scripts:
        raise SystemExit("could not find the ui script tags in ui/index.html")
    h = scripts.replace("@@SCRIPTS@@", f"""<script src="engine.js?v={v}"></script>
<script src="rivals.js?v={v}"></script>
<script src="net-local.js?v={v}"></script>
<script src="campaign-data.js?v={v}"></script>
<script src="net-campaign.js?v={v}"></script>
<script>window.NET_LABEL = '\\u{{1F3AE}} <b>DEMO</b> \\u00b7 local, no wallet';</script>
<script src="../ui/render3d.js?v={v}"></script>
<script src="../ui/app.js?v={v}"></script>
<script src="../ui/campaign.js?v={v}"></script>
<script src="demo-tools.js?v={v}"></script>""")

    h = h.replace("<title>Maze Runners: Pocket GP</title>",
                  "<title>Maze Runners: Pocket GP · Demo</title>")
    h = h.replace("POCKET GP · on-chain", "POCKET GP · demo")
    h = h.replace("connecting to the chain", "booting local engine")
    h = h.replace("</style>", TOOLBAR_CSS, 1)
    h = h.replace("</header>", BANNER_HTML, 1)
    h = h.replace("</body>", TOOLBAR_HTML)

    DST.write_text(h)
    print(f"demo/index.html regenerated from ui/index.html (v={v})")


if __name__ == "__main__":
    main()
