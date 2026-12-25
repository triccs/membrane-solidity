// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {DecimalNormalizer} from "../contracts/lib/DecimalNormalizer.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {ICollateral} from "../contracts/interfaces/IPhaseD.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorIncentiveFacet
} from "./mocks/MockDeploymentVaultProvenance.sol";
import {MockRegistry, MockToken} from "./CuratorVault.t.sol";

contract DecimalNormalizerHarness {
    function scale(uint8 decimals_) external pure returns (uint256) {
        return DecimalNormalizer.scale(decimals_);
    }

    function toCanonical(uint256 amount, uint8 decimals_, Math.Rounding rounding) external pure returns (uint256) {
        return DecimalNormalizer.toCanonical(amount, decimals_, rounding);
    }

    function fromCanonical(uint256 amount, uint8 decimals_, Math.Rounding rounding) external pure returns (uint256) {
        return DecimalNormalizer.fromCanonical(amount, decimals_, rounding);
    }

    function representable(uint256 amount, uint8 decimals_) external pure returns (bool) {
        return DecimalNormalizer.isCanonicalRepresentable(amount, decimals_);
    }
}

contract ArbitraryDecimalToken is ERC20 {
    uint8 private immutable _tokenDecimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _tokenDecimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract ArbitraryDecimalCollateral is ICollateral {
    function requireWithdrawAllowed(bytes32) external pure {}
    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}

    function currentMaxLTV(bytes32) external pure returns (uint256) {
        return 0;
    }

    function isAssetInOnboarding(bytes32) external pure returns (bool) {
        return false;
    }

    function isValidCollateral(bytes32) external pure returns (bool) {
        return true;
    }
}

contract DecimalBondVault {
    address public curator = address(0xC0FFEE);

    function setCurator(address nextCurator) external {
        curator = nextCurator;
    }

    function debitBridge(CuratorBondEscrow escrow, uint256 fundingId, uint256 amount) external returns (uint256) {
        return escrow.debitBridgeForLenderYield(fundingId, amount);
    }

    function onCuratorBondRecapitalized(uint256) external {}
}

contract DecimalBondRegistry {
    mapping(address => uint256) public trackedAum;
    mapping(address => uint256) public redemptionExposure;
    mapping(address => uint256) public effectiveRate;
    mapping(address => uint256) public owedPhi;
    mapping(address => address) public curatorBondEscrow;

    function setRate(address vault, uint256 rate) external {
        effectiveRate[vault] = rate;
    }

    function debitLoss(CuratorBondEscrow escrow, bytes32 incidentId, uint256 amount) external returns (uint256) {
        return escrow.debitForLoss(incidentId, amount);
    }
}

contract DecimalCarryFactory {
    address public immutable carryLedgerImplementation;

    constructor(address implementation_) {
        carryLedgerImplementation = implementation_;
    }

    function deploy(address vault, address asset, address registry, bytes32 salt) external returns (address ledger) {
        ledger = Clones.cloneDeterministic(carryLedgerImplementation, salt);
        CuratorCarryLedger(ledger).initialize(vault, asset, registry);
    }
}

contract DecimalVaultTracker {
    mapping(address => uint256) public drawnOf;
    mapping(address => uint256) public retiredOf;
    uint256 public cumulativePairedDeposited;
    uint256 public cumulativePairedSwappedIn;
    uint256 public seniorRefillEscrow;

    function drawForVault(uint256) external pure returns (uint256) {
        return 0;
    }

    function retireForVault(uint256) external pure returns (uint256) {
        return 0;
    }

    function convertRecallForVault(uint256) external pure returns (uint256) {
        return 0;
    }

    function liveVaultExposure(address vault) external view returns (uint256) {
        return drawnOf[vault] - retiredOf[vault];
    }

    function currentUtilizationFeeWad() external pure returns (uint256) {
        return 0;
    }
}

contract DecimalVaultEngine {
    address public immutable servedAsset;
    uint8 public immutable servedAssetDecimals;
    MockToken public immutable cdt;

    constructor(address servedAsset_, MockToken cdt_) {
        servedAsset = servedAsset_;
        servedAssetDecimals = ERC20(servedAsset_).decimals();
        cdt = cdt_;
    }

    function serve(CuratorVault vault, uint256 requestedNative, uint256 allocatedCdt, address receiver)
        external
        returns (uint256 served)
    {
        cdt.approve(address(vault), allocatedCdt);
        (served,) = vault.serveRedemption(requestedNative, allocatedCdt, receiver);
    }
}

