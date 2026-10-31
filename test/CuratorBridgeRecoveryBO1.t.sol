// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {IBridgeRecoveryLedger} from "../contracts/interfaces/IBridgeRecoveryLedger.sol";
import {ICuratorBondEscrow} from "../contracts/interfaces/ICuratorBondEscrow.sol";

contract BO1TestToken is ERC20 {
    bool public feeEnabled;
    address public feeSource;

    constructor() ERC20("Paired", "PAIR") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFeeEnabled(bool enabled) external {
        feeEnabled = enabled;
    }

    function setFeeSource(address source) external {
        feeSource = source;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if ((feeEnabled || from == feeSource) && from != address(0) && to != address(0) && amount != 0) {
            super._update(from, to, amount - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, amount);
        }
    }
}

/// @notice Exercises token custody against the real escrow and FIFO ledger.
///         The vault/factory helpers supply only curator identity and deployment wiring.
contract CuratorBridgeClaimRepaymentTest is Test {
    address constant OWNER_A = address(0xA1);
    address constant OWNER_B = address(0xB1);
    address constant DONOR_A = address(0xC1);
    address constant DONOR_B = address(0xC2);
    bytes32 constant REPAYMENT_DOMAIN = keccak256("membrane.bridge.claim.repayment.v1");

    BO1TestToken token;
    BO1TestVault vault;
    CuratorBondEscrow escrow;
    IBridgeRecoveryLedger ledger;

    struct RepaymentSnapshot {
        uint256 donorBalance;
        uint256 escrowBalance;
        uint256 bridgeAvailable;
        uint256 bridgeTotalShares;
        uint256 oldOwnerShares;
        uint256 newOwnerShares;
        uint256 oldOwnerClaim;
        uint256 newOwnerClaim;
    }

    function setUp() public {
        token = new BO1TestToken();
        vault = new BO1TestVault(OWNER_A);
        (escrow, ledger) = (new BO1TestFactory()).deploy(address(vault), address(token));
        token.mint(DONOR_A, 500 ether);
        token.mint(DONOR_B, 500 ether);
        vm.prank(DONOR_A);
        token.approve(address(escrow), type(uint256).max);
        vm.prank(DONOR_B);
        token.approve(address(escrow), type(uint256).max);
    }

    function _refill(uint256 amount) internal {
        vm.prank(DONOR_A);
        escrow.contributeBridge(amount);
    }

    function _one(uint256 lotId, uint256 amount)
        internal
        pure
        returns (IBridgeRecoveryLedger.FundingAllocation[] memory page)
    {
        page = new IBridgeRecoveryLedger.FundingAllocation[](1);
        page[0] = IBridgeRecoveryLedger.FundingAllocation(lotId, amount);
    }

    function _repay(address donor, uint256 amount, bytes32 id, IBridgeRecoveryLedger.FundingAllocation[] memory page)
        internal
        returns (uint256 received, uint256 sharesMinted, uint256 funded, uint256 refunded)
    {
        vm.prank(donor);
        return escrow.contributeBridge(amount, ICuratorBondEscrow.BridgeRoute.CLAIM_REPAYMENT, id, page, page.length);
    }

    function _key(address donor, bytes32 id) internal view returns (bytes32) {
        return keccak256(abi.encode(REPAYMENT_DOMAIN, address(escrow), donor, id));
    }

    function test_ExplicitRefillPreservesExistingSharesAndDoesNotRepayDeficit() public {
        _refill(100 ether);
        vault.debit(escrow, 1, 40 ether);
        vault.setCurator(OWNER_B);
        IBridgeRecoveryLedger.FundingAllocation[] memory empty = new IBridgeRecoveryLedger.FundingAllocation[](0);
        vm.prank(DONOR_B);
        (uint256 received, uint256 shares, uint256 funded, uint256 refunded) =
            escrow.contributeBridge(50 ether, ICuratorBondEscrow.BridgeRoute.BRIDGE_REFILL, bytes32(0), empty, 0);
        assertEq(received, 50 ether);
        assertGt(shares, 0);
        assertEq(funded, 0);
        assertEq(refunded, 0);
        assertEq(escrow.bridgeSharesOf(OWNER_B), shares);
        assertEq(escrow.bridgeAvailable(), 110 ether);
        assertEq(escrow.bridgeDeficit(), 40 ether);
        assertEq(ledger.recoveryDueNative(), 40 ether);
        assertEq(escrow.historicalCustody(), 0);
    }

    function test_ClaimRepaymentFundsOldOwnerWithoutSuccessorWindfall() public {
        _refill(100 ether);
        uint256 oldShares = escrow.bridgeSharesOf(OWNER_A);
        vault.debit(escrow, 2, 100 ether);
        vault.setCurator(OWNER_B);
        _refill(100 ether);
        uint256 successorShares = escrow.bridgeSharesOf(OWNER_B);
        uint256 successorClaim = escrow.bridgeClaimOf(OWNER_B);
        uint256 donorBefore = token.balanceOf(DONOR_B);
        uint256 escrowBefore = token.balanceOf(address(escrow));

        (uint256 received, uint256 shares, uint256 funded, uint256 refunded) =
            _repay(DONOR_B, 100 ether, bytes32("claim-2"), _one(1, 100 ether));
        assertEq(received, 100 ether);
        assertEq(shares, 0);
        assertEq(funded, 100 ether);
        assertEq(refunded, 0);
        assertEq(token.balanceOf(DONOR_B), donorBefore - 100 ether);
        assertEq(token.balanceOf(address(escrow)), escrowBefore + 100 ether);
        assertEq(escrow.bridgeAvailable(), 100 ether);
        assertEq(escrow.bridgeSharesOf(OWNER_B), successorShares);
        assertEq(escrow.bridgeClaimOf(OWNER_B), successorClaim);
        assertEq(escrow.historicalCustody(), 100 ether);
        assertEq(escrow.bridgeDeficit(), 0);
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(ledger.recoveryBackingNative(), 100 ether);
        assertEq(ledger.ownerSharesAtLot(1, OWNER_A), oldShares);
        assertEq(ledger.ownerFundedTarget(1, OWNER_A), 100 ether);
        assertEq(ledger.ownerFundedTarget(1, OWNER_B), 0);

        // A later refill creates only new live shares; historical custody
        // cannot enlarge the successor's current claim.
        vm.prank(DONOR_A);
        (uint256 refillReceived, uint256 refillShares) = escrow.contributeBridge(50 ether);
        assertEq(refillReceived, 50 ether);
        assertEq(escrow.bridgeTotalShares(), successorShares + refillShares);
        assertEq(escrow.bridgeClaimOf(OWNER_B), 150 ether);
        assertEq(escrow.bridgeAvailable(), 150 ether);
        assertEq(escrow.historicalCustody(), 100 ether);
        assertEq(ledger.ownerFundedTarget(1, OWNER_A), 100 ether);
        assertEq(ledger.ownerFundedTarget(1, OWNER_B), 0);

        // Current-owner withdrawal can consume only live bridge backing.
        vm.prank(OWNER_B);
        escrow.requestBridgeWithdrawal(150 ether);
        vm.warp(block.timestamp + 14 days);
        vm.prank(OWNER_B);
        escrow.executeBridgeWithdrawal(150 ether);
        assertEq(token.balanceOf(address(escrow)), escrow.historicalCustody());
        assertEq(escrow.bridgeAvailable(), 0);
        assertEq(ledger.recoveryBackingNative(), escrow.historicalCustody());
    }

    function testFuzz_ClaimRepaymentConservesHistoricalCustodyAcrossSuccession(
        uint96 initialSeed,
        uint96 lossSeed,
        uint96 refillSeed,
        uint96 donationSeed,
        bool fullLoss,
        bool refillSuccessor
    ) public {
        uint256 initial = bound(uint256(initialSeed), 2, type(uint96).max / 2);
        uint256 loss = fullLoss ? initial : bound(uint256(lossSeed), 1, initial - 1);
        uint256 freshRefill = refillSuccessor ? bound(uint256(refillSeed), initial, initial * 2) : 0;
        uint256 donation = bound(uint256(donationSeed), 1, loss * 2);

        token.mint(DONOR_A, initial);
        token.mint(DONOR_B, freshRefill + donation);
        _refill(initial);
        uint256 originalShares = escrow.bridgeSharesOf(OWNER_A);
        vault.debit(escrow, 71, loss);
        assertEq(ledger.ownerSharesAtLot(1, OWNER_A), originalShares);
        assertEq(ledger.ownerSharesAtLot(1, OWNER_B), 0);
        vault.setCurator(OWNER_B);
        if (freshRefill != 0) {
            vm.prank(DONOR_B);
            escrow.contributeBridge(freshRefill);
        }

        RepaymentSnapshot memory beforeRepayment = RepaymentSnapshot({
            donorBalance: token.balanceOf(DONOR_B),
            escrowBalance: token.balanceOf(address(escrow)),
            bridgeAvailable: escrow.bridgeAvailable(),
            bridgeTotalShares: escrow.bridgeTotalShares(),
            oldOwnerShares: escrow.bridgeSharesOf(OWNER_A),
            newOwnerShares: escrow.bridgeSharesOf(OWNER_B),
            oldOwnerClaim: escrow.bridgeClaimOf(OWNER_A),
            newOwnerClaim: escrow.bridgeClaimOf(OWNER_B)
        });
        assertEq(escrow.bridgeDeficit(), loss);
        assertEq(ledger.recoveryDueNative(), loss);
        assertEq(escrow.historicalCustody(), 0);
        assertEq(ledger.recoveryBackingNative(), 0);

        uint256 expectedFunded = donation < loss ? donation : loss;
        uint256 expectedRefund = donation - expectedFunded;
        (uint256 received, uint256 sharesMinted, uint256 funded, uint256 refunded) =
            _repay(DONOR_B, donation, bytes32("fuzz-repayment"), _one(1, expectedFunded));

        assertEq(received, donation);
        assertEq(sharesMinted, 0);
        assertEq(funded, expectedFunded);
        assertEq(refunded, expectedRefund);
        assertEq(token.balanceOf(DONOR_B), beforeRepayment.donorBalance - expectedFunded);
        assertEq(token.balanceOf(address(escrow)), beforeRepayment.escrowBalance + expectedFunded);
        assertEq(escrow.bridgeDeficit(), loss - expectedFunded);
        assertEq(ledger.recoveryDueNative(), escrow.bridgeDeficit());
        assertEq(escrow.historicalCustody(), expectedFunded);
        assertEq(ledger.recoveryBackingNative(), escrow.historicalCustody());
        assertEq(token.balanceOf(address(escrow)), escrow.bridgeAvailable() + escrow.historicalCustody());
        assertEq(escrow.bridgeAvailable(), beforeRepayment.bridgeAvailable);
        assertEq(escrow.bridgeTotalShares(), beforeRepayment.bridgeTotalShares);
        assertEq(escrow.bridgeSharesOf(OWNER_A), beforeRepayment.oldOwnerShares);
        assertEq(escrow.bridgeSharesOf(OWNER_B), beforeRepayment.newOwnerShares);
        assertEq(escrow.bridgeClaimOf(OWNER_A), beforeRepayment.oldOwnerClaim);
        assertEq(escrow.bridgeClaimOf(OWNER_B), beforeRepayment.newOwnerClaim);
        assertEq(ledger.ownerFundedTarget(1, OWNER_A), expectedFunded);
        assertEq(ledger.ownerFundedTarget(1, OWNER_B), 0);
    }

    function test_OnlyAboveDeficitRefundedAndZeroDueRoundTripConsumesOwnKey() public {
        _refill(100 ether);
        vault.debit(escrow, 3, 40 ether);
        uint256 donorBefore = token.balanceOf(DONOR_B);
        (uint256 received, uint256 shares, uint256 funded, uint256 refunded) =
            _repay(DONOR_B, 60 ether, bytes32("cap"), _one(1, 40 ether));
        assertEq(received, 60 ether);
        assertEq(shares, 0);
        assertEq(funded, 40 ether);
        assertEq(refunded, 20 ether);
        assertEq(token.balanceOf(DONOR_B), donorBefore - 40 ether);
        assertEq(escrow.bridgeAvailable(), 60 ether);
        assertEq(escrow.historicalCustody(), 40 ether);

        IBridgeRecoveryLedger.FundingAllocation[] memory empty = new IBridgeRecoveryLedger.FundingAllocation[](0);
        uint256 balanceBefore = token.balanceOf(DONOR_B);
        (received, shares, funded, refunded) = _repay(DONOR_B, 7 ether, bytes32("zero-due"), empty);
        assertEq(received, 7 ether);
        assertEq(shares, 0);
        assertEq(funded, 0);
        assertEq(refunded, 7 ether);
        assertEq(token.balanceOf(DONOR_B), balanceBefore);
        assertTrue(escrow.bridgeRepaymentProcessed(_key(DONOR_B, bytes32("zero-due"))));
        assertEq(escrow.historicalCustody(), 40 ether);
    }

    function test_RepaymentKeyIsCallerScopedAndExactReplayRevertsBeforeTransfer() public {
        _refill(100 ether);
        vault.debit(escrow, 4, 100 ether);
        bytes32 id = bytes32("same-raw-id");
        _repay(DONOR_B, 10 ether, id, _one(1, 10 ether));
        assertTrue(escrow.bridgeRepaymentProcessed(_key(DONOR_B, id)));
        assertFalse(escrow.bridgeRepaymentProcessed(_key(DONOR_A, id)));
        uint256 donorBefore = token.balanceOf(DONOR_B);
        vm.expectRevert(
            abi.encodeWithSelector(ICuratorBondEscrow.BridgeRepaymentAlreadyProcessed.selector, _key(DONOR_B, id))
        );
        _repay(DONOR_B, 10 ether, id, _one(1, 10 ether));
        assertEq(token.balanceOf(DONOR_B), donorBefore);
        _repay(DONOR_A, 90 ether, id, _one(1, 90 ether));
        assertTrue(escrow.bridgeRepaymentProcessed(_key(DONOR_A, id)));
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(escrow.historicalCustody(), 100 ether);
    }

    function test_InexactIncomingReceiptRollsBackAndSameIdentityCanRetry() public {
        _refill(100 ether);
        vault.debit(escrow, 5, 40 ether);
        bytes32 id = bytes32("incoming-fee");
        uint256 donorBefore = token.balanceOf(DONOR_B);
        uint256 escrowBefore = token.balanceOf(address(escrow));
        uint256 vaultBefore = token.balanceOf(address(vault));
        uint256 supplyBefore = token.totalSupply();
        uint256 sharesBefore = escrow.bridgeTotalShares();
        token.setFeeEnabled(true);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InexactBridgeContribution.selector, 40 ether, 40 ether, 40 ether - 1
            )
        );
        _repay(DONOR_B, 40 ether, id, _one(1, 40 ether));
        assertEq(token.balanceOf(DONOR_B), donorBefore);
        assertEq(token.balanceOf(address(escrow)), escrowBefore);
        assertEq(token.balanceOf(address(vault)), vaultBefore);
        assertEq(token.totalSupply(), supplyBefore);
        assertEq(escrow.bridgeAvailable(), 60 ether);
        assertEq(escrow.bridgeTotalShares(), sharesBefore);
        assertEq(escrow.bridgeDeficit(), 40 ether);
        assertEq(escrow.historicalCustody(), 0);
        assertEq(ledger.recoveryDueNative(), 40 ether);
        assertEq(ledger.recoveryBackingNative(), 0);
        assertEq(ledger.recoveryLot(1).fundedNative, 0);
        assertFalse(escrow.bridgeRepaymentProcessed(_key(DONOR_B, id)));

        token.setFeeEnabled(false);
        _repay(DONOR_B, 40 ether, id, _one(1, 40 ether));
        assertTrue(escrow.bridgeRepaymentProcessed(_key(DONOR_B, id)));
        assertEq(token.balanceOf(DONOR_B), donorBefore - 40 ether);
        assertEq(token.balanceOf(address(escrow)), escrowBefore + 40 ether);
        assertEq(escrow.bridgeDeficit(), 0);
        assertEq(escrow.historicalCustody(), 40 ether);
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(ledger.recoveryBackingNative(), 40 ether);
    }

    function test_InexactRefundRollsBackAndSameIdentityCanRetry() public {
        _refill(100 ether);
        vault.debit(escrow, 5, 40 ether);
        bytes32 id = bytes32("refund-fee");
        uint256 donorBefore = token.balanceOf(DONOR_B);
        uint256 escrowBefore = token.balanceOf(address(escrow));
        uint256 vaultBefore = token.balanceOf(address(vault));
        uint256 supplyBefore = token.totalSupply();
        uint256 sharesBefore = escrow.bridgeTotalShares();
        token.setFeeSource(address(escrow));
        vm.expectRevert(
            abi.encodeWithSelector(ICuratorBondEscrow.InexactBridgeRefund.selector, 20 ether, 20 ether, 20 ether - 1)
        );
        _repay(DONOR_B, 60 ether, id, _one(1, 40 ether));
        assertEq(token.balanceOf(DONOR_B), donorBefore);
        assertEq(token.balanceOf(address(escrow)), escrowBefore);
        assertEq(token.balanceOf(address(vault)), vaultBefore);
        assertEq(token.totalSupply(), supplyBefore);
        assertEq(escrow.bridgeAvailable(), 60 ether);
        assertEq(escrow.bridgeTotalShares(), sharesBefore);
        assertEq(escrow.bridgeDeficit(), 40 ether);
        assertEq(escrow.historicalCustody(), 0);
        assertEq(ledger.recoveryDueNative(), 40 ether);
        assertEq(ledger.recoveryBackingNative(), 0);
        assertEq(ledger.recoveryLot(1).fundedNative, 0);
        assertFalse(escrow.bridgeRepaymentProcessed(_key(DONOR_B, id)));

        token.setFeeSource(address(0));
        (uint256 received, uint256 shares, uint256 funded, uint256 refunded) =
            _repay(DONOR_B, 60 ether, id, _one(1, 40 ether));
        assertEq(received, 60 ether);
        assertEq(shares, 0);
        assertEq(funded, 40 ether);
        assertEq(refunded, 20 ether);
        assertTrue(escrow.bridgeRepaymentProcessed(_key(DONOR_B, id)));
        assertEq(token.balanceOf(DONOR_B), donorBefore - 40 ether);
        assertEq(token.balanceOf(address(escrow)), escrowBefore + 40 ether);
        assertEq(escrow.bridgeDeficit(), 0);
        assertEq(escrow.historicalCustody(), 40 ether);
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(ledger.recoveryBackingNative(), 40 ether);
    }

    function test_PreexistingCounterOnlyLedgerFundingIsRejectedRatherThanAdoptedAsCash() public {
        _refill(100 ether);
        vault.debit(escrow, 6, 40 ether);
        vm.prank(address(escrow));
        ledger.recordBridgeRecoveryFunding(bytes32("counter-only"), _one(1, 10 ether), 1);
        uint256 donorBefore = token.balanceOf(DONOR_B);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.BridgeRecoveryStateMismatch.selector, 40 ether, 30 ether, 0, 10 ether
            )
        );
        _repay(DONOR_B, 30 ether, bytes32("after-counter"), _one(1, 30 ether));
        assertEq(token.balanceOf(DONOR_B), donorBefore);
        assertEq(escrow.bridgeDeficit(), 40 ether);
        assertEq(escrow.historicalCustody(), 0);
    }

    function test_WrongFifoPageRollsBackExactReceiptAndIdentity() public {
        _refill(100 ether);
        vault.debit(escrow, 7, 10 ether);
        vault.debit(escrow, 8, 10 ether);
        uint256 donorBefore = token.balanceOf(DONOR_B);
        uint256 escrowBefore = token.balanceOf(address(escrow));
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.FundingOutOfOrder.selector, 2, 1));
        _repay(DONOR_B, 10 ether, bytes32("wrong-head"), _one(2, 10 ether));
        assertEq(token.balanceOf(DONOR_B), donorBefore);
        assertEq(token.balanceOf(address(escrow)), escrowBefore);
        assertEq(escrow.bridgeDeficit(), 20 ether);
        assertEq(escrow.historicalCustody(), 0);
        assertEq(ledger.recoveryDueNative(), 20 ether);
        assertFalse(escrow.bridgeRepaymentProcessed(_key(DONOR_B, bytes32("wrong-head"))));
    }

    function test_FifoPageMustFundEntireCapAndNeverRefundWithinDeficit() public {
        for (uint256 i = 1; i <= 33; ++i) {
            _refill(1 ether);
            vault.debit(escrow, i + 100, 1 ether);
        }
        assertEq(ledger.lotCount(), 33);
        assertEq(escrow.bridgeDeficit(), 33 ether);
        IBridgeRecoveryLedger.FundingAllocation[] memory first32 = new IBridgeRecoveryLedger.FundingAllocation[](32);
        for (uint256 i; i < 32; ++i) {
            first32[i] = IBridgeRecoveryLedger.FundingAllocation(i + 1, 1 ether);
        }
        uint256 donorBefore = token.balanceOf(DONOR_B);
        vm.expectRevert(
            abi.encodeWithSelector(ICuratorBondEscrow.BridgeFundingAllocationMismatch.selector, 32 ether, 33 ether)
        );
        _repay(DONOR_B, 33 ether, bytes32("under-page"), first32);
        assertEq(token.balanceOf(DONOR_B), donorBefore);
        assertEq(ledger.recoveryDueNative(), 33 ether);
        assertEq(ledger.recoveryBackingNative(), 0);
        assertEq(escrow.historicalCustody(), 0);

        _repay(DONOR_B, 32 ether, bytes32("page-32"), first32);
        _repay(DONOR_B, 1 ether, bytes32("page-33"), _one(33, 1 ether));
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(escrow.bridgeDeficit(), 0);
        assertEq(ledger.recoveryBackingNative(), 33 ether);
        assertEq(escrow.historicalCustody(), 33 ether);
    }

    function test_PageAboveThirtyTwoLotsRevertsBeforeReceiptAndKeepsIdentityFree() public {
        for (uint256 i = 1; i <= 33; ++i) {
            _refill(1 ether);
            vault.debit(escrow, i + 200, 1 ether);
        }
        IBridgeRecoveryLedger.FundingAllocation[] memory page = new IBridgeRecoveryLedger.FundingAllocation[](33);
        for (uint256 i; i < 33; ++i) {
            page[i] = IBridgeRecoveryLedger.FundingAllocation(i + 1, 1 ether);
        }
        bytes32 id = bytes32("too-many-lots");
        uint256 donorBefore = token.balanceOf(DONOR_B);
        uint256 escrowBefore = token.balanceOf(address(escrow));
        uint256 vaultBefore = token.balanceOf(address(vault));
        uint256 sharesBefore = escrow.bridgeTotalShares();
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidMaxLots.selector, 33));
        _repay(DONOR_B, 33 ether, id, page);
        assertEq(token.balanceOf(DONOR_B), donorBefore);
        assertEq(token.balanceOf(address(escrow)), escrowBefore);
        assertEq(token.balanceOf(address(vault)), vaultBefore);
        assertEq(escrow.bridgeAvailable(), 0);
        assertEq(escrow.bridgeTotalShares(), sharesBefore);
        assertEq(escrow.bridgeDeficit(), 33 ether);
        assertEq(escrow.historicalCustody(), 0);
        assertEq(ledger.recoveryDueNative(), 33 ether);
        assertEq(ledger.recoveryBackingNative(), 0);
        assertEq(ledger.outstandingLotHead(), 1);
        assertFalse(escrow.bridgeRepaymentProcessed(_key(DONOR_B, id)));
    }
}

