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

    // PROPOSAL D4-narrow: optional MID-CASCADE oracle move, so a test can prove
    // that what STEP 7 hands the blacklist auction is the LIVE price and not a
    // pre-cascade snapshot. INERT unless `armPriceMove` is called.
    BL_Oracle internal _pmOracle;
    bytes32 internal _pmDenom;
    uint256 internal _pmPrice;

    function armPriceMove(address oracle_, bytes32 denom, uint256 newPrice) external {
        _pmOracle = BL_Oracle(oracle_);
        _pmDenom = denom;
        _pmPrice = newPrice;
    }

    function liquidate(uint256 pid, address) external {
        liquidateCalled = true;
        lastLiquidatedPid = pid;
        if (_fdCdp != address(0)) {
            Cdp(_fdCdp).pullFee(pid, _rOwner, _fdDenom, _fdAmount, address(this));
        }
        if (_pmPrice != 0) _pmOracle.setPrice(_pmDenom, _pmPrice);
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

contract UsdcBlacklistAuctionTest is Test {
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
        cp.liqFee = 5e16;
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

        vm.startPrank(OWNER);
        cdp.initialize(
            address(auction),
            address(mEngine),
            address(disco),
            address(oracle),
            address(mReserve),
            address(mJunior),
            address(mSenior)
        );
        cdp.registerSupplyCap(ATOM, 10_000_000e18);
        cdp.registerSupplyCap(USDC, 10_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setAssetToken(USDC, address(usdc));
        // USDC blacklist isolation wiring.
        cdp.setUsdcCustodyImpl(address(custodyImpl));
        cdp.setCustodiedDenom(USDC, true);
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
        vm.prank(OWNER);
        cdp.setAssetToken(USDC, token);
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
        vm.startPrank(user);
        pid = cdp.deposit(0, user, _funds(ATOM, atomSeed == 0 ? 1e18 : atomSeed));
        IERC20(token).approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, user, _funds(USDC, amt));
        clone = cdp.usdcCustodyOf(pid);
        if (atomSeed == 0) cdp.withdraw(pid, _funds(ATOM, 1e18));
        vm.stopPrank();
    }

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
        auction.settleBlacklistAuction(pid);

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

    // ============================================================
    // Liquidation freeze-awareness
    // ============================================================

    function test_Liquidate_RegularFirst_LeavesFrozenResidualForAuction() public {
        // 10 ATOM + 100 USDC backing 50 debt: at-risk once USDC is valued at 0.
        // Liquidation runs the engine over the NON-frozen ATOM first (bypassing
        // the frozen USDC) and leaves the position OPEN holding only the frozen
        // USDC + residual debt — to be resolved by the auction next.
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
        (,,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "liquidate auto-started the blacklist auction");
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);
        // 3) unsold → bad debt + USDC to protocol
        uint256 reservedBefore = disco.reservedTotal();
        auction.concludeUnsoldBlacklistAuction(pid);
        assertGt(disco.reservedTotal() - reservedBefore, 0, "residual debt routed to cascade");
        assertEq(IPositionCustody(clone).owner(), TREASURY, "frozen USDC to protocol");
    }

    function test_Pipeline_LiquidateThenAuctionSold() public {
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
        (,,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "liquidate auto-started the blacklist auction");

        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid); // buyer pays, repays residual debt
        assertEq(cdp.positionDebt(pid), 0, "residual debt repaid by auction proceeds");
        assertEq(IPositionCustody(clone).owner(), BUYER, "frozen USDC to buyer");
    }

    function test_Liquidate_SolventAtZero_NotLiquidatable() public {
        // 100 ATOM + 100 USDC backing 50 debt — ATOM alone covers it even with
        // USDC valued at 0, so the protocol isn't at risk: not liquidatable.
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

    // ============================================================
    // A — STEP 4.4 mid-cascade freeze re-read
    // ============================================================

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
        (address qClone, uint256 faceValue,) = cdp.quoteFrozenAuction(pid);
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
    // B — zero-face-value auction escape
    // ============================================================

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
        (, uint256 faceValue,) = cdp.quoteFrozenAuction(pid);
        assertEq(faceValue, 0, "zero-face lot");
    }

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
        (,, uint256 face,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "zero-face auction opened");
        assertEq(face, 0, "recorded face value is zero");

        // Anti-giveaway: it can never be settled, at any price point.
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid);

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
    function test_Auction_ZeroFaceValue_CanNeverBeSettled() public {
        (uint256 pid,) = _stageDestroyedBalance();
        auction.startBlacklistAuction(pid);
        (,,,, , uint64 endTime,) = auction.blacklistAuctions(pid);

        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid);

        // Mid-decay (the discount has ticked well past the 3% opener).
        skip(auction.blacklistAuctionDuration() / 2);
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid);

        // Final tick before expiry — maximum discount, still refused.
        skip(endTime - block.timestamp);
        assertEq(block.timestamp, endTime, "sitting on the last settleable second");
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid);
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
    function test_RouteFrozenToBadDebt_PooledPositionWithNoClone() public {
        vm.prank(OWNER);
        cdp.setCustodiedDenom(USDC, false); // pooled: funds stay in the CDP

        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1e18));
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        cdp.withdraw(pid, _funds(ATOM, 1e18)); // USDC-only, pooled
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();

        assertEq(cdp.usdcCustodyOf(pid), address(0), "no clone exists for a pooled denom");
        assertEq(usdc.balanceOf(address(cdp)), 100e18, "funds sit in the shared pool");

        // The issuer freezes the POOL holder — the CDP itself.
        usdc.blacklist(address(cdp));
        assertTrue(cdp.isUsdcCloneBlacklisted(pid), "pooled entry reads frozen");

        auction.startBlacklistAuction(pid);
        skip(auction.blacklistAuctionDuration() + 1);

        uint256 reservedBefore = disco.reservedTotal();
        auction.concludeUnsoldBlacklistAuction(pid);

        assertGe(disco.reservedTotal() - reservedBefore, 50e18, "pooled debt written off");
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 0, "collateral accounting reversed");
        assertEq(cdp.positionDebt(pid), 0, "no debt left stranded");
    }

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
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        (,,,,,, bool liveBefore) = auction.blacklistAuctions(pid);
        assertFalse(liveBefore, "no auction before the liquidation");

        _armEngineSeizesAtom(pid, 100e18, 10e18);
        cdp.liquidate(pid, ALICE); // ONE call, no follow-up

        (uint256 srcPid, address auctionClone, uint256 face,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "liquidate handed the frozen lot straight to the auction");
        assertEq(srcPid, pid, "auction keyed on the liquidated position");
        assertEq(auctionClone, clone, "auction holds the position's clone");
        assertEq(face, 100e18, "face value quoted at oracle price");
    }

    /// @notice PINS (PROPOSAL D4-narrow): STEP 7 quotes the frozen lot at the
    ///         LIVE oracle price, never at the pre-cascade snapshot the
    ///         transient price memo holds.
    /// @dev    The lot has to contain a NON-frozen custodied entry for the two
    ///         designs to differ: on the frozen lane STEP 2b resolves through
    ///         `_liquidationPrices`, which prices the FROZEN denom 0, and a 0 is
    ///         never memoised. So this makes ATOM custodied too — it lands in
    ///         the same clone, is priced (and memoised) at $1.00 at STEP 2b,
    ///         and then halves while the engine runs.
    ///         REGRESSION IF: the memo survives past STEP 4.1, or is served to a
    ///         caller other than the engine. On D4-as-built (`c7e7f6d8`) the memo
    ///         is still open across `startBlacklistAuction`, so the auction
    ///         records the ATOM leg at the stale $1.00 and the lot is written in
    ///         at 110e18 instead of 105e18.
    function test_D4Narrow_BlacklistAuctionQuote_UsesTheLivePrice() public {
        vm.prank(OWNER);
        cdp.setCustodiedDenom(ATOM, true);

        vm.startPrank(ALICE);
        // The ATOM deposit is now the one that mints the clone (STEP 2.5
        // promote), so the LATER USDC deposit transfers straight into it and
        // needs the clone — not the CDP — as the approved spender.
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        address clone = cdp.usdcCustodyOf(pid);
        usdc.approve(address(cdp), type(uint256).max);
        usdc.approve(clone, type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone); // frozen at STEP 2.5, so USDC prices 0 at STEP 2b

        // ATOM halves mid-cascade. Both entries survive the partial settlement.
        mEngine.armPriceMove(address(oracle), ATOM, 5e17);
        bytes32[] memory rd = new bytes32[](2);
        rd[0] = ATOM;
        rd[1] = USDC;
        uint256[] memory ra = new uint256[](2);
        ra[0] = 10e18;
        ra[1] = 100e18;
        mEngine.armResult(pid, ALICE, 0, false, rd, ra);

        cdp.liquidate(pid, ALICE);

        (,, uint256 face,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "STEP 7 handed the frozen lot to the auction");
        assertEq(usdc.balanceOf(clone), 100e18, "USDC leg intact");
        assertEq(atomToken.balanceOf(clone), 10e18, "ATOM leg intact in the same clone");
        assertEq(face, 100e18 + 5e18, "lot quoted at the LIVE $0.50 ATOM");
        assertTrue(face != 100e18 + 10e18, "NOT the $1.00 the memo held at STEP 2b");
    }

    /// @notice PINS: STEP 7's try/catch is load-bearing — a `startBlacklistAuction`
    ///         that always reverts must cost the auction one block, never the
    ///         liquidation.
    /// @dev    REGRESSION IF: the try/catch is dropped (or the auction organ is
    ///         called unguarded). An unwired, mid-upgrade or already-active
    ///         auction would then brick `liquidate` for every frozen position —
    ///         exactly the positions the protocol most needs to close.
    function test_Liquidate_SucceedsWhenAutoStartReverts() public {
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
        (,,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "retry opens the auction the handoff missed");
    }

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
