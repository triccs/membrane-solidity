// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {Cdp, IOracleMin} from "../contracts/Cdp.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../contracts/Collateral.sol";
import {Debt} from "../contracts/Debt.sol";
import {SystemDiscounts} from "../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {PositionCustody, IPositionCustody} from "../contracts/lib/PositionCustody.sol";
import {SeizureTransfer} from "../contracts/lib/SeizureTransfer.sol";
import {Auction} from "../contracts/Auction.sol";
import {MockFiatToken} from "./mocks/MockFiatToken.sol";
import {MockGhostFreezeToken} from "./mocks/MockGhostFreezeToken.sol";
import {
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView,
    ILiquidationEngine
} from "../contracts/interfaces/IPhaseD.sol";

// ---- minimal cross-organ mocks (prefixed BL_ to avoid cross-file clashes) ----

contract BL_Reserve is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) {
        return 0;
    }

    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract BL_Disco is ILtvDiscoQueueAuction {
    uint256 public reservedTotal;
    uint256 public capacity = type(uint128).max;

    function queueAuction(bytes32, uint256 residual) external returns (uint256 reservedCdt) {
        reservedCdt = residual > capacity ? capacity : residual;
        capacity -= reservedCdt;
        reservedTotal += reservedCdt;
    }
}

contract BL_Junior is ITransmuterJuniorAbsorber, ITransmuterTrancheView {
    function trancheTotalStaked(bytes32) external pure returns (uint256) {
        return 0;
    }

    function absorbFromJunior(bytes32, uint256) external pure returns (uint256) {
        return 0;
    }
}

contract BL_Senior is ITransmuterSeniorAbsorber {
    function absorbFromSenior(bytes32, uint256 amount) external pure returns (uint256, uint256) {
        return (0, amount);
    }
}

contract BL_Engine is ILiquidationEngine {
    function hasArmedTimer(address, uint256) external pure returns (bool) {
        return false;
    }

    function clearRecoveredTimer(uint256, address) external pure {}

    /// @dev Q94: this double reports no fill by source, so the CDP's
    ///      "LTV must not increase" check applies to the whole call.
    function lastLiquidationFills() external pure returns (uint256, uint256, uint256) {
        return (0, 0, 0);
    }

    bool public liquidateCalled;
    uint256 public lastLiquidatedPid;

    // Optional armed result so a test can simulate the real engine seizing the
    // non-frozen collateral and leaving the frozen USDC in `remainingAmounts`.
    bool internal _valid;
    uint256 internal _rPid;
    address internal _rOwner;
    uint256 internal _rRepaid;
    bool internal _rFully;
    bytes32[] internal _rDenoms;
    uint256[] internal _rAmounts;

    function armResult(
        uint256 pid,
        address owner_,
        uint256 repaid,
        bool fully,
        bytes32[] memory denoms,
        uint256[] memory amounts
    ) external {
        _valid = true;
        _rPid = pid;
        _rOwner = owner_;
        _rRepaid = repaid;
        _rFully = fully;
        _rDenoms = denoms;
        _rAmounts = amounts;
    }

    // Optional MID-CASCADE freeze discovery. When armed, the engine calls the
    // CDP's `onlyEngine` seizure entrypoint from INSIDE its own `liquidate` —
    // the only path that ever plants `observedFrozen` in production. A token
    // with an UNKNOWN freeze ABI is invisible to the STEP 2.5 pre-engine
    // snapshot and only becomes visible here, which is precisely the case
    // STEP 4.4's re-read exists for.
    address internal _fdCdp;
    bytes32 internal _fdDenom;
    uint256 internal _fdAmount;

    function armFreezeDiscovery(address cdp_, bytes32 denom, uint256 amount) external {
        _fdCdp = cdp_;
        _fdDenom = denom;
        _fdAmount = amount;
    }

    function liquidate(uint256 pid, address owner_, address) external {
        this.liquidate(pid, owner_);
    }

    function liquidate(uint256 pid, address) external {
        liquidateCalled = true;
        lastLiquidatedPid = pid;
        if (_fdCdp != address(0)) {
            Cdp(_fdCdp).pullFee(pid, _rOwner, _fdDenom, _fdAmount, address(this));
        }
    }

    function lastLiquidationResult()
        external
        view
        returns (uint256, address, uint256, bool, bool, bool, bytes32[] memory, uint256[] memory)
    {
        // 8-tuple (timer-only seam fix, 2026-08-14): `timerOnly` inserted after
        // `valid`, always false here — this mock never arms a timer-only result.
        return (_rPid, _rOwner, _rRepaid, _rFully, _valid, false, _rDenoms, _rAmounts);
    }
}

contract BL_DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 a, uint256 v) external {
        ltvs[a] = v;
    }

    function queryAverageLTV(bytes32 a) external view returns (uint256) {
        return ltvs[a];
    }
}

contract BL_Oracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        return (prices[a], block.timestamp);
    }

    function isPriceSafe(bytes32) external pure returns (bool) {
        return true;
    }
}

contract BL_RecoveryAllocator {
    Cdp public immutable cdp;
    mapping(address => mapping(address => uint256)) public principalOf;

    constructor(Cdp cdp_) {
        cdp = cdp_;
    }

    function bind(uint256 positionId, address user, address vault, uint256 principal) external {
        principalOf[user][vault] = principal;
        cdp.bindCuratorAllocation(positionId, user, vault, user);
    }
}

/// @notice Tether-shaped fiat token: the issuer freeze list (`isBlackListed`,
///         the Tether ABI leg of `AssetFreezeList`) PLUS `destroyBlackFunds`,
///         the power to zero a frozen holder's balance outright. The position
///         keeps recording the collateral it deposited while the clone holds
///         nothing — the zero-face-value lot that Change B has to escape.
contract BL_DestroyableFiatToken is ERC20 {
    mapping(address => bool) public isBlackListed;
    bool private _destroying;

    error Blacklisted(address account);

    constructor() ERC20("Tether USD", "USDT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function addBlackList(address account) external {
        isBlackListed[account] = true;
    }

    /// @notice Issuer confiscation: burns the frozen holder's whole balance,
    ///         bypassing the blacklist gate exactly as Tether's own does.
    function destroyBlackFunds(address account) external {
        _destroying = true;
        _burn(account, balanceOf(account));
        _destroying = false;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (!_destroying) {
            if (from != address(0) && isBlackListed[from]) revert Blacklisted(from);
            if (to != address(0) && isBlackListed[to]) revert Blacklisted(to);
        }
        super._update(from, to, value);
    }
}

