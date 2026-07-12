// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Acquisition} from "../contracts/Acquisition.sol";
import {ITransmuterAcquisitionView, ILtvDiscoForAcquisition} from "../contracts/Acquisition.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {AcquisitionInvariants as AqInv} from "../contracts/invariants/AcquisitionInvariants.sol";

/// @notice Minimal Transmuter mock that returns whatever we set.
contract MockTransmuter is ITransmuterAcquisitionView {
    uint256 public stored;
    uint256 public tvl;
    uint256 public paired;

    function setTotal(uint256 v) external {
        stored = v;
    }

    function setVaultInfo(uint256 tvl_, uint256 paired_) external {
        tvl = tvl_;
        paired = paired_;
    }

    function acquisitionDepositTotal() external view returns (uint256) {
        return stored;
    }

    function vaultInfoForAcquisition()
        external
        view
        returns (uint256 totalDepositValue, uint256 pairedAssetBalance)
    {
        return (tvl, paired);
    }
}

/// @notice Minimal Disco mock — records last call args.
contract MockDisco is ILtvDiscoForAcquisition {
    bytes32 public lastAsset;
    uint256 public lastSlot;
    uint256 public lastAmount;
    address public lastRecipient;
    address public lastManager;
    address public lastAffiliate;
    uint256 public callCount;
    uint256 public nextDepositId = 42;

    function depositOnBehalf(
        bytes32 asset,
        uint256 slot,
        uint256 amount,
        address recipient,
        address manager,
        address affiliate
    ) external returns (uint256 depositId) {
        lastAsset = asset;
        lastSlot = slot;
        lastAmount = amount;
        lastRecipient = recipient;
        lastManager = manager;
        lastAffiliate = affiliate;
        callCount += 1;
        depositId = nextDepositId;
    }
}

