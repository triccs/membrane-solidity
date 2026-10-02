// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {CdpInternal} from "../lib/CdpInternal.sol";

/// @notice Minimal view of `Cdp.sol` the router needs. Kept as an interface
///         (not an import of the full contract) so the periphery stays
///         lightweight and can be deployed/verified independently.
interface ICdpForRouter {
    function deposit(uint256 positionId, address positionOwner, CdpInternal.Fund[] calldata funds)
        external
        returns (uint256 finalPositionId);
    function increaseDebt(uint256 positionId, bytes32 borrowAsset, uint256 amount) external;
    function increaseDebtAndCarry(uint256 positionId, bytes32 borrowAsset, uint256 amount, address vault)
        external
        returns (uint256 shares);
    function repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset) external;
    function withdraw(uint256 positionId, CdpInternal.Fund[] calldata funds) external;
    /// @dev PORT-ONLY position-operator primitive added to Cdp (owner-approved 2026-07-06).
    function positionOperator(address owner, address operator) external view returns (bool);
    function permitPositionOperator(
        address owner,
        address operator,
        bool approved,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
    function assetToken(bytes32 denom) external view returns (address);
    /// @dev Owner is the 2nd return value; other fields are unused by the router.
    function position(uint256 positionId)
        external
        view
        returns (
            uint256 id,
            address owner_,
            uint256 pendingInterest,
            uint256 totalAccrued,
            uint256 collLen,
            uint256 segLen
        );
}

interface ICuratorAllocatorForRouter {
    function allocateFor(uint256 positionId, address user, address vault, uint256 amount)
        external
        returns (uint256 shares);
}

/// @notice ERC-2612 permit, probed via try/catch. The router falls back to the
///         plain allowance path when a token lacks permit support or a permit
///         was already consumed.
interface IERC20Permit {
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;
}

