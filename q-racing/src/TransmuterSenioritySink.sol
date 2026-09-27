// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ITreasurySink} from "./Treasury.sol";

/// The slice of the Membrane Transmuter (contracts/Transmuter.sol) this adapter
/// drives, declared locally so the q-racing build never pulls the protocol tree
/// in. Signatures copied from Transmuter.sol (enterVault ~:1291, exitVault
/// ~:1570, userStakeCdt ~:2414, WithdrawAs ~:624 — PROPORTIONAL=0, CDT=1,
/// PAIRED=2). NOT a mock: any change there must be mirrored here.
interface ITransmuterVault {
    function enterVault(
        address recipient,
        uint256 fundsCdt,
        uint256 fundsPaired,
        bytes32[] calldata trancheAssets,
        bool[] calldata trancheJunior,
        uint256[] calldata trancheAmounts,
        bytes32 affiliate
    ) external;

    function exitVault(
        address effectiveUser,
        address recipient,
        bytes32[] calldata trancheAssets,
        bool[] calldata trancheJunior,
        uint256[] calldata vtAmounts,
        uint8 withdrawAs
    ) external;

    function userTranches(address user, bytes32 asset, bool junior) external view returns (uint256);
    function userStakeCdt(address user, bytes32 asset, bool junior) external view returns (uint256);
}

/// @title TransmuterSenioritySink — the Treasury's protocol-owned USDC position
/// @notice Owner ruling 2026-09-27: the Treasury's idle USDC goes into the
///         Membrane Transmuter "untranched" = FULLY SENIOR on EVERY listed
///         tranche asset (junior=false for all entries). The Transmuter has no
///         untranched deposit entry point (enterVault requires >= 1 tranche
///         entry), so this adapter expresses "untranched" as an EQUAL SPLIT of
///         each deposit across the owner-listed tranche assets, all senior
///         (the last asset absorbs the rounding remainder). Pro-rata to live
///         senior totals was the alternative; equal split needs no extra reads
///         and cannot be steered by other depositors — FLAGGED for review.
///
///         Only the Treasury may deposit/claim. The position is held BY THIS
///         CONTRACT (enterVault recipient = address(this)), which the Treasury
///         deploys/lists and which has no withdrawal path other than yield —
///         protocol-owned liquidity by construction.
///
///         YIELD = share-price appreciation over principal, per asset:
///         value = userStakeCdt(this, asset, false); excess = value - principal;
///         claimYield exits exactly the shares worth `excess` (floor) as PAIRED
///         (USDC) and forwards the received USDC to the Treasury.
///
/// FLAGS (the Transmuter side, NOT modified here):
///   1. No untranched / "senior on everything" entry point exists; this
///      adapter's equal-split is the stand-in.
///   2. enterVault sums fundsCdt + fundsPaired RAW (Transmuter.sol STEP 1/4)
///      and exitVault pays `stake` units — the USDC (6-dec) vs CDT (18-dec)
///      unit convention inside tranche accounting must be confirmed before
///      this adapter goes live (the adapter reads its own USDC balance delta
///      on claim, so a unit mismatch cannot over-credit the Treasury, but it
///      would mis-size `excess`).
///   3. Senior exits revert AssetInOnboarding while an asset is onboarding
///      (_requireExitPermitted); claimYield skips nothing — a single
///      onboarding asset reverts the whole harvest. List only onboarded assets.
///   4. The position also accrues Lender-class POINTS on exit
///      (_realizeAppreciation) credited to this adapter — unclaimed/unused.
contract TransmuterSenioritySink is ITreasurySink {
    uint8 internal constant WITHDRAW_AS_PAIRED = 2;

    ITransmuterVault public immutable transmuter;
    IERC20 public immutable usdc;
    address public immutable treasury;

    bytes32[] internal _assets;             // listed tranche assets (all SENIOR)
    mapping(bytes32 => uint256) public principal; // USDC principal per asset

    error NotTreasury();
    error NoAssets();

    constructor(ITransmuterVault _transmuter, IERC20 _usdc, address _treasury, bytes32[] memory assets_) {
        if (assets_.length == 0) revert NoAssets();
        transmuter = _transmuter;
        usdc = _usdc;
        treasury = _treasury;
        _assets = assets_;
    }

    function assets() external view returns (bytes32[] memory) {
        return _assets;
    }

    /// Pull `amount` USDC from the Treasury and enter it SENIOR on every listed
    /// asset, equal split.
    function deposit(uint256 amount) external {
        if (msg.sender != treasury) revert NotTreasury();
        require(usdc.transferFrom(msg.sender, address(this), amount), "usdc");
        uint256 n = _assets.length;
        bool[] memory junior = new bool[](n); // all false = SENIOR
        uint256[] memory amts = new uint256[](n);
        uint256 each = amount / n;
        for (uint256 i; i < n; i++) {
            amts[i] = i + 1 == n ? amount - each * (n - 1) : each;
            principal[_assets[i]] += amts[i];
        }
        require(usdc.approve(address(transmuter), amount), "approve");
        transmuter.enterVault(address(this), 0, amount, _assets, junior, amts, bytes32(0));
    }

    /// Exit the appreciation above principal on every asset as USDC and send it
    /// to the Treasury. Returns the USDC forwarded.
    function claimYield() external returns (uint256 sent) {
        if (msg.sender != treasury) revert NotTreasury();
        uint256 n = _assets.length;
        bytes32[] memory one = new bytes32[](1);
        bool[] memory senior = new bool[](1);
        uint256[] memory vt = new uint256[](1);
        uint256 before = usdc.balanceOf(address(this));
        for (uint256 i; i < n; i++) {
            bytes32 a = _assets[i];
            uint256 value = transmuter.userStakeCdt(address(this), a, false);
            uint256 p = principal[a];
            if (value <= p) continue;
            uint256 shares = transmuter.userTranches(address(this), a, false);
            uint256 burn = (value - p) * shares / value; // floor: never dips principal
            if (burn == 0) continue;
            one[0] = a;
            vt[0] = burn;
            transmuter.exitVault(address(this), address(this), one, senior, vt, WITHDRAW_AS_PAIRED);
        }
        sent = usdc.balanceOf(address(this)) - before;
        if (sent > 0) require(usdc.transfer(treasury, sent), "usdc");
    }
}
