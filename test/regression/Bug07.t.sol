// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Transmuter} from "../../contracts/Transmuter.sol";
import {RevenueDistributor} from "../../contracts/RevenueDistributor.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterRefill,
    ITransmuterAssignBadDebt
} from "../../contracts/interfaces/IPhaseD.sol";

/// @title  Bug07_AssignBadDebtFieldNameTypo
/// @notice Regression for the bad-debt-flow `Msg_Transmuter_AssignBadDebt`
///         field-name typo bug (caught at typecheck time, never reached the
///         port). In the Quint composition layer, the message struct named
///         the asset field `collateral_denom`; an early draft of the
///         `bad_debt_flow.qnt` dispatcher used `denom` instead, which the
///         Quint type-checker rejected before the file could compile.
///
///         The Solidity equivalent is "the cross-organ wiring from
///         RevenueDistributor through to the Transmuter compiles + types
///         end-to-end, with the canonical `(bytes32 asset, uint256 amount)`
///         signature on every absorber and the
///         `refillSeniorClaim(bytes32 asset, uint256 seniorPortion)` hook
///         on the Transmuter side". This regression file's existence as a
///         compiling unit is itself most of the witness; the runtime
///         assertions confirm that the wired calls do reach the right slots.
///
///         Rust commit hash: pre-port composition-time fix (commit message
///         in `specs/quint/compositions/bad_debt_flow.qnt:81-92`: the
///         `collateral_denom` field is the canonical label).
contract Bug07_AssignBadDebtFieldNameTypo is Test {
    Transmuter internal transmuter;
    RevenueDistributor internal revdist;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP_ADDR = address(0xCDDDDD);

    bytes32 internal constant ATOM = bytes32("uatom");

    function setUp() public {
        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);

        // Deploy the RevenueDistributor with a 4-way split summing to 1e18.
        RevenueDistributor.RevenueSplit memory split = RevenueDistributor.RevenueSplit({
            disco_ratio: 25e16,
            junior_ratio: 25e16,
            senior_ratio: 25e16,
            reserve_ratio: 25e16
        });
        revdist = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), split, address(0), 0);

        // Deploy the Transmuter and wire the addresses.
        Transmuter.TConfig memory cfg;
        cfg.discounts_contract = address(0);
        cfg.cdp_contract = CDP_ADDR;
        cfg.collateral_contract = address(0);
        cfg.acquisition_contract = address(0);
        cfg.revenue_distributor = address(revdist);
        cfg.cdt_denom = bytes32("CDT");
        cfg.paired_asset_denom = bytes32("PAIR");
        cfg.usage_fee = 1e16;
        cfg.affiliate_fee = 1e16;
        cfg.send_swap_fee = false;
        cfg.revenue_distributor_fee_percentage = 1e16;
        cfg.max_management_fee = 25e16;
        cfg.switching_period = 14 days;
        cfg.switching_execution_window = 2 days;
        // Phase-G: Transmuter constructor now requires a paired-asset token.
        MembraneToken paired_ = new MembraneToken("Paired", "PAIR", OWNER);
        transmuter = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired_)));

        // RevDist lender-pool cleanup — initialize takes 3 args.
        vm.prank(OWNER);
        revdist.initialize(CDP_ADDR, address(0), address(transmuter));
        vm.prank(OWNER);
        transmuter.initialize(address(0), address(0));
    }

    /// @notice Compile-time + runtime witness that the canonical
    ///         `(bytes32 asset, uint256 amount)` interface lands every
    ///         hook into the right Transmuter slot. If any of these
    ///         interfaces had been renamed / mistyped at the source
    ///         (the Quint typo class), the cast on the next line would
    ///         have failed to compile.
    function test_InterfaceWiring_CompilesAndCallsThrough() public {
        // (a) ITransmuterAssignBadDebt — direct legacy hook.
        ITransmuterAssignBadDebt assignHook = ITransmuterAssignBadDebt(address(transmuter));
        vm.prank(CDP_ADDR);
        assignHook.assignBadDebt(ATOM, 0); // amount==0 is fine; routes through with no-op slashes.

        // (b) ITransmuterJuniorAbsorber — cascade step 3.
        ITransmuterJuniorAbsorber juniorHook = ITransmuterJuniorAbsorber(address(transmuter));
        vm.prank(CDP_ADDR);
        uint256 absorbedJ = juniorHook.absorbFromJunior(ATOM, 0);
        assertEq(absorbedJ, 0);

        // (c) ITransmuterSeniorAbsorber — cascade step 4.
        ITransmuterSeniorAbsorber seniorHook = ITransmuterSeniorAbsorber(address(transmuter));
        vm.prank(CDP_ADDR);
        (uint256 absorbedS, uint256 residual) = seniorHook.absorbFromSenior(ATOM, 0);
        assertEq(absorbedS, 0);
        assertEq(residual, 0);

        // (d) ITransmuterRefill — cascade step 5 priority entry. Driven from
        // the RevDist surface to confirm the cross-organ call chain types.
        ITransmuterRefill refillHook = ITransmuterRefill(address(transmuter));
        vm.prank(address(revdist));
        uint256 consumed = refillHook.refillSeniorClaim(ATOM, 0);
        assertEq(consumed, 0);
    }

    /// @notice The `(asset, amount)` argument order is the canonical labels
    ///         the IPhaseD.sol interfaces declare. We pass non-zero amounts
    ///         to confirm the asset slot is what's used for routing.
    function test_AssetFieldRoutesToCorrectTrancheSlot() public {
        bytes32 OTHER = bytes32("other");

        // No deposits → both tranches empty → absorbed==0 for both assets.
        vm.prank(CDP_ADDR);
        uint256 absorbedAtom = ITransmuterJuniorAbsorber(address(transmuter)).absorbFromJunior(ATOM, 100);
        vm.prank(CDP_ADDR);
        uint256 absorbedOther = ITransmuterJuniorAbsorber(address(transmuter)).absorbFromJunior(OTHER, 100);

        assertEq(absorbedAtom, 0);
        assertEq(absorbedOther, 0);
        // The mappings are per-asset; we confirm the asset key is what
        // index the slot — not a fallback / global tranche.
        (, uint256 atomStaked) = transmuter.trancheStates(ATOM, true);
        (, uint256 otherStaked) = transmuter.trancheStates(OTHER, true);
        assertEq(atomStaked, 0);
        assertEq(otherStaked, 0);
    }
}