contract ArbitraryPairedDecimalsTest is Test {
    address private constant OWNER = address(0xA11CE);
    address private constant GOVERNANCE = address(0xB0B);
    address private constant ALICE = address(0xA11);
    address private constant REVENUE = address(0xD157);
    bytes32 private constant TRANCHE_ASSET = bytes32("eth");
    address private constant VENUE = address(0xBEEF);
    uint256 private constant EXPOSURE = 1000e18;

    DecimalNormalizerHarness private normalizer;
    CuratorCarryLedger private carryImplementation;
    DecimalCarryFactory private carryFactory;

    function setUp() public {
        vm.warp(30 days);
        normalizer = new DecimalNormalizerHarness();
        carryImplementation = new CuratorCarryLedger();
        carryFactory = new DecimalCarryFactory(address(carryImplementation));
    }

    function test_RepresentativeHighDecimalDirectionsAndRejectSeventyEight() public view {
        assertEq(normalizer.scale(19), 10);
        assertEq(normalizer.scale(24), 1e6);
        assertEq(normalizer.scale(77), 1e59);

        assertEq(normalizer.toCanonical(19, 19, Math.Rounding.Floor), 1);
        assertEq(normalizer.toCanonical(19, 19, Math.Rounding.Ceil), 2);
        assertEq(normalizer.fromCanonical(1, 24, Math.Rounding.Floor), 1e6);
        assertEq(normalizer.fromCanonical(1, 77, Math.Rounding.Floor), 1e59);
        assertFalse(normalizer.representable(19, 19));
        assertTrue(normalizer.representable(20, 19));
    }

    function test_RejectsDecimalMetadataAboveSeventySeven() public {
        vm.expectRevert(abi.encodeWithSelector(DecimalNormalizer.InvalidDecimals.selector, uint8(78)));
        normalizer.scale(78);

        ArbitraryDecimalToken token78 = new ArbitraryDecimalToken("D78", "D78", 78);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidDecimals.selector, uint8(78)));
        carryFactory.deploy(address(this), address(token78), address(this), bytes32("reject-78"));
    }

    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_DirectionalRoundTripAcrossZeroThroughSeventySeven(uint8 decimals_, uint256 seed) public view {
        decimals_ = uint8(bound(decimals_, 0, 77));
        uint256 factor = normalizer.scale(decimals_);
        uint256 amount;
        if (decimals_ < 18) {
            amount = bound(seed, 0, type(uint256).max / factor);
        } else {
            amount = seed;
        }

        uint256 down = normalizer.toCanonical(amount, decimals_, Math.Rounding.Floor);
        uint256 up = normalizer.toCanonical(amount, decimals_, Math.Rounding.Ceil);
        assertLe(down, up);
        if (decimals_ > 18) assertLe(up - down, 1);

        uint256 nativeFloor = normalizer.fromCanonical(down, decimals_, Math.Rounding.Floor);
        assertLe(nativeFloor, amount);
        assertTrue(normalizer.representable(nativeFloor, decimals_));
        assertEq(normalizer.toCanonical(nativeFloor, decimals_, Math.Rounding.Floor), down);
    }

    function test_BondAndBridgeCoverageCeilInNativeUnits() public {
        uint8[4] memory cases = [uint8(6), 19, 24, 77];
        uint256[4] memory expected = [uint256(1), 10, 1e6, 1e59];

        for (uint256 i; i < cases.length; ++i) {
            ArbitraryDecimalToken paired = new ArbitraryDecimalToken("PAIR", "PAIR", cases[i]);
            DecimalBondVault vault = new DecimalBondVault();
            DecimalBondRegistry registry = new DecimalBondRegistry();
            registry.setRate(address(vault), 1e18);
            CuratorBondEscrow escrow =
                new CuratorBondEscrow(address(vault), address(registry), address(paired), address(0));

            assertEq(escrow.requiredBondForAum(1), expected[i], "bond floor rounded down");
            assertEq(escrow.requiredBridgeForAum(1), expected[i], "bridge floor rounded down");
        }
    }

    function test_SeventySevenDecimalBondAndBridgeFundAndSocializeLossProRata() public {
        address curatorA = address(0xA0);
        address curatorB = address(0xB0);
        uint256 contributionA = 2e76;
        uint256 contributionB = 3e76;
        uint256 debitAmount = 1e76;

        ArbitraryDecimalToken paired = new ArbitraryDecimalToken("PAIR77", "PAIR77", 77);
        DecimalBondVault vault = new DecimalBondVault();
        DecimalBondRegistry registry = new DecimalBondRegistry();
        CuratorBondEscrow escrow = new CuratorBondEscrow(address(vault), address(registry), address(paired), address(0));
        paired.mint(address(this), 1e77);
        paired.approve(address(escrow), type(uint256).max);

        vault.setCurator(curatorA);
        (uint256 receivedA, uint256 bondSharesA) = escrow.contribute(contributionA);
        (, uint256 bridgeSharesA) = escrow.contributeBridge(contributionA);
        vault.setCurator(curatorB);
        (uint256 receivedB, uint256 bondSharesB) = escrow.contribute(contributionB);
        (, uint256 bridgeSharesB) = escrow.contributeBridge(contributionB);

        assertEq(receivedA, contributionA);
        assertEq(receivedB, contributionB);
        assertEq(bondSharesA, contributionA, "large initial bond shares did not use overflow-safe scale");
        assertEq(bondSharesB, contributionB);
        assertEq(bridgeSharesA, contributionA, "large initial bridge shares did not use overflow-safe scale");
        assertEq(bridgeSharesB, contributionB);

        assertEq(registry.debitLoss(escrow, bytes32("d77-loss"), debitAmount), debitAmount);
        assertEq(vault.debitBridge(escrow, 1, debitAmount), debitAmount);

        assertEq(escrow.claimOf(curatorA), 16e75);
        assertEq(escrow.claimOf(curatorB), 24e75);
        assertEq(escrow.bridgeClaimOf(curatorA), 16e75);
        assertEq(escrow.bridgeClaimOf(curatorB), 24e75);
        assertEq(escrow.claimOf(curatorA) + escrow.claimOf(curatorB), escrow.totalBonded());
        assertEq(escrow.bridgeClaimOf(curatorA) + escrow.bridgeClaimOf(curatorB), escrow.bridgeAvailable());
    }

    function test_SeventySevenDecimalCanonicalAtomContributionsCannotOverflowShareSupply() public {
        address curatorA = address(0xA0);
        address curatorB = address(0xB0);
        uint256 oneCanonicalAtom = 1e59;

        ArbitraryDecimalToken paired = new ArbitraryDecimalToken("PAIR77", "PAIR77", 77);
        DecimalBondVault vault = new DecimalBondVault();
        DecimalBondRegistry registry = new DecimalBondRegistry();
        CuratorBondEscrow escrow = new CuratorBondEscrow(address(vault), address(registry), address(paired), address(0));
        paired.mint(address(this), 4 * oneCanonicalAtom);
        paired.approve(address(escrow), type(uint256).max);

        vault.setCurator(curatorA);
        (, uint256 bondSharesA) = escrow.contribute(oneCanonicalAtom);
        (, uint256 bridgeSharesA) = escrow.contributeBridge(oneCanonicalAtom);
        vault.setCurator(curatorB);
        (, uint256 bondSharesB) = escrow.contribute(oneCanonicalAtom);
        (, uint256 bridgeSharesB) = escrow.contributeBridge(oneCanonicalAtom);

        assertEq(bondSharesA, oneCanonicalAtom);
        assertEq(bondSharesB, oneCanonicalAtom);
        assertEq(bridgeSharesA, oneCanonicalAtom);
        assertEq(bridgeSharesB, oneCanonicalAtom);
        assertEq(escrow.totalShares(), 2 * oneCanonicalAtom);
        assertEq(escrow.bridgeTotalShares(), 2 * oneCanonicalAtom);
    }

    function test_StandardSizedInitialContributionPreservesHistoricalShareScale() public {
        ArbitraryDecimalToken paired = new ArbitraryDecimalToken("PAIR6", "PAIR6", 6);
        DecimalBondVault vault = new DecimalBondVault();
        DecimalBondRegistry registry = new DecimalBondRegistry();
        CuratorBondEscrow escrow = new CuratorBondEscrow(address(vault), address(registry), address(paired), address(0));
        paired.mint(address(this), 200e6);
        paired.approve(address(escrow), type(uint256).max);

        (, uint256 bondShares) = escrow.contribute(100e6);
        (, uint256 bridgeShares) = escrow.contributeBridge(100e6);

        assertEq(bondShares, 100e6 * 1e18);
        assertEq(bridgeShares, 100e6 * 1e18);
    }

    function test_RateRefreshNormalizesNineteenTwentyFourAndSeventySevenDecimals() public {
        uint8[3] memory cases = [uint8(19), 24, 77];
        uint256 expectedRate;

        for (uint256 i; i < cases.length; ++i) {
            uint8 decimals_ = cases[i];
            uint64 started = uint64(30 days + i * 14 days);
            vm.warp(started);
            ArbitraryDecimalToken asset = new ArbitraryDecimalToken("RATE", "RATE", decimals_);
            CuratorCarryLedger ledger = CuratorCarryLedger(
                carryFactory.deploy(address(this), address(asset), address(this), bytes32(uint256(i + 1)))
            );
            CuratorRateIndex index = new CuratorRateIndex(address(this));
            ledger.recordExposureCheckpoint(0, EXPOSURE);
            index.recordFirstDrawBootstrap(address(this), address(ledger), 1);
            ledger.recordVenueSupply(VENUE, 1, 0, 1, 1);

            vm.warp(uint256(started) + 14 days);
            uint256 oneToken = 10 ** uint256(decimals_);
            ledger.recordVenueWithdrawal(VENUE, oneToken + 1, 1, 1, 1);
            _refresh(index, ledger);
            (,,, uint256 rawRate,,,,,,) = index.publishedRateState(address(this));
            if (i == 0) expectedRate = rawRate;
            else assertEq(rawRate, expectedRate, "decimal direction changed annualized rate");
        }
    }

    function test_TransmuterHighDecimalExitSettlesExactlyAndLeavesDust() public {
        MembraneToken cdt = new MembraneToken("CDT", "CDT", OWNER);
        ArbitraryDecimalToken paired = new ArbitraryDecimalToken("PAIR24", "PAIR24", 24);
        ArbitraryDecimalCollateral collateral = new ArbitraryDecimalCollateral();
        Transmuter transmuter = new Transmuter(
            OWNER, GOVERNANCE, _config(address(collateral)), IERC20(address(cdt)), IERC20(address(paired))
        );

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        paired.mint(ALICE, 2e24 + 9);
        cdt.mint(ALICE, 7);
        vm.stopPrank();

        bytes32[] memory assets = new bytes32[](1);
        bool[] memory junior = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = TRANCHE_ASSET;
        amounts[0] = 2e18 + 7;

        vm.startPrank(ALICE);
        paired.approve(address(transmuter), 2e24);
        cdt.approve(address(transmuter), 7);
        transmuter.enterVault(ALICE, 7, 2e24, assets, junior, amounts, bytes32(0));
        paired.transfer(address(transmuter), 9);

        uint256 pairedBefore = paired.balanceOf(ALICE);
        uint256 cdtBefore = cdt.balanceOf(ALICE);
        transmuter.exitVault(ALICE, ALICE, assets, junior, amounts, Transmuter.WithdrawAs.PAIRED);
        vm.stopPrank();

        assertEq(paired.balanceOf(ALICE) - pairedBefore, 2e24);
        assertEq(cdt.balanceOf(ALICE) - cdtBefore, 7);
        assertEq(paired.balanceOf(address(transmuter)), 9, "sub-canonical dust escaped custody");
    }

    function test_CuratorVaultPartialIdleServiceFloorsAndRetainsTwentyFourDecimalDust() public {
        MockToken cdt = new MockToken("CDT", "CDT");
        ArbitraryDecimalToken paired = new ArbitraryDecimalToken("PAIR24", "PAIR24", 24);
        MockRegistry registry = new MockRegistry();
        registry.setCdt(address(cdt));
        registry.setRevenueDistributor(REVENUE);
        CuratorAllocator allocator = new CuratorAllocator(registry, address(cdt), address(paired));
        registry.setCuratorAllocator(address(allocator));
        DecimalVaultTracker tracker = new DecimalVaultTracker();
        registry.setTransmuter(address(tracker));
        DecimalVaultEngine engine = new DecimalVaultEngine(address(paired), cdt);
        registry.wireEngine(address(engine));

        CuratorVault vault = new CuratorVault(
            CuratorVault.CoreParams({
                owner: OWNER,
                asset: address(paired),
                name: "24-decimal Curator Vault",
                symbol: "24CV",
                cdt: address(cdt),
                registry: address(registry),
                drawTracker: address(tracker),
                revenueDistributor: REVENUE,
                timelock: 1 days,
                bufferTargetWad: 0
            }),
            address(new AllowAllDeploymentVaultProvenance()),
            deployCuratorIncentiveFacet()
        );

        paired.mint(ALICE, 1e6 + 5);
        vm.startPrank(ALICE);
        paired.approve(address(allocator), 1e6 + 5);
        allocator.allocate(address(vault), 1e6 + 5);
        vm.stopPrank();
        cdt.mint(address(engine), 2);

        uint256 served = engine.serve(vault, 2e6, 2, ALICE);
        assertEq(served, 1e6);
        assertEq(paired.balanceOf(ALICE), 1e6);
        assertEq(paired.balanceOf(address(vault)), 5);
        assertEq(vault.idleLedger(), 5);
        assertEq(vault.cdtBufferLedger(), 1);
        assertEq(cdt.balanceOf(address(engine)), 1);
        assertEq(vault.totalAssets(), 1e6 + 5, "redemption created or destroyed vault value");
    }

    function _refresh(CuratorRateIndex index, CuratorCarryLedger ledger) private {
        bool finalized = index.beginRateRefresh(address(this), address(ledger), type(uint256).max);
        while (!finalized) (finalized,) = index.continueRateRefresh(address(this), 32);
    }

    function _config(address collateral) private pure returns (Transmuter.TConfig memory) {
        return Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: collateral,
            acquisition_contract: address(0),
            revenue_distributor: REVENUE,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("PAIR"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }
}
