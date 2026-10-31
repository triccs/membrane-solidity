// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "../contracts/vaults/CuratorIncentiveFacet.sol";
import {KeeperExecutionReserveLedger} from "../contracts/vaults/KeeperExecutionReserveLedger.sol";
import {KeeperExecutionReserveEscrow} from "../contracts/vaults/KeeperExecutionReserveEscrow.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract ReserveCustodyToken is ERC20 {
    uint8 private immutable _nativeDecimals;
    uint8 public mode;
    address public callbackTarget;
    bytes public callbackData;
    bool public callbackSucceeded;
    bytes public callbackReturnData;

    constructor(uint8 decimals_) ERC20("Reserve paired token", "RPAIR") {
        _nativeDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) { return _nativeDecimals; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
    function setMode(uint8 next) external { mode = next; }
    function setCallback(address target, bytes calldata data) external {
        callbackTarget = target;
        callbackData = data;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (mode == 1) return false;
        if (mode == 2 && value != 0) value -= 1;
        if (mode == 3 && value != 0) {
            _transfer(msg.sender, to, value - 1);
            _burn(msg.sender, 1);
            return true;
        }
        return super.transfer(to, value);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (mode == 1) return false;
        if (mode == 2 && value != 0) value -= 1;
        if (mode == 3 && value != 0) {
            _spendAllowance(from, msg.sender, value);
            _transfer(from, to, value - 1);
            _burn(from, 1);
        } else {
            super.transferFrom(from, to, value);
        }
        if (callbackTarget != address(0)) {
            address target = callbackTarget;
            callbackTarget = address(0); // One shot: an unguarded nested transfer must not recurse.
            (callbackSucceeded, callbackReturnData) = target.call(callbackData);
        }
        return true;
    }
}

contract ReserveCustodyTransmuterIdentity {
    address public pairedAsset;
    uint8 public immutable pairedAssetDecimals;
    uint256 public immutable pairedScale;

    constructor(address token, uint8 decimals_) {
        pairedAsset = token;
        pairedAssetDecimals = decimals_;
        pairedScale = 10 ** uint256(decimals_ > 18 ? decimals_ - 18 : 18 - decimals_);
    }

    function setPairedAsset(address token) external { pairedAsset = token; }
}

contract ReserveCustodyRegistry {
    address public immutable transmuter;
    address public immutable curatorAllocator;

    constructor(address transmuter_, address allocator_) {
        transmuter = transmuter_;
        curatorAllocator = allocator_;
    }

    function trackedAum(address) external pure returns (uint256) { return 0; }
}

contract ReserveCustodyDepositRouter {
    function depositFor(CuratorVault vault, ReserveCustodyToken token, address receiver, uint256 amount)
        external
        returns (uint256 shares)
    {
        token.approve(address(vault), amount);
        shares = vault.deposit(amount, receiver);
    }
}

contract ReserveCustodyCuratorCallback {
    function accept(CuratorVault vault) external { vault.acceptCurator(); }
    function clear(CuratorVault vault) external { vault.setCurator(address(0)); }
}

