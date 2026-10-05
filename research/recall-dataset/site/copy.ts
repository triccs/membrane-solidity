// Hand-written text of the Recall Coverage page (site/recall-coverage.html), kept apart from the build so it can be read
// and reviewed as text. Every number in it is a placeholder that site/build-site.ts resolves from a committed file:
//
//   {{E4-2:calls}}   site/data/conclusions.json, claim E4-2, numbers.calls.text
//   {{page:g4_fees}} site/data/conclusions.json page_numbers.g4_fees.text
//   {{const:stipend}} site/data/conclusions.json constants.stipend.text
//   {{e3:q2.calls.5.fees.from_collateral|usdc}}  analysis/e3-mechanism.json at that path, formatted by fmtNum('usdc', 2)
//
// A missing placeholder fails the build. test/site.build.test.ts also checks that every number the page prints in this
// text appears in conclusions.json or analysis/e3-mechanism.md, so a hand-typed number cannot slip in.
//
// The owner's claim standard (2026-10-05): every conclusion is the claim, how / why (the mechanism), the evidence, what
// would refute it, and what it does not show. The `why` lines below are one-line versions of each claim's how / why; the
// full mechanism, evidence, refutation and scope come from conclusions.json and sit under each claim.

/** One plain line per claim: the mechanism that produces it. Shown at rest under the claim. */
export const WHY: Readonly<Record<string, string>> = {
  'E4-1': 'Morpho opens a position to liquidation once its health factor is below 1, lets the liquidator repay the whole borrow, and pays it the repaid amount times the incentive factor {{E4-1:lif}} in collateral; the 20 loops started at HF {{E4-1:hf0_min}}–{{E4-1:hf0_max}}, inside the oracle\'s {{E4-1:fall_low}} fall.',
  'E4-2': 'The keeper call runs recall before any sale and asks for up to the whole debt; recall delivered {{E4-2:rec_d}} of the debt against a cure need of at most {{E4-2:rcure_max}}, so the recall-only lane cured without selling.',
  'E4-3': 'The vault probe caps the ask at {{E4-3:haircut}} of what the vault can gather, and the DeploymentVault pays its idle USDC before it withdraws from its venue.',
  'E4-4': 'A MetaMorpho withdrawal walks the vault\'s whole queue, which held {{E4-4:w_min}}–{{E4-4:w_max}} at every pulled block, far above the largest single ask of {{E4-4:max_ask}}.',
  'E4-5': 'The cure need is R_cure = D − M·C; with the oracle down at most {{E4-1:fall_low}}, every call stayed below {{E4-5:thr_m}}·M, the level the vault\'s idle USDC covers on its own.',
  'E4-6': 'A: with only the idle USDC recalled, the fixed {{E4-6:stipend}} stipend makes the call raise LTV on debts under about {{E4-6:dstar_hi}}, so the monotone check reverts it. B: a second breach meets DeploymentVault CDT that a USDC vault cannot credit, the vault is banned, and collateral is sold.',
  'E4-7': 'The market oracle is a 900 s TWAP that followed a spike lasting minutes; oracles that average over an hour or ignore the implied rate saw less of the real spike, and every base call still cured.',
  'E4-8': 'The vault serves owners first-come in keeper-call order; earlier positions take the USDC, and the last one\'s pull is paid in DeploymentVault CDT that a USDC CuratorVault does not credit.',
  'E4-9': 'The counterpart holds the loop\'s equity, not its leverage (a median {{E4-9:lev}} less PT), and pays no Morpho incentive; the gap is leverage and the incentive, not recall.',
  'E3-1': 'Aave priced every USD-loop collateral from Chainlink USD feeds and contract rates, which barely moved (USDT/USD worst {{E3-1:usdt_worst}}); the closest loop needed a {{E3-1:need}} fall.',
  'E3-2': 'The DeploymentVault pays its idle USDC before it asks Aave, and the in-lock cure need ({{E3-2:rcure}}) was far below that idle cash ({{E3-2:idle}}).',
  'E3-3': 'The lock pushed the loops\' borrow rate to a {{E3-3:peak}} peak on debt many times their equity, while the counterpart\'s deployed debt earned Aave\'s supply rate ({{E3-3:sup}} time-weighted) against the seed charge.',
  'E3-4': 'A cure needs the frozen venue only when R_cure exceeds the vault\'s idle USDC, which takes a fall in the collateral\'s price during the lock; the Membrane oracle\'s USDe leg moved only {{E3-4:lo}} to {{E3-4:hi}}.',
  'E1-1': 'Aave priced USDe and sUSDe from Chainlink USDT/USD, so no USDe market price was an input to an Aave price; the Morpho market used a market feed that fell {{E1-1:oracle_low}}, enough at LTV {{E1-1:ltv}} against an LLTV of {{E1-1:lltv}}.',
  'E1-2': 'With no recall venue in E1 (E = 0), a no-delay call sells at once toward B; the counterpart holds only the loop\'s equity, so there is no {{E1-2:lev2}} debt to pay an incentive on.',
  'E1-3': 'The spec mechanism has rules the census lacks: the monotone check, fees taken before the sale, a second sale when fees leave a position above its line, and the delayed-class timer. The monotone-lock part ({{E1-3:lock_t}}) runs on held prices and is not established (E1-4); the other rules net {{E1-3:est_t}}.',
  'E1-4': 'Most lock accounts run on a held price that never moves; on the chain\'s own price rounds {{E1-4:hit}} of {{E1-4:main}} mainnet accounts reach L ≥ 1, where the seize-all close skips the monotone check.',
  'G-1': 'A call that would raise D/C reverts; with no recall, the keeper ramp plus liqFee reach that bound at (1 + ref)/(2 + liqFee), so a sale cannot commit in the band below L = 1.',
  'G-2': 'The fee base is lifted to the {{G-2:dmin}} CDT minimum and the stipend is a fixed {{G-2:stip}}, so a small cure pays a floor of about {{G-2:min_fee}} before the keeper ramp.',
  'G-3': 'Master checks borrows and withdrawals against M, not against B, so a same-LTV counterpart can start between B and M and breach on a small move.',
  'G-4': 'E2 is not pulled, E1 has no recall venue, E3\'s collateral price did not move, and the clean-story test needs a sentence the owner signs.',
  'RA-1': 'Master asks each vault for up to the whole debt; the to-B ask (owner direction, not built) asks only D − B·C, which still exceeds R_cure, so the recall-only lane cures {{RA-1:cured_t}} of {{RA-1:n}} call-replays, lands at about B ({{RA-1:land_t}} median) and charges its fees on E instead of R_liq. The cure test is before the fees, so on {{RA-1:above}} small positions the fixed fees push the landing above M and the keeper calls again.',
  'RA-2': 'A to-B cure keeps the position\'s leverage: at about B a further fall breaches it again, and a small position whose fees left it above M is called again at once. Where bbqUSDC pays nothing the second call meets only DeploymentVault CDT that a USDC vault cannot credit, so it sells ({{RA-2:w_x_t}} against {{RA-2:w_x_b}}).',
  'RA-3': 'The DeploymentVault pays its idle USDC first, so the to-B ask of {{RA-3:ask}} needs only {{RA-3:aave}} from the locked pool, which Aave could pay under every fill rule.',
  'RA-4': 'With E = D − B·C a small position cannot carry the fixed {{const:stipend}} stipend on the cure lane, so its call reverts; a re-breach on the worst side sells; in a crowded vault each to-B clone takes less, so the last position still cures.',
  'RA-5': 'A to-cure position sits at M (on master just above it, because the CDT ask is sized before the Transmuter fee), so the keeper calls it again: {{RA-5:calls_c}} keeper calls against {{RA-5:calls_b}} for the full-debt ask, and {{RA-5:m_miss}} master runs lock on a LiquidationRaisedLtv revert.',
};

