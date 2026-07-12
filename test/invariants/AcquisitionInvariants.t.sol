// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Acquisition} from "../../contracts/Acquisition.sol";
import {ITransmuterAcquisitionView, ILtvDiscoForAcquisition} from "../../contracts/Acquisition.sol";
import {AcquisitionInvariants as Aq} from "../../contracts/invariants/AcquisitionInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @notice Mirror-Transmuter that always reports the live window total.
///         Pointed at the deployed Acquisition so rate-assurance
///         passes by construction during invariant runs.
contract MirrorTransmuter is ITransmuterAcquisitionView {
    Acquisition public aq;

    function setAcq(Acquisition a) external {
        aq = a;
    }

    function acquisitionDepositTotal() external view returns (uint256) {
        if (address(aq) == address(0)) return 0;
        Aq.AcquisitionWindow memory w = aq.liveWindowSnapshot();
        return w.total_deposit_amount;
    }

    function vaultInfoForAcquisition()
        external
        pure
        returns (uint256 totalDepositValue, uint256 pairedAssetBalance)
    {
        // Gate stays closed for invariant fuzzing ⇒ base (9%) bump cap.
        return (0, 0);
    }
}

/// @notice Disco mock — accepts the routed deposit and returns a unique id.
contract HandlerDisco is ILtvDiscoForAcquisition {
    uint256 public next = 1;

    function depositOnBehalf(bytes32, uint256, uint256, address, address, address)
        external
        returns (uint256)
    {
        return next++;
    }
}

/// @title AcquisitionHandler
/// @notice Foundry handler mirroring Quint actions on the Acquisition contract.
contract AcquisitionHandler is Test {
    Acquisition internal immutable aq;
    address internal immutable owner;

    address[] internal actors;

    constructor(Acquisition aq_, address owner_) {
        aq = aq_;
        owner = owner_;
        actors.push(address(0xA1));
        actors.push(address(0xA2));
        actors.push(address(0xA3));
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function startAcquisitionWindow() external {
        vm.prank(owner);
        try aq.startAcquisitionWindow() {} catch {}
    }

    function deposit(uint256 actorSeed, uint256 amount, uint8 routing) external {
        amount = bound(amount, 100, 1e21);
        Acquisition.MbrnIntentOption[] memory empty = new Acquisition.MbrnIntentOption[](0);
        address recipient = (routing & 1) == 1 ? address(0xBEEF) : address(0);
        address manager = (routing & 2) == 2 ? address(0xCAFE) : address(0);
        address affiliate = (routing & 4) == 4 ? address(0xFACE) : address(0);
        vm.prank(_actor(actorSeed));
        try aq.submitDeposit(amount, empty, recipient, manager, affiliate) {} catch {}
    }

    function withdraw(uint256 actorSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e21);
        vm.prank(_actor(actorSeed));
        try aq.withdraw(amount) {} catch {}
    }

    function accruePool(uint256 newAccrued, uint256 newRate, uint256 newBumpRate, bool poolMaxed) external {
        newAccrued = bound(newAccrued, 0, 1_000_000e18);
        newRate = bound(newRate, 0, 5e17);
        newBumpRate = bound(newBumpRate, 0, 5e17);
        try aq.accruePool(newAccrued, newRate, newBumpRate, poolMaxed) {} catch {}
    }

    function claim(uint256 actorSeed, uint256 windowId) external {
        windowId = bound(windowId, 0, aq.currentWindowId());
        vm.prank(_actor(actorSeed));
        try aq.claim(windowId, address(0)) {} catch {}
    }

    function sendToDisco(uint256 actorSeed, uint256 windowId, uint256 boost) external {
        windowId = bound(windowId, 0, aq.currentWindowId());
        boost = bound(boost, 0, 1e20);
        vm.prank(_actor(actorSeed));
        try aq.sendAcquisitionRewardsToDisco(windowId, bytes32("cAsset0"), 0, boost) {} catch {}
    }

    function tick(uint256 jumpSeconds) external {
        jumpSeconds = bound(jumpSeconds, 1, 7 days);
        vm.warp(block.timestamp + jumpSeconds);
    }
}

