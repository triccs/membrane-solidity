// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";

contract TU is ERC20 {
    constructor(string memory n) ERC20(n, n) {}

    function mint(address to, uint256 v) external {
        _mint(to, v);
    }
}

contract MockPhiRecipient {
    uint256 public quote;
    uint256 public mode;

    function setQuote(uint256 quote_) external { quote = quote_; }
    function setMode(uint256 mode_) external { mode = mode_; }
    function currentUtilizationFeeWad() external view returns (uint256) {
        if (mode == 1) revert("quote unavailable");
        if (mode == 2) {
            uint256 x;
            while (gasleft() > 100) { unchecked { ++x; } }
            return x;
        }
        return quote;
    }
}

/// @dev A curator vault stand-in for the redemption lane. Holds served-asset
///      (USDC) liquidity; `serveRedemption` pulls the FULL cdtIn (matching the
///      real vault) and serves `min(usdcRequested, serveCap)` — `serveCap`
///      < instant liquidity models an over-reporting (slashable) vault.
contract MockRedemptionVault {
    IERC20 public immutable cdt;
    IERC20 public immutable usdc;
    address public immutable asset;
    uint256 public liquidity; // reported instant liquidity
    uint256 public serveCap; // actual servable this call (defaults to liquidity)
    bool public capSet;

    constructor(address cdt_, address usdc_) {
        cdt = IERC20(cdt_);
        usdc = IERC20(usdc_);
        asset = usdc_;
    }

    function fund(uint256 amount) external {
        liquidity += amount;
    }

    function setServeCap(uint256 cap) external {
        serveCap = cap;
        capSet = true;
    }

    function instantLiquidity() external view returns (uint256) {
        return liquidity;
    }

    function serveRedemption(uint256 usdcRequested, uint256 cdtIn, address lender) external returns (uint256 served) {
        uint256 servable = capSet ? serveCap : liquidity;
        served = usdcRequested < servable ? usdcRequested : servable;
        // G2: pull ONLY the CDT matching what we serve (1:1), never the full cdtIn.
        if (cdtIn > usdcRequested) cdtIn = usdcRequested;
        uint256 requestedFee = usdcRequested - cdtIn;
        uint256 charged = usdcRequested == 0 ? 0 : (requestedFee * served) / usdcRequested;
        uint256 cdtKeep = served - charged;
        if (cdtKeep > 0) cdt.transferFrom(msg.sender, address(this), cdtKeep);
        if (served > 0) {
            usdc.transfer(lender, served);
            liquidity -= served;
        }
        capSet = false; // one-shot
    }

    // The redemption lane serves USDC; the engine reads this off the caller.
    function servedAsset() external view returns (address) {
        return address(usdc);
    }
}

/// @dev A vault whose asset() != servedAsset — must be skipped by the engine.
contract MockOtherAssetVault {
    address public immutable asset;

    constructor(address a) {
        asset = a;
    }

    function instantLiquidity() external pure returns (uint256) {
        return 1_000_000e18;
    }

    function serveRedemption(uint256, uint256, address) external pure returns (uint256) {
        revert("should not be called");
    }
}

contract MockRedRegistry {
    uint256 internal constant NO = type(uint256).max;
    mapping(uint256 => address[]) internal _members;
    mapping(uint256 => uint256[]) internal _aums;
    uint256 internal _min = NO;
    uint256 internal _max;

    mapping(address => uint256) public slashedOf;
    uint256 public slashCalls;
    mapping(address => bool) internal _notExposed; // default: exposed
    mapping(address => uint256) public realizedRate;
    uint256 public avoidanceRate;

    function setRates(address vault, uint256 realized, uint256 avoidance) external {
        realizedRate[vault] = realized;
        avoidanceRate = avoidance;
    }

    function setNotExposed(address v) external {
        _notExposed[v] = true;
    }

    function redemptionExposed(address v) external view returns (bool) {
        return !_notExposed[v];
    }

    function setBucket(uint256 b, address[] memory vs, uint256[] memory a) external {
        _members[b] = vs;
        _aums[b] = a;
        if (b < _min) _min = b;
        if (b > _max) _max = b;
    }

    function bucketMembers(uint256 i) external view returns (address[] memory, uint256[] memory) {
        return (_members[i], _aums[i]);
    }

    function slash(address v, uint256 amt) external returns (uint256) {
        slashedOf[v] += amt;
        slashCalls++;
        return amt;
    }

    function lowestNonEmptyBucket() external view returns (uint256) {
        return _min;
    }

    function highestSeenBucket() external view returns (uint256) {
        return _max;
    }

    function noBucketSentinel() external pure returns (uint256) {
        return NO;
    }
}