abstract contract UsdcBlacklistAuctionBase is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    Auction internal auction;
    BL_Oracle internal oracle;
    BL_Disco internal disco;
    BL_Engine internal mEngine;

    MembraneToken internal cdt;
    MembraneToken internal atomToken;
    MockFiatToken internal usdc;
    PositionCustody internal custodyImpl;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant BUYER = address(0x3333);
    address internal constant TREASURY = address(0x7777);
    /// @dev Unrelated third party used by the adversarial probe tests — never
    ///      the position owner, never wired to any role.
    address internal constant GRIEFER = address(0x9999);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant USDC = bytes32("USDC");
    bytes32 internal constant MBRN = bytes32("MBRN");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");

    /// @notice Override to `false` in a derived suite that must model a system
    ///         with NO CLONE SOURCE, so `_custodyMintable()` is false and every
    ///         above-floor position stays POOLED.
    function _wiresCustodyImpl() internal view virtual returns (bool) {
        return true;
    }

    /// @notice The Disco, junior and senior bad-debt sinks the Cdp is wired to.
    ///         The default is the three doubles of this file. A derived suite
    ///         overrides it to wire REAL contracts (R125: the real LtvDisco).
    ///         Called from `setUp` after the Cdp and the Auction exist.
    function _badDebtSinks(address discoDouble, address juniorDouble, address seniorDouble)
        internal
        virtual
        returns (address, address, address)
    {
        return (discoDouble, juniorDouble, seniorDouble);
    }

    function setUp() public {
        // Genesis collateral: ATOM (70% LTV) + USDC (90% LTV), no onboarding window.
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](2);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[1].denom = USDC;
        genesis[1].temp_ltv = 9e17;
        genesis[1].max_threshold_to_delay = 97e16;
        genesis[1].oracle_source = address(0xFEED);
        genesis[1].enabled = true;

        collateral = new Collateral(OWNER, GOV, genesis);
        BL_DiscoStub discoStub = new BL_DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        discoStub.setLtv(USDC, 9e17);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), address(0xD15C0));

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);
        usdc = new MockFiatToken("USD Coin", "USDC");
        custodyImpl = new PositionCustody();

        sysd = new SystemDiscounts(OWNER, GOV);
        oracle = new BL_Oracle();
        oracle.setPrice(ATOM, 1e18);
        oracle.setPrice(USDC, 1e18);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 1_000_000e18, // seeds the daily mint quota (10% ⇒ 100k)
            pending_revenue: 0,
            debt_cap: 10_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        address predictedCdp = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        debt = new Debt(OWNER, GOV, predictedCdp, IERC20(address(cdt)), seeded, 1e17);

        Cdp.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.oracle = address(oracle);
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "cdp prediction");

        // Auction.
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: address(cdp),
            stakingContract: address(0x2),
            twapTimeframeM: 60,
            initialDiscount: 3e16, // 3%
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16, // 1%/tick
            sendToStakers: false,
            delayWindowM: 60
        });
        auction = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);

        // Roles.
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        BL_Reserve mReserve = new BL_Reserve();
        disco = new BL_Disco();
        BL_Junior mJunior = new BL_Junior();
        BL_Senior mSenior = new BL_Senior();
        mEngine = new BL_Engine();

        (address discoSink, address juniorSink, address seniorSink) =
            _badDebtSinks(address(disco), address(mJunior), address(mSenior));

        vm.startPrank(OWNER);
        cdp.initialize(
            address(auction), address(mEngine), discoSink, address(oracle), address(mReserve), juniorSink, seniorSink
        );
        cdp.registerSupplyCap(ATOM, 10_000_000e18);
        cdp.registerSupplyCap(USDC, 10_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        // NOTE: the USDC denom's asset token is deliberately NOT wired here.
        // `Cdp.setAssetToken` is create-once (`AssetTokenAlreadyWired`), and
        // several tests need to wire an issuer-token DOUBLE (ghost/destroyable/
        // unknown-ABI) in place of the default mock via `_useIssuerToken`. Every
        // path that needs USDC deposited routes through `_ensureUsdcWired`
        // instead, which wires whichever token that test wants, exactly once.
        // USDC blacklist isolation wiring. Gated on {_wiresCustodyImpl} so a
        // derived suite can model a system with NO CLONE SOURCE. Unsetting it
        // afterwards is no longer possible — `setUsdcCustodyImpl` rejects
        // `address(0)` (2026-09-19), because that was the only way to reach
        // `_custodyMintable() == false` on a correctly-deployed system and it
        // let a live misconfiguration hide behind the promote-branch
        // early-return. Never wiring it is still expressible, and that is the
        // state the deploy-time `_assertConformance` is there to catch.
        if (_wiresCustodyImpl()) cdp.setUsdcCustodyImpl(address(custodyImpl));
        // NOTE: there is no custody configuration call of any kind any more.
        // CUSTODY IS DEFAULT-ON WITH NO LEVER (owner ruling 2026-09-18, plus
        // the same-day follow-on that removed the exemption escape hatch), so
        // `isCustodiedDenom` is the single conjunct `assetToken[d] != 0`. Two
        // consequences for this fixture:
        //   - USDC becomes custodied at the moment `_ensureUsdcWired` wires
        //     whichever issuer-token double the test chose. No ordering
        //     constraint survives: the wire IS the activation.
        //   - ATOM (wired just above) is custodied too, where it used to be
        //     pooled in this suite. That is the ruling, not an accident.
        cdp.setProtocolTreasury(TREASURY);
        vm.stopPrank();

        // Auction → CDP blacklist extraction wiring.
        vm.prank(OWNER);
        auction.setCdpBlacklistExtraction(address(cdp));

        // Seed balances.
        vm.startPrank(OWNER);
        atomToken.mint(ALICE, 1_000_000e18);
        atomToken.mint(BOB, 1_000_000e18);
        cdt.mint(BUYER, 1_000_000e18);
        vm.stopPrank();
        usdc.mint(ALICE, 1_000_000e18);
        usdc.mint(BOB, 1_000_000e18);

        vm.startPrank(ALICE);
        atomToken.approve(address(cdp), type(uint256).max);
        cdt.approve(address(cdp), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(BOB);
        atomToken.approve(address(cdp), type(uint256).max);
        vm.stopPrank();
        vm.prank(BUYER);
        cdt.approve(address(auction), type(uint256).max);
    }

    // ---- helpers ----

    /// @dev Guards the USDC denom's create-once `setAssetToken` wire (see the
    ///      NOTE in `setUp`). Every path that needs USDC deposited — the
    ///      default mock or a swapped issuer-token double — must call this
    ///      instead of `cdp.setAssetToken` directly, so a test that opens
    ///      multiple positions (or calls both an `_open*` helper and
    ///      `_useIssuerToken`) only ever wires it once.
    bool internal _usdcAssetWired;

    function _ensureUsdcWired(address token) internal {
        if (!_usdcAssetWired) {
            vm.startPrank(OWNER);
            // ONE CALL, and it is the activation: under default-on custody the
            // `assetToken` wire is itself what makes `isCustodiedDenom(USDC)`
            // true. The old two-call ordering constraint is gone.
            cdp.setAssetToken(USDC, token);
            vm.stopPrank();
            _usdcAssetWired = true;
        }
    }

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    /// @notice Arm the mock engine to report a liquidation that seized ALL the
    ///         non-frozen collateral (only `USDC` remains, at `usdcRemaining`)
    ///         and repaid `repaid` of debt — i.e. the frozen USDC is preserved in
    ///         `remainingAmounts`, mirroring how the real engine prices it at 0.
    function _armEngineSeizesAtom(uint256 pid, uint256 usdcRemaining, uint256 repaid) internal {
        bytes32[] memory rd = new bytes32[](1);
        rd[0] = USDC;
        uint256[] memory ra = new uint256[](1);
        ra[0] = usdcRemaining;
        mEngine.armResult(pid, ALICE, repaid, false, rd, ra);
    }

    /// @notice Open a position for `user` holding `usdcAmt` USDC (in its clone)
    ///         plus a dust ATOM seed used only to create the position, then
    ///         optionally remove the seed for a USDC-only position.
    function _openUsdcPosition(address user, uint256 usdcAmt, bool usdcOnly) internal returns (uint256 pid, address clone) {
        _ensureUsdcWired(address(usdc));
        vm.startPrank(user);
        pid = cdp.deposit(0, user, _funds(ATOM, 1e18)); // seed creates the position
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, user, _funds(USDC, usdcAmt));
        clone = cdp.usdcCustodyOf(pid);
        if (usdcOnly) {
            cdp.withdraw(pid, _funds(ATOM, 1e18)); // remove the seed → USDC-only
        }
        vm.stopPrank();
    }

    /// @notice Repoint the `USDC` genesis denom at a different issuer double so
    ///         one registered denom can stand in for a Circle-ABI, a Tether-ABI
    ///         or an unknown-ABI token, and fund `user` with it. Custody wiring
    ///         (`isCustodiedDenom`) is unaffected by the swap.
    function _useIssuerToken(address token, address user, uint256 amount) internal {
        _ensureUsdcWired(token);
        (bool ok,) = token.call(abi.encodeWithSignature("mint(address,uint256)", user, amount));
        require(ok, "mint");
    }

    /// @notice `_openUsdcPosition` for an arbitrary custodied-denom token: dust
    ///         ATOM seed creates the position, `amt` of `token` lands in the
    ///         clone, and the seed is removed when `atomSeed == 0`.
    function _openCustodiedWith(address user, address token, uint256 amt, uint256 atomSeed)
        internal
        returns (uint256 pid, address clone)
    {
        _ensureUsdcWired(token);
        vm.startPrank(user);
        pid = cdp.deposit(0, user, _funds(ATOM, atomSeed == 0 ? 1e18 : atomSeed));
        IERC20(token).approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, user, _funds(USDC, amt));
        clone = cdp.usdcCustodyOf(pid);
        if (atomSeed == 0) cdp.withdraw(pid, _funds(ATOM, 1e18));
        vm.stopPrank();
    }

    /// @notice Stage an unknown-freeze-ABI position that is insolvent at LIVE
    ///         oracle prices and whose freeze is invisible until the engine's
    ///         seizure transfer runs. STEP 2.5 must snapshot `frozen == false`;
    ///         only STEP 4.4's re-read can see the truth.
    function _stageMidCascadeFreeze(uint256 debtAmt) internal returns (uint256 pid, address clone) {
        MockGhostFreezeToken ghost = new MockGhostFreezeToken("Ghost USD", "gUSD");
        _useIssuerToken(address(ghost), ALICE, 1_000_000e18);
        (pid, clone) = _openCustodiedWith(ALICE, address(ghost), 100e18, 10e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, debtAmt);

        // Issuer freezes the clone with an ABI nothing on-chain can read.
        ghost.setFrozenHolder(clone, true);
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "STEP 2.5 must see a stale false");

        // Drive the position insolvent at live prices so `liquidate` proceeds
        // past STEP 2b (a freeze-blind price cut, not the freeze itself).
        oracle.setPrice(USDC, 2e17);
        // The engine discovers the freeze at its seizure transfer.
        mEngine.armFreezeDiscovery(address(cdp), USDC, 1e18);
    }

    /// @notice Stage a Tether-shaped position whose frozen balance the issuer
    ///         DESTROYED: the position still records 100 units of collateral,
    ///         the clone holds nothing, so the lot quotes a face value of 0.
    function _stageDestroyedBalance() internal returns (uint256 pid, address clone) {
        BL_DestroyableFiatToken usdt = new BL_DestroyableFiatToken();
        _useIssuerToken(address(usdt), ALICE, 1_000_000e18);
        (pid, clone) = _openCustodiedWith(ALICE, address(usdt), 100e18, 0);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);

        usdt.addBlackList(clone);
        usdt.destroyBlackFunds(clone);
        assertEq(usdt.balanceOf(clone), 0, "issuer destroyed the balance");
        assertTrue(cdp.isUsdcCloneBlacklisted(pid), "clone still reads frozen");
        (, uint256 faceValue,,) = cdp.quoteFrozenAuction(pid);
        assertEq(faceValue, 0, "zero-face lot");
    }
}

