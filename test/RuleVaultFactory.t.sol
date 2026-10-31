// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RuleVaultFactory, LqBidderDeployer} from "../contracts/vaults/rulevaults/RuleVaultFactory.sol";
import {LqBidderVault} from "../contracts/vaults/rulevaults/LqBidderVault.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {KeeperExecutionReserveLedger} from "../contracts/vaults/KeeperExecutionReserveLedger.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {MockToken} from "./CuratorVault.t.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorIncentiveFacet,
    deployCuratorInitCodeStores,
    deployCuratorVaultFactory
} from "./mocks/MockDeploymentVaultProvenance.sol";

contract RuleFactoryCdpSource {
    address public immutable liquidationEngine = address(this);
}

contract RuleFactoryAllocatorSource {
    address public immutable cdp;

    constructor(address cdp_) {
        cdp = cdp_;
    }
}

contract RuleFactoryRegistrySource {
    address public immutable curatorAllocator;
    address public immutable transmuter;

    constructor(address curatorAllocator_, address transmuter_) {
        curatorAllocator = curatorAllocator_;
        transmuter = transmuter_;
    }
}

/// @title  RuleVaultFactory (W7 — factory recognition for rule vaults)
/// @notice The factory is a BEHAVIOR-PRESERVING SUPERSET of
///         `CuratorVaultFactory`. Tests: the split `LqBidderDeployer` wiring
///         and its CREATE2 prediction, LqBidder minting + the SHARED
///         `isCuratorVault` / `isFactoryVault` recognition set that
///         `CuratorRegistry.list()` gates on, dual enumeration
///         (`allVaults` vs `allLqBidderVaults`), the inherited curator-vault
///         path staying byte-identical, and param/salt rejection.
contract RuleVaultFactoryTest is Test {
    LqBidderDeployer internal deployer;
    RuleVaultFactory internal factory;
    MockToken internal cdt;
    /// @dev The template constructor now reads `liqQueue.getQueue(trancheAsset)`
    ///      (static-ladder deploy check — owner ruling 2026-09-02,
    ///      docs/LQBIDDER-STATIC-TIER-DUAL-CRANK-DESIGN.md §1: every rung must
    ///      satisfy `1 <= tier <= maxPremium` and the queue must EXIST). A dummy
    ///      `liqQueue` address would revert every construction, so the factory
    ///      fixture wires a REAL LiqQueue (mirrors the LqBidderVault.t.sol setUp).
    MockToken internal coll;
    LiqQueue internal liq;
    LiquidationEscrow internal esc;
    address internal liqQueueAddr;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant TRANSMUTER = address(0x7A417);
    address internal constant REGISTRY = address(0x5E6157);
    address internal constant REVDIST = address(0xDDDD);
    address internal constant DRAW = address(0xD4A9);
    address internal constant CREATOR = address(0xC7EA704);
    address internal constant SELLROUTER = address(0x5E11);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal cdpSource;
    RuleFactoryRegistrySource internal registrySource;

    bytes32 internal constant ASSET = bytes32("eth");
    uint256 internal constant PROTOCOL_RATE = 1e17; // 10%

    event LqBidderVaultCreated(address indexed vault, address indexed creator, bytes32 indexed salt);

    function setUp() public {
        cdt = new MockToken("CDT", "CDT");
        deployer = new LqBidderDeployer();
        (address headStore, address tailStore) = deployCuratorInitCodeStores();
        factory = new RuleVaultFactory(
            deployer,
            address(new AllowAllDeploymentVaultProvenance()),
            deployCuratorIncentiveFacet(),
            headStore,
            tailStore,
            address(new CuratorCarryLedger()),
            address(new BridgeRecoveryLedger()),
            address(new KeeperExecutionReserveLedger())
        );
        cdpSource = address(new RuleFactoryCdpSource());
        RuleFactoryAllocatorSource allocatorSource = new RuleFactoryAllocatorSource(cdpSource);
        registrySource = new RuleFactoryRegistrySource(address(allocatorSource), DRAW);

        // Real LiqQueue so the template's constructor ladder check (rungs within
        // [1, maxPremium], queue must exist) has something to read. Ladder is
        // {1,5,10}, so the queue's maxPremium must be >= 10.
        coll = new MockToken("ETHC", "ETHC");
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1000,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        liq = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(liq));
        vm.startPrank(OWNER);
        liq.initialize(address(0xF0F0));
        liq.addQueue(ASSET, 10, 1_000_000e18, IERC20(address(coll)));
        vm.stopPrank();
        liqQueueAddr = address(liq);
    }

    function _tiers() internal pure returns (uint256[] memory t) {
        t = new uint256[](3);
        t[0] = 1;
        t[1] = 5;
        t[2] = 10;
    }

    function _weights() internal pure returns (uint256[] memory w) {
        w = new uint256[](3);
        w[0] = 5e17;
        w[1] = 3e17;
        w[2] = 2e17;
    }

    function _lqParams() internal view returns (LqBidderVault.Params memory) {
        return LqBidderVault.Params({
            transmuter: TRANSMUTER,
            cdt: address(cdt),
            trancheAsset: ASSET,
            junior: false,
            registry: REGISTRY,
            liqQueue: liqQueueAddr,
            sellRouter: SELLROUTER,
            crankFeeBps: 300,
            // Static-ladder + dual-crank params (owner ruling 2026-09-02):
            // kick multiplier 1.3x oracle, 1-day linear decay to the sale floor.
            auctionStartMultWad: 13e17,
            auctionDuration: 1 days,
            name: "LQ Bidder CDT",
            symbol: "lqbCDT",
            tiers: _tiers(),
            weights: _weights()
        });
    }

    function _curatorParams() internal view returns (CuratorVault.CoreParams memory) {
        return CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(cdt),
            name: "Curator CDT Vault",
            symbol: "cvCDT",
            cdt: address(cdt),
            registry: address(registrySource),
            drawTracker: DRAW,
            revenueDistributor: REVDIST,
            timelock: 1 days,
            bufferTargetWad: 1e17
        });
    }

    function _completeCuratorVaultAdmission(address vault_) internal {
        CuratorVault vault = CuratorVault(vault_);
        vm.startPrank(OWNER);
        vault.setCdpContract(cdpSource);
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
    }

    // ================================================================
    // Constructor wiring
    // ================================================================

    function test_Constructor_StoresTheSplitDeployer() public view {
        assertEq(address(factory.lqDeployer()), address(deployer), "deployer not wired");
        assertEq(factory.allVaultsLength(), 0);
        assertEq(factory.allLqBidderVaultsLength(), 0);
    }

    /// @dev The split exists purely for EIP-170: the factory must NOT embed a
    ///      second template's init code and must stay under the code cap.
    function test_Constructor_FactoryStaysUnderEip170() public {
        // Size pin is production-codegen-specific: coverage instrumentation
        // (--ir-minimum, optimizer off) inflates the factory to ~35k. Skip
        // under the coverage run (COVERAGE exported by scripts/coverage.sh +
        // the foundry.yml coverage step); enforced in plain `forge test`.
        if (vm.envOr("COVERAGE", false)) return;
        assertLt(address(factory).code.length, 24_576, "factory exceeds EIP-170");
        assertGt(address(deployer).code.length, 0, "deployer has no code");
        assertLt(type(RuleVaultFactory).creationCode.length, 49_152, "factory initcode exceeds EIP-3860");
    }

    // ================================================================
    // LqBidderVault minting + recognition + enumeration
    // ================================================================

    function test_CreateLqBidder_DeploysRecordsAndEnumerates() public {
        vm.prank(CREATOR);
        address vault = factory.createLqBidderVault(_lqParams(), bytes32(uint256(1)));

        assertTrue(vault != address(0));
        assertGt(vault.code.length, 0, "no template code deployed");

        // SHARED recognition set — this is the whole point of the superset.
        assertTrue(factory.isCuratorVault(vault), "not in the recognition set");
        assertTrue(factory.isFactoryVault(vault), "CuratorRegistry gate would reject it");

        // Dual enumeration: the shared list AND the LqBidder-specific list.
        assertEq(factory.allVaultsLength(), 1);
        assertEq(factory.allVaults(0), vault);
        assertEq(factory.allLqBidderVaultsLength(), 1);
        assertEq(factory.allLqBidderVaults(0), vault);
    }

    function test_CreateLqBidder_ConstructorArgsLandAsImmutables() public {
        address vault = factory.createLqBidderVault(_lqParams(), bytes32(uint256(1)));
        LqBidderVault v = LqBidderVault(vault);

        assertEq(address(v.transmuter()), TRANSMUTER, "transmuter not wired");
        assertEq(address(v.cdt()), address(cdt), "cdt not wired");
        assertEq(v.asset(), address(cdt), "4626 asset must be CDT");
        assertEq(v.trancheAsset(), ASSET);
        assertFalse(v.junior(), "senior side expected");
        assertEq(v.registry(), REGISTRY);
        assertEq(v.name(), "LQ Bidder CDT");
        assertEq(v.symbol(), "lqbCDT");

        uint256[] memory t = v.tiers();
        uint256[] memory w = v.weights();
        assertEq(t.length, 3);
        assertEq(t[0], 1);
        assertEq(t[2], 10);
        assertEq(w[0], 5e17);
        assertEq(w[2], 2e17);

        // The template pre-approves the transmuter to pull its CDT.
        assertEq(cdt.allowance(vault, TRANSMUTER), type(uint256).max, "tranche approval missing");
    }

    function test_CreateLqBidder_EmitsCreationEvent() public {
        bytes32 salt = bytes32(uint256(99));
        address predicted = deployer.predict(_lqParams(), salt);

        vm.expectEmit(true, true, true, true, address(factory));
        emit LqBidderVaultCreated(predicted, CREATOR, salt);

        vm.prank(CREATOR);
        factory.createLqBidderVault(_lqParams(), salt);
    }

    function test_CreateLqBidder_TwoSaltsTwoDistinctVaults() public {
        address v1 = factory.createLqBidderVault(_lqParams(), bytes32(uint256(1)));
        address v2 = factory.createLqBidderVault(_lqParams(), bytes32(uint256(2)));

        assertTrue(v1 != v2, "salt did not change the address");
        assertTrue(factory.isCuratorVault(v1) && factory.isCuratorVault(v2));
        assertEq(factory.allLqBidderVaultsLength(), 2);
        assertEq(factory.allLqBidderVaults(0), v1);
        assertEq(factory.allLqBidderVaults(1), v2);
        assertEq(factory.allVaultsLength(), 2);
    }

    function test_Recognition_UnmintedAddressIsNotRecognized() public {
        // A LqBidderVault deployed OUTSIDE the factory must not be listable.
        LqBidderVault rogue = new LqBidderVault(_lqParams());
        assertFalse(factory.isCuratorVault(address(rogue)), "rogue vault recognized");
        assertFalse(factory.isFactoryVault(address(rogue)));
        assertFalse(factory.isFactoryVault(address(0xBEEF)));
        assertEq(factory.allVaultsLength(), 0);
    }

    // ================================================================
    // CREATE2 determinism through the split deployer
    // ================================================================

    function test_Predict_MatchesTheDeployedAddress() public {
        bytes32 salt = keccak256("deterministic");
        address predicted = deployer.predict(_lqParams(), salt);
        address actual = factory.createLqBidderVault(_lqParams(), salt);
        assertEq(actual, predicted, "predict/deploy divergence");
    }

    function test_Predict_ParamsChangeTheAddress() public view {
        bytes32 salt = bytes32(uint256(7));
        LqBidderVault.Params memory p = _lqParams();
        address a = deployer.predict(p, salt);
        p.junior = true;
        address b = deployer.predict(p, salt);
        assertTrue(a != b, "init-code hash ignored a constructor arg");
    }

    function test_Predict_SaltChangesTheAddress() public view {
        address a = deployer.predict(_lqParams(), bytes32(uint256(7)));
        address b = deployer.predict(_lqParams(), bytes32(uint256(8)));
        assertTrue(a != b);
    }

    function test_CreateLqBidder_DuplicateSaltAndParamsReverts() public {
        bytes32 salt = bytes32(uint256(42));
        factory.createLqBidderVault(_lqParams(), salt);
        // CREATE2 collision on identical (initcode, salt).
        vm.expectRevert();
        factory.createLqBidderVault(_lqParams(), salt);
        // ...and nothing was recorded twice.
        assertEq(factory.allLqBidderVaultsLength(), 1);
        assertEq(factory.allVaultsLength(), 1);
    }

    // ================================================================
    // Invalid template params are rejected by the template constructor
    // ================================================================

    function test_CreateLqBidder_RejectsZeroTransmuter() public {
        LqBidderVault.Params memory p = _lqParams();
        p.transmuter = address(0);
        vm.expectRevert(LqBidderVault.ZeroAddress.selector);
        factory.createLqBidderVault(p, bytes32(uint256(1)));
    }

    function test_CreateLqBidder_RejectsZeroCdt() public {
        LqBidderVault.Params memory p = _lqParams();
        p.cdt = address(0);
        vm.expectRevert(LqBidderVault.ZeroAddress.selector);
        factory.createLqBidderVault(p, bytes32(uint256(1)));
    }

    // `RejectsZeroRevenueDistributor` / `RejectsProtocolRateAboveWad` removed:
    // an LQ bidder takes no protocol fee, so neither param exists to validate.

    function test_CreateLqBidder_RejectsEmptyLadder() public {
        LqBidderVault.Params memory p = _lqParams();
        p.tiers = new uint256[](0);
        p.weights = new uint256[](0);
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        factory.createLqBidderVault(p, bytes32(uint256(1)));
    }

    function test_CreateLqBidder_RejectsLadderLengthMismatch() public {
        LqBidderVault.Params memory p = _lqParams();
        p.weights = new uint256[](2);
        p.weights[0] = 1e18;
        p.weights[1] = 1e18;
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        factory.createLqBidderVault(p, bytes32(uint256(1)));
    }

    function test_CreateLqBidder_RejectsZeroWeight() public {
        LqBidderVault.Params memory p = _lqParams();
        uint256[] memory w = _weights();
        w[1] = 0;
        p.weights = w;
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        factory.createLqBidderVault(p, bytes32(uint256(1)));
    }

    /// @dev A rejected creation must leave the recognition set untouched.
    function test_CreateLqBidder_FailedCreationRecordsNothing() public {
        LqBidderVault.Params memory p = _lqParams();
        p.transmuter = address(0);
        vm.expectRevert(LqBidderVault.ZeroAddress.selector);
        factory.createLqBidderVault(p, bytes32(uint256(1)));

        assertEq(factory.allVaultsLength(), 0);
        assertEq(factory.allLqBidderVaultsLength(), 0);
    }

    // ================================================================
    // Superset property: the inherited curator-vault path is unchanged
    // ================================================================

    function test_InheritedCuratorPath_StillMintsAndRecognizes() public {
        vm.prank(CREATOR);
        address cv = factory.createCuratorVault(_curatorParams(), bytes32(uint256(5)));

        assertTrue(factory.isCuratorVault(cv));
        assertFalse(factory.isFactoryVault(cv));
        assertEq(factory.allVaultsLength(), 1);
        assertEq(factory.allVaults(0), cv);
        address keeper = factory.keeperExecutionReserveLedgerOf(cv);
        assertEq(keeper, factory.predictKeeperExecutionReserveLedger(cv));
        KeeperExecutionReserveLedger reserve = KeeperExecutionReserveLedger(keeper);
        assertTrue(reserve.initialized());
        assertEq(reserve.factory(), address(factory));
        assertEq(reserve.vault(), cv);
        assertEq(reserve.carryLedger(), factory.carryLedgerOf(cv));
        // Curator vaults are NOT in the LqBidder-specific enumeration.
        assertEq(factory.allLqBidderVaultsLength(), 0, "curator vault leaked into LQ list");

        // Constructor wiring landed on the audited template unchanged.
        CuratorVault v = CuratorVault(cv);
        assertEq(v.owner(), OWNER);
        assertEq(v.asset(), address(cdt));
        assertEq(address(v.registry()), address(registrySource));
        assertEq(v.revenueDistributor(), REVDIST);
        assertEq(v.timelock(), 1 days);
        assertEq(v.bufferTargetWad(), 1e17);

        _completeCuratorVaultAdmission(cv);
        assertEq(v.owner(), address(0));
        assertTrue(factory.isFactoryVault(cv));
    }

    /// @dev BYTE-IDENTICAL: the superset must mint the same `CuratorVault`
    ///      runtime code as the base factory. Their CREATE2 addresses differ
    ///      because each factory is the deployer.
    function test_InheritedCuratorPath_IsByteIdenticalToTheBaseFactory() public {
        CuratorVaultFactory base = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        bytes32 salt = keccak256("same-salt");

        address viaBase = base.createCuratorVault(_curatorParams(), salt);
        address viaSuperset = factory.createCuratorVault(_curatorParams(), salt);

        assertEq(keccak256(viaSuperset.code), keccak256(viaBase.code), "template code diverged");
        // Each factory's prediction must match its own deployment address.
        assertEq(factory.predictCuratorVault(_curatorParams(), salt), viaSuperset, "superset prediction diverged");
        assertEq(base.predictCuratorVault(_curatorParams(), salt), viaBase);
    }

    function test_MixedMinting_SharesOneRecognitionSetButTwoEnumerations() public {
        address cv = factory.createCuratorVault(_curatorParams(), bytes32(uint256(1)));
        address lq = factory.createLqBidderVault(_lqParams(), bytes32(uint256(2)));
        address cv2 = factory.createCuratorVault(_curatorParams(), bytes32(uint256(3)));

        assertEq(factory.allVaultsLength(), 3, "shared enumeration wrong");
        assertEq(factory.allVaults(0), cv);
        assertEq(factory.allVaults(1), lq);
        assertEq(factory.allVaults(2), cv2);

        assertEq(factory.allLqBidderVaultsLength(), 1);
        assertEq(factory.allLqBidderVaults(0), lq);
        assertEq(factory.keeperExecutionReserveLedgerOf(lq), address(0), "LQ vault gained a keeper satellite");
        vm.prank(lq);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorVaultFactory.UnauthorizedKeeperExecutionReserveVault.selector, lq)
        );
        factory.ensureKeeperExecutionReserveEscrow();

        assertFalse(factory.isFactoryVault(cv));
        assertFalse(factory.isFactoryVault(cv2));
        _completeCuratorVaultAdmission(cv);
        _completeCuratorVaultAdmission(cv2);
        assertTrue(factory.isFactoryVault(cv));
        assertTrue(factory.isFactoryVault(lq));
        assertTrue(factory.isFactoryVault(cv2));
    }

    // ================================================================
    // The split deployer is permissionless (audited immutable template)
    // ================================================================

    function test_Deployer_CanBeCalledDirectlyButYieldsNoRecognition() public {
        address vault = deployer.deploy(_lqParams(), bytes32(uint256(77)));
        assertGt(vault.code.length, 0);
        assertFalse(factory.isFactoryVault(vault), "direct deploy must not be recognized");
        assertEq(factory.allVaultsLength(), 0);
    }

    function test_CreateLqBidder_IsPermissionless() public {
        address rando = address(0xFEE1);
        vm.prank(rando);
        address vault = factory.createLqBidderVault(_lqParams(), bytes32(uint256(1)));
        assertTrue(factory.isFactoryVault(vault), "permissionless mint not recognized");
    }
}