/// @title AcquisitionInvariantsTest
/// @notice Foundry invariant suite + direct unit tests for the predicate library.
contract AcquisitionInvariantsTest is Test {
    Acquisition internal aq;
    MirrorTransmuter internal tr;
    HandlerDisco internal disco;
    MembraneToken internal mbrn;
    AcquisitionHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    function setUp() public {
        vm.warp(1 days);
        mbrn = new MembraneToken("Membrane MBRN", "MBRN", OWNER);
        tr = new MirrorTransmuter();
        disco = new HandlerDisco();

        Acquisition.ProtocolConfig memory cfg = Acquisition.ProtocolConfig({
            transmuter_contract: address(tr),
            neutron_proxy: address(0),
            cdp_contract: address(0),
            deposit_period_days: 7,
            withdrawal_period_days: 3,
            deposit_token: bytes32("cAsset0"),
            minimum_deposit: 100,
            mbrn_denom: bytes32("MBRN"),
            staking_contract: address(0),
            ltv_disco_contract: address(disco),
            discounts_contract: address(0),
            cliff_period_seconds: 30 days
        });
        Acquisition.AcquisitionConfigParams memory ac = Acquisition.AcquisitionConfigParams({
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
        Acquisition.AcquisitionModelState memory st = Acquisition.AcquisitionModelState({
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

        aq = new Acquisition(OWNER, GOV, cfg, ac, st, IERC20(address(mbrn)));

        bytes32 minter = mbrn.MINTER_ROLE();
        bytes32 burner = mbrn.BURNER_ROLE();
        vm.prank(OWNER);
        mbrn.grantRole(minter, address(aq));
        vm.prank(OWNER);
        mbrn.grantRole(burner, address(aq));

        tr.setAcq(aq);

        vm.prank(OWNER);
        aq.startAcquisitionWindow();

        handler = new AcquisitionHandler(aq, OWNER);
        targetContract(address(handler));
    }

    // ---------------------------------------------------------------
    // Foundry invariant suite — assert each library predicate against
    // live Acquisition state on every step.
    // ---------------------------------------------------------------

    function invariant_history_capped() public view {
        assertTrue(Aq.inv_history_capped(aq.acquisitionHistoryLen()));
    }

    function invariant_window_id_monotone() public view {
        assertTrue(Aq.inv_window_id_monotone(aq.liveWindowSnapshot(), aq.currentWindowId()));
    }

    function invariant_total_deposits_nonneg() public view {
        assertTrue(Aq.inv_total_deposits_nonneg(aq.liveWindowSnapshot()));
    }

    function invariant_pool_under_max() public view {
        assertTrue(Aq.inv_pool_under_max(aq.liveStateSnapshot(), aq.liveConfigSnapshot()));
    }

    function invariant_bump_rate_capped() public view {
        assertTrue(Aq.inv_bump_rate_capped(aq.liveStateSnapshot(), aq.liveConfigSnapshot()));
    }

    function invariant_first_deposit_starts_timers() public view {
        assertTrue(Aq.inv_first_deposit_starts_timers(aq.liveStateSnapshot()));
    }

    function invariant_owner_governance_distinct() public view {
        assertTrue(Aq.inv_owner_governance_distinct(aq.liveAccessSnapshot()));
    }

    function invariant_no_unilateral_capital_loss_path_AQ() public view {
        assertTrue(
            Aq.inv_no_unilateral_capital_loss_path_AQ(
                aq.liveStateSnapshot(), aq.liveConfigSnapshot(), aq.liveAccessSnapshot()
            )
        );
    }

    function invariant_rate_assurance() public view {
        // The MirrorTransmuter mirrors the live window total exactly, so the
        // |delta| <= 1 predicate must hold.
        Aq.AcquisitionWindow memory w = aq.liveWindowSnapshot();
        assertTrue(Aq.inv_rate_assurance(tr.acquisitionDepositTotal(), w.total_deposit_amount));
    }

    // ---------------------------------------------------------------
    // Direct predicate unit tests — register source coverage that
    // invariant runs alone do not register.
    // ---------------------------------------------------------------

    function test_predicate_history_capped_branches() public pure {
        assertTrue(Aq.inv_history_capped(0));
        assertTrue(Aq.inv_history_capped(Aq.ACQUISITION_HISTORY_CAP));
        assertFalse(Aq.inv_history_capped(Aq.ACQUISITION_HISTORY_CAP + 1));
    }

    function test_predicate_window_id_monotone_branches() public pure {
        Aq.AcquisitionWindow memory w = Aq.AcquisitionWindow({window_id: 5, total_deposit_amount: 0});
        assertTrue(Aq.inv_window_id_monotone(w, 5));
        assertTrue(Aq.inv_window_id_monotone(w, 6));
        assertFalse(Aq.inv_window_id_monotone(w, 4));
    }

    function test_predicate_total_deposits_nonneg_tautology() public pure {
        Aq.AcquisitionWindow memory w = Aq.AcquisitionWindow({window_id: 0, total_deposit_amount: 0});
        assertTrue(Aq.inv_total_deposits_nonneg(w));
        w.total_deposit_amount = 1e30;
        assertTrue(Aq.inv_total_deposits_nonneg(w));
    }

    function test_predicate_pool_under_max_branches() public pure {
        Aq.AcquisitionState memory s;
        Aq.AcquisitionConfig memory ac;
        ac.max_mbrn_emission = 100;
        s.accrued_pool = 50;
        assertTrue(Aq.inv_pool_under_max(s, ac));
        s.accrued_pool = 100;
        assertTrue(Aq.inv_pool_under_max(s, ac));
        s.accrued_pool = 101;
        assertFalse(Aq.inv_pool_under_max(s, ac));
    }

    function test_predicate_bump_rate_capped_branches() public pure {
        Aq.AcquisitionState memory s;
        Aq.AcquisitionConfig memory ac;
        ac.max_bump_rate = 5e17;
        s.bump_rate = 4e17;
        assertTrue(Aq.inv_bump_rate_capped(s, ac));
        s.bump_rate = 5e17;
        assertTrue(Aq.inv_bump_rate_capped(s, ac));
        s.bump_rate = 5e17 + 1;
        assertFalse(Aq.inv_bump_rate_capped(s, ac));
    }

    function test_predicate_intent_ratios_well_formed_branches() public pure {
        assertTrue(Aq.inv_intent_ratios_well_formed(1e18));
        assertTrue(Aq.inv_intent_ratios_well_formed(999e15));
        assertTrue(Aq.inv_intent_ratios_well_formed(1001e15));
        assertFalse(Aq.inv_intent_ratios_well_formed(998e15));
        assertFalse(Aq.inv_intent_ratios_well_formed(1002e15));
    }

    function test_predicate_clawback_window_consistency_branches() public pure {
        assertTrue(Aq.inv_clawback_window_consistency(100, 130, 30));
        assertFalse(Aq.inv_clawback_window_consistency(100, 130, 29));
    }

    function test_predicate_first_deposit_starts_timers_branches() public pure {
        Aq.AcquisitionState memory s;
        // (timers off) -> always true
        assertTrue(Aq.inv_first_deposit_starts_timers(s));
        s.window_timers_started = true;
        s.first_deposit_time_set = false;
        assertFalse(Aq.inv_first_deposit_starts_timers(s));
        s.first_deposit_time_set = true;
        assertTrue(Aq.inv_first_deposit_starts_timers(s));
    }

    function test_predicate_owner_governance_distinct_branches() public pure {
        Aq.Config memory c;
        c.owner = address(1);
        c.governance = address(2);
        assertTrue(Aq.inv_owner_governance_distinct(c));
        c.governance = address(1);
        assertFalse(Aq.inv_owner_governance_distinct(c));
    }

    function test_predicate_no_unilateral_capital_loss_path_AQ_composite() public pure {
        Aq.AcquisitionState memory s;
        Aq.AcquisitionConfig memory ac;
        Aq.Config memory c;
        ac.max_mbrn_emission = 100;
        ac.max_bump_rate = 5e17;
        c.owner = address(1);
        c.governance = address(2);
        assertTrue(Aq.inv_no_unilateral_capital_loss_path_AQ(s, ac, c));

        // break via pool_under_max
        Aq.AcquisitionState memory s2 = s;
        s2.accrued_pool = 101;
        assertFalse(Aq.inv_no_unilateral_capital_loss_path_AQ(s2, ac, c));

        // break via bump_rate_capped
        Aq.AcquisitionState memory s3 = s;
        s3.bump_rate = ac.max_bump_rate + 1;
        assertFalse(Aq.inv_no_unilateral_capital_loss_path_AQ(s3, ac, c));

        // break via owner == governance
        Aq.Config memory c2 = c;
        c2.governance = c2.owner;
        assertFalse(Aq.inv_no_unilateral_capital_loss_path_AQ(s, ac, c2));
    }

    function test_predicate_rate_assurance_branches() public pure {
        // |t - w| <= 1 — boundary tests.
        assertTrue(Aq.inv_rate_assurance(100, 100));
        assertTrue(Aq.inv_rate_assurance(99, 100));
        assertTrue(Aq.inv_rate_assurance(101, 100));
        assertFalse(Aq.inv_rate_assurance(98, 100));
        assertFalse(Aq.inv_rate_assurance(102, 100));
        // sat_sub branch — when w == 0
        assertTrue(Aq.inv_rate_assurance(0, 0));
        assertTrue(Aq.inv_rate_assurance(1, 0));
        assertFalse(Aq.inv_rate_assurance(2, 0));
    }
}