contract UsdcBlacklistAuction_CustodyAndLifecycleTest is UsdcBlacklistAuctionBase {
    // ============================================================
    // Custody isolation
    // ============================================================

    function test_Custody_DepositRoutesToClone() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, false);
        assertEq(usdc.balanceOf(clone), 100e18, "usdc in clone");
        assertEq(usdc.balanceOf(address(cdp)), 0, "no usdc at cdp");
        assertEq(cdp.usdcCustodyOf(pid), clone, "registry set");
        assertEq(IPositionCustody(clone).cdp(), address(cdp), "clone cdp");
    }

    function test_Custody_WithdrawPullsFromClone() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, false);
        uint256 before = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(USDC, 40e18));
        assertEq(usdc.balanceOf(clone), 60e18, "clone reduced");
        assertEq(usdc.balanceOf(ALICE) - before, 40e18, "alice received");
    }

    function test_Custody_BlacklistIsolatesOnePosition() public {
        (uint256 pidA, address cloneA) = _openUsdcPosition(ALICE, 100e18, false);
        (uint256 pidB, address cloneB) = _openUsdcPosition(BOB, 100e18, false);

        // Circle blacklists position A's clone only.
        usdc.blacklist(cloneA);
        assertTrue(cdp.isUsdcCloneBlacklisted(pidA), "A frozen");
        assertFalse(cdp.isUsdcCloneBlacklisted(pidB), "B free");

        // A's USDC withdraw reverts; B's succeeds; both ATOM withdraws succeed.
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.withdraw(pidA, _funds(USDC, 10e18));

        vm.prank(BOB);
        cdp.withdraw(pidB, _funds(USDC, 10e18));
        assertEq(usdc.balanceOf(cloneB), 90e18, "B clone drained");

        vm.prank(ALICE);
        cdp.withdraw(pidA, _funds(ATOM, 1e18));
        vm.prank(BOB);
        cdp.withdraw(pidB, _funds(ATOM, 1e18));
    }

    // ============================================================
    // Blacklist auction — SOLD path
    // ============================================================

    function test_Auction_SoldPath() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18); // borrow 50 CDT against USDC

        usdc.blacklist(clone);

        // Start the auction (permissionless, on-chain gated).
        auction.startBlacklistAuction(pid);
        uint256 price = auction.blacklistAuctionPrice(pid);
        assertEq(price, 97e18, "3% discount on 100 face"); // (1 - 0.03) * 100

        uint256 aliceCdtBefore = cdt.balanceOf(ALICE);
        uint256 creditBefore = cdp.creditMinted();

        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid, type(uint256).max);

        // Debt fully repaid (50), excess (47) to ALICE; USDC removed; clone → BUYER.
        assertEq(cdp.positionDebt(pid), 0, "debt cleared");
        assertEq(cdt.balanceOf(ALICE) - aliceCdtBefore, 47e18, "excess to owner");
        assertEq(creditBefore - cdp.creditMinted(), 50e18, "creditMinted reduced by repaid");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "registry cleared");
        assertEq(IPositionCustody(clone).owner(), BUYER, "clone owned by buyer");
        assertTrue(IPositionCustody(clone).detached(), "clone detached");

        // Buyer can claim once Circle un-freezes.
        vm.prank(BUYER);
        vm.expectRevert();
        IPositionCustody(clone).claim(address(usdc), BUYER, 100e18); // still frozen
        usdc.unBlacklist(clone);
        vm.prank(BUYER);
        IPositionCustody(clone).claim(address(usdc), BUYER, 100e18);
        assertEq(usdc.balanceOf(BUYER), 100e18, "buyer got frozen usdc");
    }

    // ============================================================
    // Blacklist auction — UNSOLD → bad-debt → protocol
    // ============================================================

    function test_Auction_UnsoldRoutesToBadDebtAndProtocol() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);

        usdc.blacklist(clone);
        auction.startBlacklistAuction(pid);

        // No buyer; let it expire.
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);

        uint256 reservedBefore = disco.reservedTotal();
        auction.concludeUnsoldBlacklistAuction(pid);

        // Position routed to bad debt + closed; clone handed to the protocol.
        // Queued debt = 50 principal + ~7d accrued interest (≈50.5).
        uint256 queued = disco.reservedTotal() - reservedBefore;
        assertGe(queued, 50e18, "debt (principal+interest) queued to cascade");
        assertApproxEqRel(queued, 50e18, 0.02e18, "queued within 2% of principal");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "registry cleared");
        assertEq(IPositionCustody(clone).owner(), TREASURY, "clone to protocol");
        (,, uint256 pi,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 0, "collateral removed");
        assertEq(pi, 0, "no pending interest");

        // Protocol recovers the USDC once un-frozen.
        usdc.unBlacklist(clone);
        vm.prank(TREASURY);
        IPositionCustody(clone).claim(address(usdc), TREASURY, 100e18);
        assertEq(usdc.balanceOf(TREASURY), 100e18, "protocol recovered usdc");
    }
}

contract UsdcBlacklistAuction_LiquidationPipelineTest is UsdcBlacklistAuctionBase {
    /// @notice The blacklist-auction terminal is a second exact bad-debt
    ///         origin. If deployment principal survives the failed recall,
    ///         the written-off amount becomes the same position-level recovery
    ///         cap used by the ordinary LiquidationEngine terminal.
    function test_Auction_UnsoldWithSurvivingDeploymentRecordsExactRecoveryCap() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);

        BL_RecoveryAllocator allocator = new BL_RecoveryAllocator(cdp);
        vm.prank(OWNER);
        cdp.setCuratorAllocator(address(allocator));
        allocator.bind(pid, ALICE, address(0xCA11), 25e18);

        usdc.blacklist(clone);
        auction.startBlacklistAuction(pid);
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);
        uint256 reservedBefore = disco.reservedTotal();

        auction.concludeUnsoldBlacklistAuction(pid);

        uint256 writtenOff = disco.reservedTotal() - reservedBefore;
        assertGt(writtenOff, 0, "fixture did not socialize bad debt");
        assertEq(cdp.badDebtRecoveryDue(pid), writtenOff, "frozen terminal bypassed exact recovery cap");
    }

    // ============================================================
    // Liquidation freeze-awareness
    // ============================================================

    function test_Liquidate_RegularFirst_LeavesFrozenResidualForAuction() public {
        // 10 ATOM + 100 USDC backing 50 debt: at-risk once USDC is valued at 0.
        // Liquidation runs the engine over the NON-frozen ATOM first (bypassing
        // the frozen USDC) and leaves the position OPEN holding only the frozen
        // USDC + residual debt — to be resolved by the auction next.
        _ensureUsdcWired(address(usdc));
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        // Simulate the engine seizing the non-frozen ATOM and leaving the frozen
        // USDC in `remainingAmounts` (priced 0, untouched) at full amount.
        _armEngineSeizesAtom(pid, 100e18, 10e18);
        cdp.liquidate(pid, ALICE);

        assertTrue(mEngine.liquidateCalled(), "non-frozen ATOM ran through the engine");
        assertEq(mEngine.lastLiquidatedPid(), pid, "engine saw this position");
        // Position stays open, now USDC-only, frozen USDC still in its clone.
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 1, "only the frozen USDC remains");
        assertEq(usdc.balanceOf(clone), 100e18, "frozen USDC still custodied (not yet to protocol)");
        assertEq(cdp.usdcCustodyOf(pid), clone, "clone still attached to the position");
        assertGt(cdp.positionDebt(pid), 0, "residual debt carried against frozen USDC");
    }

    function test_Pipeline_LiquidateThenAuctionThenBadDebt() public {
        // Full ordering: regular liquidation → auction (unsold) → bad debt.
        _ensureUsdcWired(address(usdc));
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        // 1) regular liquidation first (engine seizes ATOM, leaves frozen USDC)
        _armEngineSeizesAtom(pid, 100e18, 10e18);
        cdp.liquidate(pid, ALICE);
        // 2) the auction is ALREADY live — `liquidate` STEP 7 opened it in the
        //    same tx (auto-start handoff). The former explicit second call here
        //    now reverts `BlacklistAuctionActive`, which is the handoff working.
        (,,,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "liquidate auto-started the blacklist auction");
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);
        // 3) unsold → bad debt + USDC to protocol
        uint256 reservedBefore = disco.reservedTotal();
        auction.concludeUnsoldBlacklistAuction(pid);
        assertGt(disco.reservedTotal() - reservedBefore, 0, "residual debt routed to cascade");
        assertEq(IPositionCustody(clone).owner(), TREASURY, "frozen USDC to protocol");
    }

    function test_Pipeline_LiquidateThenAuctionSold() public {
        _ensureUsdcWired(address(usdc));
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        cdp.liquidate(pid, ALICE); // regular liquidation first (residual debt ~50)
        // STEP 7 auto-started the auction inside `liquidate`; no second call.
        (,,,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "liquidate auto-started the blacklist auction");

        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid, type(uint256).max); // buyer pays, repays residual debt
        assertEq(cdp.positionDebt(pid), 0, "residual debt repaid by auction proceeds");
        assertEq(IPositionCustody(clone).owner(), BUYER, "frozen USDC to buyer");
    }

    function test_Liquidate_SolventAtZero_NotLiquidatable() public {
        // 100 ATOM + 100 USDC backing 50 debt — ATOM alone covers it even with
        // USDC valued at 0, so the protocol isn't at risk: not liquidatable.
        _ensureUsdcWired(address(usdc));
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 100e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, ATOM, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        vm.expectRevert(abi.encodeWithSelector(Cdp.InsolventAfterAction.selector));
        cdp.liquidate(pid, ALICE);
    }

    function test_Auction_StartRevertsWhenNotBlacklisted() public {
        (uint256 pid,) = _openUsdcPosition(ALICE, 100e18, true);
        vm.expectRevert(abi.encodeWithSelector(Auction.CollateralNotFrozen.selector, pid));
        auction.startBlacklistAuction(pid);
    }
}

