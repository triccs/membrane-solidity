// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Adapter4626Base} from "../contracts/oracle/Adapter4626Base.sol";
import {ExpirySeriesAdapter} from "../contracts/oracle/ExpirySeriesAdapter.sol";
import {OracleTemplateFactory} from "../contracts/oracle/OracleTemplateFactory.sol";
import {IOracleView} from "../contracts/interfaces/IOracleView.sol";
import {IPPrincipalTokenMinimal} from "../contracts/interfaces/pendle/IPPrincipalTokenMinimal.sol";

// ---------------------------------------------------------------- mocks

/// @notice Settable IOracleView for the UNDERLYING leg (matches the sibling
///         Oracle4626Adapter suite's mock conventions).
contract MockOracleView is IOracleView {
    uint256 public price;
    bool public safe;
    bool public getReverts;

    function set(uint256 p, bool s) external {
        price = p;
        safe = s;
    }

    function setGetReverts(bool r) external {
        getReverts = r;
    }

    function getPrice(bytes32) external view returns (uint256, uint256) {
        require(!getReverts, "get revert");
        return (price, block.timestamp);
    }

    function isPriceSafe(bytes32) external view returns (bool) {
        return safe;
    }
}

/// @notice Selector-dispatched mock used for the Pendle PT (and, when planted at
///         an allowlisted factory address via `vm.etch`, for a malicious
///         `isPT`). Every selector can be (a) answered with a properly-encoded
///         typed value, (b) made to revert, or (c) answered with ARBITRARY raw
///         returndata of any length — the last is what exercises the R10(iii)
///         `returndata.length == 32` gate in `isMember`.
contract SelectorMock {
    mapping(bytes4 => bytes) private _ret;
    mapping(bytes4 => bool) private _rev;

    function setReturn(bytes4 sel, bytes calldata data) external {
        _ret[sel] = data;
    }

    function setRevert(bytes4 sel, bool v) external {
        _rev[sel] = v;
    }

    function setAddr(bytes4 sel, address a) external {
        _ret[sel] = abi.encode(a);
    }

    function setBool(bytes4 sel, bool b) external {
        _ret[sel] = abi.encode(b);
    }

    function setUint(bytes4 sel, uint256 u) external {
        _ret[sel] = abi.encode(u);
    }

    fallback() external {
        bytes4 sel = msg.sig;
        require(!_rev[sel], "SelectorMock: revert");
        bytes memory out = _ret[sel];
        assembly {
            return(add(out, 0x20), mload(out))
        }
    }
}

/// @notice Allowlisted Pendle yield-contract factory stand-in — answers
///         `isPT(address)`. Planted at a real allowlist address via `vm.etch`.
contract MockFactory {
    mapping(address => bool) public isPT; // auto-getter == isPT(address) selector

    function setPT(address t, bool v) external {
        isPT[t] = v;
    }
}

/// @notice Settable Pendle market — `readTokens()` triple, plus a revert switch.
contract MockPendleMarket {
    address public s;
    address public p;
    address public y;
    bool public rv;

    function set(address s_, address p_, address y_) external {
        s = s_;
        p = p_;
        y = y_;
    }

    function setRevert(bool v) external {
        rv = v;
    }

    function readTokens() external view returns (address, address, address) {
        require(!rv, "market revert");
        return (s, p, y);
    }
}

/// @notice Settable Pendle PYLp oracle — the TWAP rate + oracle-state source.
///         Both reads independently settable and independently revertable.
contract MockPendleOracle {
    uint256 public rate;
    bool public rateReverts;
    bool public cardReq;
    uint16 public cardNeeded;
    bool public oldestSat;
    bool public stateReverts;

    function setRate(uint256 r) external {
        rate = r;
    }

    function setRateReverts(bool v) external {
        rateReverts = v;
    }

    function setState(bool cr, uint16 cn, bool os) external {
        cardReq = cr;
        cardNeeded = cn;
        oldestSat = os;
    }

    function setStateReverts(bool v) external {
        stateReverts = v;
    }

    function getPtToAssetRate(address, uint32) external view returns (uint256) {
        require(!rateReverts, "rate revert");
        return rate;
    }

    function getOracleState(address, uint32) external view returns (bool, uint16, bool) {
        require(!stateReverts, "state revert");
        return (cardReq, cardNeeded, oldestSat);
    }
}

// ---------------------------------------------------------------- tests

