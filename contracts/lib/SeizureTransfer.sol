// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
// Imported from its OWN file, not re-exported through PositionCustody.sol.
// PositionCustody.sol imports BOTH this library and AssetFreezeList, so
// reaching AssetFreezeList back through it made the two files mutually
// importing. Solidity resolves a symbol re-exported across an import CYCLE
// only for some traversal orders, so adding any new importer of
// PositionCustody.sol (Collateral.sol, for the custody clone factory) broke
// the build with `Declaration "AssetFreezeList" not found`. Importing from the
// real home file removes the cycle instead of re-ordering around it.
import {AssetFreezeList} from "./AssetFreezeList.sol";

/// @title  SeizureTransfer
/// @notice Guarded ERC20 transfer for LIQUIDATION SEIZURE sites only: attempts
///         the transfer and, instead of reverting, CLASSIFIES a genuine
///         issuer-freeze failure so the caller can mark the asset
///         frozen-for-this-position and continue the liquidation cascade.
/// @dev    PORT NOTE: net-new, no Quint parity.
///
///         SECURITY MODEL — a "frozen" verdict from this library later gates a
///         PERMISSIONLESS Dutch auction that decays to a 99% discount, so a
///         false "frozen" classification is a theft primitive. Three guards
///         make the verdict unforgeable by the liquidation caller:
///
///         1. GAS FLOOR, BEFORE AND AFTER (Code4rena Ambire #9 precedent):
///            EIP-150 forwards at most 63/64 of remaining gas, so a caller
///            could underfund the outer call to make the inner transfer OOG
///            and read the failure as "frozen". `_guardedCall` reverts unless
///            `gasleft() >= SEIZE_GAS_FLOOR` before the call — the token then
///            provably received >= floor*63/64 gas, an order of magnitude above
///            any real token transfer — and re-checks the EIP-150 retained
///            floor after a failed call, treating a breach as OOG (bubbled
///            revert), never as frozen.
///
///         2. BOUNDED RETURNDATA: revert data is copied via assembly with a
///            hard cap so a return-bombing token cannot grief the cascade.
///
///         3. RECIPIENT-FAILURE DISCRIMINATION: an attacker-supplied recipient
///            (e.g. a blacklisted liquidation caller collecting the caller
///            fee) also makes the transfer revert — but the SENDER is not
///            frozen. On failure the library first asks the issuer's own
///            freeze list (`AssetFreezeList.isFrozen`, Circle + Tether ABIs);
///            when the ABI is unknown it retries the SAME transfer to
///            `address(this)` (a self-transfer moves nothing on success).
///            Only "fails even to ourselves" is classified frozen; a
///            recipient-specific failure bubbles as a normal revert.
///
///         The try/catch equivalent here wraps ONLY the raw
///         `token.transfer` call — no surrounding accounting — per the
///         change-control ruling that a blacklist classification may only
///         ever originate from the ERC20 transfer call itself failing.
library SeizureTransfer {
    /// @notice Minimum gas that must remain before attempting the transfer.
    ///         The callee then receives at least floor*63/64 ≈ 393k gas —
    ///         far above any legitimate ERC20 transfer (USDC ~55k, USDT ~50k,
    ///         hooked/upgradeable exotics < 200k) — so an inner OOG cannot be
    ///         caused by the caller underfunding the outer call.
    uint256 internal constant SEIZE_GAS_FLOOR = 400_000;

    /// @notice Cap on copied revert data: selector + 4 words. Enough to
    ///         preserve an Error(string)/custom-error prefix for debugging,
    ///         small enough to neuter a return bomb.
    uint256 internal constant RETURNDATA_CAP = 132;

    /// @notice The gas floor was breached (before the call, or after a failed
    ///         call per EIP-150 retention) — the failure cannot be trusted as
    ///         a freeze signal. Always bubbles; never classified.
    error InsufficientSeizureGas();

    /// @notice The transfer failed for a non-freeze reason (e.g. the RECIPIENT
    ///         is blacklisted, or the token has no code). Carries the bounded
    ///         original revert data.
    error SeizureTransferFailed(address token, address to, bytes reason);

    /// @notice Attempt to transfer `amount` of `token` from `address(this)` to
    ///         `to`. Returns the balance-delta actually sent on success, or
    ///         `frozen = true` when the failure is attributable to an issuer
    ///         freeze on the SENDER (this contract). Any other failure
    ///         reverts.
    function attempt(IERC20 token, address to, uint256 amount) internal returns (uint256 sent, bool frozen) {
        if (amount == 0) return (0, false);
        if (address(token).code.length == 0) {
            revert SeizureTransferFailed(address(token), to, "no code");
        }

        uint256 balBefore = token.balanceOf(address(this));
        (bool ok, bytes memory ret) = _guardedCall(address(token), to, amount);
        if (ok) {
            uint256 balAfter = token.balanceOf(address(this));
            return (balBefore > balAfter ? balBefore - balAfter : 0, false);
        }

        // The transfer itself failed, with gas provably sufficient. Classify.
        // Belt: the issuer's own freeze list confirms (Circle/Tether ABIs).
        if (AssetFreezeList.isFrozen(address(token), address(this))) return (0, true);
        // Suspenders (unknown freeze ABIs): a self-transfer probe. If the token
        // still moves to OURSELVES, the failure was recipient-specific — bubble
        // it as a normal revert. If even the self-transfer fails, the sender's
        // balance is unusable (frozen, paused, or destroyed) — the seizure
        // definition of frozen.
        (bool selfOk,) = _guardedCall(address(token), address(this), amount);
        if (selfOk) revert SeizureTransferFailed(address(token), to, ret);
        return (0, true);
    }

    /// @notice The freeze-list probe was asked of a token whose balance here is
    ///         zero, so an "unknown-ABI" transfer probe could not distinguish a
    ///         freeze from insufficient funds. Never classified.
    error ProbeRequiresBalance(address token);

    /// @notice STATE-WRITING freeze probe for the KEEPER LEVER: does the issuer
    ///         currently refuse to let `address(this)` move `token`? Same
    ///         verdict semantics as {attempt}, with NO seizure and NO recipient.
    /// @dev    THEFT MODEL — this is the sharp edge of the whole subsystem. A
    ///         `true` here is enough to price the asset at 0, make the position
    ///         insolvent, and open a permissionless Dutch auction that decays
    ///         to 99% off. It is reachable by ANY caller, so every guard that
    ///         makes {attempt}'s verdict unforgeable must hold here too, and
    ///         one more besides:
    ///
    ///         1. NO RECIPIENT ARGUMENT — not "the caller shouldn't pass one",
    ///            but there is nowhere to put one. The destination is
    ///            `address(this)`, fixed in code. {attempt} needs recipient
    ///            discrimination precisely because its `to` is attacker-
    ///            influenced; here the whole class is deleted by construction.
    ///
    ///         2. GAS FLOOR, BEFORE AND AFTER — inherited from {_guardedCall},
    ///            so a caller cannot underfund the outer call (EIP-150 63/64)
    ///            to force an inner OOG and read it as a freeze.
    ///
    ///         3. NON-ZERO BALANCE REQUIRED, and the probe moves EXACTLY 1 wei
    ///            to ourselves. This is the guard {attempt} does not need and
    ///            the prober cannot live without:
    ///              - a 1-wei probe against a ZERO balance fails as
    ///                insufficient-funds on every honest token — a free false
    ///                "frozen" on any healthy, fully-withdrawn position. Hence
    ///                the explicit revert rather than a verdict.
    ///              - a ZERO-VALUE probe would dodge the balance problem but
    ///                trades it for a worse one: tokens that `require(amount >
    ///                0)` would report frozen while perfectly healthy. Between
    ///                a false NEGATIVE (asset stays seizable, no loss) and a
    ///                false POSITIVE (auction at 99% off), the probe must fail
    ///                toward the negative every time.
    ///            A self-transfer of 1 wei is a no-op on net balance, so a
    ///            griefer calling this in a loop moves no value.
    ///
    ///         RESIDUAL, ACCEPTED: a token that explicitly forbids
    ///         `to == msg.sender` reads as frozen. That is not new surface —
    ///         {attempt}'s suspenders leg at the self-transfer retry already
    ///         classifies such a token identically — so the prober inherits
    ///         the subsystem's existing self-transfer assumption rather than
    ///         adding a new one. `observedFrozen` is clearable (a deposit of
    ///         the denom, or a later successful probe), so the state is
    ///         recoverable rather than terminal.
    function probeSelf(IERC20 token) internal returns (bool frozen) {
        address self = address(this);
        if (address(token).code.length == 0) {
            revert SeizureTransferFailed(address(token), self, "no code");
        }
        // Known issuer ABI (Circle/Tether): a pure staticcall settles it with
        // no transfer at all, so this leg costs no gas floor. This is the leg
        // that answers the "keepers should be able to run a blacklist check"
        // ask cheaply for the assets that actually matter today.
        if (AssetFreezeList.isFrozen(address(token), self)) return true;
        // Unknown ABI: the transfer itself is the only signal that exists.
        if (token.balanceOf(self) == 0) revert ProbeRequiresBalance(address(token));
        (bool ok,) = _guardedCall(address(token), self, 1);
        return !ok;
    }

    /// @dev Raw `transfer(to, amount)` with the gas floors and bounded
    ///      returndata described above. `ok` accounts for ERC20 false-return
    ///      tokens: call success with a >=32-byte zero first word is a failure.
    function _guardedCall(address token, address to, uint256 amount) private returns (bool ok, bytes memory ret) {
        if (gasleft() < SEIZE_GAS_FLOOR) revert InsufficientSeizureGas();

        bytes memory callData = abi.encodeCall(IERC20.transfer, (to, amount));
        uint256 retSize;
        assembly ("memory-safe") {
            ok := call(gas(), token, 0, add(callData, 0x20), mload(callData), 0, 0)
            retSize := returndatasize()
        }
        uint256 copySize = retSize > RETURNDATA_CAP ? RETURNDATA_CAP : retSize;
        ret = new bytes(copySize);
        assembly ("memory-safe") {
            returndatacopy(add(ret, 0x20), 0, copySize)
        }

        if (ok) {
            // ERC20 false-return (no-revert failure) counts as failure; tokens
            // returning nothing (USDT-style) count as success (code-existence
            // was checked by the caller).
            if (retSize >= 32) {
                uint256 word;
                assembly ("memory-safe") {
                    word := mload(add(ret, 0x20))
                }
                ok = word != 0;
            }
        } else if (gasleft() < SEIZE_GAS_FLOOR / 64) {
            // EIP-150: having entered with >= floor, we must retain >= floor/64
            // after a failed call. A breach means the failure may be our own
            // OOG — bubble, never classify.
            revert InsufficientSeizureGas();
        }
    }
}
