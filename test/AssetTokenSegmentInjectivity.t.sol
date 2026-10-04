// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";

/// @title  Segment injectivity — `Cdp.setAssetToken` keyed by (token, ltvCap)
/// @notice Owner ruling 2026-09-19: a listing IS a (token, ltvCap) pair — an
///         asset evolves by adding a NEW denom at a NEW cap (a new SEGMENT),
///         never by a second denom at the SAME (token, cap). `setAssetToken`
///         enforces this via `denomOfSegment[segmentKey(token, capOf(denom))]`
///         (contracts/Cdp.sol:1068-1090): `segmentKey` (Cdp.sol:1092-1095),
///         `segmentOf` (Cdp.sol:1097-1104), and the TOLERANT cap read
///         `_ltvCapOf` (Cdp.sol:1106-1116) — which folds to cap 0 on ANY
///         revert / missing function / no-code Collateral, so the guard
///         degrades to plain one-denom-per-token whenever no cap-reporting
///         Collateral is wired.
///
///         This file proves the SEGMENT semantics in isolation against a
///         purpose-built MOCK collateral (`MockLtvCapCollateral` below)
///         exposing `ltvCap(bytes32)`, so the behaviour is provable
///         independent of whether the real `Collateral` contract has grown
///         that view yet.
///
/// @dev    CONSTRUCTOR RECIPE — `Cdp.ConstructorParams` only strictly
///         requires non-zero, DISTINCT `owner`/`governance`; see
///         `MembraneAccessControl._initAccessControl`
///         (contracts/lib/AccessControl.sol:128-135), which reverts
///         `ZeroAddress` on either being zero and `OwnerGovernanceCollision`
///         (line 130) when they're equal. Every other constructor field
///         (`collateral`, `debtContract`, `systemDiscounts`, `oracle`, fees,
///         rates) is a bare assignment/cast with NO zero-address or
///         cross-organ check in the constructor body
///         (contracts/Cdp.sol:941-984) — confirmed by
///         `test/Cdp.t.sol` `test_Constructor_RejectsAffiliateFeeAboveCap`
///         (its `RejectsLiqFeeAboveCap` twin was removed with the protocol
///         fee, 2026-10-04), which builds a `ConstructorParams` with ONLY
///         `owner`/`governance`/one fee
///         field set (everything else, including `collateral`, left at its
///         zero default) and only revert on the fee-cap check — proving
///         `collateral == address(0)` is constructor-legal. `setAssetToken`
///         itself needs nothing beyond owner (or wired-LtvDisco) auth
///         (contracts/Cdp.sol:1068-1069) — no `initialize()` call required.
///         So this fixture skips every sibling mock `test/Cdp.t.sol` wires
///         (Debt, SystemDiscounts, Oracle, LiqQueue, Engine, Auction, ...)
///         and supplies only the one mock this guard actually reads:
///         `collateral`.
contract AssetTokenSegmentInjectivityTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    Cdp internal cdp;
    MockLtvCapCollateral internal mockCollateral;

    function setUp() public {
        mockCollateral = new MockLtvCapCollateral();
        cdp = _deployCdp(address(mockCollateral));
    }

    /// @dev Smallest working `ConstructorParams` subset — see contract
    ///      NatSpec above for the file:line justification.
    function _deployCdp(address collateralAddr) internal returns (Cdp) {
        Cdp.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = collateralAddr;
        return new Cdp(cp);
    }

    // =================================================================
    // 1. Same token, different caps ⇒ distinct segments, both allowed.
    // =================================================================
    function test_SameTokenDifferentCap_AllowedAsSegments() public {
        MembraneToken t = new MembraneToken("Token", "TKN", OWNER);
        bytes32 A = bytes32("A");
        bytes32 B = bytes32("B");
        mockCollateral.setCap(A, 90e16);
        mockCollateral.setCap(B, 96e16);

        vm.prank(OWNER);
        cdp.setAssetToken(A, address(t));
        vm.prank(OWNER);
        cdp.setAssetToken(B, address(t));

        assertEq(cdp.denomOfSegment(cdp.segmentKey(address(t), 90e16)), A, "segment(T,90%) -> A");
        assertEq(cdp.denomOfSegment(cdp.segmentKey(address(t), 96e16)), B, "segment(T,96%) -> B");
        assertEq(cdp.segmentOf(A), cdp.segmentKey(address(t), 90e16), "segmentOf(A) matches its wired segment");
    }

    // =================================================================
    // 2. Same token, same cap ⇒ second wire reverts TokenAlreadyWired.
    // =================================================================
    function test_SameTokenSameCap_Reverts() public {
        MembraneToken t = new MembraneToken("Token", "TKN", OWNER);
        bytes32 A = bytes32("A");
        bytes32 C = bytes32("C");
        mockCollateral.setCap(A, 96e16);
        mockCollateral.setCap(C, 96e16);

        vm.prank(OWNER);
        cdp.setAssetToken(A, address(t));

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.TokenAlreadyWired.selector, address(t), A));
        cdp.setAssetToken(C, address(t));
    }

    // =================================================================
    // 3. Unregistered denoms (mock reverts `AssetNotRegistered`) fall to the
    //    DEFAULT (90%) segment — the same one a registered default listing
    //    lands in (Collateral normalises a 0 cap to MAX_LTV_HARD_CAP, and the
    //    guard normalises an unreadable cap the same way — integration fix
    //    2026-09-20). A denom capped ABOVE the default is a different segment
    //    and is allowed.
    // =================================================================
    function test_UnregisteredDenom_FallsToDefaultSegment() public {
        MembraneToken t = new MembraneToken("Token", "TKN", OWNER);
        bytes32 U1 = bytes32("U1"); // never registered on mockCollateral
        bytes32 U2 = bytes32("U2"); // never registered on mockCollateral
        bytes32 D90 = bytes32("D90"); // registered at the default cap
        bytes32 CAPPED = bytes32("CAPPED"); // registered above the default
        mockCollateral.setCap(D90, MembraneConstants.MAX_LTV_HARD_CAP);
        mockCollateral.setCap(CAPPED, 96e16);
        vm.prank(OWNER);
        cdp.setAssetToken(U1, address(t));
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.TokenAlreadyWired.selector, address(t), U1));
        cdp.setAssetToken(U2, address(t));
        // A REGISTERED default-cap denom is the SAME segment as the unregistered one.
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.TokenAlreadyWired.selector, address(t), U1));
        cdp.setAssetToken(D90, address(t));
        // A denom capped above the default lands in a different segment.
        vm.prank(OWNER);
        cdp.setAssetToken(CAPPED, address(t));
        assertEq(
            cdp.denomOfSegment(cdp.segmentKey(address(t), MembraneConstants.MAX_LTV_HARD_CAP)), U1, "default segment held by U1"
        );
        assertEq(cdp.denomOfSegment(cdp.segmentKey(address(t), 96e16)), CAPPED, "96% segment holds CAPPED");
    }

    // =================================================================
    // 4. No Collateral wired ⇒ `_ltvCapOf` always reads 0 (no-code short
    //    circuit) ⇒ every denom of one token collides in the cap-0
    //    segment — plain one-denom-per-token, proving the fallback.
    // =================================================================
    function test_NoCollateralWired_CapZeroSegment() public {
        Cdp bareCdp = _deployCdp(address(0));
        MembraneToken t = new MembraneToken("Token", "TKN", OWNER);
        bytes32 D1 = bytes32("D1");
        bytes32 D2 = bytes32("D2");

        vm.prank(OWNER);
        bareCdp.setAssetToken(D1, address(t));

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.TokenAlreadyWired.selector, address(t), D1));
        bareCdp.setAssetToken(D2, address(t));
    }

    // =================================================================
    // 5. Zero token address reverts MembraneAccessControl.ZeroAddress,
    //    before any segment machinery runs.
    // =================================================================
    /// The AUTONOMOUS caller (the wired ltvDisco) may list a fresh token but
    /// may not add a segment to a listed one, even at a different cap — that
    /// is an owner act (refuter F1, 2026-09-19).
    function test_DiscoCannotAddSegmentToListedToken() public {
        address discoId = address(0xD15C0);
        vm.prank(OWNER);
        cdp.initialize(address(0xA1), address(0xE1), discoId, address(0x01), address(0xF1), address(0), address(0));
        MembraneToken t = new MembraneToken("Seg", "SEG", OWNER);
        bytes32 A = bytes32("A");
        bytes32 B = bytes32("B");
        mockCollateral.setCap(A, 90e16);
        mockCollateral.setCap(B, 96e16);

        vm.prank(OWNER);
        cdp.setAssetToken(A, address(t));
        vm.prank(discoId);
        vm.expectRevert(abi.encodeWithSelector(Cdp.AutonomousSegmentNotAllowed.selector, address(t), A));
        cdp.setAssetToken(B, address(t));
        // The owner may add that very segment.
        vm.prank(OWNER);
        cdp.setAssetToken(B, address(t));
        assertEq(cdp.denomOfSegment(cdp.segmentKey(address(t), 96e16)), B, "owner-added segment");

        // A FRESH token is fine for the autonomous caller.
        MembraneToken f = new MembraneToken("Fresh", "FR", OWNER);
        bytes32 F = bytes32("F");
        mockCollateral.setCap(F, 90e16);
        vm.prank(discoId);
        cdp.setAssetToken(F, address(f));
        assertEq(cdp.firstDenomOfToken(address(f)), F, "anchor set by the autonomous caller");
    }

    function test_ZeroToken_Reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        cdp.setAssetToken(bytes32("Z"), address(0));
    }
}

/// @notice Minimal stand-in for `Collateral.ltvCap(bytes32)` — a settable
///         denom→cap map that reverts `AssetNotRegistered` for a denom that
///         was never set, mirroring the real `Collateral` contract's own
///         registration-required errors (contracts/Collateral.sol:128
///         `error AssetNotRegistered(bytes32 denom);`, thrown the same way
///         at e.g. contracts/Collateral.sol:377). `Cdp._ltvCapOf` calls this
///         via a tolerant `staticcall` and treats ANY revert (including
///         this one) as cap 0 (contracts/Cdp.sol:1111-1116).
contract MockLtvCapCollateral {
    error AssetNotRegistered(bytes32 denom);

    mapping(bytes32 => uint256) internal _cap;
    mapping(bytes32 => bool) internal _isSet;

    function setCap(bytes32 denom, uint256 cap) external {
        _cap[denom] = cap;
        _isSet[denom] = true;
    }

    function ltvCap(bytes32 denom) external view returns (uint256) {
        if (!_isSet[denom]) revert AssetNotRegistered(denom);
        return _cap[denom];
    }
}
