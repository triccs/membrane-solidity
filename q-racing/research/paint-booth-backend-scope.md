# Paint Booth backend — scope for AI photo customization

**Status: SUPERSEDED same day (2026-09-02) by owner ruling.** The owner doesn't
want the game's own AI in the loop — players make images with *their own* tools
(their AI, their camera, MS Paint) and upload them. That shipped as the
upload-as-wrap feature in `ui/app.js` (`scanImageToLivery` now emits a `skin`
dataURL; `liverySkinImg` cache; clip-draws in `drawRace`/`drawPet`) — fully
on-device, no backend, no consent problem, earned mods still exclusive. This
memo is kept for the analysis (vision-not-generation, spec-vs-texture, cost
model) in case a server-side design service is ever revisited.
**Prereq context:** the on-device Scanner (hue-bucket palette extraction → `{body, accent, glow}` livery) shipped 2026-09-02 in `ui/app.js` and stays as the default/fallback path. Earned mods (flares, trails, aura…) remain quest-gated — no scanner, on-device or backed, ever grants them. This memo scopes the **backend upgrade**: real model-driven design from an uploaded photo.

## 1. What "AI powers" honestly means here

Claude models have **vision** (they read images) but do **not generate images**. Two candidate shapes:

| | A. Vision → design spec (recommended) | B. External image-gen API |
|---|---|---|
| Flow | photo → Claude sees it → returns a structured **livery + decal spec** → the game's canvas renders it procedurally | photo → third-party image model → returns a texture we stamp on the car |
| Fit to the game | Perfect — the car is a ~40px vector roundRect; specs (colors, pattern kind, params) are exactly what `drawRace`/`drawPet` can render crisply at any size | Poor — texture detail is wasted at 40px, needs image hosting/caching, adds a second vendor + its own content-moderation burden |
| Cost/latency | ~$0.02–0.03 and ~2–5s per scan (see §4) | Higher, slower, plus storage |
| Safety | Output is schema-constrained JSON — a prompt-injection image can't smuggle anything through a strict spec | Raw generated pixels need moderation before display |

**Recommendation: A.** The model *designs* (reads the photo's mood, picks a palette, chooses a decal pattern and its parameters, names the livery in the game's voice); the client *renders*. That's a genuine upgrade over the on-device scanner — which can only average hues — while staying vector-native.

## 2. Architecture

```
demo/ui (browser)                    booth service (new, tiny)              Anthropic API
──────────────────                   ────────────────────────              ─────────────
📸 pick photo
 └─ downscale to ≤512px JPEG  ──►  POST /scan  (multipart, no auth v1)
    (client-side — cuts tokens        └─ anthropic SDK, key in env
     AND privacy surface)             └─ messages.parse(
                                           model="claude-opus-4-8",   ──►  vision + structured
                                           image + design prompt,          outputs (json_schema)
                                           output_config.format)      ◄──  validated LiverySpec
                                      └─ rate limit + size cap
 preview modal (existing)     ◄──  LiverySpec JSON (never the image back)
 └─ "Bolt it on" → LIVERY.set(spec)
    renderer draws decal procedurally
```

