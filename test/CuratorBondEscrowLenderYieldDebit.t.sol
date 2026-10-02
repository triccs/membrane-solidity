// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {ICuratorBondEscrow} from "../contracts/interfaces/ICuratorBondEscrow.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";

contract BridgeDebitToken is ERC20 {
    uint8 private immutable _nativeDecimals;
    bool public feeEnabled;

    constructor(uint8 decimals_) ERC20("Paired", "PAIR") {
        _nativeDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _nativeDecimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFeeEnabled(bool enabled) external {
        feeEnabled = enabled;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (feeEnabled && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, value);
        }
    }
}

contract BridgeDebitVault {
    address public curator;

    constructor(address curator_) {
        curator = curator_;
    }

    function setCurator(address next) external {
        curator = next;
    }

    function debitBridge(ICuratorBondEscrow escrow, uint256 fundingId, uint256 amount)
        external
        returns (uint256 debited)
    {
        return escrow.debitBridgeForLenderYield(fundingId, amount);
    }
}

contract CuratorBondEscrowLenderYieldDebitTest is Test {
    address internal constant CURATOR_A = address(0xCA);
    address internal constant CURATOR_B = address(0xCB);
    address internal constant CONTRIBUTOR = address(0xC0);
    address internal constant STRANGER = address(0xBAD);

    BridgeDebitToken internal paired;
    BridgeDebitVault internal vault;
    CuratorBondEscrow internal escrow;

    function setUp() public {
        paired = new BridgeDebitToken(6);
        vault = new BridgeDebitVault(CURATOR_A);
        escrow = new CuratorBondEscrow(address(vault), address(this), address(paired), address(0));
        _contribute(escrow, paired, 100e6);
    }

    function _contribute(CuratorBondEscrow target, BridgeDebitToken token, uint256 amount) internal {
        token.mint(CONTRIBUTOR, amount);
        vm.startPrank(CONTRIBUTOR);
        token.approve(address(target), amount);
        target.contributeBridge(amount);
        vm.stopPrank();
    }

    function test_PartialDebitTransfersExactNativeUnitsAndSpreadsShareLoss() public {
        uint256 sharesBefore = escrow.bridgeTotalShares();

        uint256 debited = vault.debitBridge(escrow, 1, 40e6);

        assertEq(debited, 40e6);
        assertEq(paired.balanceOf(address(vault)), 40e6);
        assertEq(paired.balanceOf(address(escrow)), 60e6);
        assertEq(escrow.bridgeAvailable(), 60e6);
        assertEq(escrow.bridgeDeficit(), 40e6);
        assertEq(escrow.bridgeTotalShares(), sharesBefore);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 60e6);
        assertTrue(escrow.bridgeFundingProcessed(1));
        assertEq(escrow.backedBridge(), 60e6, "deficit incorrectly counted as physical backing");
    }

    function test_DebitIsCappedByAvailableAndFullDepletionResetsShareEpoch() public {
        uint256 epochBefore = escrow.bridgeShareEpoch();

        uint256 debited = vault.debitBridge(escrow, 2, 150e6);

        assertEq(debited, 100e6);
        assertEq(escrow.bridgeAvailable(), 0);
        assertEq(escrow.bridgeDeficit(), 100e6);
        assertEq(escrow.bridgeTotalShares(), 0);
        assertEq(escrow.bridgeSharesOf(CURATOR_A), 0);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 0);
        assertEq(escrow.bridgeShareEpoch(), epochBefore + 1);

        _contribute(escrow, paired, 25e6);
        assertEq(escrow.bridgeAvailable(), 25e6);
        assertEq(escrow.bridgeDeficit(), 100e6);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 25e6);
    }

    /// @dev BO1 characterization only: the current epoch reset leaves an
    ///      outstanding vault recovery deficit with no externally visible
    ///      historical owner. Physical bridge shares and claims should remain
    ///      zero at zero backing; a future repair needs a separate nonphysical
    ///      recovery-entitlement view without selecting repayment policy here.
    function test_CurrentFullDepletionLeavesDeficitWithoutHistoricalOwner_BO1Characterization() public {
        uint256 epochBefore = escrow.bridgeShareEpoch();
        assertGt(escrow.bridgeSharesOf(CURATOR_A), 0);

        assertEq(vault.debitBridge(escrow, 12, 100e6), 100e6);

        assertEq(escrow.bridgeDeficit(), 100e6, "vault recovery deficit disappeared");
        assertEq(escrow.bridgeAvailable(), 0);
        assertEq(escrow.bridgeShareEpoch(), epochBefore + 1);
        assertEq(escrow.bridgeSharesOf(CURATOR_A), 0, "current code exposes historical ownership");
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 0, "current code exposes a historical recovery claim");
    }

    function test_ReplayCannotDrainLaterContributions() public {
        assertEq(vault.debitBridge(escrow, 3, 30e6), 30e6);
        _contribute(escrow, paired, 20e6);

        vm.expectRevert(abi.encodeWithSelector(ICuratorBondEscrow.BridgeFundingAlreadyProcessed.selector, 3));
        vault.debitBridge(escrow, 3, 30e6);

        assertEq(escrow.bridgeAvailable(), 90e6);
        assertEq(escrow.bridgeDeficit(), 30e6);
        assertEq(paired.balanceOf(address(vault)), 30e6);
    }

    function test_EmptyBridgeStillLatchesFundingIdAgainstLaterCapital() public {
        vault.debitBridge(escrow, 4, 100e6);
        assertEq(vault.debitBridge(escrow, 5, 25e6), 0);
        assertTrue(escrow.bridgeFundingProcessed(5));

        _contribute(escrow, paired, 25e6);
        vm.expectRevert(abi.encodeWithSelector(ICuratorBondEscrow.BridgeFundingAlreadyProcessed.selector, 5));
        vault.debitBridge(escrow, 5, 25e6);

        assertEq(escrow.bridgeAvailable(), 25e6);
        assertEq(escrow.bridgeDeficit(), 100e6);
    }

    function test_PartialDebitSuccessorThirdPartyRefillMintsLiveSharesWithoutRepayingHistoricalDeficit() public {
        vault.debitBridge(escrow, 6, 40e6);
        vault.setCurator(CURATOR_B);

        _contribute(escrow, paired, 25e6);
        assertEq(escrow.bridgeDeficit(), 40e6);
        assertEq(escrow.bridgeAvailable(), 85e6);
        assertGt(escrow.bridgeSharesOf(CURATOR_B), 0);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 60e6);

        _contribute(escrow, paired, 80e6);
        assertEq(escrow.bridgeDeficit(), 40e6, "refill above deficit must preserve recovery due");
        assertEq(escrow.bridgeAvailable(), 165e6);
        assertGt(escrow.bridgeClaimOf(CURATOR_B), 100e6);
        assertEq(paired.balanceOf(address(escrow)), 165e6);
    }

    function test_FullDepletionSuccessorThirdPartyRefillPreservesOldRecoveryAndNewOwnership() public {
        uint256 oldEpoch = escrow.bridgeShareEpoch();
        assertEq(vault.debitBridge(escrow, 16, 100e6), 100e6);
        vault.setCurator(CURATOR_B);

        _contribute(escrow, paired, 150e6);

        assertEq(escrow.bridgeShareEpoch(), oldEpoch + 1);
        assertEq(escrow.bridgeSharesOf(CURATOR_A), 0);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 0);
        assertGt(escrow.bridgeSharesOf(CURATOR_B), 0);
        assertEq(escrow.bridgeClaimOf(CURATOR_B), 150e6);
        assertEq(escrow.bridgeAvailable(), 150e6);
        assertEq(escrow.bridgeDeficit(), 100e6, "old recovery due survives successor refill");
        assertEq(paired.balanceOf(address(escrow)), 150e6);
    }

    function test_PartialDebitSpreadsLossAcrossHistoricalCuratorsProRata() public {
        vault.debitBridge(escrow, 7, 100e6);
        _contribute(escrow, paired, 60e6);
        vault.setCurator(CURATOR_B);
        _contribute(escrow, paired, 40e6);

        uint256 sharesBefore = escrow.bridgeTotalShares();
        vault.debitBridge(escrow, 8, 25e6);

        assertEq(escrow.bridgeClaimOf(CURATOR_A), 45e6);
        assertEq(escrow.bridgeClaimOf(CURATOR_B), 30e6);
        assertEq(escrow.bridgeTotalShares(), sharesBefore);
        assertEq(escrow.bridgeAvailable(), 75e6);
    }

    function test_OnlyImmutableVaultMayDebit() public {
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(ICuratorBondEscrow.NotVault.selector, STRANGER));
        escrow.debitBridgeForLenderYield(9, 1);

        assertFalse(escrow.bridgeFundingProcessed(9));
        assertEq(escrow.bridgeAvailable(), 100e6);
    }

    function test_ZeroFundingIdAndAmountRejectWithoutConsumingIdentity() public {
        vm.expectRevert(ICuratorBondEscrow.ZeroBridgeFundingId.selector);
        vault.debitBridge(escrow, 0, 1);

        vm.expectRevert(ICuratorBondEscrow.ZeroBridgeDebitAmount.selector);
        vault.debitBridge(escrow, 10, 0);

        assertFalse(escrow.bridgeFundingProcessed(10));
        assertEq(escrow.bridgeAvailable(), 100e6);
    }

    function test_FeeOnTransferDebitRollsBackCustodyAccountingAndFundingId() public {
        paired.setFeeEnabled(true);

        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InexactBridgeLenderYieldDebit.selector,
                uint256(50e6),
                uint256(50e6),
                uint256(50e6 - 1)
            )
        );
        vault.debitBridge(escrow, 11, 50e6);

        assertFalse(escrow.bridgeFundingProcessed(11));
        assertEq(escrow.bridgeAvailable(), 100e6);
        assertEq(escrow.bridgeDeficit(), 0);
        assertEq(paired.balanceOf(address(escrow)), 100e6);
        assertEq(paired.balanceOf(address(vault)), 0);
    }

    function test_ZeroSixAndEighteenDecimalDebitsRemainNativeExact() public {
        _assertNativeExact(0, 3, 2, 12);
        _assertNativeExact(6, 3e6 + 1, 2e6 + 1, 13);
        _assertNativeExact(18, 3e18 + 1, 2e18 + 1, 14);
    }

    function _assertNativeExact(uint8 decimals_, uint256 contributed, uint256 requested, uint256 fundingId) internal {
        BridgeDebitToken token = new BridgeDebitToken(decimals_);
        BridgeDebitVault targetVault = new BridgeDebitVault(CURATOR_A);
        CuratorBondEscrow target =
            new CuratorBondEscrow(address(targetVault), address(this), address(token), address(0));
        _contribute(target, token, contributed);

        uint256 debited = targetVault.debitBridge(target, fundingId, requested);

        assertEq(debited, requested);
        assertEq(token.balanceOf(address(targetVault)), requested);
        assertEq(target.bridgeAvailable(), contributed - requested);
        assertEq(target.bridgeDeficit(), requested);
    }

    function testFuzz_DebitConservesAvailableAndSpentCapital(uint256 requested) public {
        requested = bound(requested, 1, 200e6);
        uint256 expected = requested < 100e6 ? requested : 100e6;

        uint256 debited = vault.debitBridge(escrow, 15, requested);

        assertEq(debited, expected);
        assertEq(escrow.bridgeAvailable() + escrow.bridgeDeficit(), 100e6);
        assertEq(paired.balanceOf(address(escrow)) + paired.balanceOf(address(vault)), 100e6);
    }

    function testFuzz_LiveShareRefillCannotDecreaseHistoricalDeficit(uint256 debit, uint256 refill) public {
        debit = bound(debit, 1, 100e6);
        refill = bound(refill, 1, 200e6);
        assertEq(vault.debitBridge(escrow, 17, debit), debit);
        uint256 historicalDeficit = escrow.bridgeDeficit();
        uint256 availableBefore = escrow.bridgeAvailable();
        uint256 sharesBefore = escrow.bridgeTotalShares();
        vault.setCurator(CURATOR_B);

        _contribute(escrow, paired, refill);

        assertGt(escrow.bridgeTotalShares(), sharesBefore);
        assertGt(escrow.bridgeSharesOf(CURATOR_B), 0);
        assertEq(escrow.bridgeAvailable(), availableBefore + refill);
        assertEq(escrow.bridgeDeficit(), historicalDeficit);
        assertEq(paired.balanceOf(address(escrow)), escrow.bridgeAvailable());
    }
}