contract AcquisitionTest is Test {
    Acquisition internal aq;
    MembraneToken internal mbrn;
    MockTransmuter internal tr;
    MockDisco internal disco;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant CAROL = address(0x3333);

    bytes32 internal constant CASSET = bytes32("cAsset0");
    bytes32 internal constant MBRN_DENOM = bytes32("MBRN");

    function _baseConfig() internal view returns (Acquisition.ProtocolConfig memory) {
        return Acquisition.ProtocolConfig({
            transmuter_contract: address(tr),
            neutron_proxy: address(0),
            cdp_contract: address(0),
            deposit_period_days: 7,
            withdrawal_period_days: 3,
            deposit_token: CASSET,
            minimum_deposit: 100,
            mbrn_denom: MBRN_DENOM,
            staking_contract: address(0),
            ltv_disco_contract: address(disco),
            discounts_contract: address(0),
            cliff_period_seconds: 30 days
        });
    }

    function _baseAcqCfg() internal pure returns (Acquisition.AcquisitionConfigParams memory) {
        return Acquisition.AcquisitionConfigParams({
            base_acquisition_rate: 1e16,
            initial_acquisition_amount: 0,
            max_mbrn_emission: 1_000_000e18,
            target_utilization: 5e17,
            bump_increment: 1e15,
            bump_interval_seconds: 1 days,
            reduction_speed_multiplier: 1e18,
            efficiency_threshold: 5e17,
            max_rate_change_per_mutation: 1e17,
            max_bump_rate: 5e17,
            mutation_cooldown_seconds: 1 days,
            accrual_ramp_seconds: 1 days,
            accrual_ramp_start_fraction: 1e17
        });
    }

    function _baseState() internal pure returns (Acquisition.AcquisitionModelState memory) {
        return Acquisition.AcquisitionModelState({
            current_acquisition_rate: 1e16,
            accrued_pool: 0,
            last_accrual_time: 0,
            pool_maxed: false,
            bump_rate: 0,
            last_bump_time: 0,
            window_timers_started: false,
            first_deposit_time_set: false,
            first_deposit_time: 0,
            deposit_event_count: 0,
            total_new_deposits: 0,
            last_mutation_efficiency_set: false,
            last_mutation_efficiency: 0,
            last_mutation_time_set: false,
            last_mutation_time: 0,
            efficiency_clamped: false
        });
    }

    function setUp() public {
        // Move time forward so `block.timestamp` is non-trivial.
        vm.warp(1 days);

        mbrn = new MembraneToken("Membrane MBRN", "MBRN", OWNER);
        tr = new MockTransmuter();
        disco = new MockDisco();

        aq = new Acquisition(OWNER, GOV, _baseConfig(), _baseAcqCfg(), _baseState(), IERC20(address(mbrn)));

        // Phase O Stream 3.A — cross-organ wiring folded into `initialize`.
        vm.prank(OWNER);
        aq.initialize(address(disco), address(tr));

        bytes32 minter = mbrn.MINTER_ROLE();
        bytes32 burner = mbrn.BURNER_ROLE();
        vm.prank(OWNER);
        mbrn.grantRole(minter, address(aq));
        vm.prank(OWNER);
        mbrn.grantRole(burner, address(aq));

        vm.prank(OWNER);
        aq.startAcquisitionWindow();
    }

    function _emptyIntents() internal pure returns (Acquisition.MbrnIntentOption[] memory) {
        return new Acquisition.MbrnIntentOption[](0);
    }

    // ---------------------------------------------------------------
    // Constructor / init
    // ---------------------------------------------------------------

    function test_Constructor_RejectsZeroMbrn() public {
        Acquisition.ProtocolConfig memory cfg = _baseConfig();
        Acquisition.AcquisitionConfigParams memory ac = _baseAcqCfg();
        Acquisition.AcquisitionModelState memory st = _baseState();
        vm.expectRevert(Acquisition.ZeroAmount.selector);
        new Acquisition(OWNER, GOV, cfg, ac, st, IERC20(address(0)));
    }

    function test_Constructor_OwnerGovernanceCollision() public {
        Acquisition.ProtocolConfig memory cfg = _baseConfig();
        Acquisition.AcquisitionConfigParams memory ac = _baseAcqCfg();
        Acquisition.AcquisitionModelState memory st = _baseState();
        vm.expectRevert(MembraneAccessControl.OwnerGovernanceCollision.selector);
        new Acquisition(OWNER, OWNER, cfg, ac, st, IERC20(address(mbrn)));
    }

    function test_StartWindow_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        aq.startAcquisitionWindow();
    }

    function test_StartWindow_IncrementsId() public {
        uint256 idBefore = aq.currentWindowId();
        vm.prank(OWNER);
        aq.startAcquisitionWindow();
        assertEq(aq.currentWindowId(), idBefore + 1);
    }

    // ---------------------------------------------------------------
    // submitDeposit — variant matrix on (recipient, manager, affiliate)
    // ---------------------------------------------------------------

    function test_SubmitDeposit_None_None_None() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        assertTrue(aq.depositExists(ALICE, aq.currentWindowId()));
        assertEq(disco.callCount(), 0);
    }

    function test_SubmitDeposit_Some_None_None() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), CAROL, address(0), address(0));
        assertEq(disco.lastRecipient(), CAROL);
        assertEq(disco.lastManager(), address(0));
        assertEq(disco.lastAffiliate(), address(0));
        assertEq(disco.lastAmount(), 1_000);
        assertEq(disco.callCount(), 1);
    }

    function test_SubmitDeposit_None_Some_None() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), CAROL, address(0));
        assertEq(disco.lastManager(), CAROL);
    }

    function test_SubmitDeposit_None_None_Some() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), CAROL);
        assertEq(disco.lastAffiliate(), CAROL);
    }

    function test_SubmitDeposit_Some_Some_Some() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), CAROL, BOB, ALICE);
        assertEq(disco.lastRecipient(), CAROL);
        assertEq(disco.lastManager(), BOB);
        assertEq(disco.lastAffiliate(), ALICE);
    }

    function test_SubmitDeposit_RevertsBelowMinimum() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Acquisition.DepositTooSmall.selector, uint256(1), uint256(100)));
        aq.submitDeposit(1, _emptyIntents(), address(0), address(0), address(0));
    }

    function test_SubmitDeposit_RevertsAfterDepositPeriod() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        vm.warp(block.timestamp + 8 days);
        vm.prank(BOB);
        vm.expectRevert();
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
    }

    function test_SubmitDeposit_NoDiscoConfigured_Reverts() public {
        // Phase O Stream 3.A — `setLtvDisco` is gone. Stand up a fresh
        // Acquisition with the disco slot left zero in `initialize` to
        // exercise the "NoDiscoConfigured" branch.
        Acquisition aq2 = new Acquisition(OWNER, GOV, _baseConfig(), _baseAcqCfg(), _baseState(), IERC20(address(mbrn)));
        vm.prank(OWNER);
        aq2.initialize(address(0), address(tr));
        bytes32 minter = mbrn.MINTER_ROLE();
        bytes32 burner = mbrn.BURNER_ROLE();
        vm.prank(OWNER);
        mbrn.grantRole(minter, address(aq2));
        vm.prank(OWNER);
        mbrn.grantRole(burner, address(aq2));
        vm.prank(OWNER);
        aq2.startAcquisitionWindow();

        vm.prank(ALICE);
        vm.expectRevert(Acquisition.NoDiscoConfigured.selector);
        aq2.submitDeposit(1_000, _emptyIntents(), CAROL, address(0), address(0));
    }

    function test_SubmitDeposit_BadIntents_Reverts() public {
        Acquisition.MbrnIntentOption[] memory ints = new Acquisition.MbrnIntentOption[](1);
        ints[0] = Acquisition.MbrnIntentOption({
            kind: Acquisition.MbrnIntentKind.Stake,
            asset: bytes32(0),
            slot: 0,
            recipient: address(0),
            ratio: 5e17,
            lockDurationSet: false,
            lockDurationDays: 0
        });
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Acquisition.IntentRatiosNotOne.selector, uint256(5e17)));
        aq.submitDeposit(1_000, ints, address(0), address(0), address(0));
    }

    function test_SubmitDeposit_GoodIntents_Persisted() public {
        Acquisition.MbrnIntentOption[] memory ints = new Acquisition.MbrnIntentOption[](2);
        ints[0] = Acquisition.MbrnIntentOption({
            kind: Acquisition.MbrnIntentKind.Stake,
            asset: bytes32(0),
            slot: 0,
            recipient: address(0),
            ratio: 4e17,
            lockDurationSet: false,
            lockDurationDays: 0
        });
        ints[1] = Acquisition.MbrnIntentOption({
            kind: Acquisition.MbrnIntentKind.SendToAddress,
            asset: bytes32(0),
            slot: 0,
            recipient: BOB,
            ratio: 6e17,
            lockDurationSet: false,
            lockDurationDays: 0
        });
        vm.prank(ALICE);
        aq.submitDeposit(1_000, ints, address(0), address(0), address(0));
        assertEq(aq.intentsRatioSum(ALICE), 1e18);
        assertTrue(aq.userIntentsSet(ALICE));
        Acquisition.MbrnIntentOption[] memory back = aq.getIntents(ALICE);
        assertEq(back.length, 2);
        assertEq(back[1].recipient, BOB);
    }

    // ---------------------------------------------------------------
    // Lazy timer activation
    // ---------------------------------------------------------------

    function test_LazyTimer_FirstDepositActivates() public {
        AqInv.AcquisitionWindow memory w0 = aq.liveWindowSnapshot();
        assertEq(w0.total_deposit_amount, 0);

        uint64 tBefore = uint64(block.timestamp);

        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));

        AqInv.AcquisitionState memory s = aq.liveStateSnapshot();
        assertTrue(s.window_timers_started);
        assertTrue(s.first_deposit_time_set);

        AqInv.AcquisitionWindow memory w1 = aq.liveWindowSnapshot();
        assertEq(w1.total_deposit_amount, 1_000);

        // Lazy-timer ends are not on the snapshot; assert via a follow-up
        // deposit attempt past the implied deposit_end.
        vm.warp(uint256(tBefore) + 8 days);
        vm.prank(BOB);
        vm.expectRevert();
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
    }

    function test_LazyTimer_SecondDepositKeepsTimers() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        AqInv.AcquisitionState memory s1 = aq.liveStateSnapshot();
        vm.warp(block.timestamp + 1 days);
        vm.prank(BOB);
        aq.submitDeposit(2_000, _emptyIntents(), address(0), address(0), address(0));
        AqInv.AcquisitionState memory s2 = aq.liveStateSnapshot();
        assertEq(s1.first_deposit_time_set ? 1 : 0, s2.first_deposit_time_set ? 1 : 0);
        AqInv.AcquisitionWindow memory w = aq.liveWindowSnapshot();
        assertEq(w.total_deposit_amount, 3_000);
    }

    // ---------------------------------------------------------------
    // Withdraw / clawback
    // ---------------------------------------------------------------

    function test_Withdraw_Partial() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        vm.prank(ALICE);
        aq.withdraw(400);
        Acquisition.AcquisitionDeposit memory d = aq.getDeposit(ALICE, aq.currentWindowId());
        assertEq(d.amount, 600);
        AqInv.AcquisitionWindow memory w = aq.liveWindowSnapshot();
        assertEq(w.total_deposit_amount, 600);
    }

    function test_Withdraw_PartialWithMultipleDepositors() public {
        // Bob also deposits — Alice's full withdraw is < window total.
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        vm.prank(BOB);
        aq.submitDeposit(500, _emptyIntents(), address(0), address(0), address(0));
        // Alice withdraws her full 1000 — window goes from 1500 to 500.
        vm.prank(ALICE);
        aq.withdraw(1_000);
        AqInv.AcquisitionWindow memory w = aq.liveWindowSnapshot();
        assertEq(w.total_deposit_amount, 500);
        assertFalse(aq.depositExists(ALICE, aq.currentWindowId()));
        assertTrue(aq.depositExists(BOB, aq.currentWindowId()));
    }

    function test_Withdraw_Full_Deletes() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        vm.prank(ALICE);
        aq.withdraw(1_000);
        assertFalse(aq.depositExists(ALICE, aq.currentWindowId()));
    }

    function test_Withdraw_RejectsExceeding() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        vm.prank(ALICE);
        vm.expectRevert();
        aq.withdraw(2_000);
    }

    function test_Withdraw_NoDepositReverts() public {
        vm.prank(BOB);
        vm.expectRevert();
        aq.withdraw(1);
    }

    function test_Withdraw_PostCliffNoClawback() public {
        // hasDisco=true, isAfterWithdrawal=true, beforeCliff=false → no clawback.
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.warp(block.timestamp + 11 days);
        vm.prank(ALICE);
        aq.sendAcquisitionRewardsToDisco(wid, CASSET, 0, 100);

        vm.warp(block.timestamp + 31 days); // past cliff
        vm.recordLogs();
        vm.prank(ALICE);
        aq.withdraw(1_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("DepositWithdrawn(address,uint256,uint256,bool)");
        bool clawbackFlag = true;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig) {
                (, bool flag) = abi.decode(logs[i].data, (uint256, bool));
                clawbackFlag = flag;
            }
        }
        assertFalse(clawbackFlag);
    }

    function test_Withdraw_TriggersClawback() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);

        vm.warp(block.timestamp + 11 days);
        vm.prank(ALICE);
        aq.sendAcquisitionRewardsToDisco(wid, CASSET, 0, 100);

        vm.recordLogs();
        vm.prank(ALICE);
        aq.withdraw(1_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // Find the DepositWithdrawn event and decode the data.
        bytes32 sig = keccak256("DepositWithdrawn(address,uint256,uint256,bool)");
        bool found = false;
        bool clawbackFlag = false;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig) {
                (uint256 amt, bool flag) = abi.decode(logs[i].data, (uint256, bool));
                amt;
                clawbackFlag = flag;
                found = true;
                break;
            }
        }
        assertTrue(found, "DepositWithdrawn not emitted");
        assertTrue(clawbackFlag, "clawback not flagged");
    }

    // ---------------------------------------------------------------
    // accruePool
    // ---------------------------------------------------------------

    function test_AccruePool_HappyPath() public {
        aq.accruePool(50e18, 1e16, 1e15, false);
        AqInv.AcquisitionState memory s = aq.liveStateSnapshot();
        assertEq(s.accrued_pool, 50e18);
        assertEq(s.bump_rate, 1e15);
    }

    function test_AccruePool_RejectsRateAboveBump() public {
        vm.expectRevert();
        aq.accruePool(0, 1e18, 0, false); // > max_bump_rate, > current_acquisition_rate
    }

    function test_AccruePool_AcceptsRateAtCap() public {
        aq.accruePool(0, 5e17, 1e15, false); // boundary — passes
        AqInv.AcquisitionState memory s = aq.liveStateSnapshot();
        assertEq(s.bump_rate, 1e15);
    }

    function test_AccruePool_RejectsBumpAboveCap() public {
        vm.expectRevert();
        aq.accruePool(0, 1e16, 1e18, false);
    }

    /// @notice Split bump cap: default 9%, rises to the configured ceiling
    ///         only when the Transmuter clears BOTH the 10M TVL gate and the
    ///         >90% utilization gate. (Test config caps max_bump_rate at 50%.)
    function test_AccruePool_BumpCap_SplitGate() public {
        // Ungated (tr TVL = 0): cap is the 9% base. A 20% bump is rejected.
        vm.expectRevert();
        aq.accruePool(0, 1e16, 2e17, false);

        // Clear BOTH gates: TVL = 10M, paired = 0 ⇒ utilization = 100% > 90%.
        tr.setVaultInfo(10_000_000e18, 0);
        aq.accruePool(0, 1e16, 2e17, false); // now allowed (cap = min(100%, 50%) = 50%)
        AqInv.AcquisitionState memory s = aq.liveStateSnapshot();
        assertEq(s.bump_rate, 2e17, "elevated cap admits the 20% bump");
    }

    /// @notice The elevated cap requires BOTH gates; either alone stays at base.
    function test_AccruePool_BumpCap_RequiresBothGates() public {
        // TVL just below 10M, utilization 100% ⇒ still base (9%) ⇒ reject 20%.
        tr.setVaultInfo(10_000_000e18 - 1, 0);
        vm.expectRevert();
        aq.accruePool(0, 1e16, 2e17, false);

        // TVL >= 10M but utilization = 50% (paired = half) ⇒ base ⇒ reject 20%.
        tr.setVaultInfo(10_000_000e18, 5_000_000e18);
        vm.expectRevert();
        aq.accruePool(0, 1e16, 2e17, false);
    }

    function test_AccruePool_RateAssurance_Holds() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        aq.accruePool(0, 1e16, 1e15, false);
    }

    function test_AccruePool_RateAssurance_FailsOnDrift() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(500);
        vm.expectRevert();
        aq.accruePool(0, 1e16, 1e15, false);
    }

    function test_AccruePool_RateAssurance_NoTransmuterIsNoOp() public {
        // Phase O Stream 3.A — `setTransmuter` is gone. Spin up a fresh
        // Acquisition initialised with `transmuter = address(0)` to
        // exercise the no-op rate-assurance branch.
        Acquisition aq2 = new Acquisition(OWNER, GOV, _baseConfig(), _baseAcqCfg(), _baseState(), IERC20(address(mbrn)));
        vm.prank(OWNER);
        aq2.initialize(address(disco), address(0));
        bytes32 minter = mbrn.MINTER_ROLE();
        bytes32 burner = mbrn.BURNER_ROLE();
        vm.prank(OWNER);
        mbrn.grantRole(minter, address(aq2));
        vm.prank(OWNER);
        mbrn.grantRole(burner, address(aq2));
        vm.prank(OWNER);
        aq2.startAcquisitionWindow();
        aq2.accruePool(0, 1e16, 1e15, false);
    }

    function test_AccruePool_HistoryCaps() public {
        for (uint256 i = 0; i < 5; ++i) {
            aq.accruePool(0, 1e16, 1e15, false);
        }
        assertEq(aq.acquisitionHistoryLen(), 5);
    }

    function test_AccruePool_HistoryStopsAtCap() public {
        // Hammer accruePool > ACQUISITION_HISTORY_CAP (365) times. Once at
        // the cap, further calls do not increment.
        uint256 cap = 365;
        for (uint256 i = 0; i < cap; ++i) {
            aq.accruePool(0, 1e16, 1e15, false);
        }
        assertEq(aq.acquisitionHistoryLen(), cap);
        // One more call — the else branch fires; counter stays at cap.
        aq.accruePool(0, 1e16, 1e15, false);
        assertEq(aq.acquisitionHistoryLen(), cap);
    }

    function test_AccruePool_PoolUnderMaxRevert() public {
        // Set max_mbrn_emission to a small value via direct state poking
        // (we can't config-change AcquisitionConfigParams in this port).
        // Instead, exercise the failure by passing newAccrued > max_emission.
        uint256 maxE = 1_000_000e18;
        vm.expectRevert();
        aq.accruePool(maxE + 1, 1e16, 1e15, false);
    }

    // ---------------------------------------------------------------
    // claim
    // ---------------------------------------------------------------

    function test_Claim_PreCliff_Reverts() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.prank(ALICE);
        vm.expectRevert();
        aq.claim(wid, address(0));
    }

    function test_Claim_PostCliff_HappyPath() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.warp(block.timestamp + 31 days);
        vm.prank(ALICE);
        aq.claim(wid, address(0));
        assertFalse(aq.depositExists(ALICE, wid));
    }

    // Phase O Stream 3.D — `setMbrnClaimAmount` was deleted. With no
    // remaining production path to set `mbrn_claim_amount_set = true`,
    // the claim path always mints zero. Below we lock in the zero-mint
    // contract (which is the on-spec behaviour now that the
    // reply-chain-equivalent owner setter is gone — the tokenfactory
    // reply that populates the claim amount is not yet ported).
    function test_Claim_PostCliff_ZeroMintWithoutClaimSetter() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.warp(block.timestamp + 31 days);
        uint256 preBal = mbrn.balanceOf(ALICE);
        vm.prank(ALICE);
        aq.claim(wid, address(0));
        // No path materializes mbrn_claim_amount → zero mint, deposit cleared.
        assertEq(mbrn.balanceOf(ALICE), preBal);
        assertFalse(aq.depositExists(ALICE, wid));
    }

    function test_Claim_NoDeposit_Reverts() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(BOB);
        vm.expectRevert();
        aq.claim(wid, address(0));
    }

    function test_Claim_Override_OnlyClaimsForUser() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.warp(block.timestamp + 31 days);
        vm.prank(BOB);
        aq.claim(wid, ALICE);
        assertFalse(aq.depositExists(ALICE, wid));
    }

    // ---------------------------------------------------------------
    // sendAcquisitionRewardsToDisco
    // ---------------------------------------------------------------

    function test_SendDisco_BeforeWithdrawalEnd_Reverts() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.prank(ALICE);
        vm.expectRevert();
        aq.sendAcquisitionRewardsToDisco(wid, CASSET, 0, 100);
    }

    /// @notice REGRESSION (C5): the caller-supplied `boostedAmount` argument is
    ///         IGNORED — routing to disco mints only the deposit's accrued
    ///         entitlement (`mbrn_claim_amount`), which no path has set here, so
    ///         the mint is 0. Pre-fix, the arbitrary `250` was minted directly,
    ///         making this a permissionless unbounded-MBRN-mint primitive.
    function test_SendDisco_PostWithdrawal_HappyPath() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.warp(block.timestamp + 11 days);
        vm.prank(ALICE);
        aq.sendAcquisitionRewardsToDisco(wid, CASSET, 5, 250);

        // The caller passed 250, but nothing was minted — no entitlement accrued.
        assertEq(mbrn.balanceOf(address(aq)), 0, "C5: caller-supplied amount is not minted");
        Acquisition.AcquisitionDeposit memory d = aq.getDeposit(ALICE, wid);
        assertTrue(d.sent_to_disco);
        assertEq(d.disco_slot, 5);
        assertEq(d.disco_asset, CASSET);
        assertEq(d.claimed_mbrn_amount, 0, "C5: routed entitlement is 0, not the caller's 250");
    }

    /// @notice REGRESSION (C5): routing to disco is one-shot. Pre-fix, the
    ///         function had no replay guard, so it could be called repeatedly on
    ///         the same deposit to mint a caller-chosen amount each time.
    function test_SendDisco_C5_SecondCallReverts() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.warp(block.timestamp + 11 days);
        vm.prank(ALICE);
        aq.sendAcquisitionRewardsToDisco(wid, CASSET, 0, 999_999e18);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Acquisition.AlreadySentToDisco.selector, ALICE, wid));
        aq.sendAcquisitionRewardsToDisco(wid, CASSET, 0, 999_999e18);
    }

    function test_SendDisco_NoDeposit_Reverts() public {
        uint256 wid = aq.currentWindowId();
        vm.warp(block.timestamp + 11 days);
        vm.prank(BOB);
        vm.expectRevert();
        aq.sendAcquisitionRewardsToDisco(wid, CASSET, 0, 100);
    }

    function test_SendDisco_ZeroBoost_NoMint() public {
        uint256 wid = aq.currentWindowId();
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        tr.setTotal(1_000);
        vm.warp(block.timestamp + 11 days);
        vm.prank(ALICE);
        aq.sendAcquisitionRewardsToDisco(wid, CASSET, 0, 0);
        assertEq(mbrn.balanceOf(address(aq)), 0);
    }

    // ---------------------------------------------------------------
    // Admin / setters / config change
    // ---------------------------------------------------------------

    function test_Initialize_OnlyOwner() public {
        // Phase O Stream 3.A regression — `initialize` is owner-gated.
        Acquisition aq2 = new Acquisition(OWNER, GOV, _baseConfig(), _baseAcqCfg(), _baseState(), IERC20(address(mbrn)));
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        aq2.initialize(address(0x999), address(0x999));

        vm.prank(OWNER);
        aq2.initialize(address(0x999), address(0x999));
    }

    function test_Initialize_RevertsSecondCall() public {
        // Phase O Stream 3.A regression — `initialize` is one-shot.
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        aq.initialize(address(0x999), address(0x999));
    }

    function test_RenounceOwnership_BlocksSetters() public {
        // Phase O Stream 3.A+3.D regression — post-renounce, EVERY
        // owner-gated setter is dead. With `setMbrnClaimAmount` deleted
        // in Stream 3.D, we exercise `initialize` (one-shot owner-gated)
        // as the canonical "renounce blocks owner paths" check.
        vm.prank(OWNER);
        aq.renounceOwnership();
        Acquisition aq2 = new Acquisition(OWNER, GOV, _baseConfig(), _baseAcqCfg(), _baseState(), IERC20(address(mbrn)));
        // Initialize is gated by `whenInitialized` on `renounceOwnership` —
        // we MUST initialize first, then renounce, then assert that owner
        // paths revert. (Initialized requirement is the Stream 3.A
        // structural witness that ownership cannot be renounced before
        // cross-organ wiring is set.)
        vm.prank(OWNER);
        aq2.initialize(address(0x111), address(0x222));
        vm.prank(OWNER);
        aq2.renounceOwnership();
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        aq2.initialize(address(0x999), address(0x999));
    }

    function test_ApplyConfig_MinimumDeposit() public {
        bytes32 fid = bytes32("acq.minimum_deposit");
        bytes memory v = abi.encode(uint256(500));
        vm.prank(OWNER);
        aq.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        aq.executeConfigChange(fid);
    }

    function test_ApplyConfig_CliffPeriod() public {
        bytes32 fid = bytes32("acq.cliff_period_seconds");
        bytes memory v = abi.encode(uint64(60 days));
        vm.prank(OWNER);
        aq.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        aq.executeConfigChange(fid);
    }

    function test_ApplyConfig_DepositPeriodDays() public {
        bytes32 fid = bytes32("acq.deposit_period_days");
        bytes memory v = abi.encode(uint64(14));
        vm.prank(OWNER);
        aq.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        aq.executeConfigChange(fid);
    }

    function test_ApplyConfig_WithdrawalPeriodDays() public {
        bytes32 fid = bytes32("acq.withdrawal_period_days");
        bytes memory v = abi.encode(uint64(7));
        vm.prank(OWNER);
        aq.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        aq.executeConfigChange(fid);
    }

    function test_ApplyConfig_UnknownField() public {
        bytes32 fid = bytes32("acq.bogus");
        bytes memory v = abi.encode(uint256(1));
        vm.prank(OWNER);
        aq.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        aq.executeConfigChange(fid);
    }

    // ---------------------------------------------------------------
    // Snapshots / getters / NotSelf
    // ---------------------------------------------------------------

    function test_LiveSnapshots_ReturnConsistentState() public {
        vm.prank(ALICE);
        aq.submitDeposit(1_000, _emptyIntents(), address(0), address(0), address(0));
        AqInv.AcquisitionState memory s = aq.liveStateSnapshot();
        assertTrue(s.window_timers_started);
        AqInv.AcquisitionWindow memory w = aq.liveWindowSnapshot();
        assertEq(w.total_deposit_amount, 1_000);
        AqInv.AcquisitionConfig memory ac = aq.liveConfigSnapshot();
        assertEq(ac.max_mbrn_emission, 1_000_000e18);
        AqInv.Config memory c = aq.liveAccessSnapshot();
        assertEq(c.owner, OWNER);
        assertEq(c.governance, GOV);
    }

    function test_GetIntents_EmptyByDefault() public view {
        Acquisition.MbrnIntentOption[] memory back = aq.getIntents(BOB);
        assertEq(back.length, 0);
        assertFalse(aq.userIntentsSet(BOB));
    }

    function test_GetDeposit_DefaultIsZero() public view {
        Acquisition.AcquisitionDeposit memory d = aq.getDeposit(BOB, 1);
        assertEq(d.amount, 0);
    }
}