contract UsdcBlacklistAuction_MidCascadeFreezeTest is UsdcBlacklistAuctionBase {
    // ============================================================
    // A — STEP 4.4 mid-cascade freeze re-read
    // ============================================================

    /// @notice PINS: an engine reporting `fully` on a position whose freeze was
    ///         discovered MID-CASCADE must NOT be fully closed — the frozen
    ///         entry stays on the position and the lot stays auctionable.
    /// @dev    REGRESSION IF: STEP 4.4's re-read is removed. `frozen` stays at
    ///         the stale STEP 2.5 `false`, `fully && !frozen` fires
    ///         `_closePositionFully`, the collateral accounting is wiped and
    ///         `quoteFrozenAuction` quotes an empty lot — the clone still
    ///         physically holds the funds but nothing can ever auction them.
    function test_Liquidate_MidCascadeFreeze_FullyReport_DoesNotWipePosition() public {
        (uint256 pid, address clone) = _stageMidCascadeFreeze(50e18);

        // Engine reports the collateral EXHAUSTED (`fully = true`) while the
        // frozen entry is still sitting in `remainingAmounts`.
        bytes32[] memory rd = new bytes32[](1);
        rd[0] = USDC;
        uint256[] memory ra = new uint256[](1);
        ra[0] = 100e18;
        mEngine.armResult(pid, ALICE, 5e18, true, rd, ra);

        cdp.liquidate(pid, ALICE);

        assertTrue(cdp.observedFrozen(pid, USDC), "engine planted the freeze mid-cascade");
        // `_closePositionFully` leaves `p.owner` set, so the observable proxies
        // for `p.exists` are the surviving collateral list and the surviving
        // debt (a full close retires both).
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 1, "the frozen entry survives on collateral_assets");
        assertGt(cdp.positionDebt(pid), 0, "position still open (not full-closed)");
        (bytes32[] memory assets, uint256[] memory amounts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(assets[0], USDC, "surviving entry is the frozen denom");
        assertEq(amounts[0], 100e18, "frozen amount preserved in full");

        // The lot is still auctionable — the whole point of not wiping it.
        (address qClone, uint256 faceValue,,) = cdp.quoteFrozenAuction(pid);
        assertEq(qClone, clone, "clone still attached to the position");
        assertGt(faceValue, 0, "non-empty auction lot");
    }

    /// @notice PINS: a frozen-heavy position left ABOVE maxLTV by a partial
    ///         cascade must not revert the liquidation, and the `observedFrozen`
    ///         write the cascade just earned must survive the transaction.
    /// @dev    REGRESSION IF: STEP 4.4's re-read is removed. STEP 6 then sees
    ///         `frozen == false`, runs `_assertPositionSolventPostOp`, which
    ///         values the frozen entry at LIVE oracle price and reverts
    ///         `InsolventAfterAction` — rolling back the very freeze discovery
    ///         that would have made the position auctionable.
    function test_Liquidate_MidCascadeFreeze_PartialAboveMaxLtv_DoesNotRevert() public {
        (uint256 pid,) = _stageMidCascadeFreeze(50e18);

        // Partial cascade: nothing repaid, only the frozen entry remains — the
        // position is left well above maxLTV at live prices.
        _armEngineSeizesAtom(pid, 100e18, 0);

        cdp.liquidate(pid, ALICE); // must NOT revert

        assertTrue(cdp.observedFrozen(pid, USDC), "observedFrozen survived the tx");
        assertGt(cdp.positionDebt(pid), 0, "residual debt carried against the frozen entry");
        assertTrue(cdp.isUsdcCloneBlacklisted(pid), "position is now auctionable");
    }

    // ============================================================
    // D — auto-start handoff (STEP 7)
    // ============================================================

    /// @notice PINS: `liquidate` alone leaves a LIVE blacklist auction — no
    ///         second, unincentivised keeper call required.
    /// @dev    REGRESSION IF: STEP 7 is removed. `startBlacklistAuction` pays
    ///         the caller nothing on an all-frozen position (collateral values
    ///         at 0, so the gas-indexed stipend caps to 0), so nothing in
    ///         production ever calls it and the frozen lot sits forever.
    function test_Liquidate_AutoStartsBlacklistAuction() public {
        _ensureUsdcWired(address(usdc));
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        (,,,,,,, bool liveBefore) = auction.blacklistAuctions(pid);
        assertFalse(liveBefore, "no auction before the liquidation");

        _armEngineSeizesAtom(pid, 100e18, 10e18);
        cdp.liquidate(pid, ALICE); // ONE call, no follow-up

        (uint256 srcPid, address auctionClone, uint256 face,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "liquidate handed the frozen lot straight to the auction");
        assertEq(srcPid, pid, "auction keyed on the liquidated position");
        assertEq(auctionClone, clone, "auction holds the position's clone");
        assertEq(face, 100e18, "face value quoted at oracle price");
    }

    /// @notice PINS: STEP 7's try/catch is load-bearing — a `startBlacklistAuction`
    ///         that always reverts must cost the auction one block, never the
    ///         liquidation.
    /// @dev    REGRESSION IF: the try/catch is dropped (or the auction organ is
    ///         called unguarded). An unwired, mid-upgrade or already-active
    ///         auction would then brick `liquidate` for every frozen position —
    ///         exactly the positions the protocol most needs to close.
    function test_Liquidate_SucceedsWhenAutoStartReverts() public {
        _ensureUsdcWired(address(usdc));
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        // The auction organ is wired but its starter always reverts.
        vm.mockCallRevert(
            address(auction),
            abi.encodeWithSelector(Auction.startBlacklistAuction.selector, pid),
            abi.encodeWithSelector(Auction.BlacklistAuctionActive.selector, pid)
        );

        _armEngineSeizesAtom(pid, 100e18, 10e18);
        cdp.liquidate(pid, ALICE); // must NOT revert

        assertTrue(mEngine.liquidateCalled(), "the cascade still ran");
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 1, "position settled to the frozen residual as normal");

        // The permissionless entrypoint is still the retry path.
        vm.clearMockedCalls();
        auction.startBlacklistAuction(pid);
        (,,,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "retry opens the auction the handoff missed");
    }
}

contract UsdcBlacklistAuction_RouteToBadDebtTest is UsdcBlacklistAuctionBase {
    // ============================================================
    // B — zero-face-value auction escape
    // ============================================================

    /// @notice PINS: a DESTROYED frozen balance still gets an auction opened, a
    ///         settle that is permanently refused, and — once the duration
    ///         elapses — a working write-off into the bad-debt cascade.
    /// @dev    REGRESSION IF: `startBlacklistAuction` re-adds the
    ///         `faceValue == 0` / `clone == address(0)` rejection. Because
    ///         `concludeUnsoldBlacklistAuction` is the ONLY `onlyAuction` caller
    ///         of `routeFrozenToBadDebt`, refusing to start leaves the residual
    ///         debt with no write-off path whatsoever.
    function test_Auction_DestroyedBalance_StartsUnsettleableAndRoutesToBadDebt() public {
        (uint256 pid, address clone) = _stageDestroyedBalance();

        auction.startBlacklistAuction(pid);
        (,, uint256 face,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "zero-face auction opened");
        assertEq(face, 0, "recorded face value is zero");

        // Anti-giveaway: it can never be settled, at any price point.
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid, type(uint256).max);

        // Expire it — the write-off path the escape exists to reach.
        // TIMESTAMP TRAP: `skip`, never a second `vm.warp` (via_ir folds
        // `block.timestamp` across warps and the second one silently no-ops).
        skip(auction.blacklistAuctionDuration() + 1);
        uint256 reservedBefore = disco.reservedTotal();
        auction.concludeUnsoldBlacklistAuction(pid);

        assertGe(disco.reservedTotal() - reservedBefore, 50e18, "debt written off to the cascade");
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 0, "collateral accounting reversed");
        assertEq(cdp.positionDebt(pid), 0, "no debt left stranded");
        assertEq(IPositionCustody(clone).owner(), TREASURY, "empty clone handed to the protocol");
    }

    /// @notice PINS: the anti-giveaway guard — a zero-face auction can NEVER be
    ///         settled, at open, mid-decay, or at the final tick before expiry.
    /// @dev    REGRESSION IF: `settleBlacklistAuction` drops its
    ///         `frozenFaceValue == 0` check. Price decays off the face value, so
    ///         a zero-face lot prices at 0 and ANY caller could take the clone
    ///         (and any balance the issuer later restores) for free, while
    ///         `extractFrozenCollateral` wipes the owner's debt-backed entry.
    ///
    ///         WHICH CHECK (2026-09-19). There is now exactly ONE, and it sits
    ///         AFTER `_effectiveFrozenFace` — on the number that is actually
    ///         charged, not on the raw start snapshot. The earlier duplicate
    ///         check on the snapshot was removed deliberately: once the
    ///         snapshot became a degraded-oracle FALLBACK rather than a
    ///         ceiling, refusing on it would permanently wedge a lot that
    ///         quoted 0 during an oracle outage and is worth real money after
    ///         it. This test is unaffected — the balance here is DESTROYED, so
    ///         the live quote is 0 with `fullyPriced == true` and the surviving
    ///         check refuses on exactly the same grounds, at every tick of the
    ///         curve. If the refusal ever weakens, it is this test that must
    ///         go red, not this comment that must be softened.
    function test_Auction_ZeroFaceValue_CanNeverBeSettled() public {
        (uint256 pid,) = _stageDestroyedBalance();
        auction.startBlacklistAuction(pid);
        (,,,,,, uint64 endTime,) = auction.blacklistAuctions(pid);

        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid, type(uint256).max);

        // Mid-decay (the discount has ticked well past the 3% opener).
        skip(auction.blacklistAuctionDuration() / 2);
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid, type(uint256).max);

        // Final tick before expiry — maximum discount, still refused.
        skip(endTime - block.timestamp);
        assertEq(block.timestamp, endTime, "sitting on the last settleable second");
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid, type(uint256).max);
    }

    // ============================================================
    // C — routeFrozenToBadDebt relaxation
    // ============================================================

    /// @notice PINS: a POOLED (never-custodied) frozen position routes into the
    ///         bad-debt cascade. Below the custody value floor the collateral
    ///         never leaves the shared pool, so there is no clone to detach.
    /// @dev    REGRESSION IF: `routeFrozenToBadDebt` re-adds the
    ///         `clone == address(0) ⇒ NoUsdcCustody` requirement, or reverts to
    ///         the "every entry CUSTODIED and frozen" per-entry predicate. Both
    ///         wedge every pooled freeze with unwritable-off residual debt.
    ///
    ///         HOW THE POOLED STATE IS FORCED, and why this route. Custody has
    ///         no config lever at all now (the exemption axis was removed by
    ///         owner ruling 2026-09-18), so a custodied denom's position is
    ///         POOLED in exactly two situations: it is under
    ///         `CUSTODY_VALUE_FLOOR` ($5), or there is NO CLONE SOURCE and
    ///         `_reconcileCustody`'s `_custodyMintable()` gate keeps it pooled
    ///         (`REMEDIATION (custody-unmintable)`). This test takes the
    ///         second route — it drops `usdcCustodyImpl` back to `address(0)`,
    ///         and this fixture never calls `Collateral.wireCustody`, so
    ///         `_custodyMintable()` is false.
    ///
    ///         The sub-floor route was REJECTED because it cannot carry this
    ///         test's subject: below $5 of collateral the position cannot
    ///         solvently hold the 50e18 of debt whose write-off is the whole
    ///         assertion, so taking it would have meant shrinking every
    ///         amount here and testing a materially smaller claim. The
    ///         no-clone-source route reaches the IDENTICAL state the assertions
    ///         care about — `custodyOf[pid] == address(0)` with the funds in
    ///         the shared pool — while leaving the scenario intact. It is a
    ///         specified, separately-pinned state, not a contrivance: see
    ///         `test_DefaultOnCustody_NoCloneSource_StaysPooledInsteadOfReverting`
    ///         (`test/AutonomousCollateralWiring.t.sol`) and
    ///         `specs/CAPITAL_LOSS_SURFACE.md` CU-6 cap (a). Note it is not a
    ///         PRODUCTION state — `_assertConformance` makes an unset
    ///         `usdcCustodyImpl` deploy-fatal — but the pooled state it
    ///         produces is the same one the sub-floor case produces, and that
    ///         is what `routeFrozenToBadDebt` sees.
    ///
    ///         MOVED 2026-09-19 to `UsdcBlacklistAuction_PooledNoCloneSourceTest`
    ///         at the foot of this file, and REWRITTEN. Two owner rulings took
    ///         its old mechanics away at once:
    ///           - `setUsdcCustodyImpl(address(0))` now reverts `ZeroAddress`,
    ///             so the pooled state has to be reached by NEVER wiring the
    ///             implementation (the base fixture's {_wiresCustodyImpl}
    ///             hook), not by unsetting it afterwards.
    ///           - A pool blacklist no longer freezes a pooled position at all
    ///             (`_isFrozenFor` lost its `address(0) -> address(this)`
    ///             fallback), so the freeze now has to arrive the only way it
    ///             still can: `observedFrozen`, planted by a real engine-gated
    ///             seizure failure.
    ///         The SUBJECT is unchanged — `routeFrozenToBadDebt` must not
    ///         require a clone — and no assertion was weakened.

    /// @notice PINS: THE GUARD, not the change — a position still holding one
    ///         SEIZABLE entry must NEVER route to bad debt. This must pass both
    ///         before and after the relaxation.
    /// @dev    REGRESSION IF: the per-entry predicate is loosened past "every
    ///         entry frozen" (e.g. to "any entry frozen"). The route wipes ALL
    ///         collateral accounting, so one frozen entry would let the cascade
    ///         swallow the owner's good, liquidatable collateral for free.
    function test_RouteFrozenToBadDebt_RevertsWhileAnySeizableEntryRemains() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, false);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);

        usdc.blacklist(clone); // USDC frozen, the 1 ATOM seed is still seizable
        auction.startBlacklistAuction(pid);
        skip(auction.blacklistAuctionDuration() + 1);

        vm.expectRevert(abi.encodeWithSelector(Cdp.FrozenRoutingRequiresAllFrozen.selector, pid));
        auction.concludeUnsoldBlacklistAuction(pid);

        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 2, "owner keeps both entries");
        assertGt(cdp.positionDebt(pid), 0, "debt untouched");
    }
}