contract KeeperReserveCustodyTest is Test {
    struct Fixture {
        CuratorVault vault;
        KeeperExecutionReserveLedger ledger;
        KeeperExecutionReserveEscrow escrow;
        ReserveCustodyToken paired;
        ReserveCustodyTransmuterIdentity transmuter;
    }

    address private constant OWNER = address(0xA11CE);
    address private constant ALICE = address(0xA1);
    address private constant BOB = address(0xB0);
    address private constant SPONSOR = address(0x5150);
    address private constant STRANGER = address(0xBAD);
    uint256 private _salt;
    CuratorVaultFactory private factory;
    ReserveCustodyToken private cdt;

    function setUp() public {
        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        cdt = new ReserveCustodyToken(18);
        vm.warp(1 days);
    }

    function _deploy(uint8 decimals_, bool cdtVault) private returns (Fixture memory f) {
        return _deployWithAllocator(decimals_, cdtVault, address(0));
    }

    function _deployWithAllocator(uint8 decimals_, bool cdtVault, address allocator)
        private
        returns (Fixture memory f)
    {
        f.paired = new ReserveCustodyToken(decimals_);
        f.transmuter = new ReserveCustodyTransmuterIdentity(address(f.paired), decimals_);
        ReserveCustodyRegistry registry = new ReserveCustodyRegistry(address(f.transmuter), allocator);
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: cdtVault ? address(cdt) : address(f.paired),
            name: "Reserve custody vault",
            symbol: "rcv",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: cdtVault ? address(0) : address(f.transmuter),
            revenueDistributor: address(0xD157),
            timelock: 1 days,
            bufferTargetWad: 0
        });
        f.vault = CuratorVault(factory.createCuratorVault(p, bytes32(++_salt)));
        f.ledger = KeeperExecutionReserveLedger(factory.keeperExecutionReserveLedgerOf(address(f.vault)));
        assertEq(factory.keeperExecutionReserveEscrowOf(address(f.vault)), address(0));
    }

    function _accept(Fixture memory f, address who) private {
        if (f.vault.curator() == address(0)) vm.prank(OWNER);
        else vm.prank(f.vault.curator());
        f.vault.setCurator(who);
        vm.prank(who);
        f.vault.acceptCurator();
    }

    function _fund(Fixture memory f, address who, uint256 amount) private returns (bytes32 id) {
        f.paired.mint(who, amount);
        vm.prank(who);
        f.paired.approve(address(f.vault), amount);
        vm.prank(who);
        id = f.vault.contributeKeeperReserve(amount);
    }

    function test_RealFactoryCustodyAcrossCdtAndPairedVaultsAndDecimals() public {
        for (uint8 i; i < 3; ++i) {
            uint8 decimals_ = i == 0 ? 6 : (i == 1 ? 8 : 18);
            Fixture memory f = _deploy(decimals_, i == 0);
            vm.prank(SPONSOR);
            vm.expectRevert(CuratorIncentiveFacet.KeeperReserveNoActiveCurator.selector);
            f.vault.contributeKeeperReserve(1);
            _accept(f, ALICE);
            uint256 amount = 100 * (10 ** uint256(decimals_));
            uint256 navBefore = f.vault.totalAssets();
            uint256 maxBefore = f.vault.maxWithdraw(ALICE);
            uint256 bufferBefore = f.vault.cdtBufferLedger();
            uint256 feeBefore = f.vault.feeBufferLedger();
            uint256 aumBefore = f.vault.lastSettledAssets();
            bytes32 id = _fund(f, SPONSOR, amount);
            f.escrow = KeeperExecutionReserveEscrow(factory.keeperExecutionReserveEscrowOf(address(f.vault)));
            assertEq(f.ledger.contributionFacts(id), keccak256(abi.encode(SPONSOR, uint256(0), amount)));
            assertEq(f.ledger.contributedBy(SPONSOR), amount);
            assertEq(f.ledger.tenureShares(0), amount);
            assertEq(f.paired.balanceOf(address(f.escrow)), amount);
            assertEq(f.vault.totalAssets(), navBefore);
            assertEq(f.vault.maxWithdraw(ALICE), maxBefore);
            assertEq(f.vault.cdtBufferLedger(), bufferBefore);
            assertEq(f.vault.feeBufferLedger(), feeBefore);
            assertEq(f.vault.lastSettledAssets(), aumBefore);
            assertEq(f.vault.depositPrincipal(ALICE), 0);
            assertEq(f.vault.idleLedger(), 0);
            f.paired.mint(address(f.escrow), amount);
            assertEq(f.ledger.availableNative(), amount, "donation minted ledger credit");
            vm.prank(SPONSOR);
            vm.expectRevert(
                abi.encodeWithSelector(CuratorIncentiveFacet.KeeperReserveNotTenureOwner.selector, 0, SPONSOR)
            );
            f.vault.requestKeeperReserveWithdrawal(0, amount);
            vm.prank(ALICE);
            f.vault.requestKeeperReserveWithdrawal(0, amount);
            (, uint64 requestedAt) = f.ledger.withdrawalRequest(0);
            vm.warp(uint256(requestedAt) + 14 days);
            assertEq(vm.getBlockTimestamp(), uint256(requestedAt) + 14 days);
            vm.prank(ALICE);
            bytes32 withdrawalId = f.vault.executeKeeperReserveWithdrawal(0, amount);
            assertTrue(withdrawalId != bytes32(0), "withdrawal operation ID is zero");
            (uint256 withdrawnAmount, bool processed) = f.ledger.withdrawalFacts(withdrawalId);
            assertEq(withdrawnAmount, amount);
            assertTrue(processed);
            assertEq(f.paired.balanceOf(ALICE), amount);
            assertEq(f.paired.balanceOf(address(f.escrow)), amount, "donation was withdrawn");
        }
    }

    /// @dev Exercises the full supported native-decimal range with real
    ///      factory/ledger/carry/escrow/vault contracts. Raw native amounts
    ///      avoid whole-token scaling overflow near 77 decimals.
    function testFuzz_ReserveRoundTripPreservesSegregation(
        uint8 decimalsInput,
        uint96 amountInput,
        uint96 donationInput,
        bool cdtVault
    ) public {
        uint8 decimals_ = uint8(bound(decimalsInput, 0, 77));
        uint256 amount = bound(uint256(amountInput), 1, type(uint96).max);
        uint256 donation = uint256(donationInput);
        Fixture memory f = _deploy(decimals_, cdtVault);
        _accept(f, ALICE);
        uint256 navBefore = f.vault.totalAssets();
        uint256 maxBefore = f.vault.maxWithdraw(ALICE);
        uint256 bufferBefore = f.vault.cdtBufferLedger();
        uint256 feeBefore = f.vault.feeBufferLedger();
        uint256 aumBefore = f.vault.lastSettledAssets();
        _fund(f, SPONSOR, amount);
        address escrow = factory.keeperExecutionReserveEscrowOf(address(f.vault));
        f.paired.mint(escrow, donation);
        assertEq(f.paired.balanceOf(escrow), amount + donation);
        assertEq(f.ledger.availableNative(), amount);
        vm.prank(ALICE);
        f.vault.requestKeeperReserveWithdrawal(0, amount);
        vm.warp(block.timestamp + 14 days);
        vm.prank(ALICE);
        f.vault.executeKeeperReserveWithdrawal(0, amount);
        assertEq(f.paired.balanceOf(ALICE), amount);
        assertEq(f.paired.balanceOf(escrow), donation);
        assertEq(f.ledger.availableNative(), 0);
        assertEq(f.ledger.totalShares(), 0);
        assertEq(f.ledger.totalWithdrawnNative(), amount);
        assertEq(f.vault.totalAssets(), navBefore);
        assertEq(f.vault.maxWithdraw(ALICE), maxBefore);
        assertEq(f.vault.cdtBufferLedger(), bufferBefore);
        assertEq(f.vault.feeBufferLedger(), feeBefore);
        assertEq(f.vault.lastSettledAssets(), aumBefore);
        assertEq(f.vault.depositPrincipal(ALICE), 0);
    }

    function test_ReserveCustodyLeavesExistingVaultPrincipalAndNavUntouched() public {
        ReserveCustodyDepositRouter router = new ReserveCustodyDepositRouter();
        Fixture memory f = _deployWithAllocator(6, true, address(router));
        _accept(f, ALICE);
        cdt.mint(address(router), 50e18);
        router.depositFor(f.vault, cdt, ALICE, 50e18);
        uint256 navBefore = f.vault.totalAssets();
        uint256 maxBefore = f.vault.maxWithdraw(ALICE);
        uint256 principalBefore = f.vault.depositPrincipal(ALICE);
        uint256 idleBefore = f.vault.idleLedger();
        uint256 baselineBefore = f.vault.lastSettledAssets();
        uint256 feeBefore = f.vault.feeBufferLedger();
        uint256 bufferBefore = f.vault.cdtBufferLedger();
        assertGt(navBefore, 0);
        assertGt(maxBefore, 0);
        assertGt(principalBefore, 0);
        _fund(f, SPONSOR, 100e6);
        assertEq(f.vault.totalAssets(), navBefore);
        assertEq(f.vault.maxWithdraw(ALICE), maxBefore);
        assertEq(f.vault.depositPrincipal(ALICE), principalBefore);
        assertEq(f.vault.idleLedger(), idleBefore);
        assertEq(f.vault.lastSettledAssets(), baselineBefore);
        assertEq(f.vault.feeBufferLedger(), feeBefore);
        assertEq(f.vault.cdtBufferLedger(), bufferBefore);
        vm.prank(ALICE);
        f.vault.requestKeeperReserveWithdrawal(0, 100e6);
        vm.warp(block.timestamp + 14 days);
        vm.prank(ALICE);
        f.vault.executeKeeperReserveWithdrawal(0, 100e6);
        assertEq(f.vault.totalAssets(), navBefore);
        assertEq(f.vault.maxWithdraw(ALICE), maxBefore);
        assertEq(f.vault.depositPrincipal(ALICE), principalBefore);
        assertEq(f.vault.idleLedger(), idleBefore);
        assertEq(f.vault.lastSettledAssets(), baselineBefore);
        assertEq(f.vault.feeBufferLedger(), feeBefore);
        assertEq(f.vault.cdtBufferLedger(), bufferBefore);
    }

    function test_HistoricalTenureAndHalfOpenWindow() public {
        Fixture memory f = _deploy(6, true);
        _accept(f, ALICE);
        _fund(f, SPONSOR, 100);
        _accept(f, BOB);
        _fund(f, BOB, 50);
        _accept(f, ALICE);
        _fund(f, SPONSOR, 25);
        // A later failure of the current registry/Transmuter path cannot
        // strand custody already pinned to this factory-created escrow.
        f.transmuter.setPairedAsset(address(0));
        assertEq(f.ledger.tenureShares(0), 100);
        assertEq(f.ledger.tenureShares(1), 50);
        assertEq(f.ledger.tenureShares(2), 25);
        vm.prank(ALICE);
        f.vault.requestKeeperReserveWithdrawal(0, 100);
        vm.warp(block.timestamp + 14 days - 1);
        vm.prank(ALICE);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalUnavailable.selector);
        f.vault.executeKeeperReserveWithdrawal(0, 100);
        vm.warp(block.timestamp + 1);
        vm.prank(ALICE);
        f.vault.executeKeeperReserveWithdrawal(0, 100);
        vm.prank(BOB);
        f.vault.requestKeeperReserveWithdrawal(1, 50);
        vm.warp(block.timestamp + 16 days);
        vm.prank(BOB);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalUnavailable.selector);
        f.vault.executeKeeperReserveWithdrawal(1, 50);
        assertEq(f.ledger.availableNative(), 75);
    }

    function test_OnlyAcceptedCurrentCuratorCanConfigureAndLedgerIsVaultOnly() public {
        Fixture memory f = _deploy(8, true);
        vm.prank(OWNER);
        vm.expectRevert(CuratorIncentiveFacet.KeeperReserveNoActiveCurator.selector);
        f.vault.configureKeeperReserve(true, 20);
        _accept(f, ALICE);
        vm.prank(SPONSOR);
        vm.expectRevert(CuratorIncentiveFacet.NotActiveCurator.selector);
        f.vault.configureKeeperReserve(true, 20);
        vm.prank(ALICE);
        f.vault.configureKeeperReserve(true, 20);
        assertTrue(f.ledger.automationEnabled());
        assertEq(f.ledger.reserveFloorNative(), 20);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.NotVault.selector, STRANGER));
        f.ledger.recordContribution(bytes32(uint256(1)), STRANGER, 0, 20);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.NotVault.selector, STRANGER));
        f.ledger.executeWithdrawal(bytes32(uint256(2)), 0, 20);
        vm.prank(STRANGER);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorVaultFactory.UnauthorizedKeeperExecutionReserveVault.selector, STRANGER)
        );
        factory.ensureKeeperExecutionReserveEscrow();
        _accept(f, BOB);
        vm.prank(ALICE);
        vm.expectRevert(CuratorIncentiveFacet.NotActiveCurator.selector);
        f.vault.configureKeeperReserve(false, 0);
    }

    function test_EnabledFloorRestrictsRealWithdrawalUntilCuratorDisablesIt() public {
        Fixture memory f = _deploy(6, true);
        _accept(f, ALICE);
        _fund(f, SPONSOR, 100);
        address escrow = factory.keeperExecutionReserveEscrowOf(address(f.vault));
        vm.prank(ALICE);
        f.vault.configureKeeperReserve(true, 30);
        vm.prank(ALICE);
        f.vault.requestKeeperReserveWithdrawal(0, 100);
        (, uint64 firstRequestedAt) = f.ledger.withdrawalRequest(0);
        vm.warp(uint256(firstRequestedAt) + 14 days);
        assertEq(vm.getBlockTimestamp(), uint256(firstRequestedAt) + 14 days);

        uint256 ownerBefore = f.paired.balanceOf(ALICE);
        uint256 escrowBefore = f.paired.balanceOf(escrow);
        (uint256 requestedBefore, uint64 requestedAtBefore) = f.ledger.withdrawalRequest(0);
        vm.prank(ALICE);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalExceedsExcess.selector);
        f.vault.executeKeeperReserveWithdrawal(0, 71);
        (uint256 requestedAfter, uint64 requestedAtAfter) = f.ledger.withdrawalRequest(0);
        assertEq(requestedAfter, requestedBefore);
        assertEq(requestedAtAfter, requestedAtBefore);
        assertEq(f.ledger.availableNative(), 100);
        assertEq(f.ledger.totalWithdrawnNative(), 0);
        assertEq(f.paired.balanceOf(ALICE), ownerBefore);
        assertEq(f.paired.balanceOf(escrow), escrowBefore);

        vm.prank(ALICE);
        f.vault.executeKeeperReserveWithdrawal(0, 70);
        assertEq(f.ledger.availableNative(), 30);
        assertEq(f.paired.balanceOf(escrow), 30);
        vm.prank(ALICE);
        f.vault.configureKeeperReserve(false, 30);
        vm.prank(ALICE);
        f.vault.requestKeeperReserveWithdrawal(0, 30);
        (, uint64 secondRequestedAt) = f.ledger.withdrawalRequest(0);
        vm.warp(uint256(secondRequestedAt) + 14 days);
        assertEq(vm.getBlockTimestamp(), uint256(secondRequestedAt) + 14 days);
        vm.prank(ALICE);
        f.vault.executeKeeperReserveWithdrawal(0, 30);
        assertEq(f.ledger.availableNative(), 0);
        assertEq(f.paired.balanceOf(escrow), 0);
        assertEq(f.paired.balanceOf(ALICE), 100);
    }

    function test_ExactTransferFailuresAreAtomicAndEscrowIsVaultOnly() public {
        Fixture memory f = _deploy(6, false);
        _accept(f, ALICE);
        f.paired.mint(SPONSOR, 500);
        vm.prank(SPONSOR);
        f.paired.approve(address(f.vault), 500);
        for (uint8 mode = 1; mode <= 3; ++mode) {
            f.paired.setMode(mode);
            vm.prank(SPONSOR);
            if (mode == 1) vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(f.paired)));
            else if (mode == 2) vm.expectRevert(
                abi.encodeWithSelector(CuratorIncentiveFacet.KeeperReserveInexactFunding.selector, 100, 99, 99)
            );
            else vm.expectRevert(
                abi.encodeWithSelector(CuratorIncentiveFacet.KeeperReserveInexactFunding.selector, 100, 100, 99)
            );
            f.vault.contributeKeeperReserve(100);
            assertEq(f.ledger.availableNative(), 0);
            assertEq(f.paired.balanceOf(SPONSOR), 500);
        }
        f.paired.setMode(0);
        _fund(f, SPONSOR, 100);
        KeeperExecutionReserveEscrow escrow = KeeperExecutionReserveEscrow(factory.keeperExecutionReserveEscrowOf(address(f.vault)));
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveEscrow.NotVault.selector, STRANGER));
        escrow.release(STRANGER, 1);
        vm.prank(ALICE);
        f.vault.requestKeeperReserveWithdrawal(0, 100);
        vm.warp(block.timestamp + 14 days);
        for (uint8 mode = 1; mode <= 3; ++mode) {
            f.paired.setMode(mode);
            vm.prank(ALICE);
            if (mode == 1) vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(f.paired)));
            else if (mode == 2) vm.expectRevert(
                abi.encodeWithSelector(KeeperExecutionReserveEscrow.InexactRelease.selector, 100, 99, 99)
            );
            else vm.expectRevert(
                abi.encodeWithSelector(KeeperExecutionReserveEscrow.InexactRelease.selector, 100, 100, 99)
            );
            f.vault.executeKeeperReserveWithdrawal(0, 100);
            assertEq(f.ledger.availableNative(), 100);
            assertEq(f.paired.balanceOf(address(escrow)), 100);
        }
        f.paired.setMode(0);
        vm.prank(ALICE);
        f.vault.executeKeeperReserveWithdrawal(0, 100);
        assertEq(f.ledger.availableNative(), 0);
    }

    function test_CallbackCannotReenterAndUnresolvedTokenDoesNotBook() public {
        Fixture memory f = _deploy(6, true);
        _accept(f, ALICE);
        f.transmuter.setPairedAsset(address(0));
        f.paired.mint(SPONSOR, 100);
        vm.prank(SPONSOR);
        f.paired.approve(address(f.vault), 100);
        vm.prank(SPONSOR);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorVaultFactory.UnresolvedKeeperExecutionReservePairedAsset.selector, address(0))
        );
        f.vault.contributeKeeperReserve(100);
        assertEq(f.ledger.availableNative(), 0);
        assertEq(factory.keeperExecutionReserveEscrowOf(address(f.vault)), address(0));
        f.transmuter.setPairedAsset(address(f.paired));
        // The callback caller can fund its own nested contribution if the guard is absent.
        f.paired.mint(address(f.paired), 1);
        vm.prank(address(f.paired));
        f.paired.approve(address(f.vault), 1);
        f.paired.setCallback(address(f.vault), abi.encodeCall(CuratorVault.contributeKeeperReserve, (1)));
        vm.prank(SPONSOR);
        f.vault.contributeKeeperReserve(100);
        assertFalse(f.paired.callbackSucceeded(), "reentrant reserve contribution succeeded");
        assertEq(
            f.paired.callbackReturnData(),
            abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector)
        );
        assertEq(f.ledger.availableNative(), 100);
        assertEq(f.ledger.totalContributedNative(), 100);
        assertEq(f.ledger.contributedBy(SPONSOR), 100);
        assertEq(f.ledger.contributedBy(address(f.paired)), 0);
        assertEq(f.ledger.tenureShares(0), 100);
        assertEq(f.paired.balanceOf(factory.keeperExecutionReserveEscrowOf(address(f.vault))), 100);
        assertEq(f.paired.balanceOf(SPONSOR), 0);
        assertEq(f.paired.balanceOf(address(f.paired)), 1);
        assertEq(f.paired.allowance(address(f.paired), address(f.vault)), 1);
    }

    function test_CallbackCuratorSuccessionCannotRedirectFunding() public {
        Fixture memory f = _deploy(6, true);
        ReserveCustodyCuratorCallback firstCurator = new ReserveCustodyCuratorCallback();
        vm.prank(OWNER);
        f.vault.setCurator(address(firstCurator));
        firstCurator.accept(f.vault);
        f.paired.mint(SPONSOR, 100);
        vm.prank(SPONSOR);
        f.paired.approve(address(f.vault), 100);
        f.paired.setCallback(address(firstCurator), abi.encodeCall(ReserveCustodyCuratorCallback.clear, (f.vault)));
        vm.prank(SPONSOR);
        vm.expectRevert(CuratorIncentiveFacet.KeeperReserveNoActiveCurator.selector);
        f.vault.contributeKeeperReserve(100);
        assertEq(f.vault.curator(), address(firstCurator));
        assertEq(f.ledger.availableNative(), 0);
        assertEq(f.paired.balanceOf(SPONSOR), 100);
        assertEq(factory.keeperExecutionReserveEscrowOf(address(f.vault)), address(0));
    }
}