/**
 * The top summary: the conclusions that matter most, each with its mechanism in one line, the dollars beside it
 * (spec §14: the exposed slice X and the fees), the code base, and the claims that carry the full evidence.
 */
export interface SummaryItem { head: string; claim: string; why: string; dollars: string; base: string; refs: readonly string[] }
export const SUMMARY: readonly SummaryItem[] = [
  {
    head: 'Aug 25 2026, PT-reUSD dip: Morpho liquidated {{E4-1:pairs}} loops; every breached Membrane counterpart was cured by recall',
    claim: 'Liquidators repaid {{E4-1:repaid}} and took {{E4-1:incentive}} of incentive, a median {{E4-1:inc_eq_med}} of each liquidated loop\'s equity. On the same oracle path, {{E4-2:calls}} of {{E4-2:calls}} Membrane call-replays were cured by recall alone and sold no collateral.',
    why: 'The keeper\'s recall runs before any sale and asks for up to the whole debt; the cure needed at most {{E4-5:rc_max}} of the debt, and the DeploymentVault\'s idle USDC alone delivers {{E4-5:idle_net}}.',
    dollars: 'Collateral sold X = {{E4-2:x}}. Fees from collateral a median {{E4-2:fees_med}} per call, plus the master Transmuter fee a median {{E4-2:tm_med}}. Landing LTV median {{E4-2:landing}}: recall de-levers the position rather than restoring it. Under the to-B ask (owner direction, not built) {{E4-2:tb_cured}} of {{E4-2:tb_n}} cure and land at a median {{E4-2:tb_land}}, with fees from collateral a median {{E4-2:tb_fees_med}} per cure.',
    base: 'master 32056e97',
    refs: ['E4-1', 'E4-2', 'E4-5'],
  },
  {
    head: 'The recall ask: master asks for up to the whole debt; the owner\'s direction (2026-10-05, not built) asks only down to B',
    claim: 'On the same E4 call-replays the to-B ask cures {{RA-1:cured_t}} of {{RA-1:n}} against {{RA-1:cured_b}} for master\'s full-debt ask, recalls {{RA-1:rec_t}} instead of {{RA-1:rec_b}}, and leaves {{RA-1:pl_t}} of {{RA-1:p}} deployed instead of {{RA-1:pl_b}}. Over every block it loses {{RA-4:fewer}} cures (small positions, and re-breaches where the venue pays nothing) and gains {{RA-4:more}} (late positions in a crowded vault), and sells X = {{RA-4:x_t}} against {{RA-4:x_b}} with {{RA-4:fees_t}} against {{RA-4:fees_b}} of fees from collateral.',
    why: 'A recall leaves the collateral in place, so landing at B needs only D − B·C; master computes that target in Step 2, after the recall has already asked for the whole debt (LiquidationEngine.sol:1314-1320, 1748-1761). The ask is modelled pre-fee with no dMin floor; OQ-18 (a) and (b) are open.',
    dollars: 'X = {{RA-1:x_t}} under both asks on the E4 base side ({{RA-2:w_x_t}} against {{RA-2:w_x_b}} on the worst side). Fees from collateral {{RA-1:fees_t}} against {{RA-1:fees_b}}; master Transmuter fee {{RA-1:tm_t}} against {{RA-1:tm_b}}. Landing LTV median {{RA-1:land_t}} (restored to about B; {{RA-1:above}} small positions land above M and are called again) against {{RA-1:land_b}} (de-levered); keeper calls {{RA-1:calls_t}} against {{RA-1:calls_b}}.',
    base: 'master 32056e97 liquidation; the to-B ask is recall_to_B, the owner\'s direction of 2026-10-05 (OQ-18), not built',
    refs: ['RA-1', 'RA-2', 'RA-4'],
  },
  {
    head: 'Those E4 breaches exist only because B is not a borrow limit on master',
    claim: '{{G-3:base_above}} of the {{G-3:base_n}} E4 base cures start above B = M − 3pp. With borrowing limited at B, none of the E4 counterparts would have breached on the market oracle.',
    why: 'Master checks borrows against M, not B; from B a position reaches M only after a fall of {{G-3:need}}, and the oracle fell at most {{G-3:fall}}.',
    dollars: 'The cures above sold X = {{E4-2:x}} and paid {{page:g4_fees}} of fees from collateral plus {{page:g4_tm}} of Transmuter fee, summed over the {{G-3:base_n}} call-replays of alternative scenarios ({{page:g4_cost_1m}} per million dollars of the replays\' debt, against Morpho\'s {{page:g4_inc_1m}} per million dollars of the loopers\' debt).',
    base: 'master 32056e97',
    refs: ['G-3', 'E4-2'],
  },
  {
    head: 'Apr 2026 Aave USDC lock: no Aave USD loop came near liquidation, and the one in-lock recall cured from the vault\'s idle cash',
    claim: 'The lowest health factor of the {{E3-1:loops}} loops was {{E3-1:hf_min}} and {{E3-1:lc_on}} of {{E3-1:lc}} LiquidationCalls hit a loop. Membrane recall ran {{E3-2:runs}} engine runs from {{E3-2:members}} counterparts; all cured. The call inside the lock needed {{E3-2:rcure}}, and its DeploymentVault held {{E3-2:idle}} of idle USDC outside the frozen pool.',
    why: 'Aave prices USD collateral from Chainlink USD feeds and contract rates, which barely moved; the DeploymentVault pays its idle USDC before it asks Aave, so a small breach cures without the locked pool.',
    dollars: 'X = {{E3-2:x}} in every call. Per counterpart, fees from collateral plus the master Transmuter fee: the PT member {{E3-2:pt_fees}} + {{E3-2:pt_tm}}; the sUSDe member {{E3-2:su_fees}} + {{E3-2:su_tm}} under back ({{E3-2:su_fees_f}} + {{E3-2:su_tm_f}} under front). Under the to-B ask (owner direction, not built): {{E3-2:tb_pt_fees}} + {{E3-2:tb_pt_tm}} and {{E3-2:tb_su_fees}} + {{E3-2:tb_su_tm}}.',
    base: 'master 32056e97 (carry runs: master 32056e97 liquidation with the Carry 236cdf97 return leg)',
    refs: ['E3-1', 'E3-2'],
  },
  {
    head: 'Where Membrane loses: a venue that pays nothing, small positions, and a second breach',
    claim: 'When bbqUSDC pays nothing (the worst venue side, a bound, not an observation), {{E4-6:EV-4s_cured}} of {{E4-6:EV-4s_n}} EV-4s call-replays still cure. The rest fail on two mechanisms: {{E4-6:EV-4s_a}} small positions whose cure reverts, and {{E4-6:EV-4s_b}} second breaches that sell collateral.',
    why: 'A buffer-only recall cannot pay the fixed {{E4-6:stipend}} stipend on debts under about {{E4-6:dstar_hi}}, so the monotone check reverts it; DeploymentVault CDT cannot pay a USDC vault, so the vault is banned and the call sells.',
    dollars: 'The second-breach failures sold {{E4-6:b_x}} of collateral (both return legs). On master alone the EV-4s worst side (bound = worst) sold X = {{page:g4w_x}} and paid {{page:g4w_fees}} of fees, summed over {{page:g4w_calls}} call-replays of alternative scenarios (median {{page:g4w_med}} per call-replay).',
    base: 'master 32056e97 (carry rows: master 32056e97 liquidation with the Carry 236cdf97 return leg)',
    refs: ['E4-6', 'E4-8'],
  },
  {
    head: 'Oct 10 2025: E1 tests liquidation without recall, and its largest census result is not established',
    claim: 'The one Morpho USD loop that broke lost {{E1-1:inc}} ({{E1-1:eq}} of its equity) to Morpho\'s incentive; its Membrane counterpart, with no recall venue, sold {{E1-2:x}}. The census finding that the spec mechanism sells {{E1-3:spec_t}} where the census sells {{E1-3:census_t}} rests on a held price: on the chain\'s prices in force at each block {{E1-4:hit}} of {{E1-4:main}} mainnet lock accounts go underwater, so its {{E1-3:lock_t}} lock bucket is not established; the other buckets net {{E1-3:est_t}}.',
    why: 'With E = 0 a no-delay call sells at once; at L ≥ 1 the seize-all close skips the monotone check, so the held price is what keeps the lock accounts unsold.',
    dollars: 'Counterpart: X = {{E1-2:x}}, fees {{E1-2:fees}} ({{E1-2:fees_eq}} of the same equity). Census, spec mechanism: X = {{E1-3:spec_t}}, fees {{E1-3:fees}}, bad debt {{E1-3:bad}}.',
    base: 'master 32056e97',
    refs: ['E1-1', 'E1-2', 'E1-3', 'E1-4'],
  },
];