contract UsdcBlacklistAuction_ProbeFrozenTest is UsdcBlacklistAuctionBase {
    // ============================================================
    // E — probeFrozen keeper lever (positive)
    // ============================================================

    /// @notice PINS: the chicken-and-egg fix — an UNKNOWN-freeze-ABI custodied
    ///         balance can be probed permissionlessly, and the recorded verdict
    ///         makes the position liquidatable EARLY.
    /// @dev    REGRESSION IF: `probeFrozen` is removed. `observedFrozen` could
    ///         then only be planted by a seizure inside a liquidation, and the
    ///         liquidation itself requires insolvency at FULL oracle price —
    ///         so a position whose issuer has valued the collateral at zero is
    ///         permanently unliquidatable and unauctionable.
    function test_ProbeFrozen_UnknownAbi_EnablesEarlyLiquidation() public {
        MockGhostFreezeToken ghost = new MockGhostFreezeToken("Ghost USD", "gUSD");
        _useIssuerToken(address(ghost), ALICE, 1_000_000e18);
        (uint256 pid, address clone) = _openCustodiedWith(ALICE, address(ghost), 100e18, 10e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);

        ghost.setFrozenHolder(clone, true);

        // BEFORE the probe: nothing on-chain can see the freeze, the position
        // is solvent at full oracle price, so it cannot be liquidated at all.
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "unknown ABI is invisible to the live probe");
        vm.expectRevert(abi.encodeWithSelector(Cdp.InsolventAfterAction.selector));
        cdp.liquidate(pid, ALICE);

        // Permissionless keeper lever.
        vm.prank(GRIEFER);
        bool frozen = cdp.probeFrozen(pid, USDC);
        assertTrue(frozen, "transfer-attempt leg returns a frozen verdict");
        assertTrue(cdp.observedFrozen(pid, USDC), "verdict recorded");

        // AFTER: the frozen entry prices at 0 and the position is liquidatable.
        cdp.liquidate(pid, ALICE);
        assertTrue(mEngine.liquidateCalled(), "early liquidation reached the cascade");
    }

    /// @notice PINS: a Circle/Tether-ABI blacklisting is settled by the CHEAP
    ///         staticcall leg — no transfer is attempted, so the probe stays
    ///         affordable for every asset that publishes a freeze list.
    /// @dev    REGRESSION IF: the `AssetFreezeList` short-circuit is dropped and
    ///         every probe falls through to `_guardedCall`. That leg carries the
    ///         400k `SEIZE_GAS_FLOOR`, so this gas-capped call would revert
    ///         `InsufficientSeizureGas` instead of returning a verdict.
    function test_ProbeFrozen_CircleAbi_AnsweredByStaticcallLegNoTransfer() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);
        usdc.blacklist(clone);

        // A budget FAR below `SEIZE_GAS_FLOOR` (400k): reaching the transfer
        // leg at all would revert `InsufficientSeizureGas`.
        vm.prank(GRIEFER);
        bool frozen = cdp.probeFrozen{gas: 250_000}(pid, USDC);

        assertTrue(frozen, "issuer freeze list settled it");
        assertTrue(cdp.observedFrozen(pid, USDC), "verdict recorded");
    }

    /// @notice PINS: the lever is SYMMETRIC — once the issuer un-freezes, a
    ///         probe clears `observedFrozen` and emits `CollateralFreezeCleared`.
    /// @dev    REGRESSION IF: the clearing branch is dropped. A stale frozen
    ///         flag keeps a recovered position permanently auctionable at a
    ///         decaying Dutch discount, which is the giveaway this whole
    ///         subsystem is built to prevent.
    function test_ProbeFrozen_ClearsStaleVerdictAfterUnfreeze() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);

        usdc.blacklist(clone);
        vm.prank(GRIEFER);
        assertTrue(cdp.probeFrozen(pid, USDC), "frozen while blacklisted");
        assertTrue(cdp.observedFrozen(pid, USDC), "verdict recorded");

        usdc.unBlacklist(clone);
        vm.expectEmit(true, false, false, true, address(cdp));
        emit Cdp.CollateralFreezeCleared(pid, USDC);
        vm.prank(GRIEFER);
        bool frozen = cdp.probeFrozen(pid, USDC);

        assertFalse(frozen, "healthy again");
        assertFalse(cdp.observedFrozen(pid, USDC), "stale verdict cleared");
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "position no longer auctionable");
        vm.expectRevert(abi.encodeWithSelector(Auction.CollateralNotFrozen.selector, pid));
        auction.startBlacklistAuction(pid);
    }
}

