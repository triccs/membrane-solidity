# First 100: carry-trader outreach

Source of the outreach tracker published at
https://claude.ai/artifact/GEvN61As5pRnK9nj4uv8bv (private to the owner until shared).

Not protocol code. Nothing in `contracts/`, `test/` or CI reads this folder.

## The workflow (daily, about 60–90 minutes)

1. **Hunt (20 min).** Run two complaint searches from the Hunt tab. Add 5 people who
   described the exact problem, in their own words.
2. **DM (20 min).** Send 5 DMs by hand. Line 1: their problem in their words. Line 2: the one
   Membrane mechanism that answers it. Line 3: pre-launch, looking for testers. Line 4: a
   question they can answer in five words. No link, no call request.
3. **Follow up.** One nudge 4 days after a DM with no reply. Then stop.
4. **Reply sprint (30 min).** 10 useful replies under carry / looping / lending posts. No
   links, no product name. Add one thing the post did not say.
5. **Log.** Move people through Found → DM sent → Replied → Talking → User.

The Today tab tracks these four counts against the targets in Settings.

## Complaint categories and the Membrane angle

| Complaint | Membrane angle |
|---|---|
| Borrow rate ate the carry | Debt deployed into approved venues accrues zero interest (CS-1, `docs/CARRY-SPINE-DESIGN.md`) |
| Liquidated on a loop | Venue recall repays debt from deployed CDT before collateral is sold (`_step1_5_venueRecall`) |
| Variable rates, can't plan | Deployed debt pays 0%; undeployed debt pays a smoothed, clamped rate (`Cdp._refreshAdaptiveRate`) |
| Stable yield too thin to loop | Zero-rated deployed debt keeps a thin venue yield positive on that leg |

Claude drafts DMs only from the product facts in the Settings tab. Update them if the
mechanisms change. Carry vaults (`docs/CARRY-VAULT-FACTORY-DESIGN.md`) are a design memo,
not shipped code, so the default facts do not mention them.

## Data

Kept in the artifact's database: `prospects/*`, `replies/*`, `config/main`.
To change the page, edit `first-100.html` and republish it to the same URL.
