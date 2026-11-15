// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {ISynchronousTerminal4626} from "../contracts/interfaces/ISynchronousTerminal4626.sol";
import {SynchronousTerminal4626} from "../contracts/vaults/SynchronousTerminal4626.sol";
import {SynchronousTerminal4626Factory} from "../contracts/vaults/SynchronousTerminal4626Factory.sol";

interface ISADCallbackObserver {
    function capture(uint8 stage) external;
}

contract SADAsset is ERC20 {
    ISADCallbackObserver public observer;
    address public terminal;
    address public venue;
    address public taxedSender;
    bool public callbacksEnabled;

    constructor() ERC20("Derivation terminal asset", "DTA") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function configureCallbacks(ISADCallbackObserver observer_, address terminal_, address venue_) external {
        observer = observer_;
        terminal = terminal_;
        venue = venue_;
    }

    function setCallbacksEnabled(bool enabled) external {
        callbacksEnabled = enabled;
    }

    function setTaxedSender(address sender) external {
        taxedSender = sender;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from == taxedSender && from != address(0) && to != address(0) && amount != 0) {
            super._update(from, to, amount - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, amount);
        }

        if (!callbacksEnabled || from == address(0) || to == address(0)) return;
        if (to == terminal && from != venue) {
            observer.capture(1); // payer -> terminal ingress
        } else if (from == terminal && to == venue) {
            observer.capture(2); // terminal -> venue ingress
        } else if (to == terminal && from == venue) {
            observer.capture(5); // venue -> terminal withdrawal delivery
        } else if (from == terminal) {
            observer.capture(6); // terminal -> final receiver delivery
        }
    }
}

