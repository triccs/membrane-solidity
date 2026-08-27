// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Adapter4626Base} from "../contracts/oracle/Adapter4626Base.sol";
import {Erc4626UnwrapAdapter} from "../contracts/oracle/Erc4626UnwrapAdapter.sol";
import {OracleTemplateFactory} from "../contracts/oracle/OracleTemplateFactory.sol";
import {Oracle} from "../contracts/Oracle.sol";
import {IOracleView} from "../contracts/interfaces/IOracleView.sol";

// ---------------------------------------------------------------- mocks

/// @notice Underlying ERC-20 stub — only `decimals()` is read by the adapter.
contract MockUnderlying {
    uint8 public decimals;

    constructor(uint8 d) {
        decimals = d;
    }
}

/// @notice Settable ERC-4626 vault: `convertToAssets` and `previewRedeem` are
///         independently controllable so the realizability probe can be
///         exercised, plus a revert switch.
contract Mock4626 {
    uint8 public decimals;
    address public asset;
    uint256 public convRate; // assets returned for `shareUnit` shares
    uint256 public prevRate; // assets returned by previewRedeem for `shareUnit`
    bool public convReverts;
    bool public prevReverts;
    uint256 public shareUnit;

    constructor(uint8 vaultDec, address asset_) {
        decimals = vaultDec;
        asset = asset_;
        shareUnit = 10 ** uint256(vaultDec);
    }

    function setRates(uint256 conv, uint256 prev) external {
        convRate = conv;
        prevRate = prev;
    }

    function setReverts(bool c, bool p) external {
        convReverts = c;
        prevReverts = p;
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        require(!convReverts, "conv revert");
        // Linear in shares against the stored per-shareUnit rate.
        return (convRate * shares) / shareUnit;
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        require(!prevReverts, "prev revert");
        return (prevRate * shares) / shareUnit;
    }
}

/// @notice Settable IOracleView for the UNDERLYING leg.
contract MockOracleView is IOracleView {
    uint256 public price;
    bool public safe;
    bool public getReverts;

    function set(uint256 p, bool s) external {
        price = p;
        safe = s;
    }

    function setGetReverts(bool r) external {
        getReverts = r;
    }

    function getPrice(bytes32) external view returns (uint256, uint256) {
        require(!getReverts, "get revert");
        return (price, block.timestamp);
    }

    function isPriceSafe(bytes32) external view returns (bool) {
        return safe;
    }
}

/// @notice A conforming adapter NOT minted by the factory — used to prove the
///         Oracle's factory gate rejects it.
contract RogueAdapter {
    function readPrice(bytes32) external pure returns (uint256, bool) {
        return (1e18, true);
    }
}

// ---------------------------------------------------------------- tests