contract UsdcBlacklistAuction_ProbeFrozenAdversarialTest is UsdcBlacklistAuctionBase {
    // ============================================================
    // E — probeFrozen ADVERSARIAL: forging a frozen verdict
    // ============================================================
    // A false frozen verdict opens a permissionless Dutch auction that decays
    // to 99% off, so every one of these is a griefer trying to buy a HEALTHY
    // position's collateral at a discount. They are the most important tests
    // in this file.

    /// @notice PINS: a griefer cannot starve the inner transfer of gas and pass
    ///         the OOG off as a freeze — the probe reverts rather than classify.
    /// @dev    REGRESSION IF: `SEIZE_GAS_FLOOR` (or its EIP-150 post-call
    ///         re-check) is removed from `_guardedCall`. Any caller could then
    ///         force `ok == false` on a perfectly healthy unknown-ABI token by
    ///         metering the call, and mint a frozen verdict at will.
    function test_ProbeFrozen_GasGrief_RevertsRatherThanClassify() public {
        MockGhostFreezeToken ghost = new MockGhostFreezeToken("Ghost USD", "gUSD");
        _useIssuerToken(address(ghost), ALICE, 1_000_000e18);
        (uint256 pid,) = _openCustodiedWith(ALICE, address(ghost), 100e18, 10e18);
        // Position is entirely healthy; only the gas budget is hostile.

        vm.prank(GRIEFER);
        vm.expectRevert(SeizureTransfer.InsufficientSeizureGas.selector);
        cdp.probeFrozen{gas: 399_000}(pid, USDC); // just under SEIZE_GAS_FLOOR

        assertFalse(cdp.observedFrozen(pid, USDC), "no verdict forged");
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "position stays unauctionable");
    }

    /// @notice PINS: a zero balance is never classified — insufficient funds and
    ///         an issuer freeze are indistinguishable to a 1-wei probe, so the
    ///         lever refuses to guess.
    /// @dev    REGRESSION IF: the `ProbeRequiresBalance` guard is removed. An
    ///         honest token fails a 1-wei transfer from an empty holder, so any
    ///         emptied clone (dust position, fully-withdrawn denom) would read
    ///         as frozen and become auctionable.
    function test_ProbeFrozen_ZeroBalance_RevertsProbeRequiresBalance() public {
        MockGhostFreezeToken ghost = new MockGhostFreezeToken("Ghost USD", "gUSD");
        _useIssuerToken(address(ghost), ALICE, 1_000_000e18);
        (uint256 pid, address clone) = _openCustodiedWith(ALICE, address(ghost), 100e18, 10e18);

        // The clone is emptied while the position still records the entry.
        deal(address(ghost), clone, 0);
        assertEq(ghost.balanceOf(clone), 0, "nothing left to probe with");

        vm.prank(GRIEFER);
        vm.expectRevert(abi.encodeWithSelector(SeizureTransfer.ProbeRequiresBalance.selector, address(ghost)));
        cdp.probeFrozen(pid, USDC);

        assertFalse(cdp.observedFrozen(pid, USDC), "no verdict forged");
    }

    /// @notice PINS: the lever cannot be aimed at an arbitrary (position, denom)
    ///         pair — the position must exist and must actually hold the denom.
    /// @dev    REGRESSION IF: either gate is dropped. A griefer could probe a
    ///         denom the position never held (or a phantom position) and plant
    ///         `observedFrozen` on a pair nobody can clear by depositing.
    function test_ProbeFrozen_WrongDenomOrPosition_Reverts() public {
        (uint256 pid,) = _openUsdcPosition(ALICE, 100e18, true); // USDC-only

        vm.prank(GRIEFER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.DenomNotPositionCollateral.selector, pid, ATOM));
        cdp.probeFrozen(pid, ATOM);

        uint256 ghostPid = 424242;
        vm.prank(GRIEFER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, ghostPid));
        cdp.probeFrozen(ghostPid, USDC);

        assertFalse(cdp.observedFrozen(pid, ATOM), "no verdict on an unheld denom");
        assertFalse(cdp.observedFrozen(ghostPid, USDC), "no verdict on a phantom position");
    }

    /// @notice PINS: the caller has NO influence over the transfer destination —
    ///         the probe always sends to the holder itself, so a token that
    ///         blocks a specific third-party recipient yields NOT frozen.
    /// @dev    REGRESSION IF: the probe ever takes a caller-supplied recipient
    ///         (or reuses the seizure recipient). A griefer would then point it
    ///         at an address the token rejects and manufacture a frozen verdict
    ///         on any healthy position. The recipient-discrimination class is
    ///         deleted by construction; this test documents that.
    function test_ProbeFrozen_RecipientDiscrimination_NotClassifiedAsFrozen() public {
        MockGhostFreezeToken ghost = new MockGhostFreezeToken("Ghost USD", "gUSD");
        _useIssuerToken(address(ghost), ALICE, 1_000_000e18);
        (uint256 pid,) = _openCustodiedWith(ALICE, address(ghost), 100e18, 10e18);

        // The token rejects transfers to the griefer specifically; the holder
        // (the clone) is not frozen at all.
        ghost.setBlockedRecipient(GRIEFER, true);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(MockGhostFreezeToken.RecipientBlocked.selector, GRIEFER));
        ghost.transfer(GRIEFER, 1); // sanity: the block is real

        vm.prank(GRIEFER);
        bool frozen = cdp.probeFrozen(pid, USDC);

        assertFalse(frozen, "self-directed probe is unaffected by a recipient block");
        assertFalse(cdp.observedFrozen(pid, USDC), "no verdict forged");
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "position stays unauctionable");
    }

    /// @notice PINS: THE HEADLINE — a griefer probing a healthy, well-collateralised
    ///         position cannot open a blacklist auction against it. End to end,
    ///         the 99%-discount theft path is closed.
    /// @dev    REGRESSION IF: `probeFrozen` writes `observedFrozen` on anything
    ///         short of a real freeze verdict, or `startBlacklistAuction` stops
    ///         gating on `isPositionCollateralFrozen`. Either one hands any
    ///         caller a permissionless Dutch auction over someone else's
    ///         collateral, decaying to 99% off.
    function test_ProbeFrozen_HealthyPosition_CannotBeAuctioned() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, false);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 10e18); // heavily over-collateralised

        uint256 cloneBalBefore = usdc.balanceOf(clone);

        vm.prank(GRIEFER);
        bool frozen = cdp.probeFrozen(pid, USDC);

        assertFalse(frozen, "an honest token yields a healthy verdict");
        assertFalse(cdp.observedFrozen(pid, USDC), "nothing recorded");
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "position not marked auctionable");

        vm.prank(GRIEFER);
        vm.expectRevert(abi.encodeWithSelector(Auction.CollateralNotFrozen.selector, pid));
        auction.startBlacklistAuction(pid);

        // The owner's position is untouched by the attempt.
        assertEq(usdc.balanceOf(clone), cloneBalBefore, "collateral intact");
        assertEq(cdp.usdcCustodyOf(pid), clone, "clone still the position's");
        assertEq(IPositionCustody(clone).owner(), address(0), "clone never detached");
    }
}

// =====================================================================
// DEFAULT-ON CUSTODY (owner ruling 2026-09-18)
// =====================================================================

/// @notice Pins the custody DEFAULT itself, not the pipeline that consumes it.
///         `Cdp.isCustodiedDenom` stopped being a written opt-in registry and
///         became the derived predicate `assetToken[denom] != address(0)` —
///         a SINGLE conjunct, because the owner ruled the same day that the
///         exemption lever that briefly sat alongside it was unnecessary.
///         Custody therefore has NO configuration surface whatsoever.
/// @dev    Deliberately SMALL and separate (playbook trap T10: solc 0.8.28
///         ICEs with `Tag too large for reserved space` when one test contract
///         carries too many cases). Three cases, no cascade, no auction.
///
///         REGRESSION IF: custody reverts to opt-in. Then case 1 fails (a
///         wired denom would need an owner call), and with it the whole point
///         of the ruling — an asset onboarded after `renounceOwnership` could
///         never be custodied, because the only writer was `onlyOwner` with no
///         timelock field. The autonomous half of that claim is pinned
///         separately, on a REAL post-renounce bootstrap, by
///         `test_AutonomousBootstrap_AssetIsCustodiedWithNoOwnerCall`
///         (`test/AutonomousCollateralWiring.t.sol`).
contract UsdcBlacklistAuction_DefaultOnCustodyTest is UsdcBlacklistAuctionBase {
    /// @dev A denom no `setAssetToken` call has ever named.
    bytes32 internal constant UNWIRED = bytes32("NOPE");

    /// @notice CASE 1 — a denom with a wired ERC20 is custodied with NO owner
    ///         action at all, and a real deposit lands in a clone.
    function test_DefaultOn_WiredDenomIsCustodiedWithNoOwnerCall() public {
        // ATOM's token is wired in `setUp`; nothing else was ever called for
        // it, and there is no other call that COULD have been made.
        assertTrue(cdp.isCustodiedDenom(ATOM), "wired denom is custodied by default");

        // The predicate is not cosmetic: the promote actually routes funds.
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        assertTrue(clone != address(0), "position isolated with no registration call");
        assertEq(atomToken.balanceOf(clone), 100e18, "collateral sits in the clone");
        assertEq(atomToken.balanceOf(address(cdp)), 0, "and not in the shared pool");
    }

    /// @notice CASE 2 — THE OLD `CustodyConfigInvalid` INVARIANT, now
    ///         structural. A denom with no wired ERC20 is never custodied, so
    ///         the state that error rejected is unreachable rather than
    ///         guarded: nothing can mark it custodied, and no freeze probe can
    ///         be aimed at a token at `address(0)`.
    /// @dev    "Unreachable" is now literal. When this was an opt-in mapping
    ///         the invalid state was one owner call away and `setCustodiedDenom`
    ///         had to refuse it; with the predicate derived from `assetToken`
    ///         alone there is no call that names custody at all.
    function test_DefaultOn_UnwiredDenomIsNotCustodied() public {
        assertEq(address(cdp.assetToken(UNWIRED)), address(0), "no token wired");
        assertFalse(cdp.isCustodiedDenom(UNWIRED), "nothing to custody");
    }

    /// @notice CASE 3 — MONOTONICITY: `isCustodiedDenom` can go false → true
    ///         but NEVER true → false, because its one and only input
    ///         (`assetToken`) is create-once.
    /// @dev    THIS IS A CAPITAL-SAFETY PIN, not a config-hygiene pin. The
    ///         withdraw/close payout source is chosen from
    ///         `isCustodiedDenom(d)` at STEP 3 / STEP 6, BEFORE
    ///         `_reconcileCustody` runs at STEP 3.5 / STEP 6.5. A true → false
    ///         flip on a denom whose positions still held clone balances would
    ///         therefore pay the withdrawer out of the SHARED POOL while the
    ///         funds sat in the clone — reverting when the pool is short, and
    ///         paying out of OTHER positions' pooled balance when it is not
    ///         (the 2026-08-27 `closePosition` custody-routing bug class,
    ///         reached through config instead of code). The deleted
    ///         `setCustodyExempt` was the only thing that could produce that
    ///         flip. With it gone the hazard is closed BY CONSTRUCTION, and
    ///         `AssetTokenAlreadyWired` is the construction.
    ///
    ///         REGRESSION IF: a second `assetToken` writer appears, the
    ///         create-once guard is relaxed to allow a re-wire, an unset/delete
    ///         path is added, or any new conjunct that an owner or governance
    ///         can drive is re-introduced into the predicate. Then
    ///         `specs/CAPITAL_LOSS_SURFACE.md` CU-1 must be re-opened.
    function test_DefaultOn_CustodyPredicateIsMonotonic() public {
        assertTrue(cdp.isCustodiedDenom(ATOM), "custodied once the token is wired");

        // The single input is create-once, in BOTH directions that would
        // matter: you cannot repoint it, and you cannot clear it.
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.AssetTokenAlreadyWired.selector, ATOM));
        cdp.setAssetToken(ATOM, address(usdc));

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.AssetTokenAlreadyWired.selector, ATOM));
        cdp.setAssetToken(ATOM, address(0));

        assertTrue(cdp.isCustodiedDenom(ATOM), "still custodied - no path un-custodies a denom");
    }
}