/**
 * The E3 explanation (analysis/e3-mechanism.md, conclusions C1–C12), answering the owner's two questions in claim form.
 * Steps are a causal chain, so they are numbered on the page.
 */
export interface E3Answer { q: string; claim: string; steps: readonly string[]; evidence: string; refute: string; scope: string; base: string; source: string }
export const E3_EXPLAINED: readonly E3Answer[] = [
  {
    q: 'How did the Aave USD loops not get near liquidation?',
    claim: 'No Aave USD loop came near liquidation: the lowest health factor of the {{E3-1:loops}} loops over the 21.3-day window was {{E3-1:hf_min}}, and {{E3-1:lc_on}} of the {{E3-1:lc}} LiquidationCalls on Aave Core hit a loop.',
    steps: [
      'Aave priced each USD-loop collateral from a Chainlink USD feed and contract values: USDe at USDT/USD, sUSDe at USDT/USD times the sUSDe vault\'s own exchange rate, each PT at USDT/USD times a fixed linear discount, USDtb at a constant {{const:usd1}} (AaveOracle sources, analysis/e3-mechanism.md C1). No market price of USDe, sUSDe or a PT is an input, so the exploit and the lock could not move these prices.',
      'Those inputs barely moved: USDT/USD fell at most {{E3-1:usdt_worst}}, and the vault exchange rates only rose (C2). A loop that owes USDT sees the same feed on both sides, so a USDT move cancels.',
      'The input that did move against the loops was the borrow rate: Core USDC and USDT sat at full utilization, where the rate curve gives {{const:rate_peak}}. For a loop that kept its balances, the health factor changed by a median {{E3-1:decomp}} over the window (C2).',
      'The closest loop needed USDT/USD to fall {{E3-1:need}}, {{E3-1:ratio}} the worst move in the window (C3). Most other low health factors were set by owners who borrowed more or withdrew collateral, and {{E3-1:closed}} loops repaid all their debt, {{E3-1:closed_lock}} of them on the five lock days (C4).',
    ],
    evidence: 'AaveOracle prices equal their source formula rebuilt from the recorded parts at {{E3-1:fc}} of {{E3-1:fc_n}} (tick, asset) points; hourly getUserAccountData reads of all {{E3-1:loops}} loops; every Pool LiquidationCall log in the window ({{E3-1:lc}}, none on a loop by the live reader\'s match). The {{E3-1:lc_usdc}} that touch Core USDC carry their user in data/chain/e3/flows and re-check offline ({{E3-1:lc_usdc_loops}} hit a loop); the other {{E3-1:lc_other}} keep only the reader\'s match. Filter: analysis/e3-mechanism.json q1.formula_check, q1.accounts, q1.drop_needed, q1.lock.not_touched.',
    refute: 'A row of data/chain/e3/flows with kind = liquidation in the window whose user is one of the {{E3-1:loops}} loops (offline); a re-read of the other LiquidationCall logs that finds a loop\'s user; one tick where an AaveOracle price differs from its rebuilt formula; or a block between two hourly ticks where USDT/USD fell by the {{E3-1:need}} the closest loop needed.',
    scope: 'Hourly reads miss intra-hour lows. The window had no USDT depeg, so this does not say how one would go. It says nothing about the market price of USDe, which the Membrane oracle does read.',
    base: 'incumbent: Aave v3 Core, observed on chain',
    source: 'analysis/e3-mechanism.md C1–C4',
  },
  {
    q: 'How was debt recalled if utilization was 100%?',
    claim: 'Neither E3 cure needed the locked pool. The call inside the lock needed R_cure = {{E3-2:rcure}}; its DeploymentVault held {{E3-2:idle}} of idle USDC outside Aave, {{E3-2:x_lock}} the need after the Transmuter fee, and that alone cured it. The other call came {{e3:q2.calls.0.hours_after_exploit|dec:1}} h after the exploit and {{e3:q2.calls.0.hours_after_lock_onset|absdec:1}} h before the lock began, when Core USDC still held {{E3-2:avail_pt}}.',
    steps: [
      'A keeper call asks the CuratorVault for up to the whole debt (LiquidationEngine.sol:1314-1320, 1451-1454). Its DeploymentVault pays its idle USDC first, then withdraws from Aave, then its CDT buffer (DeploymentVaultBase._payout :729-756).',
      'The synthetic DeploymentVault keeps 5% of the principal as a buffer, half of it idle USDC (DeploymentVaultBase.sol:254-255): {{E3-2:idle}} for this counterpart. A cure needs only E ≥ R_cure = D − M·C (LiquidationEngine.sol:1623), and the oracle dip that breached it was small, so R_cure was {{E3-2:rcure}}.',
      'Full utilization does not mean no withdrawal can succeed. In the lock, liquidity arrives as repays and supplies and leaves within a few blocks. In the call block a {{e3:q2.calls.5.venue_block.inflows|usdc}} repay raised Core USDC\'s available liquidity from {{e3:q2.calls.5.venue_block.observed_start|usdc}} to {{e3:q2.calls.5.venue_block.observed_end|usdc}}, and other withdrawers took it within {{e3dt}} s.',
      'Placed after that repay (fill rule back), the vault withdrew {{e3:q2.calls.5.sources.external_venue|usdc}} from Aave and the recall delivered {{E3-2:back_e}}. Placed before it (front), Aave paid $0: the vault\'s probe over-asked (B1) and Aave\'s fixed-amount withdraw paid nothing. The idle cash still delivered {{E3-2:front_e}}, and the call cured either way.',
      'Under the to-B ask (the owner\'s direction of 2026-10-05, OQ-18; not built) the same call asks only {{e3:q2.calls_to_b.5.step15_target|usdc}}, the debt that brings the LTV down to B: {{e3:q2.calls_to_b.5.sources.dv_idle_usdc|usdc}} from the idle cash and {{e3:q2.calls_to_b.5.sources.external_venue|usdc}} from Aave, which Aave pays whether the call sits before or after the repay. It lands at LTV {{e3:q2.calls_to_b.5.landing_ltv|dec:4}} instead of {{E3-2:land_back}} (analysis/e3-mechanism.md C13).',
    ],
    evidence: 'The {{E3-2:runs}} calls re-run with the vault and venue in reach, each equal to its committed replays rows; a re-run with zero Aave liquidity cures both counterparts (analysis/e3-mechanism.json q2.cure_dependence[*].zero_venue). The figure below plots Core USDC\'s available liquidity at the end of each block around the call (q2.fill_rule_block.vub_path). Filter: data/replays.csv.gz event_id = EV-3, protocol = membrane, n_calls > 0.',
    refute: 'A call whose R_cure exceeds the DeploymentVault\'s idle USDC net of the fee; a zero-liquidity re-run of a call that does not cure; or a Core USDC event in the call block other than the repay.',
    scope: 'The DeploymentVault buffer is the spec §6.1 synthetic layout, not an observed vault. A deeper price fall would push R_cure past the buffer; E3 had none, and the stress that would test it (EV-3x-freeze-usd-drop) is proposed, not run. Under back, the liquidity Membrane takes was taken by real withdrawers in the next blocks; their cost is not priced. Recall de-levers rather than restores: landing LTV {{E3-2:land_back}} with Aave\'s liquidity, {{E3-2:land_front}} without it. Fees from collateral {{e3:q2.calls.5.fees.from_collateral|usdc}} plus the master Transmuter fee {{e3:q2.calls.5.fees.transmuter|usdc}} on the back run; X = {{E3-2:x}}.',
    base: 'master 32056e97 (the venue chain: CuratorVault, its DeploymentVault, then Aave Core USDC)',
    source: 'analysis/e3-mechanism.md C6–C10',
  },
];