contract Oracle4626AdapterTest is Test {
    MockUnderlying underlying;
    Mock4626 vault;
    MockOracleView uOracle; // underlying-leg price source

    bytes32 constant U_DENOM = keccak256("USDS");
    bytes32 constant WRAPPED = keccak256("sUSDS");

    uint256 constant ONE = 1e18;
    // 1e12/sec ≈ 0.0001%/sec — tight enough that a same-block spike is fully clamped.
    uint256 constant MAX_RATE = 1e12;
    uint256 constant TOL = 1e16; // 1%

    function setUp() public {
        vm.warp(1_000_000);
        underlying = new MockUnderlying(18);
        vault = new Mock4626(18, address(underlying));
        vault.setRates(ONE, ONE); // 1.0 share rate, realizable
        uOracle = new MockOracleView();
        uOracle.set(ONE, true); // underlying = $1, safe
    }

    function _deployAdapter() internal returns (Erc4626UnwrapAdapter a) {
        a = new Erc4626UnwrapAdapter(address(uOracle), address(vault), U_DENOM, MAX_RATE, TOL);
    }

    // ----------------------------------------------------------- happy path

    function test_happyPath_pricing() public {
        vault.setRates(105e16, 105e16); // 1.05 rate
        Erc4626UnwrapAdapter a = _deployAdapter();
        uOracle.set(2e18, true); // underlying $2
        (uint256 p, bool ok) = a.readPrice(WRAPPED);
        assertTrue(ok);
        assertEq(p, 210e16, "1.05 share x $2 underlying = $2.10");
    }

    // ----------------------------------------------------------- donation clamp

    function test_donationJump_clamped_barelyMoves_andEmits() public {
        Erc4626UnwrapAdapter a = _deployAdapter(); // anchor = 1.0 at t0
        // Same block: rate donation-jumps 10x.
        vault.setRates(10e18, 10e18);
        (uint256 p, bool ok) = a.readPrice(WRAPPED);
        assertTrue(ok);
        // elapsed == 0 ⇒ ceiling == anchor == 1.0 ⇒ price barely moves.
        assertEq(p, ONE, "10x donation clamped to anchor at elapsed 0");

        // poke emits the clamp event with the raw vs accepted spread.
        vm.expectEmit(false, false, false, true, address(a));
        emit Adapter4626Base.RateClamped(10e18, ONE, 0);
        a.poke();
        assertEq(a.lastAcceptedRate(), ONE, "anchor advanced to clamped value, not raw");
    }

    // ----------------------------------------------------------- gradual yield

    function test_gradualYield_passesUnclamped() public {
        Erc4626UnwrapAdapter a = _deployAdapter(); // anchor 1.0 at t0
        skip(100_000); // ceiling grows: 1e18 + 1e12*100000 = 1.1e18
        vault.setRates(105e16, 105e16); // 1.05 < ceiling
        (uint256 p, bool ok) = a.readPrice(WRAPPED);
        assertTrue(ok);
        assertEq(p, 105e16, "gradual yield within ceiling passes untouched");
    }

    // ----------------------------------------------------------- downward instant

    function test_downwardMove_acceptedInstantly() public {
        Erc4626UnwrapAdapter a = _deployAdapter(); // anchor 1.0
        vault.setRates(90e16, 90e16); // rate drops to 0.9 same block
        (uint256 p, bool ok) = a.readPrice(WRAPPED);
        assertTrue(ok);
        assertEq(p, 90e16, "downward move never clamped");
    }

    // ----------------------------------------------------------- realizability

    function test_realizabilityFailure_marksUnsafe() public {
        Erc4626UnwrapAdapter a = _deployAdapter();
        // previewRedeem diverges 2% from convertToAssets (> 1% tolerance).
        vault.setRates(1e18, 98e16);
        (, bool ok) = a.readPrice(WRAPPED);
        assertFalse(ok, "unrealizable venue => unsafe (ok=false)");

        // Within tolerance is safe again.
        vault.setRates(1e18, 995e15); // 0.5% divergence
        (, bool ok2) = a.readPrice(WRAPPED);
        assertTrue(ok2);
    }

    function test_realizability_previewReverts_marksUnsafe() public {
        Erc4626UnwrapAdapter a = _deployAdapter();
        vault.setReverts(false, true);
        (, bool ok) = a.readPrice(WRAPPED);
        assertFalse(ok, "reverting previewRedeem => unsafe");
    }

    // ----------------------------------------------------------- underlying gate

    function test_underlyingUnsafe_marksUnsafe() public {
        Erc4626UnwrapAdapter a = _deployAdapter();
        uOracle.set(ONE, false); // underlying leg not safe
        (, bool ok) = a.readPrice(WRAPPED);
        assertFalse(ok, "unsafe underlying leg => unsafe wrapped price");
    }

    function test_underlyingGetReverts_marksUnsafe() public {
        Erc4626UnwrapAdapter a = _deployAdapter();
        uOracle.set(ONE, true);
        uOracle.setGetReverts(true);
        (, bool ok) = a.readPrice(WRAPPED);
        assertFalse(ok, "reverting underlying getPrice => unsafe");
    }

    // ----------------------------------------------------------- first-read init

    function test_firstRead_initializesAnchor_noBypass() public {
        // Deploy at rate 1.0, then jump 5x in the SAME block: the constructor
        // must have anchored to 1.0 (not left it 0), so the clamp engages.
        Erc4626UnwrapAdapter a = _deployAdapter();
        assertEq(a.lastAcceptedRate(), ONE, "anchor set explicitly at deploy");
        assertEq(a.lastAcceptedAt(), uint64(block.timestamp));
        vault.setRates(5e18, 5e18);
        (uint256 p,) = a.readPrice(WRAPPED);
        assertEq(p, ONE, "no first-observation clamp bypass");
    }

    function test_deploy_revertsWhenVaultRateZero() public {
        vault.setRates(0, 0);
        vm.expectRevert(Adapter4626Base.InitRateUnavailable.selector);
        new Erc4626UnwrapAdapter(address(uOracle), address(vault), U_DENOM, MAX_RATE, TOL);
    }

    // ----------------------------------------------------------- factory

    function test_factory_gating_registerAndDeploy() public {
        OracleTemplateFactory f = new OracleTemplateFactory(address(uOracle), address(this));

        // Deploy before registering the template ⇒ revert.
        vm.expectRevert(
            abi.encodeWithSelector(
                OracleTemplateFactory.TemplateNotEnabled.selector,
                OracleTemplateFactory.TemplateKind.Erc4626Unwrap
            )
        );
        f.deployErc4626Unwrap(address(vault), U_DENOM, MAX_RATE, TOL);

        f.registerTemplate(OracleTemplateFactory.TemplateKind.Erc4626Unwrap);
        address adapter = f.deployErc4626Unwrap(address(vault), U_DENOM, MAX_RATE, TOL);
        assertTrue(f.isAdapter(adapter), "minted adapter is registered");
        assertTrue(Erc4626UnwrapAdapter(adapter).canBePrimary());
        assertEq(Erc4626UnwrapAdapter(adapter).sourceKind(), 3);
    }

    function test_factory_onlyOwnerRegisters() public {
        OracleTemplateFactory f = new OracleTemplateFactory(address(uOracle), address(this));
        vm.prank(address(0xBEEF));
        vm.expectRevert(OracleTemplateFactory.NotOwner.selector);
        f.registerTemplate(OracleTemplateFactory.TemplateKind.Erc4626Unwrap);
    }

    function test_factory_expirySeriesTemplate_registerable() public {
        // Enum member `PtLinearDiscount` was renamed `ExpirySeries` and the
        // reserved-slot revert was removed: the family is now deployable, so
        // registering it simply enables it (no revert).
        OracleTemplateFactory f = new OracleTemplateFactory(address(uOracle), address(this));
        f.registerTemplate(OracleTemplateFactory.TemplateKind.ExpirySeries);
        assertTrue(
            f.templateEnabled(OracleTemplateFactory.TemplateKind.ExpirySeries), "ExpirySeries enabled"
        );
    }

    function test_factory_freezeSealsTemplateSet() public {
        OracleTemplateFactory f = new OracleTemplateFactory(address(uOracle), address(this));
        // Register at launch, then permanently seal the set.
        f.registerTemplate(OracleTemplateFactory.TemplateKind.Erc4626Unwrap);
        f.freezeRegistration();
        assertTrue(f.registrationFrozen(), "latch set");

        // Post-freeze: register/unregister both revert (owner power dies).
        vm.expectRevert(OracleTemplateFactory.RegistrationFrozenError.selector);
        f.registerTemplate(OracleTemplateFactory.TemplateKind.Erc4626Unwrap);
        vm.expectRevert(OracleTemplateFactory.RegistrationFrozenError.selector);
        f.unregisterTemplate(OracleTemplateFactory.TemplateKind.Erc4626Unwrap);

        // But PERMISSIONLESS deployment through the already-registered template
        // still works — freezing seals the family SET, not adapter minting.
        address adapter = f.deployErc4626Unwrap(address(vault), U_DENOM, MAX_RATE, TOL);
        assertTrue(f.isAdapter(adapter), "adapter still mintable post-freeze");
    }

    function test_factory_freezeOnlyOwner() public {
        OracleTemplateFactory f = new OracleTemplateFactory(address(uOracle), address(this));
        vm.prank(address(0xBEEF));
        vm.expectRevert(OracleTemplateFactory.NotOwner.selector);
        f.freezeRegistration();
    }

    // ----------------------------------------------------------- Oracle wiring

    function _realOracle() internal returns (Oracle o) {
        // owner = this (so we can call setAdapterSource); governance distinct.
        o = new Oracle(address(this), address(0x60F), 1 hours, 10e16, 20e16);
    }

    function test_oracle_delegatesToAdapter() public {
        Oracle o = _realOracle();
        OracleTemplateFactory f = new OracleTemplateFactory(address(uOracle), address(this));
        f.registerTemplate(OracleTemplateFactory.TemplateKind.Erc4626Unwrap);
        vault.setRates(105e16, 105e16);
        address adapter = f.deployErc4626Unwrap(address(vault), U_DENOM, MAX_RATE, TOL);

        o.setOracleFactory(address(f));
        o.setAdapterSource(WRAPPED, adapter);

        uOracle.set(2e18, true);
        (uint256 p,) = o.getPrice(WRAPPED);
        assertEq(p, 210e16, "Oracle.getPrice delegates to adapter");
        assertTrue(o.isPriceSafe(WRAPPED));
    }

    function test_oracle_adapterUnsafe_revertsAndUnsafe() public {
        Oracle o = _realOracle();
        OracleTemplateFactory f = new OracleTemplateFactory(address(uOracle), address(this));
        f.registerTemplate(OracleTemplateFactory.TemplateKind.Erc4626Unwrap);
        address adapter = f.deployErc4626Unwrap(address(vault), U_DENOM, MAX_RATE, TOL);
        o.setOracleFactory(address(f));
        o.setAdapterSource(WRAPPED, adapter);

        uOracle.set(ONE, false); // underlying unsafe ⇒ adapter ok=false
        assertFalse(o.isPriceSafe(WRAPPED));
        vm.expectRevert(abi.encodeWithSelector(Oracle.PriceUnavailable.selector, WRAPPED));
        o.getPrice(WRAPPED);
    }

    function test_oracle_rejectsNonFactoryAdapter() public {
        Oracle o = _realOracle();
        OracleTemplateFactory f = new OracleTemplateFactory(address(uOracle), address(this));
        o.setOracleFactory(address(f));
        RogueAdapter rogue = new RogueAdapter();
        vm.expectRevert(
            abi.encodeWithSelector(Oracle.NotFactoryAdapter.selector, address(rogue))
        );
        o.setAdapterSource(WRAPPED, address(rogue));
    }

    function test_oracle_setAdapterSource_requiresFactory() public {
        Oracle o = _realOracle();
        RogueAdapter rogue = new RogueAdapter();
        vm.expectRevert(Oracle.FactoryNotSet.selector);
        o.setAdapterSource(WRAPPED, address(rogue));
    }
}