contract ExpirySeriesAdapterTest is Test {
    // ---- Pendle template-fixed constants (must match the adapter/factory) ----
    address constant FACTORY_V6 = 0x3E6EBa46AbC5ab18ED95F6667d8B2fd4020E4637;
    address constant PENDLE_PY_LP_ORACLE = 0x5542be50420E88dd7D5B4a3D488FA6ED82F6DAc2;

    // ---- PT selectors (SY/factory hit the raw isMember staticcall path) ----
    bytes4 constant SEL_SY = IPPrincipalTokenMinimal.SY.selector;
    bytes4 constant SEL_FACTORY = IPPrincipalTokenMinimal.factory.selector;
    bytes4 constant SEL_EXPIRY = IPPrincipalTokenMinimal.expiry.selector;
    bytes4 constant SEL_ISEXPIRED = IPPrincipalTokenMinimal.isExpired.selector;
    bytes4 constant SEL_ISPT = bytes4(keccak256("isPT(address)"));

    // ---- band / timing constants ----
    uint256 constant ONE = 1e18;
    uint32 constant TWAP = 3600; // == MIN_TWAP_SECS
    uint256 constant BASELINE = 2e9; // shallow-discount edge slope, per-sec WAD
    uint256 constant MAXR = 1e10; // deep-discount edge slope (< cap 1.585e10)
    uint256 constant T0 = 10_000_000; // time-to-expiry at deploy (~115.7 days)
    uint256 constant START = 1_000_000;
    // At t = T0: ceiling = 1 - 2e9*1e7 = 0.98e18 ; floor = 1 - 1e10*1e7 = 0.90e18.
    uint256 constant ANCHOR = 95e16; // inside [0.90, 0.98]

    bytes32 constant U_DENOM = keccak256("USDC");

    MockOracleView uOracle;
    MockPendleMarket market;
    MockPendleOracle pOracle;
    SelectorMock ptMock;

    address SY_DUMMY;
    address YT_DUMMY;
    address OTHER_SY;
    address BAD_FACTORY;

    function setUp() public {
        vm.warp(START);

        SY_DUMMY = makeAddr("sy");
        YT_DUMMY = makeAddr("yt");
        OTHER_SY = makeAddr("otherSy");
        BAD_FACTORY = makeAddr("badFactory");

        uOracle = new MockOracleView();
        uOracle.set(ONE, true); // underlying $1, safe

        pOracle = new MockPendleOracle();
        pOracle.setRate(ANCHOR);
        pOracle.setState(false, 0, true); // buffer ready

        ptMock = new SelectorMock();
        ptMock.setUint(SEL_EXPIRY, START + T0);
        ptMock.setBool(SEL_ISEXPIRED, false);
        ptMock.setAddr(SEL_SY, SY_DUMMY);
        ptMock.setAddr(SEL_FACTORY, FACTORY_V6);

        market = new MockPendleMarket();
        market.set(SY_DUMMY, address(ptMock), YT_DUMMY);
    }

    // ------------------------------------------------------------ helpers

    function _construct() internal returns (ExpirySeriesAdapter) {
        return new ExpirySeriesAdapter(
            address(uOracle), U_DENOM, address(market), address(pOracle), TWAP, BASELINE, MAXR
        );
    }

    function _denom(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    function _bytesOfLen(uint256 n) internal pure returns (bytes memory b) {
        b = new bytes(n);
    }

    function _etchFactory(address t) internal returns (MockFactory) {
        MockFactory tmpl = new MockFactory();
        vm.etch(t, address(tmpl).code);
        return MockFactory(t);
    }

    function _etchPendleOracle() internal returns (MockPendleOracle o) {
        MockPendleOracle tmpl = new MockPendleOracle();
        vm.etch(PENDLE_PY_LP_ORACLE, address(tmpl).code);
        o = MockPendleOracle(PENDLE_PY_LP_ORACLE);
        o.setRate(ANCHOR);
        o.setState(false, 0, true); // etch does NOT run the ctor: set state explicitly
    }

    function _cfg() internal pure returns (OracleTemplateFactory.SeriesBandConfig memory) {
        return OracleTemplateFactory.SeriesBandConfig({
            underlyingDenom: U_DENOM,
            twapDuration: TWAP,
            baselineRatePerSecWad: BASELINE,
            maxImpliedRatePerSecWad: MAXR
        });
    }

    // ============================================================ BAND (R1/R2)

    // (1) Inside band: rate served, readPrice = rate × underlyingPrice.
    function test_band_insideBand_served() public {
        ExpirySeriesAdapter a = _construct();
        uOracle.set(2e18, true); // underlying $2
        (uint256 p, bool ok) = a.readPrice(bytes32(0));
        assertTrue(ok, "inside band => ok");
        assertEq(p, 190e16, "0.95 rate x $2 = $1.90");
    }

    // (2) TWAP-inflation direction: rate ABOVE ceiling => (0,false).
    function test_band_aboveCeiling_failsClosed() public {
        ExpirySeriesAdapter a = _construct();
        pOracle.setRate(99e16); // > ceiling 0.98 at t=T0
        (uint256 p, bool ok) = a.readPrice(bytes32(0));
        assertFalse(ok, "above ceiling => fail closed (bad-debt direction)");
        assertEq(p, 0);
    }

    // (3) Implied-rate-crush direction: rate BELOW floor => (0,false).
    function test_band_belowFloor_failsClosed() public {
        ExpirySeriesAdapter a = _construct();
        pOracle.setRate(85e16); // < floor 0.90 at t=T0
        (uint256 p, bool ok) = a.readPrice(bytes32(0));
        assertFalse(ok, "below floor => fail closed (PT-reUSD crush direction)");
        assertEq(p, 0);
    }

    // (4) Band narrows toward expiry: same rate passes at large t, fails at small t.
    function test_band_narrowsTowardExpiry() public {
        ExpirySeriesAdapter a = _construct(); // t=T0, floor 0.90, rate 0.95 inside
        (, bool okFar) = a.readPrice(bytes32(0));
        assertTrue(okFar, "0.95 inside band at large t");

        skip(9_000_000); // t = 1e7 - 9e6 = 1e6 ; floor = 1 - 1e10*1e6 = 0.99e18
        // rate still 0.95, now BELOW the narrowed floor.
        (uint256 p, bool okNear) = a.readPrice(bytes32(0));
        assertFalse(okNear, "same 0.95 rate now below the narrowed floor");
        assertEq(p, 0);
    }

    // (5) Band-edge underflow is UNREACHABLE by construction: the tenor guard
    //     rejects `max·t >= ONE` at deploy, and since baseline < max that bounds
    //     BOTH edges for the adapter's whole life (t only shrinks). The old
    //     floor-underflow/ceiling-underflow behaviors are now the guard revert;
    //     the defensive `>= ONE => 0` branches in _readRawRateWad stay as dead
    //     code by design.

    // (5a) Long tenor at the deploy band => TenorExceedsBandRange, not a live
    //      adapter with a dead floor. t = 2e8s (~6.3y): max*t = 1e10*2e8 = 2e18 >= ONE.
    function test_ctor_tenorExceedsBandRange_reverts() public {
        ptMock.setUint(SEL_EXPIRY, START + 200_000_000);
        pOracle.setRate(5e17);
        vm.expectRevert(ExpirySeriesAdapter.TenorExceedsBandRange.selector);
        _construct();
    }

    // (5b) Boundary: the longest admissible tenor constructs, and its floor is
    //      tiny but STRICTLY positive on day one — the guard's whole point.
    //      max*t = 1e10*(1e8-1) = ONE-1e10 < ONE => floor = 1e10 > 0.
    function test_ctor_tenorBoundary_constructsWithPositiveFloor() public {
        ptMock.setUint(SEL_EXPIRY, START + 100_000_000 - 1);
        pOracle.setRate(5e17); // inside [1e10, ONE - 2e9*(1e8-1) = 0.8e18]
        ExpirySeriesAdapter a = _construct();

        pOracle.setRate(1e9); // below the 1e10 floor — must FAIL, floor is alive
        (uint256 p, bool ok) = a.readPrice(bytes32(0));
        assertFalse(ok, "sub-floor rate fails: floor never underflows to 0");
        assertEq(p, 0);
    }

    // ============================================================ EXPIRY (R3)

    // (6) isExpired flips => band OFF: a sub-floor rate is served, ok=true.
    function test_expiry_bandOff_servesSubFloorRate() public {
        ExpirySeriesAdapter a = _construct(); // anchor 0.95 inside band
        ptMock.setBool(SEL_ISEXPIRED, true); // now expired
        pOracle.setRate(85e16); // below the pre-expiry floor 0.90 — would fail if band on
        (uint256 p, bool ok) = a.readPrice(bytes32(0));
        assertTrue(ok, "post-expiry redemption accounting: band OFF");
        assertEq(p, 85e16, "sub-floor rate served as-is (degraded syIndex)");
    }

    // (7) adapter.isExpired() mirrors PT; PT revert => true (fail toward retired).
    function test_isExpired_mirrorsPt_andFailsTowardRetired() public {
        ExpirySeriesAdapter a = _construct();
        assertFalse(a.isExpired(), "PT not expired => false");

        ptMock.setBool(SEL_ISEXPIRED, true);
        assertTrue(a.isExpired(), "PT expired => true");

        ptMock.setRevert(SEL_ISEXPIRED, true);
        assertTrue(a.isExpired(), "PT isExpired() reverts => true (fail toward retired)");
    }

    // (8) Constructor: already-expired PT => PtAlreadyExpired.
    function test_ctor_alreadyExpired_reverts() public {
        ptMock.setUint(SEL_EXPIRY, START); // expiry == now => <= block.timestamp
        vm.expectRevert(ExpirySeriesAdapter.PtAlreadyExpired.selector);
        _construct();
    }

    // ============================================================ REALIZABILITY (R6)

    // (9) getOracleState not ready => (0,false); poke() does NOT advance the anchor.
    function test_realizability_oracleStateNotReady_failsAndPokeNoAdvance() public {
        ExpirySeriesAdapter a = _construct();
        uint256 rate0 = a.lastAcceptedRate();
        uint64 at0 = a.lastAcceptedAt();

        // increaseCardinalityRequired = true
        pOracle.setState(true, 8, true);
        (, bool ok1) = a.readPrice(bytes32(0));
        assertFalse(ok1, "cardinality-required => unrealizable");

        a.poke(); // probe fails => must not re-anchor
        assertEq(a.lastAcceptedRate(), rate0, "anchor rate unchanged after failed poke");
        assertEq(a.lastAcceptedAt(), at0, "anchor time unchanged after failed poke");

        // oldestObservationSatisfied = false
        pOracle.setState(false, 0, false);
        (, bool ok2) = a.readPrice(bytes32(0));
        assertFalse(ok2, "oldest-observation-unsatisfied => unrealizable");
    }

    // (10) readTokens changes (sy or pt mismatch) or reverts => (0,false).
    function test_realizability_readTokensMismatch_fails() public {
        ExpirySeriesAdapter a = _construct();

        market.set(OTHER_SY, address(ptMock), YT_DUMMY); // sy mismatch
        (, bool okSy) = a.readPrice(bytes32(0));
        assertFalse(okSy, "sy mismatch => unrealizable");

        market.set(SY_DUMMY, address(0xDEAD), YT_DUMMY); // pt mismatch
        (, bool okPt) = a.readPrice(bytes32(0));
        assertFalse(okPt, "pt mismatch => unrealizable");

        market.set(SY_DUMMY, address(ptMock), YT_DUMMY);
        market.setRevert(true); // readTokens reverts
        (, bool okRv) = a.readPrice(bytes32(0));
        assertFalse(okRv, "readTokens revert => unrealizable");
    }

    // (11) Underlying leg unsafe / getPrice reverting => (0,false).
    function test_underlyingLeg_unsafeOrRevert_fails() public {
        ExpirySeriesAdapter a = _construct();

        uOracle.set(ONE, false); // isPriceSafe = false
        (, bool ok1) = a.readPrice(bytes32(0));
        assertFalse(ok1, "unsafe underlying leg => unsafe wrapped price");

        uOracle.set(ONE, true);
        uOracle.setGetReverts(true); // getPrice reverts
        (, bool ok2) = a.readPrice(bytes32(0));
        assertFalse(ok2, "reverting underlying getPrice => unsafe");
    }

    // ============================================================ GROWTH CLAMP

    // (12) In-band up-jump faster than maxYieldPerSecondWad => served clamped
    //      (lower) value; after poke()+skip() the ceiling catches up.
    function test_growthClamp_inBandUpJump_clampedThenCatchesUp() public {
        ExpirySeriesAdapter a = _construct(); // anchor 0.95 @ START
        pOracle.setRate(98e16); // 0.98 == band ceiling at t=T0, inside; but 3% above anchor

        (uint256 p1, bool ok1) = a.readPrice(bytes32(0));
        assertTrue(ok1);
        assertEq(p1, ANCHOR, "elapsed 0 => clamped up to anchor 0.95, not raw 0.98");

        a.poke(); // re-anchors to the clamped 0.95
        skip(4_000_000); // clamp ceiling: 0.95 + 0.95*1e10/1e18 * 4e6 = 0.988e18

        (uint256 p2, bool ok2) = a.readPrice(bytes32(0));
        assertTrue(ok2);
        assertEq(p2, 98e16, "after poke+skip the growth ceiling admits 0.98 unclamped");
    }

    // ============================================================ isMember (R5)

    function _member(ExpirySeriesAdapter a, address token, address boundSy) internal view returns (bool) {
        return a.isMember(_denom(token), boundSy);
    }

    // (13) Genuine member: SY==boundSy, factory allowlisted, isPT=true => true.
    function test_isMember_genuine_true() public {
        ExpirySeriesAdapter a = _construct();
        MockFactory fac = _etchFactory(FACTORY_V6);
        SelectorMock pt = new SelectorMock();
        pt.setAddr(SEL_SY, SY_DUMMY);
        pt.setAddr(SEL_FACTORY, FACTORY_V6);
        fac.setPT(address(pt), true);
        assertTrue(_member(a, address(pt), SY_DUMMY), "genuine PT is a member");
    }

    // (14) Wrong SY / non-allowlisted factory / isPT=false => false.
    function test_isMember_negatives_false() public {
        ExpirySeriesAdapter a = _construct();
        MockFactory fac = _etchFactory(FACTORY_V6);

        // wrong SY
        SelectorMock pt1 = new SelectorMock();
        pt1.setAddr(SEL_SY, OTHER_SY);
        pt1.setAddr(SEL_FACTORY, FACTORY_V6);
        fac.setPT(address(pt1), true);
        assertFalse(_member(a, address(pt1), SY_DUMMY), "wrong SY => not a member");

        // non-allowlisted factory (short-circuits before isPT)
        SelectorMock pt2 = new SelectorMock();
        pt2.setAddr(SEL_SY, SY_DUMMY);
        pt2.setAddr(SEL_FACTORY, BAD_FACTORY);
        assertFalse(_member(a, address(pt2), SY_DUMMY), "non-allowlisted factory => not a member");

        // isPT = false
        SelectorMock pt3 = new SelectorMock();
        pt3.setAddr(SEL_SY, SY_DUMMY);
        pt3.setAddr(SEL_FACTORY, FACTORY_V6);
        fac.setPT(address(pt3), false);
        assertFalse(_member(a, address(pt3), SY_DUMMY), "factory !isPT => not a member");
    }

    // (15) Returndata-length attacks on SY()/factory()/isPT() => false (not revert).
    function test_isMember_returndataLengthAttacks_false() public {
        ExpirySeriesAdapter a = _construct();

        // ---- SY() malformed lengths / revert ----
        SelectorMock p31 = new SelectorMock();
        p31.setReturn(SEL_SY, _bytesOfLen(31));
        assertFalse(_member(a, address(p31), SY_DUMMY), "SY() 31 bytes => false");

        SelectorMock p64 = new SelectorMock();
        p64.setReturn(SEL_SY, _bytesOfLen(64));
        assertFalse(_member(a, address(p64), SY_DUMMY), "SY() 64 bytes => false");

        SelectorMock p0 = new SelectorMock();
        p0.setReturn(SEL_SY, _bytesOfLen(0));
        assertFalse(_member(a, address(p0), SY_DUMMY), "SY() 0 bytes (success) => false");

        SelectorMock pRev = new SelectorMock();
        pRev.setAddr(SEL_SY, SY_DUMMY);
        pRev.setRevert(SEL_SY, true);
        assertFalse(_member(a, address(pRev), SY_DUMMY), "SY() reverts => false");

        // ---- factory() malformed (SY() must be valid to reach it) ----
        SelectorMock pf = new SelectorMock();
        pf.setAddr(SEL_SY, SY_DUMMY);
        pf.setReturn(SEL_FACTORY, _bytesOfLen(31));
        assertFalse(_member(a, address(pf), SY_DUMMY), "factory() 31 bytes => false");

        SelectorMock pfr = new SelectorMock();
        pfr.setAddr(SEL_SY, SY_DUMMY);
        pfr.setRevert(SEL_FACTORY, true);
        assertFalse(_member(a, address(pfr), SY_DUMMY), "factory() reverts => false");

        // ---- isPT malformed: factory MUST be an allowlisted address, so plant a
        //      malicious SelectorMock AT the allowlist address FACTORY_V6. ----
        SelectorMock evilFac = new SelectorMock();
        vm.etch(FACTORY_V6, address(evilFac).code);
        SelectorMock ptOk = new SelectorMock();
        ptOk.setAddr(SEL_SY, SY_DUMMY);
        ptOk.setAddr(SEL_FACTORY, FACTORY_V6);

        SelectorMock(FACTORY_V6).setReturn(SEL_ISPT, _bytesOfLen(31));
        assertFalse(_member(a, address(ptOk), SY_DUMMY), "isPT() 31 bytes => false");

        SelectorMock(FACTORY_V6).setReturn(SEL_ISPT, _bytesOfLen(64));
        assertFalse(_member(a, address(ptOk), SY_DUMMY), "isPT() 64 bytes => false");

        SelectorMock(FACTORY_V6).setReturn(SEL_ISPT, _bytesOfLen(0));
        assertFalse(_member(a, address(ptOk), SY_DUMMY), "isPT() 0 bytes => false");

        SelectorMock(FACTORY_V6).setRevert(SEL_ISPT, true);
        assertFalse(_member(a, address(ptOk), SY_DUMMY), "isPT() reverts => false");
    }

    // (16) zero denom / zero boundSy => false.
    function test_isMember_zeroArgs_false() public {
        ExpirySeriesAdapter a = _construct();
        assertFalse(a.isMember(bytes32(0), SY_DUMMY), "zero denom => false");
        assertFalse(a.isMember(_denom(address(ptMock)), address(0)), "zero boundSy => false");
    }

    // ============================================================ FACTORY

    function _factory() internal returns (OracleTemplateFactory) {
        return new OracleTemplateFactory(address(uOracle), address(this));
    }

    // (17) deployExpirySeries before registerTemplate => TemplateNotEnabled.
    function test_factory_deployBeforeRegister_reverts() public {
        OracleTemplateFactory f = _factory();
        vm.expectRevert(
            abi.encodeWithSelector(
                OracleTemplateFactory.TemplateNotEnabled.selector,
                OracleTemplateFactory.TemplateKind.ExpirySeries
            )
        );
        f.deployExpirySeries(address(market));
    }

    // (18) No band config for the SY => NoBandConfig.
    function test_factory_noBandConfig_reverts() public {
        OracleTemplateFactory f = _factory();
        f.registerTemplate(OracleTemplateFactory.TemplateKind.ExpirySeries);
        vm.expectRevert(abi.encodeWithSelector(OracleTemplateFactory.NoBandConfig.selector, SY_DUMMY));
        f.deployExpirySeries(address(market));
    }

    // (19) setSeriesBandConfig validation + freeze + owner gate.
    function test_factory_setSeriesBandConfig_validation() public {
        OracleTemplateFactory f = _factory();

        // zero underlyingDenom
        OracleTemplateFactory.SeriesBandConfig memory c = _cfg();
        c.underlyingDenom = bytes32(0);
        vm.expectRevert(OracleTemplateFactory.BandConfigInvalid.selector);
        f.setSeriesBandConfig(SY_DUMMY, c);

        // twapDuration < MIN_TWAP_SECS
        c = _cfg();
        c.twapDuration = 3599;
        vm.expectRevert(OracleTemplateFactory.BandConfigInvalid.selector);
        f.setSeriesBandConfig(SY_DUMMY, c);

        // baseline >= max
        c = _cfg();
        c.baselineRatePerSecWad = MAXR;
        vm.expectRevert(OracleTemplateFactory.BandConfigInvalid.selector);
        f.setSeriesBandConfig(SY_DUMMY, c);

        // max == 0
        c = _cfg();
        c.baselineRatePerSecWad = 0;
        c.maxImpliedRatePerSecWad = 0;
        vm.expectRevert(OracleTemplateFactory.BandConfigInvalid.selector);
        f.setSeriesBandConfig(SY_DUMMY, c);

        // max > cap
        c = _cfg();
        c.maxImpliedRatePerSecWad = f.MAX_IMPLIED_RATE_PER_SEC_WAD_CAP() + 1;
        vm.expectRevert(OracleTemplateFactory.BandConfigInvalid.selector);
        f.setSeriesBandConfig(SY_DUMMY, c);

        // zero SY key
        vm.expectRevert(OracleTemplateFactory.BandConfigInvalid.selector);
        f.setSeriesBandConfig(address(0), _cfg());

        // non-owner
        vm.prank(address(0xBEEF));
        vm.expectRevert(OracleTemplateFactory.NotOwner.selector);
        f.setSeriesBandConfig(SY_DUMMY, _cfg());

        // after freeze => RegistrationFrozenError
        f.freezeRegistration();
        vm.expectRevert(OracleTemplateFactory.RegistrationFrozenError.selector);
        f.setSeriesBandConfig(SY_DUMMY, _cfg());
    }

    // (20) Happy path: config + deploy => isAdapter, immutables, AdapterDeployed.
    function test_factory_happyPath_deployAndImmutables() public {
        _etchPendleOracle(); // constant address the factory injects
        MockFactory fac = _etchFactory(FACTORY_V6);
        fac.setPT(address(ptMock), true);

        OracleTemplateFactory f = _factory();
        f.registerTemplate(OracleTemplateFactory.TemplateKind.ExpirySeries);
        f.setSeriesBandConfig(SY_DUMMY, _cfg());

        vm.expectEmit(true, false, true, false, address(f));
        emit OracleTemplateFactory.AdapterDeployed(
            OracleTemplateFactory.TemplateKind.ExpirySeries, address(0), address(market)
        );
        address adapter = f.deployExpirySeries(address(market));

        assertTrue(f.isAdapter(adapter), "minted adapter registered in the gate map");
        ExpirySeriesAdapter a = ExpirySeriesAdapter(adapter);
        assertEq(a.market(), address(market), "market immutable");
        assertEq(a.pt(), address(ptMock), "pt resolved from market");
        assertEq(a.sy(), SY_DUMMY, "sy resolved from market");
        assertEq(a.pendleOracle(), PENDLE_PY_LP_ORACLE, "pendleOracle == template-fixed constant");
        assertEq(address(a.oracle()), address(uOracle), "canonical oracle injected by factory");
        assertEq(a.underlyingDenom(), U_DENOM, "band-config underlyingDenom");
        assertEq(uint256(a.twapDuration()), uint256(TWAP), "band-config twap");
        assertEq(a.ptExpiry(), START + T0, "cached PT expiry");
        assertEq(a.baselineRatePerSecWad(), BASELINE, "band-config baseline");
        assertEq(a.maxImpliedRatePerSecWad(), MAXR, "band-config max");
        assertEq(a.maxYieldPerSecondWad(), MAXR, "growth clamp identified with deep edge");
        assertEq(a.redeemDivergenceToleranceWad(), 0, "redeem tolerance unused (0)");
        assertEq(uint256(a.sourceKind()), 4, "sourceKind == 4 (expiry-series)");
        assertTrue(a.canBePrimary());
    }

    // (21) MachineryCheckFailed: resolved PT's factory() not allowlisted.
    function test_factory_machineryCheckFailed_reverts() public {
        _etchPendleOracle();
        ptMock.setAddr(SEL_FACTORY, BAD_FACTORY); // non-allowlisted => isMember false

        OracleTemplateFactory f = _factory();
        f.registerTemplate(OracleTemplateFactory.TemplateKind.ExpirySeries);
        f.setSeriesBandConfig(SY_DUMMY, _cfg());

        vm.expectRevert(
            abi.encodeWithSelector(OracleTemplateFactory.MachineryCheckFailed.selector, address(ptMock))
        );
        f.deployExpirySeries(address(market));
    }

    // (22) Anchor init: mock rate outside band => constructor InitRateUnavailable.
    function test_ctor_initRateOutOfBand_reverts() public {
        pOracle.setRate(99e16); // above ceiling 0.98 at t=T0
        vm.expectRevert(Adapter4626Base.InitRateUnavailable.selector);
        _construct();
    }

    // ================================================ N1: BASELINE FLOOR (ESA-A1)
    //
    // DEFECT (fixed): `setSeriesBandConfig` validated `baseline < max` but had NO
    // lower bound on `baselineRatePerSecWad`. Since the adapter's ceiling is
    // `ONE − baseline·t`, a curated `baseline == 0` parks the ceiling at exactly
    // ONE (par) — so a PT manipulated all the way UP to par still passes the
    // band, leaving the TWAP-inflation / overvalued-PT (bad-debt) direction
    // entirely undefended. Fix: `MIN_BASELINE_RATE_PER_SEC_WAD` (~0.5%/yr).

    // (23) INSTANCE REGRESSION — the floor is enforced, and it is enforced with
    //      the boundary INCLUSIVE (`<`, not `<=`: exactly MIN must be accepted).
    function test_factory_setSeriesBandConfig_baselineFloor_rejectsDegenerate() public {
        OracleTemplateFactory f = _factory();
        uint256 minBaseline = f.MIN_BASELINE_RATE_PER_SEC_WAD();
        assertGt(minBaseline, 0, "floor constant must itself be nonzero");

        // baseline == 0 — the degenerate no-op that puts the ceiling AT par.
        OracleTemplateFactory.SeriesBandConfig memory c = _cfg();
        c.baselineRatePerSecWad = 0;
        vm.expectRevert(OracleTemplateFactory.BandConfigInvalid.selector);
        f.setSeriesBandConfig(SY_DUMMY, c);

        // baseline == MIN - 1 — one wei under the floor.
        c = _cfg();
        c.baselineRatePerSecWad = minBaseline - 1;
        vm.expectRevert(OracleTemplateFactory.BandConfigInvalid.selector);
        f.setSeriesBandConfig(SY_DUMMY, c);

        // baseline == MIN exactly — ACCEPTED (guard must not be off by one).
        c = _cfg();
        c.baselineRatePerSecWad = minBaseline;
        f.setSeriesBandConfig(SY_DUMMY, c);
        (,, uint256 storedBaseline,) = f.seriesBandConfig(SY_DUMMY);
        assertEq(storedBaseline, minBaseline, "baseline == MIN is accepted and stored");

        // Sanity: this suite's own happy-path fixture sits at/above the floor, so
        // the shipped `_cfg()` still deploys.
        assertGe(BASELINE, minBaseline, "suite fixture BASELINE must clear the floor");
    }

    /// @dev Discovers the SMALLEST `baselineRatePerSecWad` the factory will
    ///      actually accept, by binary search over `try/catch` — deliberately NOT
    ///      by reading `MIN_BASELINE_RATE_PER_SEC_WAD`. This is what makes (24) a
    ///      CLASS detector: it re-derives the real curated edge from behaviour, so
    ///      it holds for any floor constant (including a future one) and fails for
    ///      ANY band edge that can be curated to a degenerate no-op.
    ///      `accepted(baseline)` is monotone on `[0, max_-1]`, and `max_-1` is
    ///      known-accepted, so lower-bound bisection is well defined.
    function _minAcceptedBaseline(OracleTemplateFactory f, uint256 max_) internal returns (uint256) {
        uint256 lo = 0;
        uint256 hi = max_ - 1;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            OracleTemplateFactory.SeriesBandConfig memory c = _cfg();
            c.baselineRatePerSecWad = mid;
            c.maxImpliedRatePerSecWad = max_;
            try f.setSeriesBandConfig(SY_DUMMY, c) {
                hi = mid;
            } catch {
                lo = mid + 1;
            }
        }
        return lo;
    }

    // (24) CLASS DETECTOR — "a band/clamp edge that can be curated to a
    //      degenerate no-op value". SEMANTIC property, no constant asserted:
    //      under the MOST PERMISSIVE ceiling the factory will accept, the
    //      pre-expiry ceiling must still be STRICTLY BELOW par, i.e. a PT
    //      manipulated to ONE must fail closed. Pre-fix, `_minAcceptedBaseline`
    //      resolves to 0, the ceiling lands exactly at ONE, `r == ONE` passes the
    //      band and is served (growth-clamped to the anchor) — this asserts false.
    function test_band_tightestAcceptedConfig_ceilingStrictlyBelowPar() public {
        MockPendleOracle po = _etchPendleOracle(); // rate = ANCHOR, buffer ready
        MockFactory fac = _etchFactory(FACTORY_V6);
        fac.setPT(address(ptMock), true);

        OracleTemplateFactory f = _factory();
        f.registerTemplate(OracleTemplateFactory.TemplateKind.ExpirySeries);

        // Widest legal deep edge => widest legal band => the WORST case for the
        // shallow edge, since it lets `baseline` sit as close to par as allowed.
        uint256 maxR = f.MAX_IMPLIED_RATE_PER_SEC_WAD_CAP();
        uint256 minBaseline = _minAcceptedBaseline(f, maxR);

        OracleTemplateFactory.SeriesBandConfig memory c = _cfg();
        c.baselineRatePerSecWad = minBaseline;
        c.maxImpliedRatePerSecWad = maxR;
        f.setSeriesBandConfig(SY_DUMMY, c);

        ExpirySeriesAdapter a = ExpirySeriesAdapter(f.deployExpirySeries(address(market)));

        // (a) The observable consequence: a PT manipulated up to par fails closed.
        po.setRate(ONE);
        (uint256 pPar, bool okPar) = a.readPrice(bytes32(0));
        assertFalse(okPar, "rate at par must breach the ceiling => fail closed");
        assertEq(pPar, 0, "fail-closed returns 0");

        // (b) ...and one wei under par too — the ceiling is not merely `< ONE` by
        //     an unusable margin.
        po.setRate(ONE - 1);
        (, bool okNearPar) = a.readPrice(bytes32(0));
        assertFalse(okNearPar, "rate one wei under par must still breach the ceiling");

        // (c) The same property stated on the ceiling arithmetic itself.
        uint256 t = a.ptExpiry() - block.timestamp;
        assertGt(t, 0, "must be pre-expiry for the band to apply");
        uint256 ceilDrop = a.baselineRatePerSecWad() * t;
        assertGt(ceilDrop, 0, "shallow edge must actually drop the ceiling off par");
        assertLt(ONE - ceilDrop, ONE, "ceiling must be STRICTLY below par");

        // (d) Control: the band is not vacuous — the anchor rate still prices.
        po.setRate(ANCHOR);
        (uint256 pIn, bool okIn) = a.readPrice(bytes32(0));
        assertTrue(okIn, "in-band rate still served under the tightest config");
        assertEq(pIn, ANCHOR, "in-band rate x $1 underlying");
    }
}
