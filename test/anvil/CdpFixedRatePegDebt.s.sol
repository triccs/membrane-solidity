// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin, ITransmuterPegSwap} from "../../contracts/Cdp.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {CdpFixedRate} from "../../contracts/lib/CdpFixedRate.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {Debt} from "../../contracts/Debt.sol";
import {SystemDiscounts} from "../../contracts/SystemDiscounts.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView,
    ILiquidationEngine
} from "../../contracts/interfaces/IPhaseD.sol";

// =====================================================================
// Minimal mocks — sized to drive the CDP path against anvil. Each mock
// implements the smallest viable surface; tests/mocks are NOT shared
// with production code.
// =====================================================================
contract MockReserve is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) { return 0; }
    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}
contract MockDiscoQ is ILtvDiscoQueueAuction {
    function queueAuction(bytes32, uint256) external pure returns (uint256) { return 0; }
}
contract MockJuniorM is ITransmuterJuniorAbsorber, ITransmuterTrancheView {
    function absorbFromJunior(bytes32, uint256) external pure returns (uint256) { return 0; }
    function trancheTotalStaked(bytes32) external pure returns (uint256) { return 0; }
}
contract MockSeniorM is ITransmuterSeniorAbsorber {
    function absorbFromSenior(bytes32, uint256 a) external pure returns (uint256, uint256) { return (0, a); }
}
contract MockEngineM is ILiquidationEngine {
    function hasArmedTimer(address, uint256) external pure returns (bool) {
        return false;
    }

    function clearRecoveredTimer(uint256, address) external pure {}

    function liquidate(uint256 _mpid, address _mowner, address) external { this.liquidate(_mpid, _mowner); } // Min-2: 3-arg overload
    function liquidate(uint256, address) external {}
}
contract MockDiscoOracle is IDiscoOracle {
    function queryAverageLTV(bytes32) external pure returns (uint256) { return 7e17; }
}
contract MockOracleM is IOracleMin {
    function getPrice(bytes32) external view returns (uint256, uint256) { return (1e18, block.timestamp); }
    function isPriceSafe(bytes32) external pure returns (bool) { return true; }
}
contract MockPegSwap is ITransmuterPegSwap {
    MembraneToken public cdt;
    MembraneToken public usdc;
    constructor(MembraneToken c, MembraneToken u) { cdt = c; usdc = u; }
    function transmute(bool, uint256 a, address r) external returns (uint256, uint256) {
        cdt.transferFrom(msg.sender, address(this), a);
        usdc.mint(r, a);
        return (a, 0);
    }
}

