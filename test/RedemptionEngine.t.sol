// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";

contract TU is ERC20 {
    error BlockedRecipient(address recipient);

    mapping(address => bool) public blockedRecipient;

    constructor(string memory n) ERC20(n, n) {}

    function mint(address to, uint256 v) external {
        _mint(to, v);
    }

    function setBlockedRecipient(address recipient, bool blocked) external {
        blockedRecipient[recipient] = blocked;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && blockedRecipient[to]) revert BlockedRecipient(to);
        super._update(from, to, value);
    }
}

contract TUD is TU {
    uint8 private immutable _decimals;

    constructor(string memory n, uint8 decimals_) TU(n) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }
}

contract MockPhiRecipient {
    IERC20 public immutable cdt;

    constructor(IERC20 cdt_) {
        cdt = cdt_;
    }

    function route(RedemptionEngine engine, address lender, uint256 amount, uint256 minOut, uint256 maxVaults)
        external
        returns (uint256 served, uint256 claimId)
    {
        cdt.transferFrom(lender, address(this), amount);
        cdt.approve(address(engine), amount);
        uint256 unused;
        (served,, unused) = engine.routeRedemption(lender, amount, minOut, maxVaults);
        if (unused != 0) cdt.transfer(lender, unused);
        claimId = engine.noClaimSentinel();
    }

    function recordVaultRedemption(address, uint256) external {}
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
    uint256 public owedProtocol;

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

    function setOwedProtocol(uint256 owed) external {
        owedProtocol = owed;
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

contract MockMalformedOwedVault {
    IERC20 public immutable cdt;
    IERC20 public immutable usdc;
    uint256 public liquidity;

    constructor(address cdt_, address usdc_, uint256 liquidity_) {
        cdt = IERC20(cdt_);
        usdc = IERC20(usdc_);
        liquidity = liquidity_;
    }

    function serveRedemption(uint256 requested, uint256 cdtIn, address lender) external returns (uint256 served) {
        served = requested < liquidity ? requested : liquidity;
        if (cdtIn > 0) cdt.transferFrom(msg.sender, address(this), cdtIn);
        usdc.transfer(lender, served);
        liquidity -= served;
    }

    fallback() external {
        assembly ("memory-safe") {
            mstore(0, 0)
            return(0, 1)
        }
    }
}

contract MockMalformedServeVault {
    IERC20 public immutable paired;
    bool public immutable movePaired;

    constructor(IERC20 paired_, bool movePaired_) {
        paired = paired_;
        movePaired = movePaired_;
    }

    // Deliberately shares the production selector but returns zero bytes.
    function serveRedemption(uint256, uint256, address settlementReceiver) external {
        if (movePaired) paired.transfer(settlementReceiver, 1);
    }
}

contract MockScaledRedemptionVault {
    IERC20 public immutable cdt;
    IERC20 public immutable paired;
    uint256 public immutable scale;
    uint256 public nativeCap;

    constructor(IERC20 cdt_, IERC20 paired_, uint256 scale_, uint256 nativeCap_) {
        cdt = cdt_;
        paired = paired_;
        scale = scale_;
        nativeCap = nativeCap_;
    }

    function serveRedemption(uint256 nativeRequested, uint256, address settlementReceiver)
        external
        returns (uint256 served)
    {
        served = nativeRequested < nativeCap ? nativeRequested : nativeCap;
        if (served != 0) {
            cdt.transferFrom(msg.sender, address(this), served * scale);
            paired.transfer(settlementReceiver, served);
        }
    }
}

contract MockRateIndexBindingRegistry {
    address public immutable rateIndex;

    constructor(address index_) {
        rateIndex = index_;
    }
}

contract MockLegacyBoundRateIndex {
    address public registry;

    function setRegistry(address registry_) external {
        registry = registry_;
    }
}

contract MockInvalidProbeRateIndex is MockLegacyBoundRateIndex {
    function bandMemberAtOrNone(uint256, uint256) external pure returns (bool, address, uint256) {
        return (true, address(1), 1);
    }
}

contract MockRedRegistry {
    uint256 internal constant NO = type(uint256).max;
    mapping(uint256 => address[]) internal _members;
    mapping(uint256 => uint256[]) internal _aums;
    uint256 internal _min = NO;
    uint256 internal _max;

    mapping(address => bool) internal _notExposed; // default: exposed
    mapping(address => uint256) public realizedRate;
    mapping(address => uint256) public phiBreachCalls;
    mapping(address => uint256) public phiTrips;
    mapping(address => uint256) public phiReindexTarget;
    mapping(address => uint256) public checkpointReindexTarget;
    mapping(address => bool) public checkpointReverts;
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

    function setPhiReindexTarget(address vault, uint256 bucket) external {
        phiReindexTarget[vault] = bucket;
    }

    function setCheckpointReindexTarget(address vault, uint256 bucket) external {
        checkpointReindexTarget[vault] = bucket;
    }

    function setCheckpointReverts(address vault, bool enabled) external {
        checkpointReverts[vault] = enabled;
    }

    function checkpointVaultRate(address vault, uint256) external returns (bool finalized, uint256 nextCursor) {
        if (checkpointReverts[vault]) revert("checkpoint failed");
        uint256 target = checkpointReindexTarget[vault];
        if (target != 0) {
            checkpointReindexTarget[vault] = 0;
            _moveVault(vault, target);
        }
        return (true, 0);
    }

    function bucketMembers(uint256 i) external view returns (address[] memory, uint256[] memory) {
        return (_members[i], _aums[i]);
    }

    function rateIndex() external view returns (address) {
        return address(this);
    }

    function registry() external view returns (address) {
        return address(this);
    }

    function bandMemberAtOrNone(uint256 i, uint256 cursor) external view returns (bool, address, uint256) {
        if (cursor >= _members[i].length) return (false, address(0), 0);
        return (true, _members[i][cursor], _aums[i][cursor]);
    }

    function redemptionBucketSlice(uint256 i, uint256 start, uint256 limit)
        external
        view
        returns (address[] memory vaults, uint256[] memory aums, uint256 nextIndex)
    {
        uint256 n = _members[i].length;
        if (start >= n || limit == 0) return (new address[](0), new uint256[](0), start);
        uint256 count = n - start;
        if (count > limit) count = limit;
        vaults = new address[](count);
        aums = new uint256[](count);
        for (uint256 j; j < count; j++) {
            vaults[j] = _members[i][start + j];
            aums[j] = _aums[i][start + j];
        }
        nextIndex = start + count;
    }

    function redemptionBucketAum(uint256 i) external view returns (uint256 total) {
        uint256 n = _members[i].length;
        for (uint256 j; j < n; j++) {
            if (!_notExposed[_members[i][j]]) total += _aums[i][j];
        }
    }

    function nextRedemptionBucket(uint256 from) external view returns (uint256) {
        for (uint256 i = from; i <= _max; i++) {
            if (_members[i].length != 0) return i;
        }
        return NO;
    }

    function inRedemptionSet(address v) external view returns (bool) {
        if (_notExposed[v]) return false;
        for (uint256 b; b <= _max; b++) {
            uint256 n = _members[b].length;
            for (uint256 i; i < n; i++) {
                if (_members[b][i] == v) return true;
            }
        }
        return false;
    }

    function bucketIndexOf(address v) external view returns (uint256) {
        for (uint256 b; b <= _max; b++) {
            uint256 n = _members[b].length;
            for (uint256 i; i < n; i++) {
                if (_members[b][i] == v) return b;
            }
        }
        return NO;
    }

    function redemptionBucketIndexOf(address v) external view returns (uint256) {
        for (uint256 b; b <= _max; b++) {
            uint256 n = _members[b].length;
            for (uint256 i; i < n; i++) {
                if (_members[b][i] == v) return b;
            }
        }
        return NO;
    }

    function recordPhiBreach(address vault) external returns (bool, uint256, uint256) {
        ++phiBreachCalls[vault];
        uint256 target = phiReindexTarget[vault];
        if (target == 0) return (false, 0, 0);

        if (_moveVault(vault, target)) {
            ++phiTrips[vault];
            return (true, 0, 0);
        }
        return (false, 0, 0);
    }

    function _moveVault(address vault, uint256 target) private returns (bool moved) {
        uint256 source = this.redemptionBucketIndexOf(vault);
        if (source == NO || source == target) return false;
        uint256 n = _members[source].length;
        for (uint256 i; i < n; ++i) {
            if (_members[source][i] != vault) continue;
            uint256 aum = _aums[source][i];
            uint256 last = n - 1;
            if (i != last) {
                _members[source][i] = _members[source][last];
                _aums[source][i] = _aums[source][last];
            }
            _members[source].pop();
            _aums[source].pop();
            _members[target].push(vault);
            _aums[target].push(aum);
            if (target < _min) _min = target;
            if (target > _max) _max = target;
            return true;
        }
        return false;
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
        phiRecipient = new MockPhiRecipient(IERC20(address(cdt)));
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
        cdt.approve(address(phiRecipient), amount);
        (served, claimId) = phiRecipient.route(engine, LENDER, amount, minOut, maxV);
        vm.stopPrank();
    }

    function _scaledRedeem(uint256 canonicalAmount, uint256 nativeCap)
        internal
        returns (uint256 served, uint256 incidents, uint256 vaultCdt)
    {
        TU localCdt = new TU("scaled CDT");
        TUD localPaired = new TUD("scaled paired", 6);
        MockRedRegistry localRegistry = new MockRedRegistry();
        MockPhiRecipient localRecipient = new MockPhiRecipient(IERC20(address(localCdt)));
        RedemptionEngine localEngine = new RedemptionEngine(
            address(localRegistry), address(localCdt), address(localPaired), address(localRecipient)
        );
        MockScaledRedemptionVault vault =
            new MockScaledRedemptionVault(IERC20(address(localCdt)), IERC20(address(localPaired)), 1e12, nativeCap);
        if (nativeCap != 0) localPaired.mint(address(vault), nativeCap);
        address[] memory vaults = new address[](1);
        uint256[] memory aums = new uint256[](1);
        vaults[0] = address(vault);
        aums[0] = canonicalAmount;
        localRegistry.setBucket(1, vaults, aums);

        localCdt.mint(LENDER, canonicalAmount);
        vm.startPrank(LENDER);
        localCdt.approve(address(localRecipient), canonicalAmount);
        (served,) = localRecipient.route(localEngine, LENDER, canonicalAmount, 0, 1);
        vm.stopPrank();
        incidents = localRegistry.phiBreachCalls(address(vault));
        vaultCdt = localCdt.balanceOf(address(vault));
    }

    function test_Redeem_FullFromOneVault() public {
        MockRedemptionVault v = _mkVault(1000e18);
        _bucket(3, address(v), 1000e18);

        (uint256 served, uint256 claimId) = _redeem(500e18, 500e18, 8);
        assertEq(served, 500e18);
        assertEq(claimId, engine.noClaimSentinel()); // fully served
        assertEq(usdc.balanceOf(LENDER), 500e18);
        assertEq(registry.phiBreachCalls(address(v)), 0, "full service is not a phi incident");
    }

    function test_Phi_OnlyUnderServiceTriggers_FullPartialAndZero() public {
        MockRedemptionVault full = _mkVault(100e18);
        _bucket(1, address(full), 100e18);
        _redeem(100e18, 0, 1);
        assertEq(registry.phiBreachCalls(address(full)), 0, "full service cannot trip phi");

        MockRedemptionVault partialVault = _mkVault(100e18);
        partialVault.setServeCap(40e18);
        _bucket(2, address(partialVault), 100e18);
        _redeem(100e18, 0, 1);
        assertEq(registry.phiBreachCalls(address(partialVault)), 1, "partial service trips exactly once");

        MockRedemptionVault zero = _mkVault(100e18);
        zero.setServeCap(0);
        _bucket(3, address(zero), 100e18);
        _redeem(100e18, 0, 1);
        assertEq(registry.phiBreachCalls(address(zero)), 1, "zero service trips exactly once");
    }

    function testFuzz_PhiTriggerIffPositiveAssignmentIsUnderServed(uint96 requestedSeed, uint96 servedSeed) public {
        uint256 requested = bound(uint256(requestedSeed), 1, 1_000_000e18);
        uint256 actual = bound(uint256(servedSeed), 0, requested);
        MockRedemptionVault vault = _mkVault(requested);
        vault.setServeCap(actual);
        _bucket(1, address(vault), requested);

        (uint256 served,) = _redeem(requested, 0, 1);

        assertEq(served, actual);
        assertEq(registry.phiBreachCalls(address(vault)), actual < requested ? 1 : 0);
    }

    function test_PhiReindexPreservesSwapPopCursorReplacement() public {
        MockRedemptionVault failing = _mkVault(100e18);
        failing.setServeCap(0);
        MockRedemptionVault replacement = _mkVault(100e18);
        address[] memory vaults = new address[](2);
        uint256[] memory aums = new uint256[](2);
        vaults[0] = address(failing);
        vaults[1] = address(replacement);
        aums[0] = 100e18;
        aums[1] = 100e18;
        registry.setBucket(1, vaults, aums);
        registry.setPhiReindexTarget(address(failing), 5);

        (uint256 served,) = _redeem(100e18, 0, 2);

        assertEq(registry.phiBreachCalls(address(failing)), 1, "one incident for the failed assignment");
        assertEq(served, 50e18, "swap-pop replacement is not skipped");
        assertEq(replacement.liquidity(), 50e18, "replacement at current index is visited");
        assertEq(registry.redemptionBucketIndexOf(address(failing)), 5, "phi target moves to its new bucket");
        assertEq(engine.cursorBucket(), 1, "cursor remains on the source bucket");
        assertEq(engine.cursorIndex(), 1, "cursor advances only after the replacement");
    }

    function test_RateCheckpointReindexPreservesSwapPopCursorReplacement() public {
        MockRedemptionVault moved = _mkVault(100e18);
        MockRedemptionVault replacement = _mkVault(100e18);
        address[] memory vaults = new address[](2);
        uint256[] memory aums = new uint256[](2);
        vaults[0] = address(moved);
        vaults[1] = address(replacement);
        aums[0] = 100e18;
        aums[1] = 100e18;
        registry.setBucket(1, vaults, aums);
        registry.setCheckpointReindexTarget(address(moved), 5);

        (uint256 first,) = _redeem(100e18, 0, 1);
        assertEq(first, 100e18, "replacement member is retried without being skipped");
        assertEq(engine.cursorBucket(), 1);
        assertEq(engine.cursorIndex(), 1, "swap-pop replacement is consumed in the same bounded walk");
        assertEq(replacement.liquidity(), 0);
        assertEq(registry.redemptionBucketIndexOf(address(moved)), 5);
    }

    function test_RateCheckpointFailureRevertsInsteadOfCreatingRedemptionEscape() public {
        MockRedemptionVault vault = _mkVault(100e18);
        _bucket(1, address(vault), 100e18);
        registry.setCheckpointReverts(address(vault), true);

        cdt.mint(LENDER, 100e18);
        vm.startPrank(LENDER);
        cdt.approve(address(phiRecipient), 100e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                RedemptionEngine.RateCheckpointFailed.selector, address(vault), uint256(1), uint256(0)
            )
        );
        phiRecipient.route(engine, LENDER, 100e18, 0, 1);
        vm.stopPrank();

        assertEq(engine.cursorBucket(), 0, "failed checkpoint rolls cursor back atomically");
        assertEq(engine.cursorIndex(), 0);
        assertEq(vault.liquidity(), 100e18, "vault was never served on stale membership");
        assertEq(cdt.balanceOf(LENDER), 100e18, "lender claim remains intact");
    }

    function test_PhiReindexThreeMemberCursorContinuesThenRevisitsHigherBucket() public {
        MockRedemptionVault failing = _mkVault(100e18);
        failing.setServeCap(0);
        MockRedemptionVault middle = _mkVault(100e18);
        MockRedemptionVault tail = _mkVault(100e18);
        address[] memory vaults = new address[](3);
        uint256[] memory aums = new uint256[](3);
        vaults[0] = address(failing);
        vaults[1] = address(middle);
        vaults[2] = address(tail);
        aums[0] = 100e18;
        aums[1] = 100e18;
        aums[2] = 100e18;
        registry.setBucket(1, vaults, aums);
        registry.setPhiReindexTarget(address(failing), 5);

        (uint256 first,) = _redeem(100e18, 0, 1);
        assertEq(first, 0);
        assertEq(engine.cursorBucket(), 1);
        assertEq(engine.cursorIndex(), 0, "swap-pop replacement remains at the current index");

        (uint256 second,) = _redeem(100e18, 0, 1);
        assertEq(second, 50e18, "swapped tail is visited next");
        assertEq(tail.liquidity(), 50e18);
        assertEq(engine.cursorIndex(), 1);

        (uint256 third,) = _redeem(100e18, 0, 1);
        assertEq(third, 50e18, "remaining source member is visited once");
        assertEq(middle.liquidity(), 50e18);
        assertEq(engine.cursorIndex(), 2);

        failing.setServeCap(0);
        (uint256 fourth,) = _redeem(100e18, 0, 1);
        assertEq(fourth, 0, "failed vault is eventually revisited at its higher rank");
        assertEq(registry.phiBreachCalls(address(failing)), 2, "each under-served assignment invokes the hook once");
        assertEq(registry.phiTrips(address(failing)), 1, "the incident state itself trips exactly once");
        assertEq(engine.cursorBucket(), 5);
    }

    function test_PhiDecimalDustBoundaries() public {
        (uint256 served, uint256 incidents, uint256 vaultCdt) = _scaledRedeem(1e12 - 1, 0);
        assertEq(served, 0, "sub-native canonical dust cannot be assigned");
        assertEq(incidents, 0, "no assignment means no phi");
        assertEq(vaultCdt, 0);

        (served, incidents, vaultCdt) = _scaledRedeem(1e12, 1);
        assertEq(served, 1, "one native atom is serviceable");
        assertEq(incidents, 0, "full one-atom service has no phi");
        assertEq(vaultCdt, 1e12);

        (served, incidents, vaultCdt) = _scaledRedeem(1e12, 0);
        assertEq(served, 0, "one native atom may be fully short");
        assertEq(incidents, 1, "one-atom under-service trips once");
        assertEq(vaultCdt, 0);
    }

    function test_Phi_RevertingAndMalformedNoValueResponsesTripOnce() public {
        MockOtherAssetVault revertingVault = new MockOtherAssetVault(address(0xDEAD));
        _bucket(1, address(revertingVault), 100e18);
        _redeem(100e18, 0, 1);
        assertEq(registry.phiBreachCalls(address(revertingVault)), 1, "reverting positive assignment trips once");

        MockMalformedServeVault malformed = new MockMalformedServeVault(IERC20(address(usdc)), false);
        _bucket(2, address(malformed), 100e18);
        _redeem(100e18, 0, 1);
        assertEq(registry.phiBreachCalls(address(malformed)), 1, "malformed no-value response trips once");
    }

    function test_NoPhi_LenderReceivesParAtAnyRate() public {
        MockRedemptionVault v = _mkVault(1000e18);
        _bucket(0, address(v), 1000e18);
        registry.setRates(address(v), 1e16, 2e16); // halfway to avoidance

        (uint256 served,) = _redeem(100e18, 100e18, 8);
        assertEq(served, 100e18);
        assertEq(usdc.balanceOf(LENDER), 100e18);
        assertEq(cdt.balanceOf(address(v)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_NoPhi_ZeroPayingVaultStillReceivesAllCdt() public {
        MockRedemptionVault v = _mkVault(1000e18);
        _bucket(0, address(v), 1000e18);
        registry.setRates(address(v), 0, 1e18);

        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(v)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function test_NoPhi_AtOrAboveAvoidanceStillReceivesAllCdt() public {
        MockRedemptionVault v = _mkVault(1000e18);
        _bucket(0, address(v), 1000e18);
        registry.setRates(address(v), 2e16, 2e16);
        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(v)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function test_NoPhi_ZeroAvoidanceStillReceivesAllCdt() public {
        MockRedemptionVault v = _mkVault(100e18);
        _bucket(0, address(v), 100e18);
        registry.setRates(address(v), 0, 0);
        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(v)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function test_NoPhi_MultipleRatesConserveFullSettlement() public {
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
        assertEq(cdt.balanceOf(address(low)), 100e18);
        assertEq(cdt.balanceOf(address(mid)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_NoPhi_ArrearsDoNotAlterRedemptionSettlement() public {
        MockRedemptionVault v = _mkVault(100e18);
        v.setOwedProtocol(1);
        _bucket(0, address(v), 100e18);
        registry.setRates(address(v), 0, 1e18);

        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(v)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function test_NoPhi_MalformedOwedProtocolDoesNotAlterSettlement() public {
        MockMalformedOwedVault v = new MockMalformedOwedVault(address(cdt), address(usdc), 100e18);
        usdc.mint(address(v), 100e18);
        _bucket(0, address(v), 100e18);
        registry.setRates(address(v), 0, 1e18);

        _redeem(100e18, 100e18, 8);
        assertEq(cdt.balanceOf(address(v)), 100e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function test_NoPhi_PartialServiceRefundsRemainder() public {
        MockRedemptionVault v = _mkVault(100e18);
        v.setServeCap(40e18);
        _bucket(0, address(v), 1000e18);
        registry.setRates(address(v), 0, 1e18);

        (uint256 served, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(served, 40e18);
        assertEq(cdt.balanceOf(address(v)), 40e18);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
        assertEq(claimId, engine.noClaimSentinel());
        assertEq(cdt.balanceOf(LENDER), 60e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_NoPhi_DustSettlementConservesValue() public {
        MockRedemptionVault v = _mkVault(1);
        _bucket(0, address(v), 1);
        registry.setRates(address(v), 0, 1e18);
        _redeem(1, 1, 8);
        assertEq(cdt.balanceOf(address(v)), 1);
        assertEq(cdt.balanceOf(address(phiRecipient)), 0);
    }

    function testFuzz_NoPhi_ConservesActualService(uint96 requestedSeed, uint96 servedSeed, uint64 rateSeed) public {
        uint256 requested = bound(uint256(requestedSeed), 1, 1_000_000e18);
        uint256 actual = bound(uint256(servedSeed), 1, requested);
        uint256 realized = bound(uint256(rateSeed), 0, 1e18);
        MockRedemptionVault v = _mkVault(actual);
        v.setServeCap(actual);
        _bucket(0, address(v), requested);
        registry.setRates(address(v), realized, 1e18);

        (uint256 served,) = _redeem(requested, 0, 8);
        realized; // rate no longer changes CDT settlement in this engine
        uint256 expectedFee;
        assertEq(served, actual);
        assertEq(cdt.balanceOf(address(phiRecipient)), expectedFee);
        assertEq(cdt.balanceOf(address(v)), actual);
        assertEq(cdt.balanceOf(LENDER), requested - actual);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_Redeem_WalksAscendingLowestFirst() public {
        MockRedemptionVault lowV = _mkVault(300e18); // low bucket = redeemed first
        MockRedemptionVault hiV = _mkVault(1000e18);
        _bucket(2, address(lowV), 300e18);
        _bucket(9, address(hiV), 1000e18);

        // Need 500: 300 from the low vault, then 200 from the high vault.
        (uint256 served,) = _redeem(500e18, 500e18, 8);
        assertEq(served, 500e18);
        assertEq(lowV.liquidity(), 0); // low bucket drained first
        assertEq(hiV.liquidity(), 800e18); // then 200 from high
    }

    function test_Redeem_ProRataWithinBucket() public {
        // Two vaults, same bucket, AUM 1:3 ⇒ a 400 redemption splits 100/300.
        MockRedemptionVault a = _mkVault(1000e18);
        MockRedemptionVault b = _mkVault(1000e18);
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

    function test_Redeem_PartialRefundsImmediately() public {
        MockRedemptionVault v = _mkVault(200e18);
        _bucket(1, address(v), 1000e18);

        (uint256 served, uint256 claimId) = _redeem(500e18, 0, 8);
        assertEq(served, 200e18);
        assertEq(claimId, engine.noClaimSentinel());
        assertEq(cdt.balanceOf(LENDER), 300e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
        // The unserved amount is refunded; the outer vault is not excluded or
        // slashed for an aggregate shortfall.
    }

    function test_Redeem_SecondCallUsesPersistentCursor() public {
        MockRedemptionVault v = _mkVault(200e18);
        _bucket(1, address(v), 1000e18);
        (, uint256 claimId) = _redeem(500e18, 0, 8);
        assertEq(claimId, engine.noClaimSentinel());

        // Liquidity replenishes; crank the claim.
        usdc.mint(address(v), 300e18);
        v.fund(300e18);
        (uint256 served,) = _redeem(300e18, 0, 8);
        assertEq(served, 300e18);
        assertEq(usdc.balanceOf(LENDER), 500e18); // 200 + 300
    }

    function test_Redeem_UnderServingVaultRefundsWithoutAggregateSlash() public {
        MockRedemptionVault v = _mkVault(500e18);
        v.setServeCap(300e18); // reports 500 liquidity but only serves 300
        _bucket(0, address(v), 1000e18);

        (uint256 served,) = _redeem(500e18, 0, 8);
        assertEq(served, 300e18);
        assertEq(cdt.balanceOf(LENDER), 200e18);
    }

    function test_Redeem_SkipsNonExposedCdtVault() public {
        // A CDT-denominated (non-exposed) vault is never redeemed nor slashed.
        MockRedemptionVault cdtVault = _mkVault(1000e18);
        registry.setNotExposed(address(cdtVault));
        _bucket(0, address(cdtVault), 1000e18);

        (uint256 served, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(served, 0); // skipped
        assertEq(claimId, engine.noClaimSentinel());
        assertEq(cdt.balanceOf(LENDER), 100e18);
        assertEq(cdtVault.liquidity(), 1000e18); // untouched
    }

    function test_Redeem_RevertingOuterVaultRefundsWithoutAggregateSlash() public {
        MockOtherAssetVault other = new MockOtherAssetVault(address(0xDEAD));
        _bucket(0, address(other), 1000e18);
        (uint256 served, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(served, 0);
        assertEq(claimId, engine.noClaimSentinel());
        assertEq(cdt.balanceOf(LENDER), 100e18);
    }

    function test_Redeem_EmptyQueueRefundsFully() public {
        (uint256 served, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(served, 0);
        assertEq(claimId, engine.noClaimSentinel());
        assertEq(cdt.balanceOf(LENDER), 100e18);
        assertEq(engine.claimsLength(), 0);
    }

    function test_Redeem_SlippageReverts() public {
        MockRedemptionVault v = _mkVault(200e18);
        _bucket(1, address(v), 1000e18);
        cdt.mint(LENDER, 500e18);
        vm.startPrank(LENDER);
        cdt.approve(address(phiRecipient), 500e18);
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.SlippageExceeded.selector, 200e18, 500e18));
        phiRecipient.route(engine, LENDER, 500e18, 500e18, 8);
        vm.stopPrank();
    }

    function test_Redeem_MaxVaultsBounds() public {
        // Three vaults across three buckets; maxVaults=2 stops after two.
        MockRedemptionVault v1 = _mkVault(100e18);
        MockRedemptionVault v2 = _mkVault(100e18);
        MockRedemptionVault v3 = _mkVault(100e18);
        _bucket(1, address(v1), 1000e18);
        _bucket(2, address(v2), 1000e18);
        _bucket(3, address(v3), 1000e18);

        (uint256 served, uint256 claimId) = _redeem(300e18, 0, 2);
        assertEq(served, 200e18); // only two vaults walked (100 each)
        assertEq(claimId, engine.noClaimSentinel());
        assertEq(cdt.balanceOf(LENDER), 100e18);
        assertEq(v3.liquidity(), 100e18); // untouched by the bounded walk
    }

    function test_Redeem_LowCallerGasRefundsWithoutSlash() public {
        MockRedemptionVault v = _mkVault(100e18);
        _bucket(0, address(v), 100e18);
        cdt.mint(LENDER, 100e18);
        vm.prank(LENDER);
        cdt.approve(address(phiRecipient), 100e18);

        vm.prank(LENDER);
        (bool ok, bytes memory result) = address(phiRecipient).call{gas: 900_000}(
            abi.encodeCall(MockPhiRecipient.route, (engine, LENDER, 100e18, 0, 8))
        );
        assertTrue(ok);
        (uint256 served, uint256 claimId) = abi.decode(result, (uint256, uint256));
        assertEq(served, 0);
        assertEq(claimId, engine.noClaimSentinel());
        assertEq(cdt.balanceOf(LENDER), 100e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_Redeem_ProgressesPastThirtyTwoMembersWithMeasuredGas() public {
        address[] memory vaults = new address[](40);
        uint256[] memory aums = new uint256[](40);
        for (uint256 i; i < 40; i++) {
            MockRedemptionVault v = _mkVault(1e18);
            vaults[i] = address(v);
            aums[i] = 1e18;
        }
        registry.setBucket(0, vaults, aums);

        uint256 gasBefore = gasleft();
        (uint256 first,) = _redeem(40e18, 0, 32);
        uint256 firstGas = gasBefore - gasleft();
        assertEq(first, 32e18);
        assertEq(engine.cursorBucket(), 0);
        assertEq(engine.cursorIndex(), 32);

        gasBefore = gasleft();
        (uint256 second,) = _redeem(40e18, 0, 32);
        uint256 secondGas = gasBefore - gasleft();
        assertEq(second, 8e18);
        assertEq(engine.cursorIndex(), 0);
        emit log_named_uint("32-member redemption gas", firstGas);
        emit log_named_uint("8-member continuation gas", secondGas);
    }

    function test_Redeem_CorrelatedFailureWaveAdvancesBoundedCursor() public {
        address[] memory vaults = new address[](36);
        uint256[] memory aums = new uint256[](36);
        for (uint256 i; i < 36; i++) {
            MockOtherAssetVault v = new MockOtherAssetVault(address(uint160(i + 1)));
            vaults[i] = address(v);
            aums[i] = 1e18;
        }
        registry.setBucket(0, vaults, aums);

        uint256 gasBefore = gasleft();
        (uint256 served,) = _redeem(36e18, 0, 32);
        uint256 firstWaveGas = gasBefore - gasleft();
        emit log_named_uint("32-vault correlated failure wave gas", firstWaveGas);
        assertEq(served, 0);
        assertEq(engine.cursorIndex(), 32, "outer failures advance the bounded cursor");
        _redeem(36e18, 0, 32);
        assertEq(engine.cursorIndex(), 0);
    }

    function test_Redeem_OuterFailureDoesNotStopLaterHealthyServiceOrTouchRegistry() public {
        MockOtherAssetVault failing = new MockOtherAssetVault(address(0xBAD));
        MockRedemptionVault healthy = _mkVault(100e18);
        address[] memory vaults = new address[](2);
        uint256[] memory aums = new uint256[](2);
        vaults[0] = address(failing);
        vaults[1] = address(healthy);
        aums[0] = 100e18;
        aums[1] = 100e18;
        registry.setBucket(0, vaults, aums);

        (uint256 served,) = _redeem(200e18, 0, 8);
        assertEq(served, 100e18);
        assertEq(usdc.balanceOf(LENDER), 100e18);
        assertEq(cdt.balanceOf(LENDER), 100e18);
    }

    function test_Redeem_RecipientTransferRevertRollsBackEntireWalk() public {
        MockRedemptionVault v = _mkVault(100e18);
        _bucket(0, address(v), 100e18);
        usdc.setBlockedRecipient(LENDER, true);

        cdt.mint(LENDER, 100e18);
        vm.startPrank(LENDER);
        cdt.approve(address(phiRecipient), 100e18);
        vm.expectRevert(abi.encodeWithSelector(TU.BlockedRecipient.selector, LENDER));
        phiRecipient.route(engine, LENDER, 100e18, 0, 1);
        vm.stopPrank();

        assertEq(v.liquidity(), 100e18, "vault service rolled back");
        assertEq(cdt.balanceOf(address(v)), 0, "vault received no CDT");
        assertEq(cdt.balanceOf(LENDER), 100e18, "lender CDT restored");
        assertEq(usdc.balanceOf(LENDER), 0, "lender received no partial output");
        assertEq(cdt.balanceOf(address(engine)), 0, "engine holds no CDT");
        assertEq(usdc.balanceOf(address(engine)), 0, "engine holds no staged USDC");
        assertEq(engine.cursorBucket(), 0, "bucket cursor rolled back");
        assertEq(engine.cursorIndex(), 0, "member cursor rolled back");
    }

    function test_CompatibilityClaimLedgerRemainsEmpty() public {
        (, uint256 claimId) = _redeem(100e18, 0, 8);
        assertEq(claimId, engine.noClaimSentinel());
        assertEq(engine.claimsLength(), 0);
        assertEq(engine.claimedCdt(), 0);
        assertEq(engine.nextSeniorClaim(), 0);
    }

    function test_Constructor_RejectsZeroRateIndex() public {
        MockRateIndexBindingRegistry invalidRegistry = new MockRateIndexBindingRegistry(address(0));
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.InvalidRateIndex.selector, address(0)));
        new RedemptionEngine(address(invalidRegistry), address(cdt), address(usdc), address(phiRecipient));
    }

    function test_Constructor_RejectsCodelessRateIndex() public {
        address codeless = address(0xBAD);
        MockRateIndexBindingRegistry invalidRegistry = new MockRateIndexBindingRegistry(codeless);
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.InvalidRateIndex.selector, codeless));
        new RedemptionEngine(address(invalidRegistry), address(cdt), address(usdc), address(phiRecipient));
    }

    function test_Constructor_RejectsRateIndexWithWrongRegistry() public {
        CuratorRateIndex wrongIndex = new CuratorRateIndex(address(0xBAD));
        MockRateIndexBindingRegistry invalidRegistry = new MockRateIndexBindingRegistry(address(wrongIndex));
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.InvalidRateIndex.selector, address(wrongIndex)));
        new RedemptionEngine(address(invalidRegistry), address(cdt), address(usdc), address(phiRecipient));
    }

    function test_Constructor_RejectsLegacyIndexWithoutScalarSelector() public {
        MockLegacyBoundRateIndex legacyIndex = new MockLegacyBoundRateIndex();
        MockRateIndexBindingRegistry legacyRegistry = new MockRateIndexBindingRegistry(address(legacyIndex));
        legacyIndex.setRegistry(address(legacyRegistry));
        vm.expectRevert();
        new RedemptionEngine(address(legacyRegistry), address(cdt), address(usdc), address(phiRecipient));
    }

    function test_Constructor_RejectsNonemptyScalarProbe() public {
        MockInvalidProbeRateIndex invalidIndex = new MockInvalidProbeRateIndex();
        MockRateIndexBindingRegistry invalidRegistry = new MockRateIndexBindingRegistry(address(invalidIndex));
        invalidIndex.setRegistry(address(invalidRegistry));
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.InvalidRateIndex.selector, address(invalidIndex)));
        new RedemptionEngine(address(invalidRegistry), address(cdt), address(usdc), address(phiRecipient));
    }

    function test_Constructor_RejectsZero() public {
        vm.expectRevert(RedemptionEngine.ZeroAddress.selector);
        new RedemptionEngine(address(0), address(cdt), address(usdc), address(phiRecipient));
        vm.expectRevert(RedemptionEngine.ZeroAddress.selector);
        new RedemptionEngine(address(registry), address(cdt), address(usdc), address(0));
    }
}