contract RedemptionEngineTest is Test {
    TU internal cdt;
    TU internal usdc;
    MockRedRegistry internal registry;
    RedemptionEngine internal engine;
    MockPhiRecipient internal phiRecipient;

    address internal constant LENDER = address(0x1E4DE2);
    address internal constant BOB = address(0xB0B2);
    address internal constant RANDO = address(0xDEAD01);

    function setUp() public {
        cdt = new TU("CDT");
        usdc = new TU("USDC");
        registry = new MockRedRegistry();
        phiRecipient = new MockPhiRecipient();
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(phiRecipient));
    }

    function _mkVault(uint256 liq) internal returns (MockRedemptionVault v) {
        v = new MockRedemptionVault(address(cdt), address(usdc));
        usdc.mint(address(v), liq);
        v.fund(liq);
    }

    function _bucket(uint256 b, address v, uint256 aum) internal {
        address[] memory vs = new address[](1);
        uint256[] memory as_ = new uint256[](1);
        vs[0] = v;
        as_[0] = aum;
        registry.setBucket(b, vs, as_);
    }

    function _redeem(uint256 amount, uint256 minOut, uint256 maxV) internal returns (uint256 served, uint256 claimId) {
        cdt.mint(LENDER, amount);
        vm.startPrank(LENDER);
        cdt.approve(address(engine), amount);
        (served, claimId) = engine.redeem(amount, minOut, maxV);
        vm.stopPrank();
    }

    function test_Redeem_FullFromOneVault() public {
        MockRedemptionVault v = _mkVault(1_000e18);
        _bucket(3, address(v), 1_000e18);

        (uint256 served, uint256 claimId) = _redeem(500e18, 500e18, 8);
        assertEq(served, 500e18);
        assertEq(claimId, engine.noClaimSentinel()); // fully served
        assertEq(usdc.balanceOf(LENDER), 500e18);
    }

    function test_Phi_FloorLinearTaperAndLenderPar() public {
        MockRedemptionVault v = _mkVault(1_000e18);
        _bucket(0, address(v), 1_000e18);
        registry.setRates(address(v), 1e16, 2e16); // halfway to avoidance

        (uint256 served,) = _redeem(100e18, 100e18, 8);
        assertEq(served, 100e18);
        assertEq(usdc.balanceOf(LENDER), 100e18);
        assertEq(cdt.balanceOf(address(v)), 99.75e18); // 50bp base × 1/2
        assertEq(cdt.balanceOf(address(phiRecipient)), 0.25e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_Phi_UsesLiveQuoteAndCapsAtFivePercent() public {
        MockRedemptionVault v = _mkVault(1_000e18);
        _bucket(0, address(v), 1_000e18);
        registry.setRates(address(v), 0, 1e18);
        phiRecipient.setQuote(9e16); // defensive cap at 5%

        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(v)), 95e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 5e18);
    }

    function test_Phi_RevertingQuoteFallsBackToFloor() public {
        MockRedemptionVault v = _mkVault(100e18);
        _bucket(0, address(v), 100e18);
        registry.setRates(address(v), 0, 1e18);
        phiRecipient.setMode(1);
        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0.5e18);
    }

    function test_Phi_GasBurningQuoteFallsBackToFloor() public {
        MockRedemptionVault v = _mkVault(100e18);
        _bucket(0, address(v), 100e18);
        registry.setRates(address(v), 0, 1e18);
        phiRecipient.setMode(2);
        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0.5e18);
    }

    function test_Phi_ZeroAtOrAboveAvoidance() public {
        MockRedemptionVault v = _mkVault(1_000e18);
        _bucket(0, address(v), 1_000e18);
        registry.setRates(address(v), 2e16, 2e16);
        phiRecipient.setQuote(5e16);

        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(v)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function test_Phi_AvoidanceZeroDisablesTaper() public {
        MockRedemptionVault v = _mkVault(100e18);
        _bucket(0, address(v), 100e18);
        registry.setRates(address(v), 0, 0);
        phiRecipient.setQuote(5e16);
        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(v)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function test_Phi_ExactFloorQuoteUsesFiftyBasisPoints() public {
        MockRedemptionVault v = _mkVault(100e18);
        _bucket(0, address(v), 100e18);
        registry.setRates(address(v), 0, 1e18);
        phiRecipient.setQuote(5e15);
        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0.5e18);
    }

    function test_Phi_MultipleRatesAggregateOnceAndConserve() public {
        MockRedemptionVault low = _mkVault(100e18);
        MockRedemptionVault mid = _mkVault(100e18);
        address[] memory vs = new address[](2);
        uint256[] memory aums = new uint256[](2);
        vs[0] = address(low);
        vs[1] = address(mid);
        aums[0] = 100e18;
        aums[1] = 100e18;
        registry.setBucket(0, vs, aums);
        registry.setRates(address(low), 0, 1e18);
        registry.setRates(address(mid), 0.5e18, 1e18);

        _redeem(200e18, 200e18, 8);
        assertEq(cdt.balanceOf(address(low)), 99.5e18);
        assertEq(cdt.balanceOf(address(mid)), 99.75e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0.75e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_Phi_FulfillClaimChargesAndKeepsClaimLedgerSolvent() public {
        uint256 claimId = _openClaim(LENDER, 100e18);
        MockRedemptionVault v = _mkVault(100e18);
        _bucket(0, address(v), 100e18);
        registry.setRates(address(v), 0, 1e18);

        uint256 served = engine.fulfillClaim(claimId, 8);
        assertEq(served, 100e18);
        assertEq(usdc.balanceOf(LENDER), 100e18);
        assertEq(cdt.balanceOf(address(v)), 99.5e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0.5e18);
        assertEq(engine.claimedCdt(), 0);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_Phi_PartialServeChargesActualVolumeAndPreservesClaim() public {
        MockRedemptionVault v = _mkVault(100e18);
        v.setServeCap(40e18);
        _bucket(0, address(v), 1_000e18);
        registry.setRates(address(v), 0, 1e18);

        (uint256 served, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(served, 40e18);
        assertEq(cdt.balanceOf(address(v)), 39.8e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0.2e18);
        (, uint256 remaining, bool active) = engine.claims(claimId);
        assertEq(remaining, 60e18);
        assertTrue(active);
        assertEq(cdt.balanceOf(address(engine)), 60e18);
    }

    function test_Phi_DustRoundsFeeDown() public {
        MockRedemptionVault v = _mkVault(1);
        _bucket(0, address(v), 1);
        registry.setRates(address(v), 0, 1e18);
        phiRecipient.setQuote(5e16);

        _redeem(1, 1, 8);
        assertEq(cdt.balanceOf(address(v)), 1);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function testFuzz_Phi_ConservesActualService(uint96 requestedSeed, uint96 servedSeed, uint64 quoteSeed, uint64 rateSeed) public {
        uint256 requested = bound(uint256(requestedSeed), 1, 1_000_000e18);
        uint256 actual = bound(uint256(servedSeed), 1, requested);
        uint256 quote = bound(uint256(quoteSeed), 0, 1e17);
        uint256 realized = bound(uint256(rateSeed), 0, 1e18);
        MockRedemptionVault v = _mkVault(actual);
        v.setServeCap(actual);
        _bucket(0, address(v), requested);
        registry.setRates(address(v), realized, 1e18);
        phiRecipient.setQuote(quote);

        (uint256 served,) = _redeem(requested, 0, 8);
        uint256 base = quote < 5e15 ? 5e15 : quote;
        if (base > 5e16) base = 5e16;
        uint256 feeRate = (base * (1e18 - realized)) / 1e18;
        uint256 requestedFee = (requested * feeRate) / 1e18;
        uint256 expectedFee = (requestedFee * actual) / requested;
        assertEq(served, actual);
        assertEq(cdt.balanceOf(address(phiRecipient)), expectedFee);
        assertEq(cdt.balanceOf(address(v)), actual - expectedFee);
        assertEq(cdt.balanceOf(address(engine)), requested - actual);
    }

    function test_Redeem_WalksAscendingLowestFirst() public {
        MockRedemptionVault lowV = _mkVault(300e18); // low bucket = redeemed first
        MockRedemptionVault hiV = _mkVault(1_000e18);
        _bucket(2, address(lowV), 300e18);
        _bucket(9, address(hiV), 1_000e18);

        // Need 500: 300 from the low vault, then 200 from the high vault.
        (uint256 served,) = _redeem(500e18, 500e18, 8);
        assertEq(served, 500e18);
        assertEq(lowV.liquidity(), 0); // low bucket drained first
        assertEq(hiV.liquidity(), 800e18); // then 200 from high
    }

    function test_Redeem_ProRataWithinBucket() public {
        // Two vaults, same bucket, AUM 1:3 ⇒ a 400 redemption splits 100/300.
        MockRedemptionVault a = _mkVault(1_000e18);
        MockRedemptionVault b = _mkVault(1_000e18);
        address[] memory vs = new address[](2);
        uint256[] memory as_ = new uint256[](2);
        vs[0] = address(a);
        vs[1] = address(b);
        as_[0] = 100_000e18;
        as_[1] = 300_000e18;
        registry.setBucket(4, vs, as_);

        (uint256 served,) = _redeem(400e18, 400e18, 8);
        assertEq(served, 400e18);
        assertEq(a.liquidity(), 900e18); // served 100 (1/4)
        assertEq(b.liquidity(), 700e18); // served 300 (3/4)
    }

    function test_Redeem_PartialOpensClaim() public {
        MockRedemptionVault v = _mkVault(200e18);
        _bucket(1, address(v), 1_000e18);

        (uint256 served, uint256 claimId) = _redeem(500e18, 0, 8);
        assertEq(served, 200e18);
        assertEq(claimId, 0); // first claim
        (address lender, uint256 cdtRemaining, bool active) = engine.claims(0);
        assertEq(lender, LENDER);
        assertEq(cdtRemaining, 300e18);
        assertTrue(active);
        // engine holds ONLY the unserved CDT backing the claim (G2: no leak —
        // the vault kept just the 200 it served, not the full 500 allocation).
        assertEq(cdt.balanceOf(address(engine)), 300e18);
        // G9: the vault was allocated 500 (≤ its AUM) but delivered 200 in USDC,
        // so the 300 shortfall is slashed.
        assertEq(registry.slashCalls(), 1);
        assertEq(registry.slashedOf(address(v)), 300e18);
    }

    function test_FulfillClaim_AfterLiquidityReturns() public {
        MockRedemptionVault v = _mkVault(200e18);
        _bucket(1, address(v), 1_000e18);
        (, uint256 claimId) = _redeem(500e18, 0, 8);
        assertEq(claimId, 0);

        // Liquidity replenishes; crank the claim.
        usdc.mint(address(v), 300e18);
        v.fund(300e18);
        uint256 served = engine.fulfillClaim(0, 8);
        assertEq(served, 300e18);
        assertEq(usdc.balanceOf(LENDER), 500e18); // 200 + 300
        (,, bool active) = engine.claims(0);
        assertFalse(active);
        assertEq(engine.nextSeniorClaim(), 1); // advanced past the filled claim
    }

    function test_Redeem_SlashesUnderServingVault() public {
        MockRedemptionVault v = _mkVault(500e18);
        v.setServeCap(300e18); // reports 500 liquidity but only serves 300
        _bucket(0, address(v), 1_000e18);

        (uint256 served,) = _redeem(500e18, 0, 8);
        assertEq(served, 300e18);
        // shortfall = take(500) - served(300) = 200 ⇒ slashed
        assertEq(registry.slashCalls(), 1);
        assertEq(registry.slashedOf(address(v)), 200e18);
    }

    function test_Redeem_SkipsNonExposedCdtVault() public {
        // A CDT-denominated (non-exposed) vault is never redeemed nor slashed.
        MockRedemptionVault cdtVault = _mkVault(1_000e18);
        registry.setNotExposed(address(cdtVault));
        _bucket(0, address(cdtVault), 1_000e18);

        (uint256 served, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(served, 0); // skipped
        assertEq(claimId, 0); // full claim opens
        assertEq(registry.slashCalls(), 0); // not slashed
        assertEq(cdtVault.liquidity(), 1_000e18); // untouched
    }

    function test_Redeem_SlashesExposedVaultThatReverts() public {
        // An EXPOSED vault that cannot serve USDC (reverts) is slashed its
        // allocation — G1 try/catch (no DoS) + G9 (must deliver USDC or slash).
        MockOtherAssetVault other = new MockOtherAssetVault(address(0xDEAD));
        _bucket(0, address(other), 1_000e18);
        (uint256 served, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(served, 0);
        assertEq(claimId, 0); // full claim opens (nothing served)
        assertEq(registry.slashCalls(), 1);
        assertEq(registry.slashedOf(address(other)), 100e18); // full allocation
    }

    function test_Redeem_EmptyQueueOpensFullClaim() public {
        (uint256 served, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(served, 0);
        assertEq(claimId, 0);
        (, uint256 cdtRemaining,) = engine.claims(0);
        assertEq(cdtRemaining, 100e18);
    }

    function test_Redeem_SlippageReverts() public {
        MockRedemptionVault v = _mkVault(200e18);
        _bucket(1, address(v), 1_000e18);
        cdt.mint(LENDER, 500e18);
        vm.startPrank(LENDER);
        cdt.approve(address(engine), 500e18);
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.SlippageExceeded.selector, 200e18, 500e18));
        engine.redeem(500e18, 500e18, 8);
        vm.stopPrank();
    }

    function test_Redeem_MaxVaultsBounds() public {
        // Three vaults across three buckets; maxVaults=2 stops after two.
        MockRedemptionVault v1 = _mkVault(100e18);
        MockRedemptionVault v2 = _mkVault(100e18);
        MockRedemptionVault v3 = _mkVault(100e18);
        _bucket(1, address(v1), 1_000e18);
        _bucket(2, address(v2), 1_000e18);
        _bucket(3, address(v3), 1_000e18);

        (uint256 served, uint256 claimId) = _redeem(300e18, 0, 2);
        assertEq(served, 200e18); // only two vaults walked (100 each)
        assertEq(claimId, 0);
        assertEq(v3.liquidity(), 100e18); // untouched by the bounded walk
    }

    // ================================================================
    // Claim queue: cancellation (G3) + strict seniority (G5)
    // ================================================================

    /// @dev With an empty queue, redeem serves nothing and opens a full claim.
    function _openClaim(address lender, uint256 amount) internal returns (uint256 claimId) {
        cdt.mint(lender, amount);
        vm.startPrank(lender);
        cdt.approve(address(engine), amount);
        (, claimId) = engine.redeem(amount, 0, 8);
        vm.stopPrank();
    }

    function test_CancelClaim_ReturnsCdtToLender() public {
        uint256 c0 = _openClaim(LENDER, 100e18);
        assertEq(c0, 0);
        assertEq(cdt.balanceOf(address(engine)), 100e18);

        vm.prank(LENDER);
        uint256 refunded = engine.cancelClaim(0);
        assertEq(refunded, 100e18);
        assertEq(cdt.balanceOf(LENDER), 100e18); // CDT returned
        assertEq(cdt.balanceOf(address(engine)), 0);
        (,, bool active) = engine.claims(0);
        assertFalse(active);
    }

    function test_CancelClaim_OnlyLender() public {
        _openClaim(LENDER, 100e18);
        vm.prank(RANDO);
        vm.expectRevert(RedemptionEngine.NotClaimLender.selector);
        engine.cancelClaim(0);
    }

    function test_FulfillClaim_EnforcesSeniority() public {
        _openClaim(LENDER, 100e18); // claim 0 (senior)
        _openClaim(BOB, 200e18); // claim 1 (junior)

        // A junior claim cannot be filled ahead of the senior.
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.NotSeniorClaim.selector, 1, 0));
        engine.fulfillClaim(1, 8);

        // The senior may be cranked (serves 0 here — no liquidity — but no revert).
        engine.fulfillClaim(0, 8);
    }

    function test_CancelSeniorUnblocksJunior() public {
        _openClaim(LENDER, 100e18); // claim 0 (senior)
        _openClaim(BOB, 200e18); // claim 1 (junior, blocked)

        vm.prank(LENDER);
        engine.cancelClaim(0); // senior lender releases
        assertEq(engine.nextSeniorClaim(), 1); // junior is now senior

        engine.fulfillClaim(1, 8); // no longer reverts NotSeniorClaim
    }

    /// @dev Exploit tripwire: a CDT drain that bypasses the claim ledger is
    ///      detected on the next money path (held < owed ⇒ revert).
    function test_Guard_TripsOnEngineDrain() public {
        _openClaim(LENDER, 100e18); // claimedCdt=100, held=100
        _openClaim(BOB, 200e18); // claimedCdt=300, held=300
        deal(address(cdt), address(engine), 250e18); // simulate a 50 CDT drain
        vm.prank(LENDER);
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.LedgerBalanceMismatch.selector, 150e18, 200e18));
        engine.cancelClaim(0);
    }

    function test_Constructor_RejectsZero() public {
        vm.expectRevert(RedemptionEngine.ZeroAddress.selector);
        new RedemptionEngine(address(0), address(cdt), address(usdc), address(phiRecipient));
        vm.expectRevert(RedemptionEngine.ZeroAddress.selector);
        new RedemptionEngine(address(registry), address(cdt), address(usdc), address(0));
    }
}
