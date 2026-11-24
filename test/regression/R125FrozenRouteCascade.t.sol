// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView
} from "../../contracts/interfaces/IPhaseD.sol";
import {UsdcBlacklistAuctionBase} from "../UsdcBlacklistAuction.t.sol";

/// @dev Stand-in for the junior tranche (`Transmuter.absorbFromJunior`). It
///      absorbs all it is asked for and records the amount per asset. The
///      contracts under test are the Cdp, the LtvDisco and the Auction, and
///      those are real. The real Transmuter on this cascade step is covered
///      by `test/regression/BadDebtDenomMiskey.t.sol` and `test/Cdp.t.sol`.
contract R125Junior is ITransmuterJuniorAbsorber, ITransmuterTrancheView {
    mapping(bytes32 => uint256) public asked;

    function trancheTotalStaked(bytes32) external pure returns (uint256) {
        return 0;
    }

    function absorbFromJunior(bytes32 asset, uint256 amount) external returns (uint256) {
        asked[asset] += amount;
        return amount;
    }
}

contract R125Senior is ITransmuterSeniorAbsorber {
    mapping(bytes32 => uint256) public asked;

    function absorbFromSenior(bytes32 asset, uint256 amount) external returns (uint256, uint256) {
        asked[asset] += amount;
        return (amount, 0);
    }
}

/// @dev The fixture of the R125 suite: the REAL Cdp, Auction, custody clone
///      and LtvDisco, with the two recording tranche sinks. It is abstract so
///      that another regression file (R137) can build on the same real
///      contracts without running the R125 tests a second time. Q101: the
///      members were moved here verbatim from `R125FrozenRouteCascadeTest`.
abstract contract R125FrozenRouteFixture is UsdcBlacklistAuctionBase {
    LtvDisco internal realDisco;
    MembraneToken internal mbrn;
    R125Junior internal junior;
    R125Senior internal senior;

    address internal constant STAKER = address(0x57A1);

    /// @dev The Cdp of this suite is wired to a REAL LtvDisco and to the two
    ///      recording tranche sinks. Called from the base `setUp`.
    function _badDebtSinks(address, address, address) internal override returns (address, address, address) {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 0,
            maxManagementFee: 25e16
        });
        realDisco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        junior = new R125Junior();
        senior = new R125Senior();

        vm.startPrank(OWNER);
        address[] memory noQuotes;
        realDisco.initialize(
            address(0), address(auction), address(cdp), address(0), address(0), address(0), address(0), address(0),
            noQuotes, address(0xDEC), address(0), address(0)
        );
        // The Auction's MBRN sale is opened by the Disco and sells its MBRN.
        auction.initialize(address(cdp), address(0), address(realDisco), address(realDisco), address(0));
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        mbrn.mint(STAKER, 1_000_000e18);
        vm.stopPrank();
        vm.prank(STAKER);
        mbrn.approve(address(realDisco), type(uint256).max);
        return (address(realDisco), address(junior), address(senior));
    }

    function _stakeUnderUsdc(uint256 amount) internal {
        vm.prank(STAKER);
        realDisco.submitDeposit(USDC, 50, amount, address(0), address(0));
    }

    /// @dev Open a USDC-only position, borrow, freeze it and let its blacklist
    ///      auction run out. Returns the debt on the books just before the
    ///      write-off.
    function _frozenUnsold(address user, uint256 usdcAmt, uint256 borrow) internal returns (uint256 pid) {
        address clone;
        (pid, clone) = _openUsdcPosition(user, usdcAmt, true);
        vm.prank(user);
        cdp.increaseDebt(pid, USDC, borrow);
        usdc.blacklist(clone);
        auction.startBlacklistAuction(pid);
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);
    }

    function _reserved(bytes32 asset) internal view returns (uint256 reservedCdt) {
        (,,,, reservedCdt,) = realDisco.assetAuction(asset);
    }
}

