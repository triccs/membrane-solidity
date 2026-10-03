# First 100: carry-trader outreach

Source of the outreach tracker published at
https://claude.ai/artifact/GEvN61As5pRnK9nj4uv8bv (private to the owner until shared).

Not protocol code. Nothing in `contracts/`, `test/` or CI reads this folder.

## Where the product facts come from

Every DM fact comes from the membrane-app landing page
(`The-Membrane/membrane-app`, commit `0a1efd6`): `pages/[chain]/landing.tsx`,
`components/Landing/*`, and the root replay page `components/Evidence/*`.
The one exception is **carry trader seniority**, which is the founder's definition:
if a venue's spread goes negative or a venue loses money, the curator pays first with
its bond, and carry traders are the last to pay.

The Playbook tab lists each fact with its source file and line, plus a "Never say" list.
Claude drafts DMs only from the facts in Settings. Edit them there if the landing page
changes.

## The workflow (daily, about 60–90 minutes)

1. **Hunt (20 min).** Run two complaint searches from the Hunt tab. Add 5 people who
   described the exact problem, in their own words.
2. **DM (20 min).** Send 5 DMs by hand. Line 1: their problem in their words. Line 2: the one
   landing-page fact that answers it, with its risk. Line 3: not on mainnet yet, looking for
   carry traders to poke at it. Line 4: a question they can answer in five words.
3. **Follow up.** One nudge 4 days after a DM with no reply. Then stop.
4. **Reply sprint (30 min).** 10 useful replies under carry / looping / lending posts. No
   links, no product name. Add one thing the post did not say.
5. **Log.** Move people through Found → DM sent → Replied → Talking → User.

## Complaints and the Membrane answer

| Complaint | Membrane answer |
|---|---|
| Spread went negative | Carry trader seniority: the curator pays first with its bond |
| A vault or curator lost money | Carry trader seniority: the curator pays first with its bond |
| Wicked out of a loop | 8 hours to cure if under 4% past the line (time, not a guarantee); past that, immediate repay-to-cap, not a full close |
| Collateral sold, stables sat idle | Venue recall: liquid deployed CDT goes against the debt before collateral |
| Stuck in a cooldown or queue | Where you deploy sets both yield and how much can be pulled back |
| Sold BTC for liquidity | Borrow against your bitcoin, keep the bitcoin |

## Data

Kept in the artifact's database: `prospects/*`, `replies/*`, `config/main`.
To change the page, edit `first-100.html` and republish it to the same URL.
