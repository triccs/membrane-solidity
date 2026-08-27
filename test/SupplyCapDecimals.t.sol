// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {Cdp} from "../contracts/Cdp.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {CdpTest} from "./Cdp.t.sol";

/// @notice Configurable-decimals ERC20 (cf. PassiveVenue4626.t.sol's 6-dec
///         mock) — stands in for syrupUSDC-class collateral.
contract DecimalsToken is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice ERC20 WITHOUT `decimals()` — exercises the try/catch default-18
///         branch in `setAssetToken`'s decimals capture.
contract NoDecimalsToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @title  Supply-cap decimals normalization — instance regressions + class
///         detector for the raw-unit cap-accounting defect.
///
/// Defect (pre-fix): `_enforceSupplyCap` compared RAW native token units.
///   (1) An absolute cap for a 6-dec token (10M syrupUSDC = 1e13 raw) sits
///       BELOW the 1e18 dispatch threshold and was silently reinterpreted
///       as a basket-share ratio — the owner could not express it, and a
///       canonical-unit cap (1e25) was unenforceable against raw current.
///   (2) The ratio path summed raw units across mixed-decimal assets, so a
///       6-dec asset computed as ~0% of an 18-dec basket regardless of its
///       real share.
///
/// Fix: caps compare in CANONICAL 18-dec units (`DecimalNormalizer`), with
/// decimals captured at the `setAssetToken` seam. 18-dec assets normalize
/// as the identity, preserving the pre-existing test surface.
contract SupplyCapDecimalsTest is CdpTest {
    bytes32 internal constant SYRUP = bytes32("syrupUSDC");
    bytes32 internal constant FUZZASSET = bytes32("FUZZ");

    DecimalsToken internal syrupToken;

    function setUp() public override {
        super.setUp();
        syrupToken = new DecimalsToken("Syrup USDC", "syrupUSDC", 6);
        _onboard(SYRUP, address(syrupToken));
        syrupToken.mint(ALICE, 100_000_000e6);
        vm.prank(ALICE);
        syrupToken.approve(address(cdp), type(uint256).max);
    }

    /// @dev Owner-path onboarding: Collateral registry (no onboarding
    ///      window), oracle price, ERC20 wiring (captures decimals).
    function _onboard(bytes32 denom, address token) internal {
        Collateral.AssetParams memory ap;
        ap.denom = denom;
        ap.temp_ltv = 7e17;
        ap.max_threshold_to_delay = 4e16;
        ap.oracle_source = address(0xFEED);
        ap.enabled = true;
        vm.prank(OWNER);
        collateral.addAssetAtInstantiate(ap);
        mockOracle.setPrice(denom, 1e18);
        vm.prank(OWNER);
        cdp.setAssetToken(denom, token);
    }

    // -----------------------------------------------------------------
    // Decimals capture at the setAssetToken seam
    // -----------------------------------------------------------------

    function test_SetAssetToken_CapturesDecimals() public {
        assertEq(cdp.assetDecimals(SYRUP), 6, "6-dec not captured");
        assertEq(cdp.assetDecimals(ATOM), 18, "18-dec not captured");
    }

    function test_SetAssetToken_CodelessAddress_DefaultsTo18() public {
        // `code.length == 0` guard: an EOA/predeploy address is not probed.
        vm.prank(OWNER);
        cdp.setAssetToken(bytes32("EOA"), address(0xBEEF));
        assertEq(cdp.assetDecimals(bytes32("EOA")), 18, "codeless token should default 18");
    }

    function test_SetAssetToken_NoDecimalsFn_DefaultsTo18() public {
        NoDecimalsToken bare = new NoDecimalsToken();
        vm.prank(OWNER);
        cdp.setAssetToken(bytes32("BARE"), address(bare));
        assertEq(cdp.assetDecimals(bytes32("BARE")), 18, "catch branch should default 18");
    }

    // -----------------------------------------------------------------
    // Instance regression 1 — absolute cap on a 6-dec asset
    // (pre-fix: a canonical 10M cap never trips against raw 6-dec current)
    // -----------------------------------------------------------------

    function test_SupplyCap_Absolute6Dec_UnderCapDeposits() public {
        vm.prank(OWNER);
        cdp.registerSupplyCap(SYRUP, 10_000_000e18); // 10M tokens, canonical

        vm.prank(ALICE);
        cdp.deposit(0, ALICE, _funds(SYRUP, 9_000_000e6)); // raw 6-dec

        (, , uint256 current, ) = cdp.supplyCaps(cdp.supplyCapIndex(SYRUP) - 1);
        assertEq(current, 9_000_000e6, "current must stay RAW native units");
    }

    function test_SupplyCap_Absolute6Dec_OverCapReverts() public {
        vm.prank(OWNER);
        cdp.registerSupplyCap(SYRUP, 10_000_000e18);

        vm.prank(ALICE);
        cdp.deposit(0, ALICE, _funds(SYRUP, 9_000_000e6));

        // 9M + 2M = 11M tokens = 11e24 canonical > 1e25 cap.
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                Cdp.SupplyCapExceeded.selector, SYRUP, 11_000_000e18, 10_000_000e18
            )
        );
        cdp.deposit(0, ALICE, _funds(SYRUP, 2_000_000e6));
    }

    // -----------------------------------------------------------------
    // Instance regression 2 — mixed-decimals basket ratio
    // (pre-fix: raw-unit sum makes a 6-dec asset ~0% of an 18-dec basket,
    //  so a 50% ratio cap never trips)
    // -----------------------------------------------------------------

    function test_SupplyCap_MixedDecimals_RatioEnforced() public {
        // Ratio cap: syrupUSDC may be at most 50% of the basket. Also park a
        // cap-registered denom with NO wired ERC20 in the basket so the
        // ratio loop exercises the 0-sentinel (uncaptured decimals ⇒ 18).
        vm.startPrank(OWNER);
        cdp.registerSupplyCap(SYRUP, 5e17);
        cdp.registerSupplyCap(bytes32("NOTOKEN"), 42e18);
        vm.stopPrank();

        // Basket: 100 ATOM (18-dec) first, then 100 syrupUSDC (6-dec).
        // Canonical share = 100e18 / 200e18 = exactly the 50% cap → passes
        // (enforcement is strict-greater).
        _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.deposit(0, ALICE, _funds(SYRUP, 100e6));

        // One more token pushes the share above 50% → must revert. Pre-fix
        // the raw-unit ratio is 101e6 / (100e18 + 101e6) ≈ 0% and passes.
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.deposit(0, ALICE, _funds(SYRUP, 1e6));
    }

    // -----------------------------------------------------------------
    // 18-dec preservation — absolute-cap revert on the pre-existing
    // 18-dec surface (no test asserted SupplyCapExceeded before).
    // -----------------------------------------------------------------

    function test_SupplyCap_Absolute18Dec_OverCapReverts() public {
        vm.prank(OWNER);
        cdp.registerSupplyCap(ATOM, 5_000e18);

        _depositAtom(ALICE, 4_000e18);

        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Cdp.SupplyCapExceeded.selector, ATOM, 6_000e18, 5_000e18)
        );
        cdp.deposit(0, ALICE, _funds(ATOM, 2_000e18));
    }

    // -----------------------------------------------------------------
    // CLASS DETECTOR (bug-to-hardening artifact 2) — decimals invariance.
    // For ANY native decimals 6..24, a canonical-unit absolute cap must
    // enforce at exactly the same whole-token boundary. Any reintroduced
    // raw-unit comparison in the cap path breaks this for dec != 18.
    // Wired into `forge test` / CI by living in test/.
    // -----------------------------------------------------------------

    function testFuzz_SupplyCap_CanonicalCapDecimalsInvariance(uint8 decSeed, uint256 tokens)
        public
    {
        uint8 dec = uint8(bound(uint256(decSeed), 6, 24));
        tokens = bound(tokens, 1, 20_000_000); // whole tokens
        uint256 raw = tokens * (10 ** uint256(dec));

        DecimalsToken t = new DecimalsToken("Fuzz", "FZ", dec);
        _onboard(FUZZASSET, address(t));
        t.mint(ALICE, raw);
        vm.prank(ALICE);
        t.approve(address(cdp), type(uint256).max);

        vm.prank(OWNER);
        cdp.registerSupplyCap(FUZZASSET, 10_000_000e18); // 10M tokens, canonical

        if (tokens > 10_000_000) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    Cdp.SupplyCapExceeded.selector, FUZZASSET, tokens * 1e18, 10_000_000e18
                )
            );
        }
        vm.prank(ALICE);
        cdp.deposit(0, ALICE, _funds(FUZZASSET, raw));
    }
}