- **Booth service:** one Python file (`scripts/booth-service.py`, stdlib `http.server` + `anthropic` SDK — matches the repo's python3-scripts convention), started by `run.sh` beside anvil and the static server, port 8934. `ANTHROPIC_API_KEY` from env; never in the browser.
- **Shared-code rule respected:** `ui/app.js` gains one fetch path with graceful degradation — booth reachable → "Deep Scan" offered; not reachable (e.g. someone serving demo/ standalone) → on-device scanner only, exactly today's behavior. No build divergence.
- **Nothing persisted:** image handled in memory, spec returned, request logged without payload.

## 3. The LiverySpec (extends today's livery)

```json
{
  "name": "Rust Belt Sunrise",             // short, game-voice; shown on the preview
  "body": "#b34a2e", "accent": "#f2d16b", "glow": "#ff9f1c",
  "decal": {
    "kind": "flames|stripes|split|scallops|bolt|camo|checker|none",
    "density": 0.0-1.0, "angle": 0-360, "secondary": "#hex"
  },
  "vibe": "one wry sentence the Workshop says about the photo"  // flavor only
}
```

- Enforced via **structured outputs** (`output_config.format`, json_schema, `additionalProperties:false`) — the response is guaranteed-parseable or the call fails cleanly to the on-device scanner.
- Renderer work: ~7 small procedural decal painters in the existing body-decal slot of `drawRace` (where stripes/wax already draw) + the pet-panel doodle. Each is 5–15 lines of canvas code.
- `LIVERY` storage ('pgp-livery') carries the whole spec unchanged; the on-device scanner path just emits `decal: {kind:"none"}`.

## 4. Model call (per the current API reference)

- **Model:** `claude-opus-4-8` ($5/$25 per MTok). This is a taste/design task, not frontier reasoning — Opus is the right default; do not use Fable ($10/$50) here.
- **Request:** image content block (base64 JPEG, client-downscaled to ≤512px ≈ well under 1.6k image tokens) + ~600-token design prompt; `thinking: {type:"adaptive"}`, `output_config: {effort:"low", format:{json_schema}}`; `max_tokens` ~1024.
- **Cost:** ≈ 2.5k input + ~250 output ≈ **$0.02/scan**. 1,000 scans ≈ $20.
- **Latency:** single short non-streaming call, ~2–5s — fine behind the existing "Scan complete" modal with a spinner line ("the Workshop squints at your picture…").
- Prompt sketch: *"You are the Workshop's eye in Maze Runners: Pocket GP. Look at this player photo and design a one-off racing livery that captures its mood. Wry, diegetic naming. Return only the spec."* Plus the palette-contrast rules (body vs track colors #0e1633/#232e5c so the car stays readable).

## 5. Consent, privacy, abuse

- **Consent is a UI change, not fine print.** Today's booth truthfully says "your picture never leaves the garage." The backend path must be a **separate, opt-in button** ("🛰 Deep Scan") whose copy says the photo is sent to the Workshop's eye (Claude) to design the livery, isn't stored, and that the local scan remains available. First use shows a one-time confirm modal.
- **Downscale before upload** (≤512px, strip EXIF via canvas re-encode) — less data leaves the machine, and it's all the model needs.
- **Rate limiting:** v1 per-IP token bucket in the booth service (e.g. 5 scans/10min) + 2MB body cap. This is a local/dev deployment first; public hosting raises the bar (see open questions).
- **Economy:** if Deep Scan should cost BYTES (a clean sink — 25–50 BYTES, same order as a paint), the game contract needs a small `payForScan`-style burn the service can verify before calling the API. That's a `src/*.sol` change → **phase 2**, separate change-control. v1 is free + rate-limited.
- **Injection:** the image is data; the strict output schema is the containment. The service never echoes model text outside the spec fields, and `name`/`vibe` are length-capped and HTML-escaped by the existing `esc()` before display.

## 6. Phases & effort

| Phase | Contents | Est. |
|---|---|---|
| **P1 — booth service + Deep Scan** | `scripts/booth-service.py`, run.sh wiring, Deep Scan button + consent modal + fallback, LiverySpec plumbing, 3 decal kinds (flames, stripes, split), preview shows name/vibe | ~half day |
| **P2 — decal set + polish** | remaining 4 decal kinds, decal on pet-panel doodle, livery name shown on BOARDS scout rows | ~2–3h |
| **P3 — BYTES metering (optional)** | contract burn hook + service-side verification, change-control artifacts | separate scope, needs owner ruling |

## 7. Open questions for the owner

1. **Hosting:** local-only (run.sh, key from the dev's env) is trivially safe. If the demo ever goes public, the booth needs real hosting + the rate-limit/abuse story hardened — is public a goal?
2. **BYTES-metered Deep Scan (P3)?** It's the one honest way this feature can *feed* the sink economy rather than sit outside it.
3. **Decal exclusivity:** should some decal kinds be quest-gated too (e.g. `camo` needs Road Tripper), keeping the earned-vs-made line even inside the booth's output?