/// @title  CdpRouter
/// @notice Stateless periphery that executes multi-step CDP flows atomically
///         on behalf of a user who has approved this router as a Cdp
///         position operator (`cdp.setPositionOperator(router, true)`):
///           - `depositAndBorrow`: pull collateral -> create/top-up position
///             owned by the user -> borrow. CDT (or transmuted USDC) lands on
///             the USER via Cdp's owner-targeted payout, never on the router.
///           - `depositBorrowAndAllocate`: consume a signed first-use operator
///             permit -> deposit/open -> borrow -> allocate through the
///             CuratorAllocator, with the position and vault shares owned by
///             the user.
///           - `repayAndWithdraw`: pull CDT -> repay -> withdraw collateral.
///             Collateral lands on the USER via Cdp's owner-targeted payout.
/// @dev    PORT-ONLY periphery-enablement — no Rust counterpart; excluded from
///         parity audits. Owner-approved 2026-07-06. Holds NO admin keys, NO
///         mutable state, and (by design + assertion) NO idle token balances.
contract CdpRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice The Cdp this router drives. Immutable — no admin, no rug vector.
    ICdpForRouter public immutable cdp;
    /// @notice The CDT/debt token, used for the repay leg. Immutable.
    IERC20 public immutable cdt;
    /// @notice The sole CuratorVault allocation organ. Immutable.
    ICuratorAllocatorForRouter public immutable curatorAllocator;

    /// @notice Per-collateral (or CDT) ERC-2612 permit. `deadline == 0` means
    ///         "no permit supplied for this slot" — the router uses the
    ///         standard allowance path instead.
    struct PermitData {
        uint256 value;
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @notice Signed first-use authorization for this router to operate the
    ///         caller's Cdp positions. `deadline == 0` skips the permit and
    ///         requires a pre-existing approval.
    struct PositionOperatorPermitData {
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @notice The caller has not approved this router as a Cdp operator. Fix
    ///         by calling `cdp.setPositionOperator(<thisRouter>, true)` once.
    error RouterNotApprovedOperator(address user, address router);
    /// @notice The caller does not own `positionId`. The router only operates
    ///         on the caller's OWN positions — it never touches a third party's
    ///         vault even if that party has separately approved this router.
    error NotPositionOwner(address caller, uint256 positionId, address owner);
    /// @notice `collateralPermits` length must be 0 (allowance path for all)
    ///         or exactly equal to `funds.length` (one slot per collateral).
    error PermitLengthMismatch(uint256 permits, uint256 funds);
    error EmptyFunds();
    error ZeroAllocationAmount();
    error ZeroAddress();
    /// @notice Belt-and-braces: a flow changed the router's token balance.
    ///         Pre-existing donated balances are tolerated so dust cannot
    ///         deny service, but each call must leave every touched balance
    ///         exactly where it started.
    error RouterHeldResidualBalance(address token, uint256 amount);

    constructor(address _cdp, address _cdt, address _curatorAllocator) {
        if (_cdp == address(0) || _cdt == address(0) || _curatorAllocator == address(0)) {
            revert ZeroAddress();
        }
        cdp = ICdpForRouter(_cdp);
        cdt = IERC20(_cdt);
        curatorAllocator = ICuratorAllocatorForRouter(_curatorAllocator);
    }

    // -----------------------------------------------------------------
    // depositAndBorrow
    // -----------------------------------------------------------------

    /// @notice Pull `funds` collateral from the caller, deposit into a
    ///         position owned by the caller (`positionId == 0` creates a new
    ///         one), then borrow `borrowAmount`. Borrowed CDT is minted
    ///         directly to the caller by Cdp (owner-targeted payout), so the
    ///         router never custodies it.
    /// @param  positionId       0 to create a new position, else an existing id owned by caller.
    /// @param  funds            collateral to deposit (denom + amount).
    /// @param  borrowAsset      the borrow-asset key (e.g. CDT denom).
    /// @param  borrowAmount     amount to borrow; 0 skips the borrow leg (deposit-only).
    /// @param  collateralPermits optional per-collateral ERC-2612 permits (see PermitData).
    /// @return finalPositionId  the created/targeted position id.
    function depositAndBorrow(
        uint256 positionId,
        CdpInternal.Fund[] calldata funds,
        bytes32 borrowAsset,
        uint256 borrowAmount,
        PermitData[] calldata collateralPermits
    ) external nonReentrant returns (uint256 finalPositionId) {
        if (funds.length == 0) revert EmptyFunds();
        if (collateralPermits.length != 0 && collateralPermits.length != funds.length) {
            revert PermitLengthMismatch(collateralPermits.length, funds.length);
        }
        address user = msg.sender;
        uint256 cdtBalanceBefore = cdt.balanceOf(address(this));

        // Operator consent is required for the borrow leg (increaseDebt is
        // owner/operator-gated in Cdp). We require it up-front even when the
        // caller happens to own the position id, so the flow's precondition is
        // explicit and the same for new (id 0) and existing positions.
        if (borrowAmount > 0 && !cdp.positionOperator(user, address(this))) {
            revert RouterNotApprovedOperator(user, address(this));
        }

        // Pull each collateral from the user (permit-or-allowance) and approve
        // Cdp to pull it back out of the router in `deposit`.
        IERC20[] memory tokens = new IERC20[](funds.length);
        uint256[] memory balancesBefore = new uint256[](funds.length);
        for (uint256 i = 0; i < funds.length; ++i) {
            IERC20 token = IERC20(cdp.assetToken(funds[i].denom));
            tokens[i] = token;
            balancesBefore[i] = token.balanceOf(address(this));
            if (collateralPermits.length != 0) {
                _tryPermit(token, user, collateralPermits[i]);
            }
            token.safeTransferFrom(user, address(this), funds[i].amount);
            token.forceApprove(address(cdp), funds[i].amount);
        }

        // Create/top-up the position OWNED BY the user; Cdp pulls collateral
        // from the router (msg.sender of the deposit call).
        finalPositionId = cdp.deposit(positionId, user, funds);

        // Borrow as operator; CDT is minted to the position owner (user).
        if (borrowAmount > 0) {
            cdp.increaseDebt(finalPositionId, borrowAsset, borrowAmount);
        }

        // No new custody: every touched balance must return to its entry value.
        // This permits harmless unsolicited token donations without letting
        // donated dust deny service to every later caller.
        for (uint256 i = 0; i < tokens.length; ++i) {
            _assertBalanceUnchanged(tokens[i], balancesBefore[i]);
        }
        _assertBalanceUnchanged(cdt, cdtBalanceBefore);
    }

    // -----------------------------------------------------------------
    // depositBorrowAndAllocate — first-use single transaction
    // -----------------------------------------------------------------

    /// @notice Consume a signed Cdp operator permit, optionally create/top up
    ///         the caller's position, borrow CDT to the caller, then route the
    ///         requested vault asset through CuratorAllocator into `vault`.
    ///         The position, vault shares, measured principal, and recall
    ///         pointer are all attributed to `msg.sender`.
    /// @dev `allocationPermit` authorizes this router to pull `vault.asset()`.
    ///      For the normal CDT-denominated carry path this is the freshly
    ///      borrowed CDT permit. A zero permit deadline uses an existing token
    ///      allowance; a zero operator-permit deadline uses an existing Cdp
    ///      operator approval.
    function depositBorrowAndAllocate(
        uint256 positionId,
        CdpInternal.Fund[] calldata funds,
        bytes32 borrowAsset,
        uint256 borrowAmount,
        address vault,
        uint256 allocationAmount,
        PermitData[] calldata collateralPermits,
        PositionOperatorPermitData calldata operatorPermit,
        PermitData calldata allocationPermit
    ) external nonReentrant returns (uint256 finalPositionId, uint256 vaultShares) {
        if (vault == address(0)) revert ZeroAddress();
        if (allocationAmount == 0) revert ZeroAllocationAmount();
        if (positionId == 0 && funds.length == 0) revert EmptyFunds();
        if (collateralPermits.length != 0 && collateralPermits.length != funds.length) {
            revert PermitLengthMismatch(collateralPermits.length, funds.length);
        }

        address user = msg.sender;
        IERC20 allocationToken = IERC20(IERC4626(vault).asset());
        uint256 allocationBalanceBefore = allocationToken.balanceOf(address(this));
        uint256 cdtBalanceBefore = cdt.balanceOf(address(this));

        // First-use authorization. If a relayer already consumed the public
        // permit, the desired approval is live and the flow can continue.
        // Otherwise invalid, expired, replayed, wrong-signer, or wrong-operator
        // permits revert in Cdp. A later failure rolls the nonce and approval
        // back with the rest of this atomic transaction.
        if (!cdp.positionOperator(user, address(this)) && operatorPermit.deadline != 0) {
            cdp.permitPositionOperator(
                user, address(this), true, operatorPermit.deadline, operatorPermit.v, operatorPermit.r, operatorPermit.s
            );
        }
        if (!cdp.positionOperator(user, address(this))) {
            revert RouterNotApprovedOperator(user, address(this));
        }

        if (positionId != 0) {
            (, address posOwner,,,,) = cdp.position(positionId);
            if (posOwner != user) revert NotPositionOwner(user, positionId, posOwner);
        }

        IERC20[] memory collateralTokens = new IERC20[](funds.length);
        uint256[] memory collateralBalancesBefore = new uint256[](funds.length);
        for (uint256 i = 0; i < funds.length; ++i) {
            IERC20 token = IERC20(cdp.assetToken(funds[i].denom));
            collateralTokens[i] = token;
            collateralBalancesBefore[i] = token.balanceOf(address(this));
            if (collateralPermits.length != 0) {
                _tryPermit(token, user, collateralPermits[i]);
            }
            token.safeTransferFrom(user, address(this), funds[i].amount);
            token.forceApprove(address(cdp), funds[i].amount);
        }

        if (funds.length != 0) {
            finalPositionId = cdp.deposit(positionId, user, funds);
        } else {
            finalPositionId = positionId;
        }

        if (borrowAmount != 0) {
            cdp.increaseDebt(finalPositionId, borrowAsset, borrowAmount);
        }

        _tryPermit(allocationToken, user, allocationPermit);
        allocationToken.safeTransferFrom(user, address(this), allocationAmount);
        allocationToken.forceApprove(address(curatorAllocator), allocationAmount);
        vaultShares = curatorAllocator.allocateFor(finalPositionId, user, vault, allocationAmount);
        allocationToken.forceApprove(address(curatorAllocator), 0);

        for (uint256 i = 0; i < collateralTokens.length; ++i) {
            _assertBalanceUnchanged(collateralTokens[i], collateralBalancesBefore[i]);
        }
        _assertBalanceUnchanged(allocationToken, allocationBalanceBefore);
        _assertBalanceUnchanged(cdt, cdtBalanceBefore);
    }

    /// @notice Deposit collateral, borrow, and atomically place the entire
    ///         fresh mint into a CuratorVault carry position. Cdp sends the
    ///         retained CDT and paired output directly to the vault; this
    ///         stateless router never receives or approves either asset.
    function depositBorrowAndCarry(
        uint256 positionId,
        CdpInternal.Fund[] calldata funds,
        bytes32 borrowAsset,
        uint256 borrowAmount,
        address vault,
        PermitData[] calldata collateralPermits,
        PositionOperatorPermitData calldata operatorPermit
    ) external nonReentrant returns (uint256 finalPositionId, uint256 vaultShares) {
        if (vault == address(0)) revert ZeroAddress();
        if (borrowAmount == 0) revert ZeroAllocationAmount();
        if (positionId == 0 && funds.length == 0) revert EmptyFunds();
        if (collateralPermits.length != 0 && collateralPermits.length != funds.length) {
            revert PermitLengthMismatch(collateralPermits.length, funds.length);
        }

        address user = msg.sender;
        uint256 cdtBalanceBefore = cdt.balanceOf(address(this));
        if (!cdp.positionOperator(user, address(this)) && operatorPermit.deadline != 0) {
            cdp.permitPositionOperator(
                user,
                address(this),
                true,
                operatorPermit.deadline,
                operatorPermit.v,
                operatorPermit.r,
                operatorPermit.s
            );
        }
        if (!cdp.positionOperator(user, address(this))) {
            revert RouterNotApprovedOperator(user, address(this));
        }
        if (positionId != 0) {
            (, address posOwner,,,,) = cdp.position(positionId);
            if (posOwner != user) revert NotPositionOwner(user, positionId, posOwner);
        }

        IERC20[] memory collateralTokens = new IERC20[](funds.length);
        uint256[] memory collateralBalancesBefore = new uint256[](funds.length);
        for (uint256 i; i < funds.length; ++i) {
            IERC20 token = IERC20(cdp.assetToken(funds[i].denom));
            collateralTokens[i] = token;
            collateralBalancesBefore[i] = token.balanceOf(address(this));
            if (collateralPermits.length != 0) _tryPermit(token, user, collateralPermits[i]);
            token.safeTransferFrom(user, address(this), funds[i].amount);
            token.forceApprove(address(cdp), funds[i].amount);
        }

        finalPositionId = funds.length == 0 ? positionId : cdp.deposit(positionId, user, funds);
        vaultShares = cdp.increaseDebtAndCarry(finalPositionId, borrowAsset, borrowAmount, vault);

        for (uint256 i; i < collateralTokens.length; ++i) {
            _assertBalanceUnchanged(collateralTokens[i], collateralBalancesBefore[i]);
        }
        _assertBalanceUnchanged(cdt, cdtBalanceBefore);
    }

    // -----------------------------------------------------------------
    // repayAndWithdraw
    // -----------------------------------------------------------------

    /// @notice Pull `repayAmount` CDT from the caller, repay the caller's
    ///         position, then withdraw `withdrawFunds` collateral. Withdrawn
    ///         collateral is pushed directly to the caller by Cdp
    ///         (owner-targeted payout), so the router never custodies it.
    /// @param  positionId    the caller's position id.
    /// @param  repayAmount   CDT to repay (Cdp clamps to outstanding debt and
    ///                        refunds any excess to the router, which is swept
    ///                        back to the caller before the no-residual check).
    /// @param  borrowAsset   the borrow-asset key the debt was taken against.
    /// @param  withdrawFunds collateral to withdraw (denom + amount).
    /// @param  cdtPermit     optional ERC-2612 permit for the CDT pull.
    function repayAndWithdraw(
        uint256 positionId,
        uint256 repayAmount,
        bytes32 borrowAsset,
        CdpInternal.Fund[] calldata withdrawFunds,
        PermitData calldata cdtPermit
    ) external nonReentrant {
        if (withdrawFunds.length == 0) revert EmptyFunds();
        address user = msg.sender;
        uint256 cdtBalanceBefore = cdt.balanceOf(address(this));

        // Bind the flow to the caller's OWN position. The withdraw leg
        // (`cdp.withdraw`) has no owner param, so without this a caller who is
        // an operator on someone else's position could trigger THAT owner's
        // withdrawal. Cdp still sends funds to the true owner, so this is a
        // grief-guard, not an anti-theft guard — but the router refuses to
        // operate on a vault the caller does not own regardless.
        (, address posOwner,,,,) = cdp.position(positionId);
        if (posOwner != user) revert NotPositionOwner(user, positionId, posOwner);

        // Withdraw is owner/operator-gated in Cdp; require consent up-front.
        if (!cdp.positionOperator(user, address(this))) {
            revert RouterNotApprovedOperator(user, address(this));
        }

        IERC20[] memory withdrawnTokens = new IERC20[](withdrawFunds.length);
        uint256[] memory withdrawnBalancesBefore = new uint256[](withdrawFunds.length);
        for (uint256 i = 0; i < withdrawFunds.length; ++i) {
            IERC20 token = IERC20(cdp.assetToken(withdrawFunds[i].denom));
            withdrawnTokens[i] = token;
            withdrawnBalancesBefore[i] = token.balanceOf(address(this));
        }

        // Pull CDT (permit-or-allowance) and approve Cdp to pull it in `repay`.
        if (repayAmount > 0) {
            _tryPermit(cdt, user, cdtPermit);
            cdt.safeTransferFrom(user, address(this), repayAmount);
            cdt.forceApprove(address(cdp), repayAmount);
            // Cdp matches the position by the `positionOwner` param and pulls
            // CDT from msg.sender (the router). Any over-payment is refunded
            // to the router; we sweep it back to the user below.
            cdp.repay(positionId, user, repayAmount, borrowAsset);
        }

        // Withdraw as operator; collateral is pushed to the position owner (user).
        cdp.withdraw(positionId, withdrawFunds);

        // Sweep any CDT the router still holds (repay over-payment refund) back
        // to the user, then assert zero residual for CDT and every withdrawn
        // collateral token.
        uint256 cdtAfter = cdt.balanceOf(address(this));
        if (cdtAfter > cdtBalanceBefore) {
            // Drop the stale Cdp allowance so no dust approval lingers.
            cdt.forceApprove(address(cdp), 0);
            cdt.safeTransfer(user, cdtAfter - cdtBalanceBefore);
        }
        _assertBalanceUnchanged(cdt, cdtBalanceBefore);
        for (uint256 i = 0; i < withdrawFunds.length; ++i) {
            _assertBalanceUnchanged(withdrawnTokens[i], withdrawnBalancesBefore[i]);
        }
    }

    // -----------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------

    /// @dev Attempt an ERC-2612 permit if one was supplied (`deadline != 0`).
    ///      Wrapped in try/catch so a front-run that consumes the signature
    ///      directly against the token (stale-nonce revert) falls through to
    ///      the allowance path instead of bricking the whole flow.
    function _tryPermit(IERC20 token, address user, PermitData calldata p) internal {
        if (p.deadline == 0) return;
        try IERC20Permit(address(token)).permit(user, address(this), p.value, p.deadline, p.v, p.r, p.s) {
            // permit succeeded — allowance is now set.
        } catch {
            // Front-run or non-permit token: fall back to pre-existing allowance.
        }
    }

    /// @dev Belt-and-braces custody guard: a flow may not increase or consume
    ///      the router's balance. Comparing against the entry balance prevents
    ///      donated dust from becoming a global denial-of-service vector.
    function _assertBalanceUnchanged(IERC20 token, uint256 expected) internal view {
        if (address(token) == address(0)) return;
        uint256 bal = token.balanceOf(address(this));
        if (bal != expected) revert RouterHeldResidualBalance(address(token), bal);
    }
}