contract BO1TestVault {
    address public curator;

    constructor(address first) {
        curator = first;
    }

    function setCurator(address next) external {
        curator = next;
    }

    function debit(CuratorBondEscrow escrow, uint256 fundingId, uint256 amount) external returns (uint256) {
        return escrow.debitBridgeForLenderYield(fundingId, amount);
    }
}

contract BO1TestFactory {
    address public immutable bridgeRecoveryLedgerImplementation;

    constructor() {
        bridgeRecoveryLedgerImplementation = address(new BridgeRecoveryLedger());
    }

    function redemptionExposure(address) external pure returns (uint256) {
        return 0;
    }

    function effectiveRate(address) external pure returns (uint256) {
        return 0;
    }

    function deploy(address vault, address asset)
        external
        returns (CuratorBondEscrow escrow, IBridgeRecoveryLedger ledger)
    {
        ledger = IBridgeRecoveryLedger(Clones.clone(bridgeRecoveryLedgerImplementation));
        escrow = new CuratorBondEscrow(vault, address(this), asset, address(ledger));
        ledger.initialize(vault, address(escrow));
    }
}

contract CuratorBridgeRecoveryBO1Test is Test {
    address constant OWNER_A = address(0xA1);
    address constant OWNER_B = address(0xB1);
    address constant OWNER_C = address(0xD1);
    address constant CONTRIBUTOR = address(0xC1);

    BO1TestToken token;
    BO1TestVault vault;
    CuratorBondEscrow escrow;
    IBridgeRecoveryLedger ledger;

    function setUp() public {
        token = new BO1TestToken();
        vault = new BO1TestVault(OWNER_A);
        (escrow, ledger) = (new BO1TestFactory()).deploy(address(vault), address(token));
        token.mint(CONTRIBUTOR, 300 ether);
        vm.prank(CONTRIBUTOR);
        token.approve(address(escrow), type(uint256).max);
    }

    function _contribute(uint256 amount) internal {
        vm.prank(CONTRIBUTOR);
        escrow.contributeBridge(amount);
    }

    // Test-only authenticated fact insertion; no paired asset is received or paid here.
    function _recordSourceFunding(bytes32 repaymentKey, bytes32 sourceKey, uint256 amountNative) internal {
        vm.prank(address(escrow));
        (bool applied, uint256 fundedNative) =
            ledger.recordSourceBridgeRecoveryFunding(repaymentKey, sourceKey, amountNative);
        assertTrue(applied);
        assertEq(fundedNative, amountNative);
    }

    function test_NamedLotFundingPreservesHistoricalOwnersAcrossDepletionAndRefill() public {
        _contribute(100 ether);
        uint256 sharesA = escrow.bridgeSharesOf(OWNER_A);
        vault.setCurator(OWNER_B);
        _contribute(100 ether);
        uint256 sharesB = escrow.bridgeSharesOf(OWNER_B);
        assertEq(sharesA, sharesB);

        assertEq(vault.debit(escrow, 21, 50 ether), 50 ether);
        bytes32 firstSource =
            keccak256(abi.encode(keccak256("membrane.bridge.lender.yield.v1"), address(escrow), uint256(21)));
        uint256 firstLot = ledger.lotIdForSource(firstSource);
        assertEq(firstLot, 1);
        assertEq(ledger.ownerSharesAtLot(firstLot, OWNER_A), sharesA);
        assertEq(ledger.ownerSharesAtLot(firstLot, OWNER_B), sharesB);

        // Odd atom funding leaves its unassigned rounding remainder neutral.
        _recordSourceFunding(bytes32("first-installment"), firstSource, 11);
        assertEq(ledger.ownerFundedTarget(firstLot, OWNER_A), 5);
        assertEq(ledger.ownerFundedTarget(firstLot, OWNER_B), 5);
        assertEq(ledger.recoveryLot(firstLot).fundedNative, 11);

        assertEq(vault.debit(escrow, 22, 200 ether), 150 ether);
        bytes32 secondSource =
            keccak256(abi.encode(keccak256("membrane.bridge.lender.yield.v1"), address(escrow), uint256(22)));
        uint256 secondLot = ledger.lotIdForSource(secondSource);
        assertEq(secondLot, 2);
        assertEq(ledger.ownershipEpoch(), 2);
        assertEq(ledger.ownerSharesAtLot(secondLot, OWNER_A), sharesA);
        assertEq(ledger.ownerSharesAtLot(secondLot, OWNER_B), sharesB);
        _recordSourceFunding(bytes32("second-installment"), secondSource, 7);
        assertEq(ledger.ownerFundedTarget(secondLot, OWNER_A), 3);
        assertEq(ledger.ownerFundedTarget(secondLot, OWNER_B), 3);

        vault.setCurator(OWNER_C);
        _contribute(100 ether);
        uint256 successorShares = escrow.bridgeSharesOf(OWNER_C);
        assertEq(ledger.currentOwnerShares(OWNER_A), 0);
        assertEq(ledger.currentOwnerShares(OWNER_B), 0);
        assertEq(ledger.currentOwnerShares(OWNER_C), successorShares);
        assertEq(ledger.ownerFundedTarget(firstLot, OWNER_A), 5);
        assertEq(ledger.ownerFundedTarget(firstLot, OWNER_B), 5);
        assertEq(ledger.ownerSharesAtLot(firstLot, OWNER_C), 0);
        assertEq(ledger.ownerSharesAtLot(secondLot, OWNER_C), 0);

        // Source-authenticated installments can close later lots before the FIFO head.
        _recordSourceFunding(bytes32("first-completion"), firstSource, 50 ether - 11);
        _recordSourceFunding(bytes32("second-completion"), secondSource, 150 ether - 7);
        assertEq(ledger.ownerFundedTarget(firstLot, OWNER_A), 25 ether);
        assertEq(ledger.ownerFundedTarget(firstLot, OWNER_B), 25 ether);
        assertEq(ledger.ownerFundedTarget(secondLot, OWNER_A), 75 ether);
        assertEq(ledger.ownerFundedTarget(secondLot, OWNER_B), 75 ether);
        assertEq(ledger.ownerFundedTarget(firstLot, OWNER_C), 0);
        assertEq(ledger.ownerFundedTarget(secondLot, OWNER_C), 0);
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(ledger.recoveryBackingNative(), 200 ether);
        assertEq(ledger.currentOwnerShares(OWNER_A), 0);
        assertEq(ledger.currentOwnerShares(OWNER_B), 0);
        assertEq(ledger.currentOwnerShares(OWNER_C), successorShares);
        assertEq(ledger.ownerSharesAtLot(firstLot, OWNER_B), sharesB);
        assertEq(ledger.ownerSharesAtLot(secondLot, OWNER_B), sharesB);
    }

    function test_MultiOwnerPreDebitCheckpointAndFullDepletionSurviveSuccession() public {
        _contribute(100 ether);
        uint256 sharesA = escrow.bridgeSharesOf(OWNER_A);
        vault.setCurator(OWNER_B);
        _contribute(100 ether);
        uint256 sharesB = escrow.bridgeSharesOf(OWNER_B);
        assertEq(ledger.currentOwnerShares(OWNER_A), sharesA);
        assertEq(ledger.currentOwnerShares(OWNER_B), sharesB);
        assertEq(ledger.ownershipCheckpointCount(), 2);
        assertEq(escrow.bridgeMutationNonce(), 2);

        assertEq(vault.debit(escrow, 7, 50 ether), 50 ether);
        uint256 firstLot = ledger.lotIdForSource(
            keccak256(abi.encode(keccak256("membrane.bridge.lender.yield.v1"), address(escrow), uint256(7)))
        );
        assertEq(firstLot, 1);
        assertEq(ledger.ownerSharesAtLot(firstLot, OWNER_A), sharesA);
        assertEq(ledger.ownerSharesAtLot(firstLot, OWNER_B), sharesB);
        assertEq(ledger.recoveryDueNative(), 50 ether);

        assertEq(vault.debit(escrow, 8, 200 ether), 150 ether);
        uint256 secondLot = ledger.lotIdForSource(
            keccak256(abi.encode(keccak256("membrane.bridge.lender.yield.v1"), address(escrow), uint256(8)))
        );
        assertEq(ledger.ownerSharesAtLot(secondLot, OWNER_A), sharesA);
        assertEq(ledger.ownerSharesAtLot(secondLot, OWNER_B), sharesB);
        assertEq(ledger.ownershipEpoch(), 2);
        assertEq(escrow.bridgeShareEpoch(), 2);
        assertEq(ledger.recoveryDueNative(), 200 ether);
        assertEq(ledger.recoveryBackingNative(), 0);

        _contribute(100 ether);
        assertEq(ledger.currentOwnerShares(OWNER_A), 0);
        assertEq(ledger.currentOwnerShares(OWNER_B), escrow.bridgeSharesOf(OWNER_B));
        assertEq(ledger.ownerSharesAtLot(firstLot, OWNER_A), sharesA);
    }

    function test_ZeroDebitConsumesFundingIdentityWithoutLot() public {
        assertEq(vault.debit(escrow, 10, 1 ether), 0);
        bytes32 source =
            keccak256(abi.encode(keccak256("membrane.bridge.lender.yield.v1"), address(escrow), uint256(10)));
        assertTrue(ledger.debitSourceUsed(source));
        assertEq(ledger.lotIdForSource(source), 0);
        assertEq(ledger.ownershipEpoch(), 1);
        vm.expectRevert();
        vault.debit(escrow, 10, 1 ether);
    }

    function test_WithdrawalBurnUpdatesDebitOwnershipCheckpoint() public {
        _contribute(100 ether);
        vault.setCurator(OWNER_B);
        _contribute(100 ether);
        uint256 sharesA = escrow.bridgeSharesOf(OWNER_A);
        uint256 sharesB = escrow.bridgeSharesOf(OWNER_B);
        vm.prank(OWNER_A);
        escrow.requestBridgeWithdrawal(50 ether);
        vm.warp(block.timestamp + 14 days);
        vm.prank(OWNER_A);
        escrow.executeBridgeWithdrawal(50 ether);

        assertEq(ledger.currentOwnerShares(OWNER_A), sharesA / 2);
        assertEq(ledger.currentOwnerShares(OWNER_B), sharesB);
        assertEq(ledger.currentTotalShares(), sharesA / 2 + sharesB);
        assertEq(escrow.bridgeMutationNonce(), 3);

        assertEq(vault.debit(escrow, 12, 30 ether), 30 ether);
        bytes32 source =
            keccak256(abi.encode(keccak256("membrane.bridge.lender.yield.v1"), address(escrow), uint256(12)));
        uint256 lot = ledger.lotIdForSource(source);
        assertEq(ledger.ownerSharesAtLot(lot, OWNER_A), sharesA / 2);
        assertEq(ledger.ownerSharesAtLot(lot, OWNER_B), sharesB);
    }

    function test_FeeOnTransferDebitRollsBackCustodyAndJournal() public {
        _contribute(100 ether);
        token.setFeeEnabled(true);
        vm.expectRevert();
        vault.debit(escrow, 11, 20 ether);
        assertEq(token.balanceOf(address(escrow)), 100 ether);
        assertEq(token.balanceOf(address(vault)), 0);
        assertEq(escrow.bridgeAvailable(), 100 ether);
        assertEq(escrow.bridgeDeficit(), 0);
        assertFalse(escrow.bridgeFundingProcessed(11));
        assertEq(ledger.lotCount(), 0);
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(ledger.ownershipCheckpointCount(), 1);
    }
}
