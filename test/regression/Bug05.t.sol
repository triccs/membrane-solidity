// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../../contracts/LtvDisco.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title  _RecordingAuction
/// @notice Mock that records every `startMBRNSale` invocation. The
///         double-count regression check asserts the count is 1, not 2,
///         per `queueAuction` call.
contract _RecordingAuction is IAuctionForLtvDisco {
    uint256 public callCount;
    uint256 public lastMaxCdt;
    bytes32 public lastAsset;
    uint256 public lastAllocation;

    function startMBRNSale(uint256 maxCdt, bytes32 asset, uint256 mbrnAllocation) external {
        ++callCount;
        lastMaxCdt = maxCdt;
        lastAsset = asset;
        lastAllocation = mbrnAllocation;
    }
}

/// @title  Bug05_StartMBRNSaleInflightDoubleCount
/// @notice Regression for the bad-debt-flow `Msg_Auction_StartMBRNSale`
///         in-flight double-count bug.
///
///         In `specs/quint/compositions/bad_debt_flow.qnt:74-84`, an early
///         draft of `in_flight_bd` summed the bad-debt-bearing payload of
///         `Msg_Auction_StartMBRNSale` AS WELL AS the disco-pending-bad-debt
///         entry the message was about to create. The same wei was therefore
///         counted in two sinks at once, breaking the conservation
///         identity. The fix excludes `Msg_Auction_StartMBRNSale` from the
///         in-flight aggregate (the bad debt it names is still in
///         `DI::pending_bad_debt`).
///
///         The Solidity port collapses the queue into synchronous calls:
///         `LtvDisco.queueAuction(asset, residual)` snapshots the MBRN-
///         under-asset pool, mutates `assetAuction[asset]` (the Disco-side
///         sink), and synchronously fires `Auction.startMBRNSale` exactly
///         once. The analogous bug shape would be either (a) firing
///         `startMBRNSale` more than once per `queueAuction` call, OR (b)
///         allowing `reservedCdt` to exceed the snapshot — both put the
///         same wei into two sinks. Post-fix property: `reservedCdt
///         == min(residual, mbrn_under_asset_snapshot[asset])` AND exactly
///         one `startMBRNSale` call fires per `queueAuction`.
///
///         Rust commit hash: pre-port composition-time fix (commit
///         message in `specs/quint/compositions/bad_debt_flow.qnt:71-76`:
///         "Msg_Auction_StartMBRNSale is a request-to-start; the bad debt it
///         names is still in DI::pending_bad_debt").
contract Bug05_StartMBRNSaleInflightDoubleCount is Test {
    LtvDisco internal disco;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;
    _RecordingAuction internal auction;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP_ADDR = address(0xCDDDDD);
    address internal constant ALICE = address(0xA1);

    bytes32 internal constant ATOM = bytes32("uatom");

    function setUp() public {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        auction = new _RecordingAuction();

        vm.startPrank(OWNER);
        // Phase O Stream 3.A — fold cross-organ setters into `initialize`.
        {
            address[] memory emptyQuotes;
            disco.initialize(
                address(0), address(auction), CDP_ADDR, address(0), address(0), address(0),
                address(0), address(0), emptyQuotes, address(0), address(0), address(0)
            );
        }
        // Mint and seed a deposit so the snapshot is non-zero.
        bytes32 minter = mbrn.MINTER_ROLE();
        mbrn.grantRole(minter, OWNER);
        mbrn.mint(ALICE, 1_000e18);
        vm.stopPrank();

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 0, 200e18, address(0), address(0), address(0));
    }

    /// @notice Forward witness — `queueAuction` clamps `reservedCdt` to the
    ///         snapshot and fires `startMBRNSale` exactly once. The Quint
    ///         double-count bug would have allowed a second message — i.e.
    ///         a second call — and inflated `reservedCdt` past the snapshot.
    function test_queueAuction_FiresStartMBRNSaleExactlyOnce() public {
        uint256 residual = 500e18; // larger than the 200e18 snapshot
        vm.prank(CDP_ADDR);
        uint256 reservedCdt = disco.queueAuction(ATOM, residual);

        // Conservation: reservedCdt is bounded by the snapshot.
        assertEq(reservedCdt, 200e18, "reservedCdt must clamp at snapshot");

        // Bug #5 forward witness: exactly one StartMBRNSale call fired.
        assertEq(auction.callCount(), 1, "Bug #5: StartMBRNSale must fire exactly once per queueAuction");
        assertEq(auction.lastAsset(), ATOM);
        assertEq(auction.lastMaxCdt(), reservedCdt);
        assertEq(auction.lastAllocation(), reservedCdt);
    }

    /// @notice The asset's auction state is set ONCE per queueAuction; a
    ///         second call without intervening `clearBadDebtFreeze` reverts
    ///         (no second StartMBRNSale, no second snapshot, no double-count).
    function test_queueAuction_SecondCallReverts_NoDoubleCount() public {
        vm.prank(CDP_ADDR);
        disco.queueAuction(ATOM, 100e18);
        assertEq(auction.callCount(), 1);

        // Second call must revert with AuctionAlreadyActive.
        vm.prank(CDP_ADDR);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AuctionAlreadyActive.selector, ATOM));
        disco.queueAuction(ATOM, 50e18);

        // Auction call counter unchanged — no second StartMBRNSale fired.
        assertEq(auction.callCount(), 1, "Bug #5: a second StartMBRNSale must not fire");
    }

    /// @notice When the snapshot is zero (no MBRN under the asset), no
    ///         StartMBRNSale fires — the cascade flow-through value is zero
    ///         and the entire residual passes to step 3. The Quint
    ///         double-count bug would still have queued an empty StartMBRNSale.
    function test_queueAuction_ZeroSnapshot_NoStartMBRNSale() public {
        bytes32 OTHER = bytes32("other");
        vm.prank(CDP_ADDR);
        uint256 reservedCdt = disco.queueAuction(OTHER, 1_000);
        assertEq(reservedCdt, 0);
        assertEq(auction.callCount(), 0, "Bug #5: empty StartMBRNSale must not fire");
    }
}
