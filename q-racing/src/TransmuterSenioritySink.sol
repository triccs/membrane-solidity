// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ITreasurySink} from "./Treasury.sol";

/// The slice of the Membrane Transmuter (contracts/Transmuter.sol) this adapter
/// drives, declared locally so the q-racing build never pulls the protocol tree
/// in. Signatures copied from Transmuter.sol (enterVault, exitVault,
/// userTranches, userStakeCdt, claimRefill, pairedScale; WithdrawAs
/// PROPORTIONAL=0, CDT=1, PAIRED=2). NOT a mock: any change there must be
/// mirrored here.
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
    function claimRefill(bytes32 asset) external returns (uint256);
    function pairedScale() external view returns (uint256);
    function cdt() external view returns (address);
}

/// @title TransmuterSenioritySink — the Treasury's protocol-owned USDC position
/// @notice Owner ruling 2026-09-27: the Treasury's idle USDC goes into the
///         Membrane Transmuter UNTRANCHED — which the Transmuter now implements
///         natively as a GLOBAL SENIOR position (`enterVault` with empty
///         tranche arrays; membrane `docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md`):
///         senior on every collateral asset in proportion to the senior
///         revenue it pays, extending to new assets automatically. No asset
///         list, no split, and no onboarding asset can block a harvest.
///
///         Only the Treasury may deposit/claim. The position is held BY THIS
///         CONTRACT, which has no withdrawal path other than yield —
///         protocol-owned liquidity by construction.
///
///         UNITS: the Transmuter keeps tranche value in CDT (18-dec) units and
///         scales USDC by `pairedScale` (1e12). `principal` is therefore in
///         CDT units: `usdc deposited × pairedScale`.
///
///         YIELD = share-price appreciation over principal:
///         excess = userStakeCdt(this, GLOBAL_SENIOR, false) − principal;
///         claimYield burns exactly the shares worth `excess` (floor) as PAIRED
///         (USDC) and forwards the USDC it actually received to the Treasury.
///
///         HAIRCUT REFILL: after a global-senior haircut the refill is paid in
///         CDT; `reinvestRefill` (permissionless) claims it and re-enters it
///         untranched WITHOUT raising principal — it restores lost value, so it
///         surfaces as yield only once the position is back above principal.
///
/// FLAG (unchanged): the position accrues Lender-class POINTS on exit
///         (_realizeAppreciation), credited to this adapter — unclaimed/unused.
contract TransmuterSenioritySink is ITreasurySink {
    /// Transmuter tranche key of the untranched position
    /// (`MembraneConstants.GLOBAL_SENIOR_KEY`).
    bytes32 public constant GLOBAL_SENIOR = bytes32(type(uint256).max);
    uint8 internal constant WITHDRAW_AS_PAIRED = 2;

    ITransmuterVault public immutable transmuter;
    IERC20 public immutable usdc;
    IERC20 public immutable cdt;
    address public immutable treasury;
    uint256 public immutable pairedScale;

    uint256 public principal; // CDT units

    error NotTreasury();

    /// Only USDC is deposited. CDT is read FROM the Transmuter (never passed
    /// in) because the one CDT flow — the haircut refill `claimRefill` pays —
    /// must be re-approved to that same Transmuter's CDT.
    constructor(ITransmuterVault _transmuter, IERC20 _usdc, address _treasury) {
        transmuter = _transmuter;
        usdc = _usdc;
        treasury = _treasury;
        cdt = IERC20(_transmuter.cdt());
        pairedScale = _transmuter.pairedScale();
    }

    /// Pull `amount` USDC from the Treasury and enter it as a global senior
    /// position.
    function deposit(uint256 amount) external {
        if (msg.sender != treasury) revert NotTreasury();
        require(usdc.transferFrom(msg.sender, address(this), amount), "usdc");
        principal += amount * pairedScale;
        require(usdc.approve(address(transmuter), amount), "approve");
        transmuter.enterVault(
            address(this), 0, amount, new bytes32[](0), new bool[](0), new uint256[](0), bytes32(0)
        );
    }

    /// Exit the appreciation above principal as USDC and send it to the
    /// Treasury. Returns the USDC forwarded.
    function claimYield() external returns (uint256 sent) {
        if (msg.sender != treasury) revert NotTreasury();
        uint256 value = transmuter.userStakeCdt(address(this), GLOBAL_SENIOR, false);
        uint256 p = principal;
        if (value > p) {
            uint256 shares = transmuter.userTranches(address(this), GLOBAL_SENIOR, false);
            uint256 burn = (value - p) * shares / value; // floor: never dips principal
            if (burn > 0) {
                bytes32[] memory a = new bytes32[](1);
                a[0] = GLOBAL_SENIOR;
                uint256[] memory vt = new uint256[](1);
                vt[0] = burn;
                uint256 before = usdc.balanceOf(address(this));
                transmuter.exitVault(address(this), address(this), a, new bool[](1), vt, WITHDRAW_AS_PAIRED);
                sent = usdc.balanceOf(address(this)) - before;
            }
        }
        if (sent > 0) require(usdc.transfer(treasury, sent), "usdc");
    }

    /// Permissionless: claim any global-senior haircut refill (paid in CDT)
    /// and re-enter it untranched. Principal is NOT raised — the refill
    /// replaces value the position lost.
    function reinvestRefill() external returns (uint256 got) {
        got = transmuter.claimRefill(GLOBAL_SENIOR);
        if (got == 0) return 0;
        require(cdt.approve(address(transmuter), got), "approve");
        transmuter.enterVault(
            address(this), got, 0, new bytes32[](0), new bool[](0), new uint256[](0), bytes32(0)
        );
    }
}