/// @notice The POOLED, NO-CLONE-SOURCE suite. Its own contract because it needs
///         a fixture the base cannot express after the fact: a system where
///         `usdcCustodyImpl` was NEVER wired, so `_custodyMintable()` is false
///         and `_reconcileCustody`'s promote branch leaves every position
///         POOLED no matter how much collateral it holds.
/// @dev    WHY NOT JUST UNSET IT. `Cdp.setUsdcCustodyImpl` rejects
///         `address(0)` as of 2026-09-19: unsetting was the only way to reach
///         `_custodyMintable() == false` on a correctly-deployed system, and
///         allowing it let a LIVE misconfiguration hide behind the promote
///         branch's early return. Never wiring it is still expressible — and
///         is exactly the mis-deploy `_assertConformance` exists to make fatal.
///
///         SMALL ON PURPOSE (playbook T10): solc 0.8.28 ICEs with "Tag too
///         large for reserved space" when one test contract carries too many
///         cases, and `UsdcBlacklistAuction_RouteToBadDebtTest` is already
///         large.
contract UsdcBlacklistAuction_PooledNoCloneSourceTest is UsdcBlacklistAuctionBase {
    function _wiresCustodyImpl() internal pure override returns (bool) {
        return false;
    }

    /// @notice PINS: a POOLED frozen position routes into the bad-debt cascade
    ///         with NO clone to detach.
    /// @dev    REGRESSION IF: `routeFrozenToBadDebt` re-adds the
    ///         `clone == address(0) => NoUsdcCustody` requirement, or reverts to
    ///         the "every entry CUSTODIED and frozen" per-entry predicate. Both
    ///         wedge every pooled freeze with unwritable-off residual debt.
    ///
    ///         ALSO PINS, IN THE SAME BODY, THE RULING THAT A POOL BLACKLIST IS
    ///         NOT A POSITION FREEZE (owner ruling 2026-09-19). Blacklisting
    ///         the CDP's own address leaves this position reading HEALTHY. That
    ///         assertion is the load-bearing one: if it ever flips back to
    ///         true, one issuer action has just made every pooled position
    ///         auctionable at once.
    ///
    ///         SO HOW DOES A POOLED POSITION EVER READ FROZEN? Through
    ///         `observedFrozen`, and only through it — written by a real
    ///         seizure failure inside an engine-gated liquidation, which is
    ///         per-position evidence rather than a shared verdict. That is the
    ///         route this test takes, and it is the only one left.
    function test_RouteFrozenToBadDebt_PooledPositionWithNoClone() public {
        _ensureUsdcWired(address(usdc));

        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1e18));
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        cdp.withdraw(pid, _funds(ATOM, 1e18)); // USDC-only, pooled
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();

        assertEq(cdp.usdcCustodyOf(pid), address(0), "no clone source: the position stays pooled");
        assertEq(usdc.balanceOf(address(cdp)), 100e18, "funds sit in the shared pool");

        // The issuer freezes the POOL holder - the CDP itself.
        usdc.blacklist(address(cdp));
        assertFalse(
            cdp.isUsdcCloneBlacklisted(pid),
            "a pool blacklist is NOT a position freeze - one issuer action must not flip every pooled position"
        );

        // The only remaining route into a pooled freeze verdict: a real
        // engine-gated seizure that fails, planting `observedFrozen`.
        oracle.setPrice(USDC, 2e17); // 20 of collateral against 50 of debt: insolvent
        bytes32[] memory rd = new bytes32[](1);
        rd[0] = USDC;
        uint256[] memory ra = new uint256[](1);
        ra[0] = 100e18;
        mEngine.armResult(pid, ALICE, 0, false, rd, ra);
        mEngine.armFreezeDiscovery(address(cdp), USDC, 1e18);
        cdp.liquidate(pid, ALICE);

        assertTrue(cdp.observedFrozen(pid, USDC), "the engine's failed seizure recorded the freeze");
        assertTrue(cdp.isUsdcCloneBlacklisted(pid), "...and THAT is what makes a pooled position frozen");

        // NO EXPLICIT START: `liquidate`'s STEP 7 auto-handoff
        // (`contracts/Cdp.sol:2293-2295`) already opened the auction inside the
        // call above, so a second `startBlacklistAuction` here reverts
        // `BlacklistAuctionActive`. Assert the handoff instead — strictly MORE
        // than the explicit call proved, because it also pins that the POOLED
        // lane reaches the auction with no keeper follow-up (the handoff exists
        // precisely because a zero-face lot pays a keeper nothing). Same idiom
        // as `UsdcBlacklistAuction_CustodyAndLifecycleTest` (this file, ~:697-702)
        // and `test_Liquidate_AutoStartsBlacklistAuction` (~:847-853).
        (, address auctionClone, uint256 face,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "liquidate auto-started the blacklist auction for the pooled position");
        assertEq(auctionClone, address(0), "the pooled lot has NO clone to detach");
        assertEq(face, 0, "a pooled lot quotes zero face - it exists only to expire into bad debt");

        skip(uint256(auction.blacklistAuctionDuration()) + 1);

        uint256 reservedBefore = disco.reservedTotal();
        auction.concludeUnsoldBlacklistAuction(pid);

        // BOUND RESTORED (was the pre-rewrite assertion, narrowed to `> 0` when
        // this test moved suites). The cascade mocks all absorb NOTHING
        // (BL_Reserve, BL_Junior, BL_Senior returns `(0, amount)`), so the whole
        // residual reaches `BL_Disco.queueAuction` one-for-one; the engine was
        // armed with `repaid = 0` and the fee pull moved nothing (frozen), so
        // the full 50 CDT of principal plus accrued interest is still owed at
        // conclude time. `> 0` would pass on a single wei of write-off.
        assertGe(disco.reservedTotal() - reservedBefore, 50e18, "pooled debt written off");
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 0, "collateral accounting reversed");
        assertEq(cdp.positionDebt(pid), 0, "no debt left stranded");
    }
}

/// @notice NET-NEW COVERAGE for the three owner-ruled companions to default-on
///         custody (2026-09-19): the FROZEN-ONLY auction lot, deposits that
///         only ever need a CDP approval, and the refusal to let a pool
///         blacklist freeze a sub-floor position.
/// @dev    Deliberately a separate, SMALL contract (playbook T10).
contract UsdcBlacklistAuction_FrozenOnlyLotTest is UsdcBlacklistAuctionBase {
    /// @notice PINS ITEM 1: the lot is the frozen entry ONLY. The healthy
    ///         custodied entry stays on the position and its tokens are
    ///         evacuated back into the CDP's pool; only the frozen one leaves
    ///         with the container.
    /// @dev    REGRESSION IF: `quoteFrozenAuction` stops filtering on
    ///         `_isFrozenFor`, or the evacuation loop in
    ///         `extractFrozenCollateral` is dropped, or
    ///         `_removeFrozenCustodiedCollateral` goes back to removing every
    ///         custodied entry. Any one of those alone re-opens SCA-L6: under
    ///         default-on custody a single Circle blacklisting would put the
    ///         position's whole basket on a permissionless 99%-off block.
    function test_FrozenOnlyLot_HealthyCustodiedEntryStaysWithThePosition() public {
        _ensureUsdcWired(address(usdc));

        // ATOM (healthy, custodied) + USDC (about to be frozen, custodied).
        // BOTH approvals go to the CDP - see the deposit test below.
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 100e18));
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, ATOM, 50e18);
        vm.stopPrank();

        assertTrue(clone != address(0), "fixture: the position is isolated");
        assertEq(atomToken.balanceOf(clone), 100e18, "fixture: ATOM shares the clone");
        assertEq(usdc.balanceOf(clone), 100e18, "fixture: so does USDC");

        usdc.blacklist(clone);
        assertTrue(cdp.isCloneBlacklisted(pid, USDC), "USDC is frozen");
        assertFalse(cdp.isCloneBlacklisted(pid, ATOM), "ATOM is not");

        // THE QUOTE: frozen entry only, at oracle value.
        (address qClone, uint256 face,,) = cdp.quoteFrozenAuction(pid);
        assertEq(qClone, clone, "the container is still the clone");
        assertEq(face, 100e18, "lot = the 100 frozen USDC, NOT the 200 in the clone");

        auction.startBlacklistAuction(pid);
        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid, type(uint256).max);

        // THE DELIVERY: the same set the quote priced, and nothing else.
        assertEq(IPositionCustody(clone).owner(), BUYER, "the clone went to the buyer");
        assertEq(usdc.balanceOf(clone), 100e18, "the frozen USDC is immovable and travelled with it");
        assertEq(atomToken.balanceOf(clone), 0, "the healthy ATOM did NOT travel with it");
        assertEq(atomToken.balanceOf(address(cdp)), 100e18, "...it was evacuated into the CDP pool");

        // THE POSITION: keeps the healthy entry, loses only the frozen one.
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 1, "only the frozen entry was removed");
        (bytes32[] memory assets, uint256[] memory amounts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(assets[0], ATOM, "the healthy entry survives");
        assertEq(amounts[0], 100e18, "...at its full recorded amount");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "pointer cleared - the next action re-promotes");
    }

    /// @notice PINS ITEM 2: a SECOND deposit into an ALREADY-ISOLATED position
    ///         succeeds with ONLY a CDP approval. The depositor never has to
    ///         discover, or approve, the per-position clone address.
    /// @dev    REGRESSION IF: `Cdp.deposit` routes an isolated position's pull
    ///         back through `IPositionCustody.pullIn`, which does
    ///         `safeTransferFrom(from, THE CLONE)`. That is the integration
    ///         break that caused custody registration to be deferred in the
    ///         first place (commit 74b0c183); under default-on custody it would
    ///         hit every depositor on every top-up.
    function test_Deposit_SecondDepositNeedsOnlyACdpApproval() public {
        _ensureUsdcWired(address(usdc));

        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 100e18));
        vm.stopPrank();

        address clone = cdp.usdcCustodyOf(pid);
        assertTrue(clone != address(0), "fixture: the first deposit already isolated the position");

        // The ONLY approval this depositor ever grants. Nothing is approved to
        // the clone - assert that explicitly, so the test cannot pass by
        // accident if a fixture elsewhere starts pre-approving clones.
        vm.prank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        assertEq(usdc.allowance(ALICE, clone), 0, "the clone holds NO allowance");

        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));

        // Accounting credited, and the funds physically reached the clone.
        (bytes32[] memory assets, uint256[] memory amounts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(assets.length, 2, "both denoms are on the position");
        assertEq(amounts[1], 100e18, "the second deposit was credited in full");
        assertEq(usdc.balanceOf(clone), 100e18, "...and the CDP moved it into the clone internally");
        assertEq(usdc.balanceOf(address(cdp)), 0, "nothing was left stranded in the pool");
        assertEq(cdp.usdcCustodyOf(pid), clone, "same clone - no re-mint");
    }

    /// @notice PINS ITEM 3: blacklisting the CDP's own address does NOT freeze
    ///         a SUB-FLOOR (pooled) position.
    /// @dev    REGRESSION IF: `_isFrozenFor` re-adds the
    ///         `holder == address(0) => address(this)` fallback, or
    ///         `probeFrozen` falls back to probing the pool. Either makes ONE
    ///         issuer action against the CDP flip every sub-floor position to
    ///         auctionable at once - a shared verdict standing in for a
    ///         per-position one. The gap that widening was closing does not
    ///         matter: CUSTODY_VALUE_FLOOR ($5) sits below DEBT_MINIMUM
    ///         (100e18, ~$100), so only never-borrowed, non-liquidatable dust is ever
    ///         pooled. This duplicates
    ///         `CustodyFloorRecycling.test_Custody_SubFloorStaysPooled_BlacklistNoOp`
    ///         on the auction-side fixture on purpose: the ruling has to hold
    ///         on the path that can actually sell the collateral.
    function test_PoolBlacklist_DoesNotFreezeASubFloorPosition() public {
        _ensureUsdcWired(address(usdc));

        // $3 of USDC: below CUSTODY_VALUE_FLOOR, so it never leaves the pool.
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 3e18));
        vm.stopPrank();

        assertEq(cdp.usdcCustodyOf(pid), address(0), "sub-floor: no clone");
        assertEq(usdc.balanceOf(address(cdp)), 3e18, "sub-floor: funds are pooled");

        usdc.blacklist(address(cdp));

        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "pool blacklist does not freeze a pooled position");
        assertFalse(cdp.isCloneBlacklisted(pid, USDC), "pool blacklist does not freeze it per-denom");

        // And the keeper lever REFUSES rather than answering from the pool.
        vm.expectRevert(abi.encodeWithSelector(Cdp.NoProbeHolder.selector, pid, USDC));
        cdp.probeFrozen(pid, USDC);

        // The auction door stays shut, which is the consequence that matters.
        vm.expectRevert(abi.encodeWithSelector(Auction.CollateralNotFrozen.selector, pid));
        auction.startBlacklistAuction(pid);
    }
}