contract SADTwoAssetsPerShareVenue is ERC20 {
    IERC20 public immutable underlying;
    ISADCallbackObserver public observer;
    bool public callbacksEnabled;
    bool public shortWithdraw;
    bool public zeroRedeem;
    bool public zeroMint;

    constructor(IERC20 underlying_) ERC20("Derivation venue share", "DVS") {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function configureObserver(ISADCallbackObserver observer_) external {
        observer = observer_;
    }

    function setCallbacksEnabled(bool enabled) external {
        callbacksEnabled = enabled;
    }

    function setShortWithdraw(bool enabled) external {
        shortWithdraw = enabled;
    }

    function setZeroRedeem(bool enabled) external {
        zeroRedeem = enabled;
    }

    function setZeroMint(bool enabled) external {
        zeroMint = enabled;
    }

    function donateShares(address to, uint256 shares) external {
        _mint(to, shares);
    }

    function destroyShares(address from, uint256 shares) external {
        _burn(from, shares);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        underlying.transferFrom(msg.sender, address(this), assets);
        shares = zeroMint ? 0 : assets / 2;
        if (shares != 0) _mint(receiver, shares);
        if (callbacksEnabled) observer.capture(3); // after venue-share ingress, before terminal accounting
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        shares = (assets + 1) / 2;
        _burn(owner, shares);
        if (callbacksEnabled) observer.capture(4); // after venue-share burn, before terminal accounting
        underlying.transfer(receiver, shortWithdraw ? assets - 1 : assets);
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        _burn(owner, shares);
        if (callbacksEnabled) observer.capture(4);
        assets = zeroRedeem ? 0 : shares * 2;
        if (assets != 0) underlying.transfer(receiver, assets);
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        return zeroRedeem ? 0 : balanceOf(owner) * 2;
    }

    function convertToShares(uint256 assets) external pure returns (uint256) {
        return assets / 2;
    }

    function previewDeposit(uint256 assets) external pure returns (uint256) {
        return assets / 2;
    }

    function previewWithdraw(uint256 assets) external pure returns (uint256) {
        return (assets + 1) / 2;
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return zeroRedeem ? 0 : shares * 2;
    }
}

contract SADCallbackObserver is ISADCallbackObserver {
    struct Snapshot {
        uint8 stage;
        uint256 authenticated;
        uint256 supply;
        uint256 beneficiaryBalance;
        uint256 physicalVenueShares;
        uint256 terminalAssetBalance;
    }

    ISynchronousTerminal4626 public immutable terminal;
    IERC20 public immutable venueShare;
    IERC20 public immutable asset;
    address public immutable beneficiary;
    address public immutable venue;
    Snapshot[] private _snapshots;

    error UnauthorizedCallback(address caller);

    constructor(
        ISynchronousTerminal4626 terminal_,
        IERC20 venueShare_,
        IERC20 asset_,
        address beneficiary_,
        address venue_
    ) {
        terminal = terminal_;
        venueShare = venueShare_;
        asset = asset_;
        beneficiary = beneficiary_;
        venue = venue_;
    }

    function capture(uint8 stage) external {
        if (msg.sender != address(asset) && msg.sender != venue) revert UnauthorizedCallback(msg.sender);
        _snapshots.push(
            Snapshot({
                stage: stage,
                authenticated: terminal.authenticatedInnerShares(),
                supply: terminal.totalSupply(),
                beneficiaryBalance: terminal.balanceOf(beneficiary),
                physicalVenueShares: venueShare.balanceOf(address(terminal)),
                terminalAssetBalance: asset.balanceOf(address(terminal))
            })
        );
    }

    function reset() external {
        delete _snapshots;
    }

    function snapshotCount() external view returns (uint256) {
        return _snapshots.length;
    }

    function snapshotAt(uint256 index) external view returns (Snapshot memory) {
        return _snapshots[index];
    }
}

/// @notice Post-edit proof that `authenticatedInnerShares` remains derivable from measured venue-share deltas.
/// @dev The ghost oracle starts at zero and changes only by venue `balanceOf(terminal)` before/after deltas
///      measured around successful deposit, withdraw, and redeem calls. It never reads total supply, the getter,
///      or the total physical venue balance to initialize or update ghost rights. Factory provenance remains pinned
///      by `SynchronousTerminal4626FamilyTest`; this proof uses that production factory without duplicating it.
contract SynchronousAuthenticatedSharesDerivationEquivalenceTest is Test {
    bytes32 private constant FAMILY_ID = keccak256("synchronous-authenticated-shares-derivation-proof");
    uint64 private constant FAMILY_VERSION = 1;

    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);
    address private constant CAROL = address(0xCA401);

    bytes32 private constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 private constant DEPOSIT_TOPIC = keccak256("Deposit(address,address,uint256,uint256)");
    bytes32 private constant WITHDRAW_TOPIC = keccak256("Withdraw(address,address,address,uint256,uint256)");
    uint256 private constant TOTAL_SUPPLY_SLOT = 2;
    uint256 private constant REMOVED_AUTHENTICATED_INNER_SHARES_SLOT = 5;
    uint8 private constant OP_SSTORE = 0x55;
    uint8 private constant OP_LOG3 = 0xa3;

    SADAsset private asset;
    SADTwoAssetsPerShareVenue private venue;
    SynchronousTerminal4626Factory private factory;
    SynchronousTerminal4626 private terminal;
    SADCallbackObserver private observer;

    uint256 private ghostSupply;
    mapping(address account => uint256 shares) private ghostBalance;

    function setUp() public {
        asset = new SADAsset();
        venue = new SADTwoAssetsPerShareVenue(asset);
        factory = new SynchronousTerminal4626Factory(FAMILY_ID, FAMILY_VERSION);
        terminal = SynchronousTerminal4626(factory.createTerminal(address(venue), address(asset)));
        observer = new SADCallbackObserver(terminal, venue, asset, BOB, address(venue));
        asset.configureCallbacks(observer, address(terminal), address(venue));
        venue.configureObserver(observer);

        asset.mint(ALICE, 1000e18);
        vm.prank(ALICE);
        asset.approve(address(terminal), type(uint256).max);

        _assertRightsEqualGhost();
    }

    function test_SelectorAndRawAbiAreExactAtZeroNonzeroZero() public {
        bytes4 selector = bytes4(keccak256("authenticatedInnerShares()"));
        assertEq(selector, ISynchronousTerminal4626.authenticatedInnerShares.selector);
        assertNotEq(selector, bytes4(keccak256("authenticatedInnerShare()")), "negative selector control");
        _assertRawAuthenticated(selector, 0);

        _deposit(ALICE, BOB, 20e18);
        _assertRawAuthenticated(selector, 10e18);

        _redeem(BOB, CAROL, ghostBalance[BOB]);
        _assertRawAuthenticated(selector, 0);
    }

    function test_DistinctPayerDonationsAndThirdPartyExitsUseOnlyOperationDeltas() public {
        assertEq(venue.previewDeposit(20e18), 10e18, "venue is deliberately non-1:1");
        _deposit(ALICE, BOB, 20e18);

        asset.mint(address(terminal), 17e18);
        venue.donateShares(address(terminal), 9e18);
        _assertRightsEqualGhost();
        assertEq(ghostSupply, 10e18, "donations never enter the ghost oracle");
        assertEq(venue.balanceOf(address(terminal)), 19e18, "physical total includes inert surplus");

        _deposit(ALICE, BOB, 12e18);
        assertEq(ghostSupply, 16e18, "only the six-share operation delta counts");
        assertEq(venue.balanceOf(address(terminal)), 25e18, "surplus remains physically visible");

        _withdraw(BOB, CAROL, 8e18);
        assertEq(ghostBalance[BOB], 12e18, "owner rights burn despite third-party receiver");
        _redeem(BOB, CAROL, ghostBalance[BOB]);

        assertEq(ghostSupply, 0);
        assertEq(asset.balanceOf(CAROL), 32e18, "receiver gets exact withdraw plus redeem assets");
        assertEq(asset.balanceOf(address(terminal)), 17e18, "raw terminal donation remains inert");
        assertEq(venue.balanceOf(address(terminal)), 9e18, "inner-share donation remains inert");
    }

    function test_CallbackReadsAndTerminalEventOrderingMatchCommitBoundaries() public {
        asset.setCallbacksEnabled(true);
        venue.setCallbacksEnabled(true);

        vm.recordLogs();
        _deposit(ALICE, BOB, 20e18);
        Vm.Log[] memory depositLogs = vm.getRecordedLogs();
        _assertDepositEventOrder(depositLogs, 20e18, 10e18);

        assertEq(observer.snapshotCount(), 3, "three deposit callback boundaries");
        _assertSnapshot(0, 1, 0, 0, 0, 0, 20e18);
        _assertSnapshot(1, 2, 0, 0, 0, 0, 0);
        _assertSnapshot(2, 3, 0, 0, 0, 10e18, 0);

        observer.reset();
        vm.recordLogs();
        _withdraw(BOB, CAROL, 4e18);
        Vm.Log[] memory withdrawLogs = vm.getRecordedLogs();
        _assertWithdrawEventOrder(withdrawLogs, 4e18, 2e18);

        assertEq(observer.snapshotCount(), 3, "three withdrawal callback boundaries");
        _assertSnapshot(0, 4, 10e18, 10e18, 10e18, 8e18, 0);
        _assertSnapshot(1, 5, 10e18, 10e18, 10e18, 8e18, 4e18);
        _assertSnapshot(2, 6, 8e18, 8e18, 8e18, 8e18, 0);

        observer.reset();
        vm.recordLogs();
        _redeem(BOB, CAROL, 8e18);
        Vm.Log[] memory redeemLogs = vm.getRecordedLogs();
        _assertWithdrawEventOrder(redeemLogs, 16e18, 8e18);

        assertEq(observer.snapshotCount(), 3, "three redeem callback boundaries");
        _assertSnapshot(0, 4, 8e18, 8e18, 8e18, 0, 0);
        _assertSnapshot(1, 5, 8e18, 8e18, 8e18, 0, 16e18);
        _assertSnapshot(2, 6, 0, 0, 0, 0, 0);
    }

    function test_SupplyWritePrecedesTransferEventAndRemovedMirrorSlotIsNeverWritten() public {
        // Foundry only initializes the debug tracer at -vvv or above. Normal
        // suite runs skip this trace-only assertion; the pinned derivation and
        // mutation commands set the flag and run at -vvv.
        if (!vm.envOr("SYNCHRONOUS_AUTH_ORDER_TRACE", false)) return;

        vm.startDebugTraceRecording();
        _deposit(ALICE, BOB, 20e18);
        Vm.DebugStep[] memory depositTrace = vm.stopAndReturnDebugTraceRecording();
        _assertSupplyWritePrecedesFirstTerminalLogAndRemovedSlotIsUntouched(depositTrace, "deposit");

        vm.startDebugTraceRecording();
        _withdraw(BOB, CAROL, 4e18);
        Vm.DebugStep[] memory withdrawTrace = vm.stopAndReturnDebugTraceRecording();
        _assertSupplyWritePrecedesFirstTerminalLogAndRemovedSlotIsUntouched(withdrawTrace, "withdraw");

        vm.startDebugTraceRecording();
        _redeem(BOB, CAROL, ghostBalance[BOB]);
        Vm.DebugStep[] memory redeemTrace = vm.stopAndReturnDebugTraceRecording();
        _assertSupplyWritePrecedesFirstTerminalLogAndRemovedSlotIsUntouched(redeemTrace, "redeem");
    }

    function test_ZeroOutputFullRedeemRetiresEveryGhostRight() public {
        _deposit(ALICE, BOB, 20e18);
        venue.setZeroRedeem(true);
        uint256 carolBefore = asset.balanceOf(CAROL);

        vm.recordLogs();
        uint256 received = _redeem(BOB, CAROL, ghostBalance[BOB]);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(received, 0);
        _assertWithdrawEventOrder(logs, 0, 10e18);
        assertEq(asset.balanceOf(CAROL), carolBefore, "zero-output exit transfers no asset");
        assertEq(ghostSupply, 0);
        assertEq(venue.balanceOf(address(terminal)), 0, "all authenticated venue rights retire");
    }

    function test_PhysicalBackingLossPreservesRightsEqualityAndClosesValuePaths() public {
        _deposit(ALICE, BOB, 20e18);
        venue.destroyShares(address(terminal), 1e18);

        _assertRightsEqualGhost();
        assertEq(ghostSupply, 10e18);
        assertEq(venue.balanceOf(address(terminal)), 9e18, "physical backing is below rights");
        assertEq(terminal.maxDeposit(BOB), 0);
        assertEq(terminal.maxWithdraw(BOB), 0);
        assertEq(terminal.maxRedeem(BOB), 0);

        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.totalAssets();
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.convertToAssets(1e18);
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.previewWithdraw(2e18);

        vm.prank(ALICE);
        vm.expectRevert(SynchronousTerminal4626.IssuanceClosed.selector);
        terminal.deposit(2e18, BOB);
        vm.prank(BOB);
        vm.expectRevert();
        terminal.withdraw(2e18, CAROL, BOB);
        vm.prank(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(SynchronousTerminal4626.InsufficientAuthenticatedBacking.selector, 9e18, 10e18)
        );
        terminal.redeem(1e18, CAROL, BOB);

        _assertRightsEqualGhost();
    }

    function test_FaultsRollbackDespiteDonatedMaskingSurplus() public {
        _deposit(ALICE, BOB, 20e18);
        asset.mint(address(terminal), 100e18);

        venue.setShortWithdraw(true);
        uint256 venueSharesBefore = venue.balanceOf(address(terminal));
        uint256 terminalAssetsBefore = asset.balanceOf(address(terminal));
        uint256 venueAssetsBefore = asset.balanceOf(address(venue));
        vm.prank(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(SynchronousTerminal4626.InvalidTerminalAssetDelta.selector, 4e18, 4e18 - 1)
        );
        terminal.withdraw(4e18, CAROL, BOB);
        _assertRollbackState(venueSharesBefore, terminalAssetsBefore, venueAssetsBefore, 0);

        venue.setShortWithdraw(false);
        asset.setTaxedSender(address(terminal));
        vm.prank(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(SynchronousTerminal4626.InvalidTerminalAssetDelta.selector, 4e18, 4e18 - 1)
        );
        terminal.withdraw(4e18, CAROL, BOB);
        _assertRollbackState(venueSharesBefore, terminalAssetsBefore, venueAssetsBefore, 0);
        asset.setTaxedSender(address(0));

        venue.donateShares(address(terminal), 5e18);
        venue.setZeroMint(true);
        venueSharesBefore = venue.balanceOf(address(terminal));
        terminalAssetsBefore = asset.balanceOf(address(terminal));
        venueAssetsBefore = asset.balanceOf(address(venue));
        uint256 aliceAssetsBefore = asset.balanceOf(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                SynchronousTerminal4626.InvalidInnerShareDelta.selector, type(uint256).max, uint256(0)
            )
        );
        terminal.deposit(4e18, BOB);
        _assertRollbackState(venueSharesBefore, terminalAssetsBefore, venueAssetsBefore, 0);
        assertEq(asset.balanceOf(ALICE), aliceAssetsBefore, "zero-mint ingress rolls payer back");
    }

    function _deposit(address payer, address beneficiary, uint256 assets) private returns (uint256 delta) {
        uint256 physicalBefore = venue.balanceOf(address(terminal));
        vm.prank(payer);
        uint256 returned = terminal.deposit(assets, beneficiary);
        uint256 physicalAfter = venue.balanceOf(address(terminal));
        delta = physicalAfter - physicalBefore;
        assertGt(delta, 0, "successful deposit must add venue shares");
        assertEq(returned, delta, "deposit return matches measured venue delta");

        ghostSupply += delta;
        ghostBalance[beneficiary] += delta;
        _assertRightsEqualGhost();
    }

    function _withdraw(address owner, address receiver, uint256 assets) private returns (uint256 delta) {
        uint256 physicalBefore = venue.balanceOf(address(terminal));
        uint256 receiverBefore = asset.balanceOf(receiver);
        vm.prank(owner);
        uint256 returned = terminal.withdraw(assets, receiver, owner);
        uint256 physicalAfter = venue.balanceOf(address(terminal));
        delta = physicalBefore - physicalAfter;
        assertGt(delta, 0, "successful withdraw must retire venue shares");
        assertEq(returned, delta, "withdraw return matches measured venue delta");
        assertEq(asset.balanceOf(receiver) - receiverBefore, assets, "withdraw receiver asset effect");

        ghostSupply -= delta;
        ghostBalance[owner] -= delta;
        _assertRightsEqualGhost();
    }

    function _redeem(address owner, address receiver, uint256 shares) private returns (uint256 assets) {
        uint256 physicalBefore = venue.balanceOf(address(terminal));
        uint256 receiverBefore = asset.balanceOf(receiver);
        vm.prank(owner);
        assets = terminal.redeem(shares, receiver, owner);
        uint256 physicalAfter = venue.balanceOf(address(terminal));
        uint256 delta = physicalBefore - physicalAfter;
        assertEq(delta, shares, "redeem retires exactly the measured venue delta");
        assertEq(asset.balanceOf(receiver) - receiverBefore, assets, "redeem receiver asset effect");

        ghostSupply -= delta;
        ghostBalance[owner] -= delta;
        _assertRightsEqualGhost();
    }

    function _assertRightsEqualGhost() private view {
        assertEq(terminal.totalSupply(), ghostSupply, "totalSupply independently equals ghost supply");
        assertEq(
            terminal.authenticatedInnerShares(), ghostSupply, "authenticated getter independently equals ghost supply"
        );
        assertEq(terminal.balanceOf(ALICE), ghostBalance[ALICE], "ALICE balance independently equals ghost");
        assertEq(terminal.balanceOf(BOB), ghostBalance[BOB], "BOB balance independently equals ghost");
        assertEq(terminal.balanceOf(CAROL), ghostBalance[CAROL], "CAROL balance independently equals ghost");
    }

    function _assertRawAuthenticated(bytes4 selector, uint256 expected) private view {
        (bool ok, bytes memory data) = address(terminal).staticcall(abi.encodeWithSelector(selector));
        assertTrue(ok, "raw authenticated getter call succeeds");
        assertEq(data.length, 32, "raw authenticated getter returns exactly one ABI word");
        assertEq(abi.decode(data, (uint256)), expected, "raw authenticated getter value");
    }

    function _assertSnapshot(
        uint256 index,
        uint8 stage,
        uint256 authenticated,
        uint256 supply,
        uint256 beneficiaryBalance,
        uint256 physical,
        uint256 terminalAssets
    ) private view {
        SADCallbackObserver.Snapshot memory value = observer.snapshotAt(index);
        assertEq(value.stage, stage, "callback stage");
        assertEq(value.authenticated, authenticated, "callback authenticated getter");
        assertEq(value.supply, supply, "callback total supply");
        assertEq(value.beneficiaryBalance, beneficiaryBalance, "callback beneficiary balance");
        assertEq(value.physicalVenueShares, physical, "callback physical venue shares");
        assertEq(value.terminalAssetBalance, terminalAssets, "callback terminal asset balance");
    }

    function _assertDepositEventOrder(Vm.Log[] memory logs, uint256 assets, uint256 shares) private {
        uint256 seen;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(terminal)) continue;
            if (seen == 0) {
                assertEq(logs[i].topics[0], TRANSFER_TOPIC, "deposit mints before announcement");
                assertEq(logs[i].topics[1], bytes32(0), "deposit mint source");
                assertEq(logs[i].topics[2], _topic(BOB), "deposit mint beneficiary");
                assertEq(abi.decode(logs[i].data, (uint256)), shares, "deposit mint amount");
            } else if (seen == 1) {
                assertEq(logs[i].topics[0], DEPOSIT_TOPIC, "deposit announcement follows mint");
                assertEq(logs[i].topics[1], _topic(ALICE), "deposit payer topic");
                assertEq(logs[i].topics[2], _topic(BOB), "deposit beneficiary topic");
                (uint256 loggedAssets, uint256 loggedShares) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(loggedAssets, assets);
                assertEq(loggedShares, shares);
            } else {
                fail("unexpected extra terminal deposit log");
            }
            ++seen;
        }
        assertEq(seen, 2, "terminal deposit emits exactly Transfer then Deposit");
    }

    function _assertWithdrawEventOrder(Vm.Log[] memory logs, uint256 assets, uint256 shares) private {
        uint256 seen;
        uint256 burnIndex = type(uint256).max;
        uint256 deliveryIndex = type(uint256).max;
        uint256 withdrawIndex = type(uint256).max;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(asset) && logs[i].topics.length == 3 && logs[i].topics[0] == TRANSFER_TOPIC
                    && logs[i].topics[1] == _topic(address(terminal)) && logs[i].topics[2] == _topic(CAROL)
                    && abi.decode(logs[i].data, (uint256)) == assets
            ) {
                deliveryIndex = i;
            }
            if (logs[i].emitter != address(terminal)) continue;
            if (seen == 0) {
                burnIndex = i;
                assertEq(logs[i].topics[0], TRANSFER_TOPIC, "withdraw burns before announcement");
                assertEq(logs[i].topics[1], _topic(BOB), "withdraw burn owner");
                assertEq(logs[i].topics[2], bytes32(0), "withdraw burn destination");
                assertEq(abi.decode(logs[i].data, (uint256)), shares, "withdraw burn amount");
            } else if (seen == 1) {
                withdrawIndex = i;
                assertEq(logs[i].topics[0], WITHDRAW_TOPIC, "withdraw announcement follows burn and delivery");
                assertEq(logs[i].topics[1], _topic(BOB), "withdraw caller topic");
                assertEq(logs[i].topics[2], _topic(CAROL), "withdraw receiver topic");
                assertEq(logs[i].topics[3], _topic(BOB), "withdraw owner topic");
                (uint256 loggedAssets, uint256 loggedShares) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(loggedAssets, assets);
                assertEq(loggedShares, shares);
            } else {
                fail("unexpected extra terminal withdraw log");
            }
            ++seen;
        }
        assertEq(seen, 2, "terminal withdraw emits exactly Transfer then Withdraw");
        if (assets == 0) {
            assertEq(deliveryIndex, type(uint256).max, "zero-output redeem has no terminal-asset delivery");
            assertLt(burnIndex, withdrawIndex, "zero-output outer burn precedes Withdraw");
        } else {
            assertLt(burnIndex, deliveryIndex, "outer burn precedes terminal-asset delivery");
            assertLt(deliveryIndex, withdrawIndex, "terminal-asset delivery precedes Withdraw");
        }
    }

    function _assertRollbackState(
        uint256 venueSharesBefore,
        uint256 terminalAssetsBefore,
        uint256 venueAssetsBefore,
        uint256 carolAssetsBefore
    ) private view {
        assertEq(venue.balanceOf(address(terminal)), venueSharesBefore, "venue-share movement rolls back");
        assertEq(asset.balanceOf(address(terminal)), terminalAssetsBefore, "terminal assets roll back");
        assertEq(asset.balanceOf(address(venue)), venueAssetsBefore, "venue assets roll back");
        assertEq(asset.balanceOf(CAROL), carolAssetsBefore, "recipient assets roll back");
        _assertRightsEqualGhost();
    }

    function _assertSupplyWritePrecedesFirstTerminalLogAndRemovedSlotIsUntouched(
        Vm.DebugStep[] memory trace,
        string memory operation
    ) private view {
        uint256 supplyWriteIndex = type(uint256).max;
        uint256 firstTerminalLogIndex = type(uint256).max;
        for (uint256 i = 0; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length >= 1) {
                assertNotEq(
                    step.stack[0],
                    REMOVED_AUTHENTICATED_INNER_SHARES_SLOT,
                    string.concat(operation, " removed mirror slot untouched")
                );
                if (supplyWriteIndex == type(uint256).max && step.stack[0] == TOTAL_SUPPLY_SLOT) {
                    supplyWriteIndex = i;
                }
            }
            if (firstTerminalLogIndex == type(uint256).max && step.opcode == OP_LOG3) {
                firstTerminalLogIndex = i;
            }
        }
        assertNotEq(supplyWriteIndex, type(uint256).max, string.concat(operation, " supply SSTORE observed"));
        assertNotEq(firstTerminalLogIndex, type(uint256).max, string.concat(operation, " terminal LOG3 observed"));
        assertLt(supplyWriteIndex, firstTerminalLogIndex, string.concat(operation, " supply precedes Transfer"));
    }

    function _topic(address account) private pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }
}
