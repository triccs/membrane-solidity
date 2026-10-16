// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";
import {TrancheVault} from "../contracts/vaults/TrancheVault.sol";
import {TrancheShareHistory} from "../contracts/vaults/TrancheShareHistory.sol";

contract ShareHistoryPointsMock {
    function sacrificeRatioWad(address, PointsSystem.Class) external pure returns (uint256) {
        return 0;
    }
}

contract BlacklistMembraneToken is MembraneToken {
    error BlockedRecipient(address recipient);

    mapping(address => bool) public blockedRecipient;

    constructor(string memory name_, string memory symbol_, address admin) MembraneToken(name_, symbol_, admin) {}

    function setBlockedRecipient(address recipient, bool blocked) external {
        blockedRecipient[recipient] = blocked;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && blockedRecipient[to]) revert BlockedRecipient(to);
        super._update(from, to, value);
    }
}

contract BlacklistMembraneToken6 is BlacklistMembraneToken {
    constructor(string memory name_, string memory symbol_, address admin)
        BlacklistMembraneToken(name_, symbol_, admin)
    {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

contract MembraneToken19 is MembraneToken {
    constructor(string memory name_, string memory symbol_, address admin) MembraneToken(name_, symbol_, admin) {}

    function decimals() public pure override returns (uint8) {
        return 19;
    }
}

contract ShareRedemptionRegistryMock {
    uint256 internal constant NONE = type(uint256).max;

    address public redemptionEngine;
    address public vault;
    uint256 public exposure;
    bool public revertSync;
    address internal bondEscrow;
    mapping(address => uint256) public owedPhi;

    function pointsSystem() external pure returns (address) {
        return address(0);
    }

    function bondOf(address) external pure returns (uint256) {
        return 0;
    }

    function slashOnLoss(address, uint256) external pure returns (uint256) {
        return 0;
    }

    function configure(address engine_, address vault_, uint256 exposure_) external {
        redemptionEngine = engine_;
        vault = vault_;
        exposure = exposure_;
    }

    function setExposure(uint256 exposure_) external {
        exposure = exposure_;
    }

    function setBondEscrow(address escrow_) external {
        bondEscrow = escrow_;
    }

    function setOwedPhi(address candidate, uint256 amount) external {
        owedPhi[candidate] = amount;
    }

    function recordPhiBreach(address) external pure returns (bool tripped, uint256 paid, uint256 charge) {
        return (false, 0, 0);
    }

    function checkpointVaultRate(address candidate, uint256)
        external
        view
        returns (bool finalized, uint256 nextCursor)
    {
        require(candidate == vault, "unknown vault");
        return (true, 0);
    }

    function setRevertSync(bool value) external {
        revertSync = value;
    }

    function isListed(address candidate) external view returns (bool) {
        return candidate == vault;
    }

    function redemptionExposed(address candidate) external view returns (bool) {
        return candidate == vault;
    }

    function curatorBondEscrow(address candidate) external view returns (address) {
        return candidate == vault ? bondEscrow : address(0);
    }

    function trackedAum(address candidate) external view returns (uint256) {
        return candidate == vault ? exposure : 0;
    }

    function syncRedemptionExposure(address candidate, uint256 next) external {
        if (revertSync) revert("sync failed");
        require(candidate == vault, "unknown vault");
        exposure = next;
    }

    function nextRedemptionBucket(uint256 from) external view returns (uint256) {
        return from == 0 && exposure != 0 ? 0 : NONE;
    }

    function noBucketSentinel() external pure returns (uint256) {
        return NONE;
    }

    function redemptionBucketAum(uint256 bucket) external view returns (uint256) {
        return bucket == 0 ? exposure : 0;
    }

    function rateIndex() external view returns (address) {
        return address(this);
    }

    function registry() external view returns (address) {
        return address(this);
    }

    function bandMemberAtOrNone(uint256 bucket, uint256 cursor) external view returns (bool, address, uint256) {
        if (bucket != 0 || cursor != 0 || exposure == 0) return (false, address(0), 0);
        return (true, vault, exposure);
    }

    function redemptionBucketSlice(uint256 bucket, uint256 start, uint256 limit)
        external
        view
        returns (address[] memory vaults, uint256[] memory aums, uint256 nextIndex)
    {
        if (bucket != 0 || start != 0 || limit == 0 || exposure == 0) {
            return (new address[](0), new uint256[](0), start);
        }
        vaults = new address[](1);
        aums = new uint256[](1);
        vaults[0] = vault;
        aums[0] = exposure;
        nextIndex = 1;
    }

    function inRedemptionSet(address candidate) external view returns (bool) {
        return candidate == vault && exposure != 0;
    }

    function bucketIndexOf(address candidate) external view returns (uint256) {
        return candidate == vault && exposure != 0 ? 0 : NONE;
    }

    function redemptionBucketIndexOf(address candidate) external view returns (uint256) {
        return candidate == vault && exposure != 0 ? 0 : NONE;
    }
}

contract ShareRedemptionBondEscrowMock {
    ShareRedemptionRegistryMock public immutable registry;
    address public immutable vault;

    constructor(ShareRedemptionRegistryMock registry_, address vault_) {
        registry = registry_;
        vault = vault_;
    }

    function enforceCoverage(uint256 canonicalAum) external view {
        require(registry.curatorBondEscrow(vault) == address(this), "noncanonical escrow");
        require(registry.trackedAum(vault) == canonicalAum, "tracked AUM mismatch");
    }

    function enforceCoverage(uint256 canonicalAum, uint256) external view {
        require(registry.curatorBondEscrow(vault) == address(this), "noncanonical escrow");
        require(registry.trackedAum(vault) == canonicalAum, "tracked AUM mismatch");
    }
}

contract ShareRedemptionVaultMock {
    IERC20 public immutable cdt;
    IERC20 public immutable usdc;
    uint256 public serveCap = type(uint256).max;
    bool public skipPayment;
    uint256 public extraPairedDonation;
    uint256 public extraCdtDonationToEngine;

    constructor(IERC20 cdt_, IERC20 usdc_) {
        cdt = cdt_;
        usdc = usdc_;
    }

    function setServeCap(uint256 cap) external {
        serveCap = cap;
    }

    function setSkipPayment(bool value) external {
        skipPayment = value;
    }

    function setExtraPairedDonation(uint256 amount) external {
        extraPairedDonation = amount;
    }

    function setExtraCdtDonationToEngine(uint256 amount) external {
        extraCdtDonationToEngine = amount;
    }

    function draw(Transmuter transmuter, uint256 amount) external {
        cdt.approve(address(transmuter), amount);
        transmuter.drawForVault(amount);
    }

    function retire(Transmuter transmuter, uint256 amount) external {
        usdc.approve(address(transmuter), amount);
        transmuter.retireForVault(amount);
    }

    function serveRedemption(uint256 requested, uint256 cdtIn, address recipient) external returns (uint256 served) {
        served = requested;
        if (served > serveCap) served = serveCap;
        uint256 liquid = usdc.balanceOf(address(this));
        if (served > liquid) served = liquid;
        uint256 scale = 10 ** (18 - IERC20Metadata(address(usdc)).decimals());
        require(cdtIn == requested * scale, "not normalized par");
        if (extraCdtDonationToEngine != 0) cdt.transfer(msg.sender, extraCdtDonationToEngine);
        if (served != 0) {
            cdt.transferFrom(msg.sender, address(this), served * scale);
            if (!skipPayment) usdc.transfer(recipient, served + extraPairedDonation);
        }
    }
}

contract BoundRedemptionEngineMock {
    IERC20 public immutable cdt;
    IERC20 public immutable paired;
    address public immutable servedAsset;
    uint8 public immutable servedAssetDecimals;
    uint256 public immutable pairedScale;
    address public immutable transmuter;
    bool public maliciousTuple;
    uint256 public extraCdtDonation;

    constructor(
        IERC20 cdt_,
        IERC20 paired_,
        address servedAsset_,
        uint8 decimals_,
        uint256 scale_,
        address transmuter_
    ) {
        cdt = cdt_;
        paired = paired_;
        servedAsset = servedAsset_;
        servedAssetDecimals = decimals_;
        pairedScale = scale_;
        transmuter = transmuter_;
    }

    function setMaliciousTuple(bool value) external {
        maliciousTuple = value;
    }

    function setExtraCdtDonation(uint256 amount) external {
        extraCdtDonation = amount;
    }

    function routeRedemption(address recipient, uint256 cdtAmount, uint256, uint256)
        external
        returns (uint256 pairedOutNative, uint256 canonicalServed, uint256 unusedCdt)
    {
        require(msg.sender == transmuter, "bad transmuter");
        canonicalServed = cdtAmount < 40e18 ? cdtAmount : 40e18;
        unusedCdt = cdtAmount - canonicalServed;
        pairedOutNative = canonicalServed / pairedScale;
        if (maliciousTuple) --pairedOutNative;
        cdt.transferFrom(msg.sender, address(this), canonicalServed);
        if (extraCdtDonation != 0) cdt.transfer(msg.sender, extraCdtDonation);
        paired.transfer(recipient, pairedOutNative);
    }
}

contract TransmuterShareRedemptionTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA11);
    address internal constant RANDO = address(0xBAD);
    bytes32 internal constant ASSET = bytes32("eth");

    MembraneToken internal cdt;
    BlacklistMembraneToken internal usdc;
    Transmuter internal transmuter;
    RedemptionEngine internal engine;
    ShareRedemptionRegistryMock internal registry;
    ShareRedemptionBondEscrowMock internal bondEscrow;
    ShareRedemptionVaultMock internal vault;
    SacrificeLedger internal lenderHistory;

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        usdc = new BlacklistMembraneToken("USDC", "USDC", OWNER);
        registry = new ShareRedemptionRegistryMock();

        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(0),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(0xDDD),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 0,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 0,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        transmuter = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(usdc)));
        ShareHistoryPointsMock points = new ShareHistoryPointsMock();
        lenderHistory = new SacrificeLedger();
        lenderHistory.initialize(address(transmuter), address(points));
        vm.startPrank(OWNER);
        transmuter.setPointsSystem(address(points));
        transmuter.setSacrificeLedger(address(lenderHistory));
        vm.stopPrank();
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(transmuter));
        vault = new ShareRedemptionVaultMock(IERC20(address(cdt)), IERC20(address(usdc)));
        registry.configure(address(engine), address(vault), 100e18);
        bondEscrow = new ShareRedemptionBondEscrowMock(registry, address(vault));
        registry.setBondEscrow(address(bondEscrow));

        vm.prank(OWNER);
        transmuter.setCuratorRegistry(address(registry));

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        usdc.grantRole(usdc.MINTER_ROLE(), OWNER);
        cdt.mint(ALICE, 200e18);
        cdt.mint(address(vault), 100e18);
        // Draw inventory. It becomes the exact lender liquidity later served.
        usdc.mint(address(transmuter), 100e18);
        vm.stopPrank();
    }

    function _enter(bool junior, uint256 amount) internal {
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = ASSET;
        juniors[0] = junior;
        amounts[0] = amount;

        vm.startPrank(ALICE);
        cdt.approve(address(transmuter), amount);
        transmuter.enterVault(ALICE, amount, 0, assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
    }

    function _newTransmuter() internal returns (Transmuter fresh) {
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(0),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(0xDDD),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 0,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 0,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        fresh = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(usdc)));
    }

    function _drawExposure() internal {
        vault.draw(transmuter, 100e18);
    }

    function _newHistoryWrapper() internal returns (TrancheVault wrapper, TrancheShareHistory history) {
        wrapper = new TrancheVault(
            TrancheVault.CoreParams({
                owner: OWNER,
                cdt: address(cdt),
                name: "History Tranche Wrapper",
                symbol: "hTRANCHE",
                registry: address(registry),
                transmuter: address(transmuter),
                mbrn: address(cdt),
                trancheAsset: ASSET
            })
        );
        history = new TrancheShareHistory();
        history.initialize(address(wrapper));
        wrapper.setShareHistory(address(history));
    }

    function _coolRedemptionHistory(address wrapper, address wrapperHistory) internal {
        vm.cool(address(transmuter));
        vm.cool(address(lenderHistory));
        vm.cool(address(engine));
        vm.cool(address(registry));
        vm.cool(address(vault));
        vm.cool(address(bondEscrow));
        vm.cool(address(cdt));
        vm.cool(address(usdc));
        vm.cool(transmuter.points());
        if (wrapper != address(0)) vm.cool(wrapper);
        if (wrapperHistory != address(0)) vm.cool(wrapperHistory);
    }

    function test_DirectWalletCdtCannotReachEngine() public {
        vm.startPrank(RANDO);
        vm.expectRevert(RedemptionEngine.NotTransmuter.selector);
        engine.routeRedemption(RANDO, 1e18, 0, 1);
        vm.expectRevert(RedemptionEngine.NotTransmuter.selector);
        engine.redeem(1e18, 0, 1);
        vm.stopPrank();
    }

    function test_SetCuratorRegistryRejectsEngineWithoutCode() public {
        Transmuter fresh = _newTransmuter();
        ShareRedemptionRegistryMock freshRegistry = new ShareRedemptionRegistryMock();
        freshRegistry.configure(address(0xBEEF), address(vault), 0);

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidRedemptionEngine.selector, address(0xBEEF)));
        fresh.setCuratorRegistry(address(freshRegistry));

        assertEq(fresh.curatorRegistry(), address(0));
        assertEq(fresh.redemptionEngine(), address(0));
    }

    function test_SetCuratorRegistryRejectsMiswiredEngineBindings() public {
        Transmuter fresh = _newTransmuter();
        ShareRedemptionRegistryMock freshRegistry = new ShareRedemptionRegistryMock();
        BoundRedemptionEngineMock wrongAsset = new BoundRedemptionEngineMock(
            IERC20(address(cdt)), IERC20(address(usdc)), address(cdt), 18, 1, address(fresh)
        );
        freshRegistry.configure(address(wrongAsset), address(vault), 0);

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.RedemptionEngineAssetMismatch.selector, address(usdc), address(cdt))
        );
        fresh.setCuratorRegistry(address(freshRegistry));

        BoundRedemptionEngineMock wrongDecimals = new BoundRedemptionEngineMock(
            IERC20(address(cdt)), IERC20(address(usdc)), address(usdc), 6, 1, address(fresh)
        );
        freshRegistry.configure(address(wrongDecimals), address(vault), 0);
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.RedemptionEngineDecimalsMismatch.selector, uint8(18), uint8(6))
        );
        fresh.setCuratorRegistry(address(freshRegistry));

        BoundRedemptionEngineMock wrongScale = new BoundRedemptionEngineMock(
            IERC20(address(cdt)), IERC20(address(usdc)), address(usdc), 18, 1e12, address(fresh)
        );
        freshRegistry.configure(address(wrongScale), address(vault), 0);
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.RedemptionEngineScaleMismatch.selector, uint256(1), uint256(1e12))
        );
        fresh.setCuratorRegistry(address(freshRegistry));

        BoundRedemptionEngineMock wrongTransmuter = new BoundRedemptionEngineMock(
            IERC20(address(cdt)), IERC20(address(usdc)), address(usdc), 18, 1, address(0xCAFE)
        );
        freshRegistry.configure(address(wrongTransmuter), address(vault), 0);
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                Transmuter.RedemptionEngineTransmuterMismatch.selector, address(fresh), address(0xCAFE)
            )
        );
        fresh.setCuratorRegistry(address(freshRegistry));
    }

    function test_ZeroEngineRegistryRemainsValidForDrawOnlyMocks() public {
        Transmuter fresh = _newTransmuter();
        ShareRedemptionRegistryMock drawOnly = new ShareRedemptionRegistryMock();
        drawOnly.configure(address(0), address(vault), 0);

        vm.prank(OWNER);
        fresh.setCuratorRegistry(address(drawOnly));

        assertEq(fresh.curatorRegistry(), address(drawOnly));
        assertEq(fresh.redemptionEngine(), address(0));
    }

    function test_MaliciousReturnTupleMismatchRollsBackAllValueAndShares() public {
        Transmuter fresh = _newTransmuter();
        ShareRedemptionRegistryMock freshRegistry = new ShareRedemptionRegistryMock();
        BoundRedemptionEngineMock malicious = new BoundRedemptionEngineMock(
            IERC20(address(cdt)), IERC20(address(usdc)), address(usdc), 18, 1, address(fresh)
        );
        malicious.setMaliciousTuple(true);
        freshRegistry.configure(address(malicious), address(vault), 0);
        vm.prank(OWNER);
        fresh.setCuratorRegistry(address(freshRegistry));

        vm.prank(OWNER);
        usdc.mint(address(malicious), 100e18);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = ASSET;
        juniors[0] = false;
        amounts[0] = 100e18;
        vm.startPrank(ALICE);
        cdt.approve(address(fresh), 100e18);
        fresh.enterVault(ALICE, 100e18, 0, assets, juniors, amounts, bytes32(0));
        uint256 alicePairedBefore = usdc.balanceOf(ALICE);
        uint256 engineCdtBefore = cdt.balanceOf(address(malicious));
        vm.expectRevert(abi.encodeWithSelector(Transmuter.RedemptionAccountingMismatch.selector, 100e18, 40e18, 60e18));
        fresh.redeemTrancheShares(ASSET, false, 100e18, ALICE, 0, 1);
        vm.stopPrank();

        assertEq(fresh.userTranches(ALICE, ASSET, false), 100e18);
        assertEq(usdc.balanceOf(ALICE), alicePairedBefore);
        assertEq(cdt.balanceOf(address(malicious)), engineCdtBefore);
        assertEq(cdt.allowance(address(fresh), address(malicious)), 0);
    }

    function test_ExposureSyncFailureRollsBackDrawTokenAndLedgerState() public {
        registry.setRevertSync(true);
        uint256 vaultCdtBefore = cdt.balanceOf(address(vault));
        uint256 vaultUsdcBefore = usdc.balanceOf(address(vault));
        uint256 transmuterCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 transmuterUsdcBefore = usdc.balanceOf(address(transmuter));

        vm.expectRevert("sync failed");
        vault.draw(transmuter, 100e18);

        assertEq(transmuter.drawnOf(address(vault)), 0);
        assertEq(cdt.balanceOf(address(vault)), vaultCdtBefore);
        assertEq(usdc.balanceOf(address(vault)), vaultUsdcBefore);
        assertEq(cdt.balanceOf(address(transmuter)), transmuterCdtBefore);
        assertEq(usdc.balanceOf(address(transmuter)), transmuterUsdcBefore);
    }

    function test_ExposureSyncFailureRollsBackRetireTokenAndLedgerState() public {
        _drawExposure();
        registry.setRevertSync(true);
        uint256 vaultCdtBefore = cdt.balanceOf(address(vault));
        uint256 vaultUsdcBefore = usdc.balanceOf(address(vault));
        uint256 transmuterCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 transmuterUsdcBefore = usdc.balanceOf(address(transmuter));

        vm.expectRevert("sync failed");
        vault.retire(transmuter, 40e18);

        assertEq(transmuter.retiredOf(address(vault)), 0);
        assertEq(transmuter.liveVaultExposure(address(vault)), 100e18);
        assertEq(cdt.balanceOf(address(vault)), vaultCdtBefore);
        assertEq(usdc.balanceOf(address(vault)), vaultUsdcBefore);
        assertEq(cdt.balanceOf(address(transmuter)), transmuterCdtBefore);
        assertEq(usdc.balanceOf(address(transmuter)), transmuterUsdcBefore);
    }

    function test_ExposureSyncFailureRollsBackRedemptionClosureAndValueFlow() public {
        _enter(false, 100e18);
        _drawExposure();
        registry.setRevertSync(true);
        uint256 sharesBefore = transmuter.userTranches(ALICE, ASSET, false);
        uint256 aliceUsdcBefore = usdc.balanceOf(ALICE);
        uint256 vaultCdtBefore = cdt.balanceOf(address(vault));
        uint256 vaultUsdcBefore = usdc.balanceOf(address(vault));

        vm.prank(ALICE);
        vm.expectRevert("sync failed");
        transmuter.redeemTrancheShares(ASSET, false, 40e18, ALICE, 0, 1);

        assertEq(transmuter.redeemedOf(address(vault)), 0);
        assertEq(transmuter.liveVaultExposure(address(vault)), 100e18);
        assertEq(transmuter.userTranches(ALICE, ASSET, false), sharesBefore);
        assertEq(usdc.balanceOf(ALICE), aliceUsdcBefore);
        assertEq(cdt.balanceOf(address(vault)), vaultCdtBefore);
        assertEq(usdc.balanceOf(address(vault)), vaultUsdcBefore);
        assertEq(cdt.balanceOf(address(engine)), 0);
        assertEq(usdc.balanceOf(address(engine)), 0);
    }

    function test_ZeroShareRequestRevertsBeforeEngine() public {
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        transmuter.redeemTrancheShares(ASSET, false, 0, ALICE, 0, 1);
        assertEq(cdt.balanceOf(address(engine)), 0);
        assertEq(usdc.balanceOf(ALICE), 0);
    }

    function test_InsufficientShareRequestRevertsBeforeEngine() public {
        _enter(false, 10e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InsufficientShares.selector, 11e18, 10e18));
        transmuter.redeemTrancheShares(ASSET, false, 11e18, ALICE, 0, 1);
        assertEq(transmuter.userTranches(ALICE, ASSET, false), 10e18);
        assertEq(usdc.balanceOf(ALICE), 0);
    }

    function test_SeniorSharesRedeemAtParAndCloseExactExposure() public {
        _enter(false, 100e18);
        _drawExposure();

        uint256 transmuterCdtBefore = cdt.balanceOf(address(transmuter));
        vm.prank(ALICE);
        (uint256 served, uint256 burned,) = transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 100e18, 1);

        assertEq(served, 100e18);
        assertEq(burned, 100e18);
        assertEq(usdc.balanceOf(ALICE), 100e18);
        assertEq(cdt.balanceOf(address(vault)), 100e18);
        assertEq(cdt.balanceOf(address(transmuter)), transmuterCdtBefore - 100e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
        assertEq(transmuter.userTranches(ALICE, ASSET, false), 0);
        assertEq(transmuter.userPrincipalBase(ALICE), 0);
        assertEq(transmuter.redeemedOf(address(vault)), 100e18);
        assertEq(transmuter.liveVaultExposure(address(vault)), 0);
    }

    function test_PartialFillBurnsOnlyServedSharesAndReturnsUnusedCdt() public {
        _enter(false, 100e18);
        _drawExposure();
        vault.setServeCap(40e18);

        uint256 transmuterCdtBefore = cdt.balanceOf(address(transmuter));
        vm.prank(ALICE);
        (uint256 served, uint256 burned,) = transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 0, 1);

        assertEq(served, 40e18);
        assertEq(burned, 40e18);
        assertEq(transmuter.userTranches(ALICE, ASSET, false), 60e18);
        (uint256 historyUser, uint256 historyTotal) = lenderHistory.historyBalances(ALICE, ASSET, false);
        assertEq(historyUser, 60e18, "history burns only shares backed by actual service");
        assertEq(historyTotal, 60e18, "tranche history total follows the partial burn");
        assertEq(transmuter.userPrincipalBase(ALICE), 60e18);
        assertEq(usdc.balanceOf(ALICE), 40e18);
        assertEq(cdt.balanceOf(address(vault)), 40e18);
        assertEq(cdt.balanceOf(address(transmuter)), transmuterCdtBefore - 40e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
        assertEq(transmuter.redeemedOf(address(vault)), 40e18);
        assertEq(transmuter.liveVaultExposure(address(vault)), 60e18);
    }

    function test_Gas_ColdDirectTrancheRedemptionWithHistory() public {
        _enter(false, 100e18);
        _drawExposure();
        skip(1 days);
        _coolRedemptionHistory(address(0), address(0));

        vm.startPrank(ALICE);
        uint256 gasBefore = gasleft();
        (, uint256 burned,) = transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 100e18, 1);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();

        emit log_named_uint("cold direct tranche redemption with history gas", gasUsed);
        assertEq(burned, 100e18);
        assertLt(gasUsed, 625_000, "direct lender redemption history gas regressed");
        (uint256 userHistory, uint256 totalHistory) = lenderHistory.historyBalances(ALICE, ASSET, false);
        assertEq(userHistory, 0);
        assertEq(totalHistory, 0);
    }

    function test_Gas_ColdPairedWrapperRedemptionUpdatesBothHistories() public {
        (TrancheVault wrapper, TrancheShareHistory wrapperHistory) = _newHistoryWrapper();
        vm.startPrank(ALICE);
        cdt.approve(address(wrapper), 100e18);
        wrapper.deposit(100e18, ALICE);
        vm.stopPrank();
        _drawExposure();
        uint256 wrapperShares = wrapper.balanceOf(ALICE);
        skip(1 days);
        _coolRedemptionHistory(address(wrapper), address(wrapperHistory));

        vm.startPrank(ALICE);
        uint256 gasBefore = gasleft();
        (, uint256 burned,) = wrapper.redeemForPaired(wrapperShares, ALICE, 100e18, 1);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();

        emit log_named_uint("cold paired wrapper redemption with both histories gas", gasUsed);
        assertEq(burned, wrapperShares);
        assertLt(gasUsed, 850_000, "paired wrapper redemption history gas regressed");
        assertEq(wrapperHistory.userShares(ALICE), 0);
        assertEq(wrapperHistory.totalShares(), 0);
        assertEq(wrapperHistory.userShareSeconds(ALICE, 1 days, block.timestamp), wrapperShares * 1 days);
        (uint256 wrapperInnerHistory, uint256 totalInnerHistory) =
            lenderHistory.historyBalances(address(wrapper), ASSET, false);
        assertEq(wrapperInnerHistory, 0);
        assertEq(totalInnerHistory, 0);
    }

    function test_MinOutFailureRollsBackServiceExposureAndShares() public {
        _enter(false, 100e18);
        _drawExposure();
        vault.setServeCap(40e18);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.SlippageExceeded.selector, 40e18, 50e18));
        transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 50e18, 1);

        assertEq(transmuter.userTranches(ALICE, ASSET, false), 100e18);
        assertEq(transmuter.redeemedOf(address(vault)), 0);
        assertEq(transmuter.liveVaultExposure(address(vault)), 100e18);
        assertEq(usdc.balanceOf(ALICE), 0);
        assertEq(cdt.balanceOf(address(vault)), 0);
    }

    function test_RecipientTransferRevertRollsBackSharesExposureAndWalkState() public {
        _enter(false, 100e18);
        _drawExposure();
        usdc.setBlockedRecipient(ALICE, true);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(BlacklistMembraneToken.BlockedRecipient.selector, ALICE));
        transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 0, 1);

        assertEq(transmuter.userTranches(ALICE, ASSET, false), 100e18, "shares restored");
        assertEq(transmuter.userPrincipalBase(ALICE), 100e18, "principal restored");
        assertEq(transmuter.redeemedOf(address(vault)), 0, "exposure closure rolled back");
        assertEq(transmuter.liveVaultExposure(address(vault)), 100e18);
        assertEq(cdt.balanceOf(address(vault)), 0, "vault CDT receipt rolled back");
        assertEq(usdc.balanceOf(address(vault)), 100e18, "vault paired payout rolled back");
        assertEq(cdt.balanceOf(address(engine)), 0);
        assertEq(usdc.balanceOf(address(engine)), 0, "no staged asset stranded");
        assertEq(engine.cursorBucket(), 0);
        assertEq(engine.cursorIndex(), 0);
    }

    function test_VaultCannotPullCdtAndReportServiceWithoutPayingRecipient() public {
        _enter(false, 100e18);
        _drawExposure();
        vault.setSkipPayment(true);

        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(RedemptionEngine.InvalidPairedSettlement.selector, address(vault), 100e18, 0)
        );
        transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 0, 1);

        assertEq(transmuter.userTranches(ALICE, ASSET, false), 100e18);
        assertEq(transmuter.redeemedOf(address(vault)), 0);
        assertEq(transmuter.liveVaultExposure(address(vault)), 100e18);
        assertEq(cdt.balanceOf(address(vault)), 0);
        assertEq(usdc.balanceOf(address(vault)), 100e18);
        assertEq(usdc.balanceOf(ALICE), 0);
    }

    function test_RedeemRetireRedrawCannotOverCloseOrCreateGhostZeroExposure() public {
        _enter(false, 100e18);
        _drawExposure();
        vault.setServeCap(60e18);

        vm.prank(ALICE);
        transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 0, 1);
        assertEq(transmuter.redeemedOf(address(vault)), 60e18);
        assertEq(transmuter.liveVaultExposure(address(vault)), 40e18);

        vm.prank(OWNER);
        usdc.mint(address(vault), 20e18);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.RetireExceedsBudget.selector, 120e18, 100e18));
        vault.retire(transmuter, 60e18);

        vault.retire(transmuter, 40e18);
        assertEq(transmuter.retiredOf(address(vault)), 40e18);
        assertEq(transmuter.liveVaultExposure(address(vault)), 0);

        vm.prank(OWNER);
        usdc.mint(address(transmuter), 10e18);
        vault.draw(transmuter, 50e18);
        assertEq(transmuter.drawnOf(address(vault)), 150e18);
        assertEq(transmuter.liveVaultExposure(address(vault)), 50e18);
    }

    function test_LargeShareRedemptionUsesFullPrecisionCeilBurn() public {
        uint256 large = 1e40;
        vm.startPrank(OWNER);
        cdt.mint(ALICE, large);
        cdt.mint(address(vault), large);
        usdc.mint(address(transmuter), large);
        vm.stopPrank();
        registry.setExposure(large);
        _enter(false, large);
        vault.draw(transmuter, large);

        vm.prank(ALICE);
        (uint256 served, uint256 burned,) = transmuter.redeemTrancheShares(ASSET, false, large / 2, ALICE, large / 2, 1);

        assertEq(served, large / 2);
        assertEq(burned, large / 2);
        assertEq(transmuter.userTranches(ALICE, ASSET, false), large / 2);
    }

    function test_JuniorIntentIsConsumedOnlyForPartialSharesActuallyBurned() public {
        _enter(true, 100e18);
        _drawExposure();
        vault.setServeCap(40e18);

        bytes memory payload = abi.encode(ASSET, 100e18, ALICE);
        vm.prank(ALICE);
        uint256 id = transmuter.requestSwitch(Transmuter.IntentKind.JuniorExit, payload);
        vm.warp(block.timestamp + 14 days);
        vm.prank(ALICE);
        transmuter.executeSwitch(id);

        vm.prank(ALICE);
        (uint256 served, uint256 burned,) = transmuter.redeemTrancheShares(ASSET, true, 100e18, ALICE, 0, 1);

        assertEq(served, 40e18);
        assertEq(burned, 40e18);
        assertEq(transmuter.userTranches(ALICE, ASSET, true), 60e18);
        assertEq(transmuter.intentBudget(ALICE, uint8(Transmuter.IntentKind.JuniorExit), ASSET, true), 60e18);
    }

    function test_JuniorWithoutIntentCannotReceiveAssetsOrCloseExposure() public {
        _enter(true, 100e18);
        _drawExposure();

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.IntentNotCovered.selector, ASSET, true, 100e18));
        transmuter.redeemTrancheShares(ASSET, true, 100e18, ALICE, 0, 1);

        assertEq(transmuter.userTranches(ALICE, ASSET, true), 100e18);
        assertEq(transmuter.redeemedOf(address(vault)), 0);
        assertEq(usdc.balanceOf(ALICE), 0);
        assertEq(cdt.balanceOf(address(vault)), 0);
    }

    function test_ExtraPairedDonationDoesNotIncreaseServiceOrBurnAndCannotDoS() public {
        _enter(false, 100e18);
        _drawExposure();
        vault.setServeCap(40e18);
        vault.setExtraPairedDonation(1);

        vm.prank(ALICE);
        (uint256 pairedOut, uint256 sharesBurned, uint256 canonicalServed) =
            transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 40e18, 1);

        assertEq(pairedOut, 40e18, "donation is not reported as service");
        assertEq(canonicalServed, 40e18, "donation cannot increase canonical service");
        assertEq(sharesBurned, 40e18, "donation cannot increase share burn");
        assertEq(transmuter.userTranches(ALICE, ASSET, false), 60e18);
        assertEq(usdc.balanceOf(ALICE), 40e18);
        assertEq(usdc.balanceOf(address(engine)), 1, "unsolicited donation remains outside service accounting");
        assertEq(transmuter.redeemedOf(address(vault)), 40e18);
        assertEq(transmuter.liveVaultExposure(address(vault)), 60e18);
    }

    function test_ExtraCdtDonationDoesNotIncreaseServiceOrBurnAndCannotDoS() public {
        Transmuter fresh = _newTransmuter();
        ShareRedemptionRegistryMock freshRegistry = new ShareRedemptionRegistryMock();
        BoundRedemptionEngineMock donating = new BoundRedemptionEngineMock(
            IERC20(address(cdt)), IERC20(address(usdc)), address(usdc), 18, 1, address(fresh)
        );
        donating.setExtraCdtDonation(1);
        freshRegistry.configure(address(donating), address(vault), 0);
        vm.prank(OWNER);
        fresh.setCuratorRegistry(address(freshRegistry));

        vm.startPrank(OWNER);
        cdt.mint(address(donating), 1);
        usdc.mint(address(donating), 40e18);
        vm.stopPrank();

        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = ASSET;
        juniors[0] = false;
        amounts[0] = 100e18;
        vm.startPrank(ALICE);
        cdt.approve(address(fresh), 100e18);
        fresh.enterVault(ALICE, 100e18, 0, assets, juniors, amounts, bytes32(0));
        uint256 freshCdtBefore = cdt.balanceOf(address(fresh));
        (uint256 pairedOut, uint256 sharesBurned, uint256 canonicalServed) =
            fresh.redeemTrancheShares(ASSET, false, 100e18, ALICE, 40e18, 1);
        vm.stopPrank();

        assertEq(pairedOut, 40e18);
        assertEq(canonicalServed, 40e18, "donation cannot increase canonical service");
        assertEq(sharesBurned, 40e18, "donation cannot increase share burn");
        assertEq(fresh.userTranches(ALICE, ASSET, false), 60e18);
        assertEq(cdt.balanceOf(address(fresh)), freshCdtBefore - 40e18 + 1, "donated CDT remains uncharged");
        assertEq(cdt.balanceOf(address(donating)), 40e18);
        assertEq(usdc.balanceOf(ALICE), 40e18);
    }

    function test_VaultCdtDonationToEngineCannotForceRevertOrCloseExposure() public {
        _enter(false, 100e18);
        _drawExposure();
        vault.setServeCap(0);
        vault.setExtraCdtDonationToEngine(1);
        vm.prank(OWNER);
        cdt.mint(address(vault), 1);

        uint256 transmuterCdtBefore = cdt.balanceOf(address(transmuter));
        vm.prank(ALICE);
        (uint256 pairedOut, uint256 sharesBurned, uint256 canonicalServed) =
            transmuter.redeemTrancheShares(ASSET, false, 100e18, ALICE, 0, 1);

        assertEq(pairedOut, 0);
        assertEq(canonicalServed, 0, "donation cannot count as service");
        assertEq(sharesBurned, 0, "donation cannot burn shares");
        assertEq(transmuter.userTranches(ALICE, ASSET, false), 100e18);
        assertEq(transmuter.totalTrancheStaked(), 100e18);
        assertEq(transmuter.userPrincipalBase(ALICE), 100e18);
        assertEq(cdt.balanceOf(address(transmuter)), transmuterCdtBefore, "authorized CDT is fully refunded");
        assertEq(cdt.balanceOf(address(engine)), 1, "surplus donation remains outside settlement accounting");
        assertEq(usdc.balanceOf(ALICE), 0);
        assertEq(transmuter.redeemedOf(address(vault)), 0);
        assertEq(transmuter.liveVaultExposure(address(vault)), 100e18);
        assertEq(registry.exposure(), 100e18);
    }
}
