// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from
    "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";

/// @title  LiquidationEscrow
/// @notice PORT-ONLY (N4) — the token-custody half of the liquidation queue.
///         `LiqQueue` is pure logic (accounting + ordering); every token this
///         system's bid auction touches lives HERE.
///
/// @dev    OWNER RULING (2026-07-24): "We can move the escrow out. That would
///         leave us with the transmuter and the liquidation_escrow as the 2
///         escrow contracts for the liquidation_queue who only handles the
///         logic."
///
///         THE TWO ESCROWS:
///           * `Transmuter`         — escrow for the VIRT legs. Tranche CDT
///                                    never leaves the pot until `drawForLiquidation`.
///           * `LiquidationEscrow`  — escrow for everything the QUEUE used to
///                                    custody: the ordinary `submitBid` CDT, the
///                                    HP-50 direct-depositor (PHY) principal,
///                                    and every collateral token the queue owes
///                                    its bidders.
///
///         WHY THIS CONTRACT EXISTS (HP-A13): `LiqQueue` sat at 24,383 B with
///         193 B of EIP-170 headroom. The owner-mandated held-balance-vs-ledger
///         runtime tripwire measured +275 B there — 82 B OVER the limit, i.e.
///         undeployable — so it had to be reverted and recorded as a KNOWN GAP.
///         Moving custody out frees the queue AND gives the custodian enough
///         headroom to carry the guard properly. `_assertCdtBacked()` below IS
///         that guard; it runs on EVERY CDT money path.
///
///         AUTH MODEL — deliberately minimal:
///           * `queue` is SET-ONCE (`setQueue`) and is the ONLY address that can
///             move a single wei. Every money entrypoint carries `onlyQueue`,
///             which also reverts while unwired (`queue == address(0)` can never
///             equal a live `msg.sender`).
///           * `wirer` may ONLY call `setQueue`, exactly once. It has NO fund
///             powers whatsoever. There is NO owner drain path, NO sweep, NO
///             rescue, NO upgrade hook. If it is not the queue asking, the money
///             does not move.
///
///         COLLATERAL CONVENTION (unchanged): the `LiquidationEngine` pre-sends
///         seized collateral to the queue via `ICollateralFeeExtractor.pullFee`
///         before calling `liquidate` (that engine code is FROZEN). The queue
///         forwards it here in the same call and registers it with
///         `receiveCollateral`; from that point the escrow custodies it and pays
///         it out only on queue instruction.
contract LiquidationEscrow is ReentrancyGuardTransient {
    using Tokenfactory for IERC20;

    // =================================================================
    // Immutables / wiring
    // =================================================================

    /// @notice The bid asset (CDT). Immutable: the escrow is single-purpose.
    IERC20 public immutable cdt;

    /// @notice May call `setQueue` exactly once. Holds NO fund authority.
    address public immutable wirer;

    /// @notice The one and only address allowed to move funds. SET-ONCE.
    address public queue;

    // =================================================================
    // The two DISJOINT CDT ledgers (mirrors of the queue's accounting).
    //
    // They are disjoint BY CONSTRUCTION: no entrypoint below writes both
    // except `burnConsumed`, which debits each by its own separately-sourced
    // number computed from the queue's per-leg walk. Nothing ever moves an
    // amount from one ledger to the other.
    // =================================================================

    /// @notice Σ CDT escrowed by ordinary `submitBid` calls (across all assets
    ///         and all premium slots, active AND waiting bids).
    uint256 public ordinaryEscrowTotal;

    /// @notice Σ unconsumed HP-50 direct-depositor (PHY) bidding principal.
    uint256 public biddingEscrowTotal;

    /// @notice `collateralToken` → the amount this escrow believes it custodies
    ///         on behalf of the queue's bidders (unclaimed winnings + the
    ///         in-flight `sentAmount` of a live liquidation).
    mapping(address => uint256) public collateralHeld;

    // =================================================================
    // Errors
    // =================================================================

    error NotQueue(address caller);
    error NotWirer(address caller);
    error AlreadyWired();
    error ZeroAddress();

    /// @notice THE TRIPWIRE. Held CDT no longer covers the sum of the two
    ///         ledgers — i.e. the escrow's books claim more than it holds.
    error HeldLedgerMismatch();

    /// @notice Held collateral no longer covers the obligation ledger.
    error CollateralLedgerMismatch();

    // =================================================================
    // Events
    // =================================================================

    event QueueWired(address indexed queue);
    event OrdinaryEscrowed(address indexed from, uint256 amount, uint256 total);
    event OrdinaryReleased(address indexed to, uint256 amount, uint256 total);
    event BiddingEscrowed(address indexed from, uint256 amount, uint256 total);
    event BiddingReleased(address indexed to, uint256 amount, uint256 total);
    event ConsumedBurned(uint256 ordinary, uint256 bidding, uint256 virtual_);
    event CollateralReceived(address indexed token, uint256 amount, uint256 held);
    event CollateralPaid(address indexed token, address indexed to, uint256 amount, uint256 held);

    // =================================================================
    // Construction / wiring
    // =================================================================

    constructor(IERC20 cdt_, address wirer_) {
        if (address(cdt_) == address(0) || wirer_ == address(0)) revert ZeroAddress();
        cdt = cdt_;
        wirer = wirer_;
    }

    /// @notice SET-ONCE. Binds this escrow to its `LiqQueue`. Until it is
    ///         called every money path below reverts, because `onlyQueue`
    ///         compares against `address(0)`.
    function setQueue(address queue_) external {
        if (msg.sender != wirer) revert NotWirer(msg.sender);
        if (queue != address(0)) revert AlreadyWired();
        if (queue_ == address(0)) revert ZeroAddress();
        queue = queue_;
        emit QueueWired(queue_);
    }

    /// @dev The ONLY authority in this contract. Also the unwired guard.
    modifier onlyQueue() {
        if (msg.sender != queue) revert NotQueue(msg.sender);
        _;
    }

    // =================================================================
    // THE RUNTIME TRIPWIRE (HP-A13 — the whole reason this contract exists).
    // =================================================================

    /// @dev Held CDT MUST cover both ledgers at all times. Runs at the end of
    ///      every CDT money path, AFTER the transfer, so it catches a
    ///      fee-on-transfer / rebasing / partially-honoured token as well as any
    ///      accounting bug. Excess (e.g. an in-flight VIRT draw, or a donation)
    ///      is fine — the assert is one-sided in the safe direction.
    function _assertCdtBacked() internal view {
        if (cdt.balanceOf(address(this)) < ordinaryEscrowTotal + biddingEscrowTotal) {
            revert HeldLedgerMismatch();
        }
    }

    /// @dev Same guard for a collateral token against its obligation ledger.
    /// @param held The ledger value for `token`. GAS (N3b): both call sites
    ///        have just WRITTEN this exact value and still hold it in scope,
    ///        and `move` is `nonReentrant` and is the only writer of
    ///        `collateralHeld`, so re-loading the slot here (even across the
    ///        `token.send` in `OP_PAY_COLLATERAL`) can only ever return the
    ///        same number. Passing it in removes that redundant SLOAD without
    ///        changing which comparison runs or what it compares.
    function _assertCollateralBacked(IERC20 token, uint256 held) internal view {
        if (token.balanceOf(address(this)) < held) {
            revert CollateralLedgerMismatch();
        }
    }

    /// @notice Public form of the CDT tripwire, for tests / offchain monitors.
    function assertBacked() external view {
        _assertCdtBacked();
    }

    /// @notice Σ of the two CDT ledgers — what the escrow's books claim.
    function totalCdtLedger() external view returns (uint256) {
        return ordinaryEscrowTotal + biddingEscrowTotal;
    }

    // =================================================================
    // THE ONE MONEY ENTRYPOINT.
    //
    // Deliberately a single `(op, a, b, c)` signature rather than seven named
    // functions, and deliberately raw `uint256` slots rather than typed ones.
    // `LiqQueue` calls custody from TEN sites and started this refactor with
    // 193 B of EIP-170 headroom; every extra calldata shape it has to encode
    // costs more caller bytecode than the token handling that moved out here.
    // ONE shape = ONE encoder = one shared, non-inlined helper on the caller
    // side. The `OP_*` constants keep the call sites self-documenting, and the
    // per-op slot meanings are tabulated below.
    //
    //   op                     a                b            c
    //   ---------------------  ---------------  -----------  ---------------
    //   OP_PULL_ORDINARY       payer            -            amount
    //   OP_PAY_ORDINARY        payee            -            amount
    //   OP_PULL_BIDDING        payer            -            amount
    //   OP_PAY_BIDDING         payee            -            amount
    //   OP_RECEIVE_COLLATERAL  collateral tkn   -            amount
    //   OP_PAY_COLLATERAL      collateral tkn   payee        amount
    //   OP_BURN_CONSUMED       ordinary share   PHY share    VIRT share
    // =================================================================

    /// @dev `LiqQueue.submitBid` — pull the bidder's CDT into custody.
    uint8 public constant OP_PULL_ORDINARY = 0;
    /// @dev `LiqQueue.retractBid` — refund escrowed bid CDT.
    uint8 public constant OP_PAY_ORDINARY = 1;
    /// @dev `LiqQueue.depositForBidding` — escrow HP-50 shared principal.
    uint8 public constant OP_PULL_BIDDING = 2;
    /// @dev `LiqQueue.withdrawBiddingPrincipal` — return unconsumed principal.
    uint8 public constant OP_PAY_BIDDING = 3;
    /// @dev `LiqQueue.liquidate` STEP 2 — book collateral the queue relayed in.
    uint8 public constant OP_RECEIVE_COLLATERAL = 4;
    /// @dev Collateral payout: retract, claim, and the two residue refunds.
    uint8 public constant OP_PAY_COLLATERAL = 5;
    /// @dev `LiqQueue.liquidate` STEP 5 — burn the CDT the walk consumed.
    uint8 public constant OP_BURN_CONSUMED = 6;

    error UnknownOp(uint8 op);

    /// @notice Move money. ONLY the wired queue may call this; there is no other
    ///         path out of this contract, for anyone, ever.
    /// @dev    See the slot table above for the meaning of `a`/`b`/`c` per op.
    ///
    ///         OP_BURN_CONSUMED detail: `c` (the VIRT share) is burned FROM THE
    ///         QUEUE, not from here. The Transmuter delivers a virtual draw to
    ///         its `liquidationConsumer` — which is the queue, and that wiring is
    ///         frozen — so the CDT is transiently on the queue for the duration
    ///         of the walk. Burning it from there in the same call is what keeps
    ///         the queue at a zero token balance at rest, and it needs no
    ///         allowance because `MembraneToken.burn(from, amount)` is
    ///         role-gated, not allowance-gated. This escrow therefore needs CDT
    ///         `BURNER_ROLE`.
    function move(uint8 op, uint256 a, uint256 b, uint256 c) external onlyQueue nonReentrant {
        if (op == OP_PULL_ORDINARY) {
            ordinaryEscrowTotal += c;
            cdt.pull(address(uint160(a)), address(this), c);
            emit OrdinaryEscrowed(address(uint160(a)), c, ordinaryEscrowTotal);
        } else if (op == OP_PAY_ORDINARY) {
            ordinaryEscrowTotal -= c;
            cdt.send(address(uint160(a)), c);
            emit OrdinaryReleased(address(uint160(a)), c, ordinaryEscrowTotal);
        } else if (op == OP_PULL_BIDDING) {
            biddingEscrowTotal += c;
            cdt.pull(address(uint160(a)), address(this), c);
            emit BiddingEscrowed(address(uint160(a)), c, biddingEscrowTotal);
        } else if (op == OP_PAY_BIDDING) {
            // The queue has ALREADY shrunk the believed depth on every active
            // leg before calling this — that ordering is load-bearing and is
            // preserved on the queue side.
            biddingEscrowTotal -= c;
            cdt.send(address(uint160(a)), c);
            emit BiddingReleased(address(uint160(a)), c, biddingEscrowTotal);
        } else if (op == OP_BURN_CONSUMED) {
            if (a > 0 || b > 0) {
                ordinaryEscrowTotal -= a;
                biddingEscrowTotal -= b;
                cdt.burn(address(this), a + b);
            }
            if (c > 0) cdt.burn(msg.sender, c);
            emit ConsumedBurned(a, b, c);
        } else if (op == OP_RECEIVE_COLLATERAL) {
            // The engine pre-sends seized collateral to the QUEUE (frozen
            // wiring); the queue relays it here in the same call and books it.
            // The post-condition assert is what makes the relay honest.
            IERC20 token = IERC20(address(uint160(a)));
            uint256 held = collateralHeld[address(token)] + c;
            collateralHeld[address(token)] = held;
            _assertCollateralBacked(token, held);
            emit CollateralReceived(address(token), c, held);
            return;
        } else if (op == OP_PAY_COLLATERAL) {
            IERC20 token = IERC20(address(uint160(a)));
            uint256 held = collateralHeld[address(token)];
            if (c > held) revert CollateralLedgerMismatch();
            unchecked {
                held -= c;
            }
            collateralHeld[address(token)] = held;
            token.send(address(uint160(b)), c);
            _assertCollateralBacked(token, held);
            emit CollateralPaid(address(token), address(uint160(b)), c, held);
            return;
        } else {
            revert UnknownOp(op);
        }
        // Every CDT branch falls through to THE TRIPWIRE.
        _assertCdtBacked();
    }
}

