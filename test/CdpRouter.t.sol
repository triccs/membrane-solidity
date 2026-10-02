// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CS3Fixture} from "./CS3Fixture.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {CdpRouter} from "../contracts/periphery/CdpRouter.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {ICuratorBondEscrow} from "../contracts/interfaces/ICuratorBondEscrow.sol";

/// @notice Tests for the periphery `CdpRouter` and the PORT-ONLY position
///         operator primitive it depends on. Inherits `CS3Fixture` to exercise
///         fully-wired deploy fixture (cdp/cdt/atomToken/oracle/organs and the
///         real CuratorAllocator/CuratorVault binding path).
contract CdpRouterTest is CS3Fixture {
    CdpRouter internal router;

    uint256 internal constant DEPOSIT = 1_000e18;
    uint256 internal constant BORROW = 500e18;
    uint256 internal constant PERMIT_USER_PK = 0xA11CE123;
    bytes32 internal constant TOKEN_PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    bytes32 internal constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant CDP_NAME_HASH = keccak256("Membrane Cdp");
    bytes32 internal constant VERSION_HASH = keccak256("1");

    address internal permitUser;

    function setUp() public override {
        super.setUp();
        permitUser = vm.addr(PERMIT_USER_PK);
        _mintAndApprove(permitUser, 10_000e18);
    }

    function _newRouter() internal {
        router = new CdpRouter(address(cdp), address(cdt), address(curatorAllocator));
    }

    /// @dev Approve the router to pull the actor's ATOM + CDT and grant it the
    ///      Cdp position-operator role for that actor.
    function _prep(address who) internal {
        vm.startPrank(who);
        atomToken.approve(address(router), type(uint256).max);
        cdt.approve(address(router), type(uint256).max);
        cdp.setPositionOperator(address(router), true);
        vm.stopPrank();
    }

    function _noPermits() internal pure returns (CdpRouter.PermitData[] memory) {
        return new CdpRouter.PermitData[](0);
    }

    function _noPermit() internal pure returns (CdpRouter.PermitData memory p) {
        // deadline == 0 => router skips permit, uses allowance.
        return p;
    }

    function _noFunds() internal pure returns (CdpInternal.Fund[] memory funds) {
        return new CdpInternal.Fund[](0);
    }

    function _newCdtVault(bytes32 salt) internal returns (CuratorVault vault) {
        vault = _newCuratorVault(address(cdt), salt);
        vm.startPrank(OWNER);
        vault.setCdpContract(address(cdp));
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
        registry.list(address(vault));
    }

    function _newPairedVault(bytes32 salt) internal returns (CuratorVault vault) {
        vault = _newCuratorVault(address(pairedTok), salt);
        vm.startPrank(OWNER);
        vault.setCdpContract(address(cdp));
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
        registry.list(address(vault));
    }

    function _signPositionOperatorPermit(
        uint256 signerKey,
        address owner_,
        address operator,
        uint256 deadline
    ) internal view returns (CdpRouter.PositionOperatorPermitData memory p) {
        return _signPositionOperatorPermitForDomain(
            signerKey, owner_, operator, deadline, cdp.DOMAIN_SEPARATOR()
        );
    }

    function _signPositionOperatorPermitForDomain(
        uint256 signerKey,
        address owner_,
        address operator,
        uint256 deadline,
        bytes32 domainSeparator
    ) internal view returns (CdpRouter.PositionOperatorPermitData memory p) {
        bytes32 structHash = keccak256(
            abi.encode(
                cdp.PERMIT_POSITION_OPERATOR_TYPEHASH(),
                owner_,
                operator,
                true,
                cdp.positionOperatorNonces(owner_),
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
        (p.v, p.r, p.s) = vm.sign(signerKey, digest);
        p.deadline = deadline;
    }

    function _cdpDomainSeparator(address verifyingContract, uint256 chainId) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(EIP712_DOMAIN_TYPEHASH, CDP_NAME_HASH, VERSION_HASH, chainId, verifyingContract)
        );
    }

    function _signTokenPermit(
        MembraneToken token,
        uint256 signerKey,
        address owner_,
        address spender,
        uint256 value,
        uint256 deadline
    ) internal view returns (CdpRouter.PermitData memory p) {
        bytes32 structHash = keccak256(
            abi.encode(TOKEN_PERMIT_TYPEHASH, owner_, spender, value, token.nonces(owner_), deadline)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (p.v, p.r, p.s) = vm.sign(signerKey, digest);
        p.value = value;
        p.deadline = deadline;
    }

    // -----------------------------------------------------------------
    // setPositionOperator primitive
    // -----------------------------------------------------------------

    function test_SetPositionOperator_SetAndRevoke() public {
        _newRouter();
        assertFalse(cdp.positionOperator(ALICE, address(router)));
        vm.prank(ALICE);
        cdp.setPositionOperator(address(router), true);
        assertTrue(cdp.positionOperator(ALICE, address(router)));
        vm.prank(ALICE);
        cdp.setPositionOperator(address(router), false);
        assertFalse(cdp.positionOperator(ALICE, address(router)));
    }

    function test_SetPositionOperator_RejectsZeroAddress() public {
        vm.prank(ALICE);
        vm.expectRevert(); // ZeroAddress (inherited from MembraneAccessControl)
        cdp.setPositionOperator(address(0), true);
    }

    function test_SetPositionOperator_IsPerOwner() public {
        _newRouter();
        vm.prank(ALICE);
        cdp.setPositionOperator(address(router), true);
        // BOB's grant map is independent of ALICE's.
        assertTrue(cdp.positionOperator(ALICE, address(router)));
        assertFalse(cdp.positionOperator(BOB, address(router)));
    }

    function test_PermitPositionOperator_RejectsDifferentCdpDeploymentDomain() public {
        _newRouter();
        uint256 deadline = block.timestamp + 1 days;
        bytes32 otherDeploymentDomain =
            _cdpDomainSeparator(address(0xC0FFEE), block.chainid);
        CdpRouter.PositionOperatorPermitData memory p = _signPositionOperatorPermitForDomain(
            PERMIT_USER_PK, permitUser, address(router), deadline, otherDeploymentDomain
        );

        vm.expectPartialRevert(Cdp.PositionOperatorInvalidSigner.selector);
        cdp.permitPositionOperator(
            permitUser, address(router), true, deadline, p.v, p.r, p.s
        );

        assertEq(cdp.positionOperatorNonces(permitUser), 0, "wrong deployment nonce unchanged");
        assertFalse(cdp.positionOperator(permitUser, address(router)), "wrong deployment rejected");
    }

    function test_PermitPositionOperator_RejectsSignatureAfterChainIdChange() public {
        _newRouter();
        uint256 deadline = block.timestamp + 1 days;
        CdpRouter.PositionOperatorPermitData memory p =
            _signPositionOperatorPermit(PERMIT_USER_PK, permitUser, address(router), deadline);

        vm.chainId(block.chainid + 1);
        vm.expectPartialRevert(Cdp.PositionOperatorInvalidSigner.selector);
        cdp.permitPositionOperator(
            permitUser, address(router), true, deadline, p.v, p.r, p.s
        );

        assertEq(cdp.positionOperatorNonces(permitUser), 0, "old-chain nonce unchanged");
        assertFalse(cdp.positionOperator(permitUser, address(router)), "old-chain signature rejected");
    }

    // -----------------------------------------------------------------
    // depositAndBorrow — happy path
    // -----------------------------------------------------------------

    function test_DepositAndBorrow_HappyPath() public {
        _newRouter();
        _prep(ALICE);

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        uint256 atomBefore = atomToken.balanceOf(ALICE);

        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        // Position created and OWNED by ALICE (not the router).
        (, address owner_,,,,) = cdp.position(pid);
        assertEq(owner_, ALICE, "position owner");

        // Borrowed CDT landed on ALICE, NOT the router.
        assertEq(cdt.balanceOf(ALICE), cdtBefore + BORROW, "CDT to owner");
        assertEq(cdt.balanceOf(address(router)), 0, "router CDT residual");

        // Collateral pulled from ALICE and forwarded into Cdp (none stuck).
        assertEq(atomToken.balanceOf(ALICE), atomBefore - DEPOSIT, "ATOM pulled");
        assertEq(atomToken.balanceOf(address(router)), 0, "router ATOM residual");

        assertEq(cdp.positionDebt(pid), BORROW, "debt booked");
    }

    function test_DepositAndBorrow_DepositOnly_NoOperatorNeeded() public {
        _newRouter();
        // Only approve collateral; no operator grant. borrowAmount == 0.
        vm.prank(ALICE);
        atomToken.approve(address(router), type(uint256).max);

        uint256 atomBefore = atomToken.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, 0, _noPermits());

        (, address owner_,,,,) = cdp.position(pid);
        assertEq(owner_, ALICE);
        assertEq(atomToken.balanceOf(ALICE), atomBefore - DEPOSIT);
        assertEq(cdp.positionDebt(pid), 0);
        assertEq(atomToken.balanceOf(address(router)), 0);
    }

    // -----------------------------------------------------------------
    // repayAndWithdraw — happy path
    // -----------------------------------------------------------------

    function test_RepayAndWithdraw_HappyPath() public {
        _newRouter();
        _prep(ALICE);

        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        uint256 atomBefore = atomToken.balanceOf(ALICE);
        uint256 cdtBefore = cdt.balanceOf(ALICE);

        vm.prank(ALICE);
        router.repayAndWithdraw(pid, BORROW, ATOM, _funds(ATOM, DEPOSIT), _noPermit());

        // Debt cleared; collateral returned to ALICE (not the router).
        assertEq(cdp.positionDebt(pid), 0, "debt cleared");
        assertEq(atomToken.balanceOf(ALICE), atomBefore + DEPOSIT, "collateral to owner");
        assertEq(atomToken.balanceOf(address(router)), 0, "router ATOM residual");

        // Exactly BORROW CDT was spent.
        assertEq(cdt.balanceOf(ALICE), cdtBefore - BORROW, "CDT spent");
        assertEq(cdt.balanceOf(address(router)), 0, "router CDT residual");
    }

    /// @notice Over-payment refund from Cdp is swept back to the user, leaving
    ///         the router with zero residual.
    function test_RepayAndWithdraw_OverpaymentSweptToUser() public {
        _newRouter();
        _prep(ALICE);

        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        uint256 cdtBefore = cdt.balanceOf(ALICE);

        // Repay 10 above the outstanding debt: excess is refunded to the
        // router by Cdp, then swept back to ALICE.
        vm.prank(ALICE);
        router.repayAndWithdraw(pid, BORROW + 10e18, ATOM, _funds(ATOM, DEPOSIT), _noPermit());

        assertEq(cdp.positionDebt(pid), 0, "debt cleared");
        assertEq(cdt.balanceOf(ALICE), cdtBefore - BORROW, "net CDT spent == debt only");
        assertEq(cdt.balanceOf(address(router)), 0, "router CDT residual");
    }

    // -----------------------------------------------------------------
    // Operator-not-set reverts
    // -----------------------------------------------------------------

    function test_DepositAndBorrow_RevertsWhenOperatorNotSet() public {
        _newRouter();
        vm.startPrank(ALICE);
        atomToken.approve(address(router), type(uint256).max);
        // Deliberately DO NOT call setPositionOperator.
        vm.expectRevert(
            abi.encodeWithSelector(CdpRouter.RouterNotApprovedOperator.selector, ALICE, address(router))
        );
        router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());
        vm.stopPrank();
    }

    function test_RepayAndWithdraw_RevertsWhenOperatorNotSet() public {
        // Build a position directly (owner path needs no operator).
        uint256 pid = _openPositionWithDebt(ALICE, DEPOSIT, 0);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, BORROW);

        _newRouter();
        vm.startPrank(ALICE);
        cdt.approve(address(router), type(uint256).max);
        // No operator grant.
        vm.expectRevert(
            abi.encodeWithSelector(CdpRouter.RouterNotApprovedOperator.selector, ALICE, address(router))
        );
        router.repayAndWithdraw(pid, BORROW, ATOM, _funds(ATOM, DEPOSIT), _noPermit());
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // A non-owner cannot exploit someone else's position via the router
    // -----------------------------------------------------------------

    function test_NonOwner_CannotRepayWithdraw_OthersPosition() public {
        _newRouter();

        // ALICE opens a position through the router.
        _prep(ALICE);
        vm.prank(ALICE);
        uint256 alicePid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        // BOB grants the router operator rights for HIMSELF (worst case) and
        // ALICE has ALSO approved the router — yet BOB still cannot touch
        // ALICE's vault: the router binds to the caller's own position.
        _prep(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(CdpRouter.NotPositionOwner.selector, BOB, alicePid, ALICE)
        );
        vm.prank(BOB);
        router.repayAndWithdraw(alicePid, 0, ATOM, _funds(ATOM, DEPOSIT), _noPermit());

        // ALICE's position is untouched.
        assertEq(cdp.positionDebt(alicePid), BORROW);
    }

    function test_NonOwner_CannotDepositBorrow_OthersPosition() public {
        _newRouter();

        _prep(ALICE);
        vm.prank(ALICE);
        uint256 alicePid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        // BOB (operator-approved for himself) tries to deposit+borrow into
        // ALICE's existing position id. Cdp.deposit rejects: existing.owner
        // (ALICE) != positionOwner param (BOB).
        _prep(BOB);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, alicePid));
        vm.prank(BOB);
        router.depositAndBorrow(alicePid, _funds(ATOM, 10e18), ATOM, 10e18, _noPermits());

        assertEq(cdp.positionDebt(alicePid), BORROW);
    }

    // -----------------------------------------------------------------
    // Permit path: front-run / non-permit token falls back to allowance
    // -----------------------------------------------------------------

    function test_DepositAndBorrow_PermitFallsBackToAllowance() public {
        _newRouter();
        _prep(ALICE); // allowance already in place

        // Supply a bogus permit (MembraneToken has no ERC-2612 permit on
        // master). The router's try/catch swallows the failed permit and uses
        // the pre-existing allowance, so the flow still succeeds.
        CdpRouter.PermitData[] memory permits = new CdpRouter.PermitData[](1);
        permits[0] = CdpRouter.PermitData({
            value: DEPOSIT,
            deadline: block.timestamp + 1 days,
            v: 27,
            r: bytes32(0),
            s: bytes32(0)
        });

        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, permits);

        assertEq(cdp.positionDebt(pid), BORROW, "flow succeeded via allowance fallback");
        assertEq(atomToken.balanceOf(address(router)), 0);
        assertEq(cdt.balanceOf(address(router)), 0);
    }

    function test_DepositAndBorrow_RevertsOnPermitLengthMismatch() public {
        _newRouter();
        _prep(ALICE);
        CdpRouter.PermitData[] memory permits = new CdpRouter.PermitData[](2); // funds.length == 1
        vm.expectRevert(abi.encodeWithSelector(CdpRouter.PermitLengthMismatch.selector, 2, 1));
        vm.prank(ALICE);
        router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, permits);
    }

    // -----------------------------------------------------------------
    // Signed first-use deposit + borrow + CuratorVault allocation
    // -----------------------------------------------------------------

    function test_DepositBorrowAndAllocate_FirstUseSingleTransaction() public {
        _newRouter();
        CuratorVault vault = _newCdtVault(bytes32("router-cdt"));
        uint256 deadline = block.timestamp + 1 days;

        // Unsolicited dust must not deny service to later users.
        vm.startPrank(OWNER);
        cdt.mint(address(router), 1);
        atomToken.mint(address(router), 1);
        vm.stopPrank();

        CdpRouter.PositionOperatorPermitData memory operatorPermit =
            _signPositionOperatorPermit(PERMIT_USER_PK, permitUser, address(router), deadline);
        CdpRouter.PermitData[] memory collateralPermits = new CdpRouter.PermitData[](1);
        collateralPermits[0] = _signTokenPermit(
            atomToken, PERMIT_USER_PK, permitUser, address(router), DEPOSIT, deadline
        );
        CdpRouter.PermitData memory cdtPermit =
            _signTokenPermit(cdt, PERMIT_USER_PK, permitUser, address(router), BORROW, deadline);

        uint256 atomBefore = atomToken.balanceOf(permitUser);
        uint256 cdtBefore = cdt.balanceOf(permitUser);
        vm.prank(permitUser);
        (uint256 pid, uint256 shares) = router.depositBorrowAndAllocate(
            0,
            _funds(ATOM, DEPOSIT),
            ATOM,
            BORROW,
            address(vault),
            BORROW,
            collateralPermits,
            operatorPermit,
            cdtPermit
        );

        (, address owner_,,,,) = cdp.position(pid);
        assertEq(owner_, permitUser, "position owner");
        assertEq(cdp.positionDebt(pid), BORROW, "debt booked");
        assertTrue(cdp.positionOperator(permitUser, address(router)), "operator permitted");
        assertEq(cdp.positionOperatorNonces(permitUser), 1, "operator nonce consumed");
        assertEq(atomToken.balanceOf(permitUser), atomBefore - DEPOSIT, "collateral pulled");
        assertEq(cdt.balanceOf(permitUser), cdtBefore, "fresh CDT allocated");
        assertEq(vault.balanceOf(permitUser), shares, "shares attributed to user");
        assertEq(curatorAllocator.principalOf(permitUser, address(vault)), BORROW, "principal attributed");
        assertEq(curatorAllocator.boundPositionOf(permitUser, address(vault)), pid, "position bound");
        assertEq(cdp.positionCoverage(pid), BORROW, "coverage uses measured principal");
        Cdp.DeploymentVenue[] memory pointers = cdp.getDeployedTo(pid);
        assertEq(pointers.length, 1, "one recall pointer");
        assertEq(pointers[0].venue, address(vault), "pointer is curator vault");
        assertEq(cdt.balanceOf(address(router)), 1, "donated CDT unchanged");
        assertEq(atomToken.balanceOf(address(router)), 1, "donated collateral unchanged");
    }

    function test_DepositBorrowAndCarry_FixedDestinationAndImmediateZeroInterestCoverage() public {
        _newRouter();
        CuratorVault vault = _newPairedVault(bytes32("router-carry"));
        ICuratorBondEscrow escrow = ICuratorBondEscrow(cvFactory.bondEscrowOf(address(vault)));
        _mintPaired(CREATOR, BORROW * 2);
        vm.startPrank(CREATOR);
        pairedTok.approve(address(escrow), BORROW * 2);
        escrow.contribute(BORROW);
        escrow.contributeBridge(BORROW);
        vm.stopPrank();
        _prep(ALICE);

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        uint256 pairedBefore = pairedTok.balanceOf(ALICE);
        vm.prank(ALICE);
        (uint256 pid, uint256 shares) = router.depositBorrowAndCarry(
            0,
            _funds(ATOM, DEPOSIT),
            ATOM,
            BORROW,
            address(vault),
            _noPermits(),
            CdpRouter.PositionOperatorPermitData(0, 0, bytes32(0), bytes32(0))
        );

        assertGt(shares, 0, "carry shares minted to borrower");
        assertEq(vault.balanceOf(ALICE), shares, "shares fixed to position owner");
        assertEq(cdt.balanceOf(ALICE), cdtBefore, "fresh CDT never reached borrower");
        assertEq(pairedTok.balanceOf(ALICE), pairedBefore, "paired output never reached borrower");
        assertEq(cdt.balanceOf(address(router)), 0, "router held no CDT");
        assertEq(pairedTok.balanceOf(address(router)), 0, "router held no paired output");
        assertEq(tm.drawn(address(vault)), BORROW, "only converted excess became exposure");
        assertEq(curatorAllocator.principalOf(ALICE, address(vault)), BORROW, "exact principal booked");
        assertEq(cdp.positionCoverage(pid), BORROW, "same-frame allocation is deployed coverage");

        vm.warp(block.timestamp + 30 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        cdp.accrue(ALICE, ids);
        (,, uint256 pending,,,) = cdp.position(pid);
        assertEq(pending, 0, "fully deployed debt accrued no borrower interest");
    }

    function test_DepositBorrowAndAllocate_ExistingPositionWithoutCollateralTopUp() public {
        uint256 pid = _openPositionWithDebt(permitUser, DEPOSIT, 0);
        _newRouter();
        CuratorVault vault = _newCdtVault(bytes32("router-existing"));
        uint256 deadline = block.timestamp + 1 days;
        CdpRouter.PositionOperatorPermitData memory operatorPermit =
            _signPositionOperatorPermit(PERMIT_USER_PK, permitUser, address(router), deadline);
        CdpRouter.PermitData memory cdtPermit =
            _signTokenPermit(cdt, PERMIT_USER_PK, permitUser, address(router), BORROW, deadline);

        vm.prank(permitUser);
        (uint256 finalPid, uint256 shares) = router.depositBorrowAndAllocate(
            pid,
            _noFunds(),
            ATOM,
            BORROW,
            address(vault),
            BORROW,
            _noPermits(),
            operatorPermit,
            cdtPermit
        );

        assertEq(finalPid, pid, "existing position retained");
        assertEq(cdp.positionDebt(pid), BORROW, "debt booked");
        assertEq(vault.balanceOf(permitUser), shares, "shares attributed to owner");
        assertEq(curatorAllocator.principalOf(permitUser, address(vault)), BORROW, "principal attributed");
        assertEq(curatorAllocator.boundPositionOf(permitUser, address(vault)), pid, "position bound");
    }

    function test_DepositBorrowAndAllocate_RejectsDirectReplayButToleratesFrontRun() public {
        _newRouter();
        CuratorVault vault = _newCdtVault(bytes32("router-replay"));
        uint256 deadline = block.timestamp + 1 days;
        CdpRouter.PositionOperatorPermitData memory operatorPermit =
            _signPositionOperatorPermit(PERMIT_USER_PK, permitUser, address(router), deadline);
        CdpRouter.PermitData[] memory collateralPermits = new CdpRouter.PermitData[](1);
        collateralPermits[0] = _signTokenPermit(
            atomToken, PERMIT_USER_PK, permitUser, address(router), DEPOSIT, deadline
        );
        CdpRouter.PermitData memory cdtPermit =
            _signTokenPermit(cdt, PERMIT_USER_PK, permitUser, address(router), BORROW, deadline);

        // A public permit may be relayed before the user's router transaction.
        vm.prank(permitUser);
        cdp.permitPositionOperator(
            permitUser,
            address(router),
            true,
            deadline,
            operatorPermit.v,
            operatorPermit.r,
            operatorPermit.s
        );
        assertEq(cdp.positionOperatorNonces(permitUser), 1);

        // Cdp itself still rejects a second consumption of the same nonce.
        vm.expectPartialRevert(Cdp.PositionOperatorInvalidSigner.selector);
        vm.prank(permitUser);
        cdp.permitPositionOperator(
            permitUser,
            address(router),
            true,
            deadline,
            operatorPermit.v,
            operatorPermit.r,
            operatorPermit.s
        );

        // The router observes that the desired approval is already live and
        // completes rather than turning public permit relay into a user DoS.
        vm.prank(permitUser);
        (uint256 pid,) =
        router.depositBorrowAndAllocate(
            0,
            _funds(ATOM, DEPOSIT),
            ATOM,
            BORROW,
            address(vault),
            BORROW,
            collateralPermits,
            operatorPermit,
            cdtPermit
        );
        assertEq(cdp.positionOperatorNonces(permitUser), 1, "front-run permit consumed once");
        assertEq(curatorAllocator.boundPositionOf(permitUser, address(vault)), pid, "allocation completed");
    }

    function test_DepositBorrowAndAllocate_RejectsExpiredOperatorPermit() public {
        _newRouter();
        CuratorVault vault = _newCdtVault(bytes32("router-expired"));
        uint256 deadline = block.timestamp + 1;
        CdpRouter.PositionOperatorPermitData memory operatorPermit =
            _signPositionOperatorPermit(PERMIT_USER_PK, permitUser, address(router), deadline);
        vm.warp(deadline + 1);

        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionOperatorPermitExpired.selector, deadline));
        vm.prank(permitUser);
        router.depositBorrowAndAllocate(
            0,
            _funds(ATOM, DEPOSIT),
            ATOM,
            BORROW,
            address(vault),
            BORROW,
            _noPermits(),
            operatorPermit,
            _noPermit()
        );
    }

    function test_DepositBorrowAndAllocate_RejectsWrongOperatorSignature() public {
        _newRouter();
        CuratorVault vault = _newCdtVault(bytes32("router-wrong-op"));
        uint256 deadline = block.timestamp + 1 days;
        CdpRouter.PositionOperatorPermitData memory operatorPermit =
            _signPositionOperatorPermit(PERMIT_USER_PK, permitUser, address(0xBEEF), deadline);

        vm.expectPartialRevert(Cdp.PositionOperatorInvalidSigner.selector);
        vm.prank(permitUser);
        router.depositBorrowAndAllocate(
            0,
            _funds(ATOM, DEPOSIT),
            ATOM,
            BORROW,
            address(vault),
            BORROW,
            _noPermits(),
            operatorPermit,
            _noPermit()
        );
    }

    function test_DepositBorrowAndAllocate_RejectsWrongSigner() public {
        _newRouter();
        CuratorVault vault = _newCdtVault(bytes32("router-wrong-signer"));
        uint256 wrongKey = 0xBAD123;
        uint256 deadline = block.timestamp + 1 days;
        CdpRouter.PositionOperatorPermitData memory operatorPermit =
            _signPositionOperatorPermit(wrongKey, permitUser, address(router), deadline);

        vm.expectRevert(
            abi.encodeWithSelector(
                Cdp.PositionOperatorInvalidSigner.selector, vm.addr(wrongKey), permitUser
            )
        );
        vm.prank(permitUser);
        router.depositBorrowAndAllocate(
            0,
            _funds(ATOM, DEPOSIT),
            ATOM,
            BORROW,
            address(vault),
            BORROW,
            _noPermits(),
            operatorPermit,
            _noPermit()
        );
    }

    function test_DepositBorrowAndAllocate_RejectsWrongPositionOwner() public {
        uint256 alicePid = _openPositionWithDebt(ALICE, DEPOSIT, 0);
        _newRouter();
        CuratorVault vault = _newCdtVault(bytes32("router-wrong-owner"));
        uint256 deadline = block.timestamp + 1 days;
        CdpRouter.PositionOperatorPermitData memory operatorPermit =
            _signPositionOperatorPermit(PERMIT_USER_PK, permitUser, address(router), deadline);

        vm.expectRevert(
            abi.encodeWithSelector(CdpRouter.NotPositionOwner.selector, permitUser, alicePid, ALICE)
        );
        vm.prank(permitUser);
        router.depositBorrowAndAllocate(
            alicePid,
            _noFunds(),
            ATOM,
            BORROW,
            address(vault),
            BORROW,
            _noPermits(),
            operatorPermit,
            _noPermit()
        );
        assertEq(cdp.positionOperatorNonces(permitUser), 0, "revert rolled nonce back");
        assertEq(curatorAllocator.principalOf(permitUser, address(vault)), 0, "no allocation");
    }

    // -----------------------------------------------------------------
    // Regression: direct (non-router) owner flows are UNCHANGED
    // -----------------------------------------------------------------

    function test_Regression_DirectOwnerFlowUnchanged() public {
        // No router, no operator: owner acts directly. Payouts (retargeted to
        // p.owner) must be behavior-identical because msg.sender == p.owner.
        uint256 pid = _openPositionWithDebt(ALICE, DEPOSIT, 0);

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, BORROW);
        // CDT minted to owner == caller.
        assertEq(cdt.balanceOf(ALICE), cdtBefore + BORROW);

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, BORROW, ATOM);
        assertEq(cdp.positionDebt(pid), 0);

        uint256 atomBefore = atomToken.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(ATOM, DEPOSIT));
        // Collateral pushed to owner == caller.
        assertEq(atomToken.balanceOf(ALICE), atomBefore + DEPOSIT);
    }
}