/// @title  R125_FrozenRouteCascade
/// @notice Board defect R125 (found in Q94 by code reading). When a blacklist
///         auction ends unsold, `Cdp.routeFrozenToBadDebt` writes the
///         position's debt off. It called `LtvDisco.queueAuction` directly,
///         with no `try`, and ignored the answer. Run on the real contracts,
///         that is three harms:
///           1. The Disco reserves at most the MBRN staked under the asset.
///              The debt above that was offered to nobody. With no stake
///              under the asset the whole debt left the books and the CDT
///              stayed in circulation with nothing behind it.
///           2. With ANY stake under the asset the write-off reverted. The
///              Disco opens its MBRN sale by calling `Auction.startMBRNSale`,
///              and the Auction was already inside its own
///              `concludeUnsoldBlacklistAuction` (`nonReentrant`). The mock
///              Disco of the older suites never called back, so no test saw
///              it. The frozen position could never be written off.
///           3. While the asset already had an active MBRN sale the call
///              reverted too (`AuctionAlreadyActive`).
///         A liquidation's bad debt takes the whole waterfall
///         (`Cdp._absorbBadDebt`): reserve, Disco revenue, Disco auction,
///         junior, senior. Each step sits in a `try` and passes the rest on.
///         The specification says the frozen terminal "routes to the bad-debt
///         cascade" (`specs/FROZEN_COLLATERAL.md`). The fix makes it do so,
///         and lets the Disco open its sale from inside that call.
///
///         REAL Cdp, REAL Auction, REAL LtvDisco, REAL custody clone. Only the
///         two tranche sinks are recording stand-ins.
///
///         CLASS DETECTOR (N1): `_assertWrittenOffDebtHasAnAbsorber`. After a
///         write-off, the amounts the waterfall sinks took sum to the debt
///         that left the books. This suite must stay green.
contract R125FrozenRouteCascadeTest is R125FrozenRouteFixture {
    /// @dev The class detector. TWO-SIDED (N10).
    ///      Attacker direction: a borrower whose collateral is frozen gains
    ///      when its debt leaves the books and NO sink takes it. The CDT it
    ///      borrowed stays in circulation and nobody pays. So the sinks must
    ///      take at least the principal. The other direction: the sinks must
    ///      not take more than the debt (principal plus the interest accrued
    ///      over the auction), or lenders pay for debt that did not exist.
    function _assertWrittenOffDebtHasAnAbsorber(uint256 absorbed, uint256 principal) internal pure {
        assertGe(absorbed, principal, "debt left the books and no waterfall sink took it");
        assertLe(absorbed, principal + principal / 100, "the sinks took more than the debt");
    }

    /// INSTANCE REGRESSION 1. No MBRN is staked under USDC. A frozen position
    /// owes 50 CDT. Red before the fix: the debt left the books and no sink
    /// was asked for anything.
    function test_R125_frozenRoute_noDiscoStake_theDebtReachesTheTranches() public {
        uint256 pid = _frozenUnsold(ALICE, 100e18, 50e18);

        auction.concludeUnsoldBlacklistAuction(pid);

        assertEq(cdp.positionDebt(pid), 0, "the debt left the books");
        assertEq(_reserved(USDC), 0, "the Disco holds no stake to reserve");
        _assertWrittenOffDebtHasAnAbsorber(junior.asked(USDC) + senior.asked(USDC), 50e18);
    }

    /// INSTANCE REGRESSION 2. 20 MBRN is staked under USDC. The Disco reserves
    /// 20 and opens its MBRN sale. The other 30 reaches the next sink.
    /// Red before the fix: `ReentrancyGuardReentrantCall()`.
    function test_R125_frozenRoute_debtAboveTheDiscoStake_reachesTheNextSink() public {
        _stakeUnderUsdc(20e18);
        uint256 pid = _frozenUnsold(ALICE, 100e18, 50e18);

        auction.concludeUnsoldBlacklistAuction(pid);

        assertEq(cdp.positionDebt(pid), 0, "the debt left the books");
        assertEq(_reserved(USDC), 20e18, "the Disco reserved what is staked under the asset");
        assertTrue(realDisco.isAssetFrozen(USDC), "the Disco's stake under the asset is frozen for the sale");
        assertTrue(auction.mbrnSaleActive(), "the Auction's MBRN sale is open");
        assertGe(junior.asked(USDC), 30e18, "the debt above the Disco stake reached the junior sink");
        _assertWrittenOffDebtHasAnAbsorber(_reserved(USDC) + junior.asked(USDC) + senior.asked(USDC), 50e18);
    }

    /// INSTANCE REGRESSION 3. Enough stake: the Disco reserves the whole debt
    /// and the tranche sinks are asked for nothing.
    /// Red before the fix: `ReentrancyGuardReentrantCall()`.
    function test_R125_frozenRoute_enoughDiscoStake_theDiscoTakesItAll() public {
        _stakeUnderUsdc(1_000e18);
        uint256 pid = _frozenUnsold(ALICE, 100e18, 50e18);

        auction.concludeUnsoldBlacklistAuction(pid);

        assertEq(cdp.positionDebt(pid), 0, "the debt left the books");
        assertTrue(auction.mbrnSaleActive(), "the Auction's MBRN sale is open");
        _assertWrittenOffDebtHasAnAbsorber(_reserved(USDC), 50e18);
        assertEq(junior.asked(USDC), 0, "nothing was left for the junior sink");
        assertEq(senior.asked(USDC), 0, "nothing was left for the senior sink");
    }

    /// INSTANCE REGRESSION 4. The asset already has an active MBRN sale (from
    /// a first frozen position). A second frozen position must still be
    /// written off, and its debt goes to the next sink.
    function test_R125_frozenRoute_activeMbrnSaleOnTheAsset_doesNotBlockTheWriteOff() public {
        _stakeUnderUsdc(1_000e18);
        uint256 pidA = _frozenUnsold(ALICE, 100e18, 50e18);
        auction.concludeUnsoldBlacklistAuction(pidA);
        assertTrue(realDisco.isAssetFrozen(USDC), "the first write-off opened an MBRN sale on USDC");
        uint256 reservedA = _reserved(USDC);
        assertEq(junior.asked(USDC), 0, "the Disco took the whole first debt");

        uint256 pidB = _frozenUnsold(BOB, 100e18, 40e18);
        auction.concludeUnsoldBlacklistAuction(pidB);

        assertEq(cdp.positionDebt(pidB), 0, "the second position was written off");
        assertEq(_reserved(USDC), reservedA, "the open sale was not touched");
        // The Disco could take nothing more, so the whole second debt went on.
        _assertWrittenOffDebtHasAnAbsorber(junior.asked(USDC) + senior.asked(USDC), 40e18);
    }
}
