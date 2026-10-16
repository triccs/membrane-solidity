// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {Stream4Fixture} from "./Stream4/Stream4Fixture.t.sol";
import {MockExternalVenue} from "./DeploymentVault/MockExternalVenue.sol";

import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../contracts/vaults/DeploymentVaultFactory.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {DecimalNormalizer} from "../contracts/lib/DecimalNormalizer.sol";
import {deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

/// @dev Transmuter stand-in for a paired-asset `CuratorVault`'s `drawTracker`.
///      Answers the three seams `CuratorVault` casts that address to:
///      `ITransmuterDrawTracker` (the storage type), `ITransmuteSwap.transmute`
///      (the public paired→CDT payment conversion) and the live liquidity views
///      live bounds `_liquidCdt` clamps against).
///
///      `feeWad` is charged only by the public payment conversion. Authenticated
///      liquidation recall conversion is fee-free, matching the real Transmuter.
contract CS3MockTransmuter {
    IERC20 public immutable pairedAsset;
    IERC20 public immutable cdtToken;
    uint8 public immutable pairedAssetDecimals;
    uint256 public immutable pairedScale;

    uint256 public feeWad;
    uint256 public seniorRefillEscrow;
    uint256 public cumulativePairedDeposited;
    uint256 public cumulativePairedSwappedIn;

    bool public refuse;
    mapping(address => uint256) public drawn;
    mapping(address => uint256) public retired;
    address public cdp;

    constructor(IERC20 paired_, IERC20 cdt_, uint256 feeWad_) {
        pairedAsset = paired_;
        uint8 pairedDecimals = address(paired_) == address(0) ? 18 : IERC20Metadata(address(paired_)).decimals();
        pairedAssetDecimals = pairedDecimals;
        pairedScale = DecimalNormalizer.scale(pairedDecimals);
        cdtToken = cdt_;
        feeWad = feeWad_;
        // Large LP floor room so `_liquidCdt` is bounded by real liquidity
        // rather than by the anti-depeg floor.
        cumulativePairedDeposited = 1e30;
    }

    function setFee(uint256 f) external {
        feeWad = f;
    }

    function setRefuse(bool r) external {
        refuse = r;
    }

    function setEscrow(uint256 e) external {
        seniorRefillEscrow = e;
    }

    function setCdp(address cdp_) external {
        require(cdp == address(0), "wired");
        cdp = cdp_;
    }

    // --- ITransmuteSwap ---
    function transmute(bool cdtIn, uint256 amount, address recipient) external returns (uint256 received, uint256 fee) {
        require(!cdtIn, "CS3MockTransmuter: paired->cdt only");
        require(!refuse, "CS3MockTransmuter: refused");
        pairedAsset.transferFrom(msg.sender, address(this), amount);
        fee = (amount * feeWad) / 1e18;
        received = amount - fee;
        cumulativePairedSwappedIn += amount;
        cdtToken.transfer(recipient, received);
    }

    // --- ITransmuterDrawTracker (present for the seam; unused here) ---
    function drawForVault(uint256) external pure returns (uint256) {
        revert("CS3MockTransmuter: no draw");
    }

    function drawCarryForVault(address vault, uint256 cdtIn) external returns (uint256 pairedOut) {
        require(msg.sender == cdp, "only cdp");
        cdtToken.transferFrom(msg.sender, address(this), cdtIn);
        pairedOut = cdtIn;
        pairedAsset.transfer(vault, pairedOut);
        drawn[vault] += cdtIn;
    }

    function retireForVault(uint256 pairedIn) external returns (uint256 cdtOut) {
        require(!refuse, "CS3MockTransmuter: refused");
        pairedAsset.transferFrom(msg.sender, address(this), pairedIn);
        cdtOut = pairedIn;
        retired[msg.sender] += cdtOut;
        cdtToken.transfer(msg.sender, cdtOut);
    }

    function convertRecallForVault(uint256 pairedIn) external returns (uint256 cdtOut) {
        require(!refuse, "CS3MockTransmuter: refused");
        pairedAsset.transferFrom(msg.sender, address(this), pairedIn);
        cdtOut = pairedIn;
        cdtToken.transfer(msg.sender, cdtOut);
    }

    function drawnOf(address vault) external view returns (uint256) {
        return drawn[vault];
    }

    function retiredOf(address vault) external view returns (uint256) {
        return retired[vault];
    }

    function liveVaultExposure(address vault) external view returns (uint256) {
        uint256 liveDrawn = drawn[vault];
        uint256 liveRetired = retired[vault];
        return liveDrawn > liveRetired ? liveDrawn - liveRetired : 0;
    }

    function currentUtilizationFeeWad() external view returns (uint256) {
        return feeWad;
    }
}

/// @dev F3 DETECTOR MOCK (owner ruling 2026-09-07). An ERC-4626-shaped venue
///      that, once armed, reverts on EVERY function — `balanceOf` included,
///      which is the first thing `CuratorVault._venueAssets` probes. It exists
///      to prove a NEGATIVE: `coverageOf` must make NO external call, so a venue
///      that cannot answer anything must be completely irrelevant to it.
///
///      It has to be a real contract (nonzero `code.length`) or the vault's
///      non-contract guard would short-circuit before any call was attempted
///      and the test would pass vacuously. It also has to hold REAL value at the
///      moment it is armed, so a reintroduced valuation walk would have
///      something it genuinely wants to read rather than a zero position it
///      could skip.
contract RevertOnEveryCallVenue {
    IERC20 public immutable underlying;
    mapping(address => uint256) internal _shares;
    bool public hostile;

    error Hostile();

    constructor(IERC20 u) {
        underlying = u;
    }

    function setHostile(bool h) external {
        hostile = h;
    }

    modifier live() {
        if (hostile) revert Hostile();
        _;
    }

    function asset() external view live returns (address) {
        return address(underlying);
    }

    function balanceOf(address who) external view live returns (uint256) {
        return _shares[who];
    }

    function convertToAssets(uint256 s) external view live returns (uint256) {
        return s;
    }

    function maxWithdraw(address who) external view live returns (uint256) {
        return _shares[who];
    }

    function deposit(uint256 assets, address receiver) external live returns (uint256) {
        underlying.transferFrom(msg.sender, address(this), assets);
        _shares[receiver] += assets;
        return assets;
    }

    function withdraw(uint256 assets, address receiver, address owner_) external live returns (uint256) {
        _shares[owner_] -= assets;
        underlying.transfer(receiver, assets);
        return assets;
    }
}

/// @dev Test-only provenance adapter. Real DeploymentVaultFactory children
///      retain their production provenance, while the CS3 suites can admit
///      individual mock leaves whose behavior is the subject of a test.
contract CS3DeploymentVaultProvenance {
    DeploymentVaultFactory public immutable realFactory;
    address public immutable harness;
    mapping(address venue => bool admitted) public admittedTestVenue;

    constructor(DeploymentVaultFactory realFactory_) {
        realFactory = realFactory_;
        harness = msg.sender;
    }

    function admitTestVenue(address venue) external {
        require(msg.sender == harness, "CS3: harness only");
        admittedTestVenue[venue] = true;
    }

    function isFactoryVault(address venue) external view returns (bool) {
        return admittedTestVenue[venue] || realFactory.isFactoryVault(venue);
    }
}

/// @notice Shared fixture for the CS-3 containment suites
///         (docs/CS3-CONTAINMENT-DESIGN.md). Stands the REAL organs up end to
///         end on top of `Stream4Fixture`'s real `Cdp`:
///
///           Cdp ◄──► CuratorAllocator ──► CuratorVault ──► DeploymentVault
///
///         The allocator measures deployed principal and binds its recall
///         pointer into Cdp. Factory provenance and registry listing remain
///         descriptive inputs to the vault graph, not coverage authority.
///         The only stub is the Transmuter seam above.
///
///         Extends `Stream4Fixture` (rather than `CdpTest`) deliberately: it is
///         `abstract` and carries no test functions, so the derived suites do
///         not silently re-run another contract's unit battery.
abstract contract CS3Fixture is Stream4Fixture {
    // Real organs.
    DeploymentVaultFactory internal dvFactory;
    DeploymentVaultFactory internal dvFactoryUnwired;
    CS3DeploymentVaultProvenance internal dvProvenance;
    DeploymentVault4626 internal dvImpl;
    DeploymentVault4626 internal dv; // a BARE DeploymentVault (ruling C1)
    MockExternalVenue internal extVenue;
    CuratorVaultFactory internal cvFactory;
    CuratorRegistry internal registry;
    CS3MockTransmuter internal tm;

    /// @notice Non-CDT deposit asset for paired CuratorVault instances. A vault
    ///         whose `asset() != cdt` is classified `redemptionExposed` at
    ///         listing (HP-35); a CDT-denominated one never is.
    MembraneToken internal pairedTok;

    uint256 internal constant DV_SEED = 10_000e18;
    uint256 internal constant CV_TIMELOCK = 1 days; // CuratorVault MIN_TIMELOCK
    uint256 internal constant FEE_WAD = 1e16; // 1% Transmuter usage fee

    bytes32 internal constant IMPL_ID = bytes32("erc4626");

    address internal constant CREATOR = address(0xC0DE);

    /// @dev OWNER RULING 2026-09-07: a CuratorVault no longer STORES an engine
    ///      address — `onlyLiquidationEngine` reads `Cdp.liquidationEngine()`
    ///      live. So the LE these fixtures must prank is whatever the real Cdp
    ///      is wired to, i.e. `Stream4Fixture.mEngine`. Assigned (not a
    ///      constant) in `_wireCarryAllocator`, after `cdp.initialize`.
    address internal CS3_LE;
    CuratorAllocator internal curatorAllocator;
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOC = address(0xA110C);
    address internal constant REVDIST = address(0xDDDD);

    /// @dev Overrides `Stream4Fixture`'s always-true stand-in: these suites need
    ///      the REAL factory behind the SET-ONCE `Cdp` wire. Runs inside
    ///      `Stream4Fixture.setUp`, i.e. after `cdp` exists (the factory's
    ///      `cdpContract` is immutable, so ordering is load-bearing).
    function _wireCarryAllocator() internal override {
        CS3_LE = address(mEngine); // the address the REAL Cdp is wired to
        pairedTok = new MembraneToken("Paired", "PUSD", OWNER);
        tm = new CS3MockTransmuter(IERC20(address(pairedTok)), IERC20(address(cdt)), FEE_WAD);
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        curatorAllocator = new CuratorAllocator(registry, address(cdt), address(pairedTok));

        dvFactory = new DeploymentVaultFactory(
            OWNER, GOV, address(cdt), address(pairedTok), address(tm), CS3_LE, address(cdp), address(0x50AA)
        );
        // A second, identical factory whose containment seam is never wired —
        // the ruling-C4 fail-safe fixture.
        dvFactoryUnwired = new DeploymentVaultFactory(
            OWNER, GOV, address(cdt), address(pairedTok), address(tm), CS3_LE, address(cdp), address(0x50AA)
        );
        dvProvenance = new CS3DeploymentVaultProvenance(dvFactory);
        cvFactory = deployCuratorVaultFactory(address(dvProvenance));
        dvImpl = new DeploymentVault4626();
        extVenue = new MockExternalVenue(IERC20(address(cdt)));

        vm.startPrank(OWNER);
        pairedTok.grantRole(pairedTok.MINTER_ROLE(), OWNER);
        // The registry needs a factory to gate listing on and a non-zero slash
        // sink; the redemption engine is optional (only `slash` needs it).
        registry.initialize(REVDIST, address(cvFactory), address(0), address(curatorAllocator));
        registry.setTransmuter(address(tm));
        tm.setCdp(address(cdp));
        dvFactory.registerImplementation(IMPL_ID, address(dvImpl));
        cdp.setCuratorAllocator(address(curatorAllocator));
        cdp.setTransmuterForPeg(address(tm));
        curatorAllocator.setCdp(address(cdp));
        cdt.mint(CREATOR, DV_SEED);
        cdt.mint(address(tm), 100_000_000e18); // Transmuter CDT inventory
        pairedTok.mint(address(tm), 100_000_000e18); // initial carry output inventory
        vm.stopPrank();

        vm.startPrank(CREATOR);
        cdt.approve(address(dvFactory), type(uint256).max);
        dv = DeploymentVault4626(
            dvFactory.createVault(IMPL_ID, address(cdt), "dvCDT", "dvCDT", abi.encode(address(extVenue)), DV_SEED)
        );
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _newCuratorVault(address asset_, bytes32 salt) internal returns (CuratorVault v) {
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: asset_,
            name: "cv",
            symbol: "cv",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(tm),
            revenueDistributor: REVDIST,
            timelock: CV_TIMELOCK,
            bufferTargetWad: 0
        });
        v = CuratorVault(payable(cvFactory.createCuratorVault(p, salt)));
    }

    function _admitTestVenue(address venue) internal {
        dvProvenance.admitTestVenue(venue);
    }

    function _mintPaired(address to, uint256 amount) internal {
        vm.prank(OWNER);
        pairedTok.mint(to, amount);
    }

    function _cvDeposit(CuratorVault v, address user, uint256 amount) internal {
        address a = v.asset();
        if (a == address(pairedTok)) _mintPaired(user, amount);
        uint256 positionId = curatorAllocator.boundPositionOf(user, address(v));
        if (positionId == 0) positionId = _openPositionWithDebt(user, 1e18, 0);
        vm.startPrank(user);
        IERC20(a).approve(address(curatorAllocator), amount);
        curatorAllocator.allocate(positionId, address(v), amount);
        vm.stopPrank();
    }

    function _pending(uint256 pid) internal view returns (uint256 pi) {
        (,, pi,,,) = cdp.position(pid);
    }

    function _idArr(uint256 pid) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = pid;
    }
}