/// @notice The two guards that the 2026-09-19 tree asserts in prose but never
///         drove: the non-zero custody implementation, and the `observedFrozen`
///         flag leaving with the entry it was attached to.
/// @dev    SMALL ON PURPOSE (playbook T10): solc 0.8.28 ICEs with "Tag too
///         large for reserved space" when one test contract carries too many
///         cases, and the suites above are already large.
contract UsdcBlacklistAuction_CustodyGuardsTest is UsdcBlacklistAuctionBase {
    /// @notice PINS: `setUsdcCustodyImpl(address(0))` REVERTS.
    /// @dev    WHY THIS NEEDED A TEST. The guard is the SOLE reason
    ///         `_custodyMintable() == false` is argued unreachable on a live
    ///         system, and that argument is what lets `_reconcileCustody`'s
    ///         promote branch silently early-return instead of reverting:
    ///         unsetting the implementation was the one way to reach the
    ///         un-mintable state after a correct deploy, which would have left
    ///         an above-floor position POOLED and let a LIVE misconfiguration
    ///         hide behind a branch written to absorb a NEVER-configured one.
    ///         Nothing else in the suite calls this setter with zero, so
    ///         deleting the guard left the whole suite green — the argument was
    ///         load-bearing and unpinned.
    ///
    ///         REGRESSION IF: the `if (impl == address(0)) revert ZeroAddress();`
    ///         line is removed. The `expectRevert` flips, and with it the
    ///         reachability claim that CU-6 CAP (a) rests on.
    function test_SetUsdcCustodyImpl_RejectsZero() public {
        assertEq(cdp.usdcCustodyImpl(), address(custodyImpl), "fixture: the impl is wired");

        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        cdp.setUsdcCustodyImpl(address(0));

        assertEq(cdp.usdcCustodyImpl(), address(custodyImpl), "the refusal left the wire intact");

        // NOT a blanket freeze: a legitimate re-point to a different
        // implementation still works, so the guard rejects only the state that
        // breaks the reachability argument.
        PositionCustody replacement = new PositionCustody();
        vm.prank(OWNER);
        cdp.setUsdcCustodyImpl(address(replacement));
        assertEq(cdp.usdcCustodyImpl(), address(replacement), "a non-zero re-point is still allowed");

        // THE CONSEQUENCE THE GUARD BUYS: with an implementation always set,
        // the promote branch's `_custodyMintable()` early return cannot fire,
        // so an above-floor position is never silently left pooled.
        _ensureUsdcWired(address(usdc));
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 100e18));
        vm.stopPrank();
        assertTrue(cdp.usdcCustodyOf(pid) != address(0), "above-floor position is ISOLATED, never left pooled");
    }

    /// @notice PINS: after a blacklist auction sells a denom, a LATER deposit
    ///         of that same denom is ordinary collateral — not an instantly
    ///         auctionable lot.
    /// @dev    THE BUG THIS CLOSES. `observedFrozen` is per-(position, denom)
    ///         and STICKY, and `_isFrozenFor` short-circuits on it BEFORE it
    ///         derives a holder, so the flag is a freeze verdict with no live
    ///         evidence behind it anywhere. `extractFrozenCollateral` removes
    ///         the entry but used to leave the flag; the only two clears —
    ///         `withdraw`'s self-heal and `probeFrozen`'s symmetric clear —
    ///         both require the denom to still be ON the position, so neither
    ///         reaches a denom that has just been sold out of it.
    ///
    ///         WHY IT BECAME THE NORMAL CASE. Before the frozen-only lot,
    ///         settlement stripped every custodied entry, so a sold position
    ///         rarely came back. Now the position SURVIVES the sale holding its
    ///         healthy entries, so "sold, then re-deposits" is the ordinary
    ///         lifecycle — and every single one of those would have
    ///         manufactured a stale flag and handed a permissionless caller a
    ///         99%-off Dutch auction over untouched collateral.
    ///
    ///         REGRESSION IF: the `delete observedFrozen` inside
    ///         `_removeFrozenCustodiedCollateral` is dropped. The
    ///         `CollateralNotFrozen` expectation below flips to a successful
    ///         `startBlacklistAuction`.
    function test_AfterSale_RedepositIsNotAuctionableWithoutFreshEvidence() public {
        // An UNKNOWN-ABI issuer, so the freeze exists ONLY as the recorded
        // flag — which is exactly the state the stale flag is made of.
        MockGhostFreezeToken ghost = new MockGhostFreezeToken("Ghost USD", "gUSD");
        _useIssuerToken(address(ghost), ALICE, 1_000_000e18);
        (uint256 pid, address clone) = _openCustodiedWith(ALICE, address(ghost), 100e18, 10e18);

        ghost.setFrozenHolder(clone, true);
        vm.prank(GRIEFER);
        assertTrue(cdp.probeFrozen(pid, USDC), "fixture: the keeper lever records the unknown-ABI freeze");
        assertTrue(cdp.observedFrozen(pid, USDC), "fixture: the sticky flag is set");

        assertEq(ghost.balanceOf(clone), 100e18, "PRE-SETTLE: the frozen gUSD is in the clone");
        assertEq(atomToken.balanceOf(clone), 10e18, "PRE-SETTLE: the healthy ATOM shares it");

        auction.startBlacklistAuction(pid);
        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid, type(uint256).max);

        // THE FLAG LEFT WITH THE ENTRY.
        assertFalse(cdp.observedFrozen(pid, USDC), "the sale cleared the flag with the entry it removed");
        assertFalse(cdp.isCloneBlacklisted(pid, USDC), "...so the position reads healthy on that denom");

        // A re-deposit of the SAME denom is ordinary collateral. The issuer has
        // frozen nothing new; the old clone belongs to the buyer.
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(USDC, 50e18));
        address fresh = cdp.usdcCustodyOf(pid);
        assertTrue(fresh != address(0), "the position re-promoted into a clone");
        assertTrue(fresh != clone, "...a FRESH one, not the container the buyer owns");
        assertEq(ghost.balanceOf(fresh), 50e18, "the re-deposit physically landed in it");
        assertFalse(cdp.isPositionCollateralFrozen(pid), "NO live evidence anywhere: the position is healthy");

        vm.expectRevert(abi.encodeWithSelector(Auction.CollateralNotFrozen.selector, pid));
        auction.startBlacklistAuction(pid);

        // AND DETECTION IS NOT BROKEN: a genuinely new freeze on the NEW holder
        // is still found. The clear narrows the verdict to live evidence; it
        // does not remove the evidence channel.
        ghost.setFrozenHolder(fresh, true);
        vm.prank(GRIEFER);
        assertTrue(cdp.probeFrozen(pid, USDC), "a real new freeze is still detectable");
        assertTrue(cdp.isPositionCollateralFrozen(pid), "...and re-arms the auction door");
    }
}

/// @notice POC PR24-TREASURY (owner decision pending —
///         docs/OWNER-DECISIONS-2026-10-29.md §4). Asserts the CURRENT
///         behaviour: with `protocolTreasury` unset (DeployFullSystem never
///         calls `Cdp.setProtocolTreasury`) and Cdp ownership renounced, the
///         unsold-auction terminal reverts at `PositionCustody.detach(0)`
///         (`Cdp.sol:5036` falls back to `owner == address(0)`). The frozen
///         position can then never be routed to bad debt. WILL FLIP when the
///         treasury is wired (deploy) or the fallback is changed.
contract UsdcBlacklistAuction_TreasuryUnsetPocTest is UsdcBlacklistAuctionBase {
    function test_POC_PR24_UnsetTreasuryAfterRenounceBricksBadDebtRoute() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);

        // Deploy-script state: treasury never set, then ownership renounced.
        vm.startPrank(OWNER);
        cdp.setProtocolTreasury(address(0));
        cdp.renounceOwnership();
        vm.stopPrank();
        assertEq(cdp.owner(), address(0), "owner renounced");
        assertEq(cdp.protocolTreasury(), address(0), "treasury unset");

        usdc.blacklist(clone);
        auction.startBlacklistAuction(pid);
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);

        // CURRENT: the terminal reverts ZeroAddress from the clone's detach.
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        auction.concludeUnsoldBlacklistAuction(pid);

        // And nothing can fix it post-renounce: setProtocolTreasury is onlyOwner.
        vm.prank(OWNER);
        vm.expectRevert();
        cdp.setProtocolTreasury(TREASURY);
    }
}