/// @notice Anvil end-to-end driver for the Stream 3 fixed-rate + peg-debt
///         port. Deploys mocks + the CDP, then runs the six scenarios from
///         the brief. Exits 0 on success, reverts on the first failed
///         assertion (`require`).
contract CdpFixedRatePegDebtScript is Script {
    bytes32 constant ATOM = bytes32("ATOM");

    function run() external {
        // Use anvil's default account #0 as deployer / owner. Account #1
        // serves as the governance address — AccessControl rejects
        // owner == governance.
        uint256 pk = vm.envOr("DEPLOYER_PK", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80));
        address deployer = vm.addr(pk);
        address governance = address(0xB0B);
        // The single broadcast wraps every deploy + tx so anvil sees one
        // session. Inside we manipulate block timestamp via vm.warp for
        // the accrual scenarios — anvil is OK with that during script
        // execution (we don't broadcast vm.warp).
        vm.startBroadcast(pk);

        // [STEP 1] Tokens.
        MembraneToken cdt = new MembraneToken("CDT", "CDT", deployer);
        MembraneToken usdc = new MembraneToken("USDC", "USDC", deployer);
        MembraneToken atomToken = new MembraneToken("ATOM", "ATOM", deployer);

        // [STEP 2] Collateral organ.
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[0].onboarding_window_end = 0;
        Collateral collateral = new Collateral(deployer, governance, genesis);
        MockDiscoOracle discoOracle = new MockDiscoOracle();
        collateral.initialize(address(discoOracle), address(0xD15C0));

        // [STEP 3] Discounts organ.
        SystemDiscounts sysd = new SystemDiscounts(deployer, governance);

        // [STEP 4] Oracle (1e18 ATOM).
        MockOracleM oracleM = new MockOracleM();

        // [STEP 5] Debt organ. Compute the CDP address one ahead so the
        // immutable cdpContract pointer aligns.
        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 100_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        address predictedCdp = vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 1);
        Debt debt = new Debt(deployer, governance, predictedCdp, IERC20(address(cdt)), seeded, 1e17);

        // [STEP 6] CDP.
        Cdp.ConstructorParams memory cp;
        cp.owner = deployer;
        cp.governance = governance;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.oracle = address(oracleM);
        cp.liqFee = 5e16;
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 0;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        Cdp cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "cdp address prediction mismatch");

        // [STEP 7] Wire roles.
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), deployer);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), deployer);
        debt.initialize(address(0), address(0xDEAD));

        // [STEP 8] Peg swap mock.
        MockPegSwap pegSwap = new MockPegSwap(cdt, usdc);
        usdc.grantRole(usdc.MINTER_ROLE(), address(pegSwap));

        // [STEP 9] CDP wiring.
        cdp.initialize(
            address(0xAACC),
            address(new MockEngineM()),
            address(new MockDiscoQ()),
            address(oracleM),
            address(new MockReserve()),
            address(new MockJuniorM()),
            address(new MockSeniorM())
        );
        cdp.registerSupplyCap(ATOM, 1_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setTransmuterForPeg(address(pegSwap));

        // [STEP 10] Fund "user" — we use deployer as the borrower for
        // simplicity. Mint balances + approve.
        atomToken.mint(deployer, 100_000e18);
        cdt.mint(deployer, 100_000e18);
        atomToken.approve(address(cdp), type(uint256).max);
        cdt.approve(address(cdp), type(uint256).max);

        // [STEP 11] Scenario 1: open position with 1000 ATOM collateral.
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: ATOM, amount: 1_000e18});
        uint256 pid = cdp.deposit(0, deployer, funds);
        require(pid != 0, "Scenario 1: deposit returned zero pid");
        console2.log("Scenario 1 passed: deposit pid =", pid);

        // [STEP 12] Scenario 2: increaseDebt 500 with 250 variable / 250 1m fixed split
        //            (50/50 ⇒ 50% fixed, way over the 20% cap). We use 80/20
        //            so the cap holds at the 20% boundary.
        CdpFixedRate.DebtSplit memory split;
        split.variable = 8e17;
        split.oneM = 2e17;
        cdp.increaseDebt(pid, ATOM, 500e18, false, split);
        require(cdp.creditMinted() == 500e18, "Scenario 2: creditMinted mismatch");
        console2.log("Scenario 2 passed: 500 CDT minted with 80/20 split");

        // [STEP 13] Scenario 3: time-jump 15 days + accrue. Assert pending interest > 0.
        //
        // We use `anvil_setNextBlockTimestamp` via vm.rpc to advance the
        // chain time on the wired node. `vm.warp` only affects in-memory
        // simulation state; the cheatcode below pushes the next-block
        // timestamp into anvil so subsequent broadcasts see the new now.
        uint256 nextTs = block.timestamp + 15 days;
        // Stop broadcasting for the RPC sequence so anvil sees the warp
        // before the next broadcast TX.
        vm.stopBroadcast();
        string[] memory params = new string[](1);
        params[0] = vm.toString(nextTs);
        vm.rpc("anvil_setNextBlockTimestamp", string(abi.encodePacked("[", vm.toString(nextTs), "]")));
        // Re-open broadcast so the accrue tx ships.
        vm.startBroadcast(pk);
        vm.warp(nextTs);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        cdp.accrue(deployer, ids);
        (, , uint256 pi, , ,) = cdp.position(pid);
        require(pi > 0, "Scenario 3: no interest accrued");
        console2.log("Scenario 3 passed: accrued interest =", pi);

        // [STEP 14] Scenario 4: peg-debt borrow. Mint 100 CDT → swap to USDC → assert USDC.
        uint256 usdcBefore = usdc.balanceOf(deployer);
        uint256 cdtBefore = cdt.balanceOf(deployer);
        CdpFixedRate.DebtSplit memory pegSplit;
        pegSplit.pegVariable = MembraneConstants.DECIMAL_FRACTIONAL;
        cdp.increaseDebt(pid, ATOM, 100e18, true, pegSplit);
        require(cdt.balanceOf(deployer) == cdtBefore, "Scenario 4: CDT balance changed");
        require(usdc.balanceOf(deployer) == usdcBefore + 100e18, "Scenario 4: USDC not credited");
        require(cdp.pegRateSegmentsLength(pid) == 1, "Scenario 4: peg segment missing");
        (uint256 pegAmt, , , , ) = cdp.pegRateSegmentAt(pid, 0);
        require(pegAmt == 100e18, "Scenario 4: peg seg amount wrong");
        console2.log("Scenario 4 passed: peg-debt routed to USDC");

        // [STEP 15] Scenario 5: cap breach. We exit the broadcast block
        // so this revert is observed in the in-memory script context only
        // (forge's --slow broadcast path treats an on-chain revert as a
        // failed tx and aborts the run, even if the script's try/catch
        // would otherwise mask it). The probing call is performed against
        // the same CDP instance with `vm.prank` so the owner check passes.
        funds[0].amount = 1_000e18;
        uint256 pid2 = cdp.deposit(0, deployer, funds);
        vm.stopBroadcast();
        CdpFixedRate.DebtSplit memory bad;
        bad.oneM = MembraneConstants.DECIMAL_FRACTIONAL;
        bool reverted = false;
        vm.prank(deployer);
        try cdp.increaseDebt(pid2, ATOM, 500e18, false, bad) { }
        catch (bytes memory rdata) {
            bytes4 sel;
            // memory-safe: reads the first word of an in-bounds `bytes` array.
            // The annotation matters beyond style — an un-annotated block
            // disables `memoryguard` for the enclosing Yul object, which
            // blocks stack-to-memory spilling and made this function the
            // "No memoryguard was present" stack-too-deep under
            // `forge coverage --ir-minimum`.
            assembly ("memory-safe") { sel := mload(add(rdata, 32)) }
            require(sel == Cdp.FixedRateCapExceeded.selector, "Scenario 5: wrong revert selector");
            reverted = true;
        }
        require(reverted, "Scenario 5: cap breach did not revert");
        vm.startBroadcast(pk);
        console2.log("Scenario 5 passed: cap breach reverted with FixedRateCapExceeded");

        // [STEP 16] Scenario 6: assert fixedRateCaps bucket equals position-level fixed sum.
        CdpFixedRate.FixedRateCaps memory caps = cdp.fixedRateCapsView();
        require(caps.oneMonth.amount == 100e18, "Scenario 6: bucket counter drift");
        console2.log("Scenario 6 passed: bucket counter = 100e18");

        vm.stopBroadcast();
        console2.log("All anvil scenarios passed.");
    }
}
