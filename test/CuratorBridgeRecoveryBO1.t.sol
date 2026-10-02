// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {IBridgeRecoveryLedger} from "../contracts/interfaces/IBridgeRecoveryLedger.sol";

contract BO1TestToken is ERC20 {
    bool public feeEnabled;

    constructor() ERC20("Paired", "PAIR") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFeeEnabled(bool enabled) external {
        feeEnabled = enabled;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (feeEnabled && from != address(0) && to != address(0) && amount != 0) {
            super._update(from, to, amount - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, amount);
        }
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
    function _recordNamedFunding(bytes32 repaymentKey, uint256 lotId, uint256 amountNative) internal {
        IBridgeRecoveryLedger.FundingAllocation[] memory allocations = new IBridgeRecoveryLedger.FundingAllocation[](1);
        allocations[0] = IBridgeRecoveryLedger.FundingAllocation(lotId, amountNative);
        vm.prank(address(escrow));
        (bool applied, uint256 fundedNative) = ledger.recordBridgeRecoveryFunding(repaymentKey, allocations, 1);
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
        _recordNamedFunding(bytes32("first-installment"), firstLot, 11);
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
        _recordNamedFunding(bytes32("second-installment"), secondLot, 7);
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

        // Installments explicitly name their lots; this fixture does not choose an allocation order.
        _recordNamedFunding(bytes32("first-completion"), firstLot, 50 ether - 11);
        _recordNamedFunding(bytes32("second-completion"), secondLot, 150 ether - 7);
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
