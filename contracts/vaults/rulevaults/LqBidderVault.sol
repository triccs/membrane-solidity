// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from
    "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev Minimal read/write seam to the FROZEN `contracts/Transmuter.sol`. The
///      wrapper IS the depositing tranche user (HP-49): it enters/exits a
///      tranche on its own behalf and elects LQ premium tiers on its own stake.
///      `WithdrawAs` mirrors `Transmuter.WithdrawAs` (PROPORTIONAL, CDT, PAIRED)
///      by ABI position (uint8).
interface ITransmuterTranche {
    enum WithdrawAs {
        PROPORTIONAL,
        CDT,
        PAIRED
    }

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
        WithdrawAs withdrawAs
    ) external;

    // HP-50: the queue asset is decoupled from the tranche asset. This vault is
    // a single-tranche wrapper, so it elects on the queue of its OWN tranche
    // asset (`trancheAsset == queueAsset`); the cross-asset freedom is available
    // to direct callers of `Transmuter.toggleLqBid`.
    function toggleLqBid(bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier, uint256 amount)
        external;
    function untoggleLqBid(bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier, uint256 amount)
        external;

    function userTranches(address user, bytes32 asset, bool junior) external view returns (uint256);
    function trancheStates(bytes32 asset, bool junior)
        external
        view
        returns (uint256 vault_token_supply, uint256 total_staked);
    function lqElected(address user, bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier)
        external
        view
        returns (uint256);
    function lqRegistry() external view returns (address);
}

/// @dev Minimal seam to the FROZEN `contracts/CuratorRegistry.sol`. The vault
///      is a listed curator vault; it pushes its own payments/AUM/declared rate
///      (all `msg.sender == vault`-gated on the registry). `list()` is called
///      permissionlessly at deploy once the vault is factory-recognized.
interface ICuratorRegistryLite {
    function isListed(address vault) external view returns (bool);
    function recordPayment(address vault, uint256 cdtAmount) external;
    function setAum(uint256 aum) external;
    function declareRate(address vault, uint256 rateWad) external;
}

/// @title  LqBidderVault  (W7 Template 2 — tranche/LQ auto-compounder)
/// @notice A zero-discretion ERC-4626 vault (asset = CDT) that pools depositor
///         CDT, deposits it into ONE transmuter tranche, and elects LQ premium
///         tiers BY RULE on its own stake. It GENERALIZES the HP-49 LQ-bidder
///         model — "the wrapper IS the depositing user" — riding the FROZEN
///         `Transmuter` unchanged (HP-58(2)/HP-59, §A12). PORT-ONLY (N4).
///
///         ── NAV / SHARE-RATE (F2 aggregate model) ──
///         The vault holds a tranche position: `userTranches` shares valued at
///         the tranche SHARE RATE (`total_staked / vault_token_supply`). When
///         the W6 liquidation backstop wins collateral, the Transmuter converts
///         it and `addRevenue`s CDT into the tranche, RAISING `total_staked` and
///         thus the share rate — so NAV appreciation from liquidation premiums
///         is AUTOMATIC and the wrapper never handles raw collateral. Hence
///         `totalAssets() = idle CDT + (shares × total_staked / vault_token_supply)`.
///         Prompt realization is the Transmuter's job (share rate); there is no
///         bespoke NAV-valuation window here.
///
///         ── ZERO DISCRETION (HP-55) ──
///         The tranche `(asset, junior)`, the tier ladder, the protocol rate and
///         all wiring are IMMUTABLE at construction. There is NO owner/guardian
///         and NO setter. The only mutating entrypoints are the standard 4626
///         `deposit`/`withdraw` and the PERMISSIONLESS cranks (`elect`,
///         `settleProtocolPayment`, `syncAum`, `syncDeclaredRate`).
contract LqBidderVault is ERC4626, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;

    uint256 internal constant WAD = 1e18;
    uint8 internal constant DECIMALS_OFFSET = 6; // virtual-shares inflation defense

    // =================================================================
    // Immutable wiring + rule parameters
    // =================================================================

    ITransmuterTranche public immutable transmuter;
    IERC20 public immutable cdt;
    /// @notice The tranche this vault stakes into (collateral asset id).
    bytes32 public immutable trancheAsset;
    /// @notice Junior/senior side. SENIOR (false) is the default so exits are
    ///         free (junior exits need the switching-intent machinery).
    bool public immutable junior;

    /// @notice Curator registry (listing + payment ranking). May be `address(0)`
    ///         (unlisted deployments still auto-compound; they just don't rank).
    address public immutable registry;
    /// @notice Protocol-payment sink (CDT).
    address public immutable revenueDistributor;
    /// @notice Protocol take on realized NAV gains (WAD). Immutable rule.
    uint256 public immutable protocolRateWad;

    /// @dev Immutable tier ladder + weights (WADs summing need not be 1e18;
    ///      normalized by `_totalWeight`). Stored once in the constructor.
    uint256[] private _tiers;
    uint256[] private _weights;
    uint256 private immutable _totalWeight;

    // =================================================================
    // Ledgers
    // =================================================================

    /// @notice Idle CDT held by the vault (dust between enter/exit + realized
    ///         protocol-payment gathering). Never `balanceOf` (donation-inert).
    uint256 public idleLedger;
    /// @notice HP-30/34 baseline: totalAssets at the last settlement.
    uint256 public lastSettledAssets;

    // =================================================================
    // Events / errors
    // =================================================================

    event Elected(uint256 totalShares, uint256 totalElected);
    event ProtocolPaymentSettled(uint256 gain, uint256 paidCdt);
    event AumSynced(uint256 aum);

    error SharesNotTransferable();
    error ReceiverMustBeSender();
    error ZeroAddress();
    error BadLadder();
    error LqRegistryNotWired();

    // =================================================================
    // Constructor — the ONLY place rule parameters are set
    // =================================================================

    struct Params {
        address transmuter;
        address cdt;
        bytes32 trancheAsset;
        bool junior;
        address registry; // optional (address(0) ⇒ unlisted)
        address revenueDistributor;
        uint256 protocolRateWad;
        string name;
        string symbol;
        uint256[] tiers;
        uint256[] weights;
    }

    constructor(Params memory p) ERC20(p.name, p.symbol) ERC4626(IERC20(p.cdt)) {
        if (p.transmuter == address(0) || p.cdt == address(0) || p.revenueDistributor == address(0)) {
            revert ZeroAddress();
        }
        if (p.protocolRateWad > WAD) revert BadLadder();
        if (p.tiers.length == 0 || p.tiers.length != p.weights.length) revert BadLadder();

        transmuter = ITransmuterTranche(p.transmuter);
        cdt = IERC20(p.cdt);
        trancheAsset = p.trancheAsset;
        junior = p.junior;
        registry = p.registry;
        revenueDistributor = p.revenueDistributor;
        protocolRateWad = p.protocolRateWad;

        uint256 tw;
        for (uint256 i = 0; i < p.tiers.length; i++) {
            if (p.weights[i] == 0) revert BadLadder();
            _tiers.push(p.tiers[i]);
            _weights.push(p.weights[i]);
            tw += p.weights[i];
        }
        _totalWeight = tw;

        // The vault pulls its own CDT into the tranche on every deposit.
        IERC20(p.cdt).forceApprove(p.transmuter, type(uint256).max);
    }

    // =================================================================
    // ERC-4626 identity
    // =================================================================

    function _decimalsOffset() internal pure override returns (uint8) {
        return DECIMALS_OFFSET;
    }

    /// @dev Non-transferable shares (house rule, CuratorVault precedent).
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
        super._update(from, to, value);
    }

    function approve(address, uint256) public pure override(ERC20, IERC20) returns (bool) {
        revert SharesNotTransferable();
    }

    function transferFrom(address, address, uint256)
        public
        pure
        override(ERC20, IERC20)
        returns (bool)
    {
        revert SharesNotTransferable();
    }

    // =================================================================
    // totalAssets = idle CDT + tranche position @ current share rate
    // =================================================================

    /// @notice Tranche position value (deposit-asset = CDT units): the vault's
    ///         `userTranches` shares priced at the live tranche share rate
    ///         `total_staked / vault_token_supply`. This is exactly how the
    ///         Transmuter values a stake on exit (`vt × total_staked /
    ///         vault_token_supply`), so NAV == realizable value at peg.
    function tranchePosition() public view returns (uint256) {
        uint256 shares = transmuter.userTranches(address(this), trancheAsset, junior);
        if (shares == 0) return 0;
        (uint256 supply, uint256 staked) = transmuter.trancheStates(trancheAsset, junior);
        if (supply == 0) return 0;
        return shares.mulDiv(staked, supply);
    }

    function totalAssets() public view override returns (uint256) {
        return idleLedger + tranchePosition();
    }

    // =================================================================
    // Deposit / withdraw — enter/exit the tranche pro-rata
    // =================================================================

    /// @dev Pull CDT (super), then stake it into the tranche. The wrapper IS
    ///      the depositing user (`recipient == address(this)`).
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        if (receiver != caller) revert ReceiverMustBeSender();
        super._deposit(caller, receiver, assets, shares); // pulls CDT → vault, mints shares
        idleLedger += assets;
        _enterTranche(assets);
        lastSettledAssets += assets; // deposits are not curator gains
    }

    /// @dev Exit enough tranche shares to realize `assets` CDT, deflating the
    ///      LQ election pro-rata first, then pay out (super).
    function _withdraw(
        address caller,
        address receiver,
        address owner_,
        uint256 assets,
        uint256 shares
    ) internal override nonReentrant {
        if (receiver != caller || owner_ != caller) revert ReceiverMustBeSender();

        uint256 have = idleLedger;
        if (have < assets) {
            _exitTrancheFor(assets - have);
        }
        super._withdraw(caller, receiver, owner_, assets, shares); // burns shares, sends CDT
        idleLedger -= assets;
        lastSettledAssets = _zeroFloorSub(lastSettledAssets, assets);
    }

    /// @notice Bounded to realizable liquidity: idle + the full tranche position
    ///         (a SENIOR post-onboarding position is freely exitable).
    function maxWithdraw(address owner_) public view override returns (uint256) {
        uint256 claim = convertToAssets(balanceOf(owner_));
        uint256 liquid = idleLedger + tranchePosition();
        return claim < liquid ? claim : liquid;
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        uint256 bal = balanceOf(owner_);
        uint256 maxA = maxWithdraw(owner_);
        uint256 claim = convertToAssets(bal);
        if (claim <= maxA) return bal;
        return convertToShares(maxA);
    }

    // =================================================================
    // Crank 1: elect (permissionless) — rule-based tier election
    // =================================================================

    /// @notice PERMISSIONLESS. Re-sync the LQ election to the current pooled
    ///         stake per the IMMUTABLE tier ladder: each tier is elected
    ///         proportional to its weight, `Σ elected ≤ shares` (the Transmuter
    ///         bound). Idempotent — safe to call any time; deposits raise the
    ///         target, withdrawals lower it. Requires the Transmuter's LQ
    ///         registry to be wired (else `toggleLqBid` reverts `NotWired`).
    function elect() external nonReentrant {
        if (transmuter.lqRegistry() == address(0)) revert LqRegistryNotWired();
        uint256 shares = transmuter.userTranches(address(this), trancheAsset, junior);
        uint256 n = _tiers.length;
        uint256 totalElected;
        for (uint256 i = 0; i < n; i++) {
            uint256 tier = _tiers[i];
            uint256 desired = shares.mulDiv(_weights[i], _totalWeight);
            uint256 curElected = transmuter.lqElected(address(this), trancheAsset, junior, trancheAsset, tier);
            if (desired > curElected) {
                transmuter.toggleLqBid(trancheAsset, junior, trancheAsset, tier, desired - curElected);
            } else if (curElected > desired) {
                transmuter.untoggleLqBid(trancheAsset, junior, trancheAsset, tier, curElected - desired);
            }
            totalElected += desired;
        }
        emit Elected(shares, totalElected);
    }

    // =================================================================
    // Crank 2: settleProtocolPayment (permissionless) — pay protocol %
    // =================================================================

    /// @notice PERMISSIONLESS. Realize the NAV gain since the last snapshot and
    ///         pay `protocolRateWad × gain` in CDT to the RevenueDistributor,
    ///         recording it on the registry (if listed) so the vault ranks by
    ///         the same trailing-realized machinery as every other curator
    ///         vault. No-op on zero/negative gain (no charge on loss).
    function settleProtocolPayment() external nonReentrant returns (uint256 paidCdt) {
        uint256 ta = totalAssets();
        uint256 gain = _zeroFloorSub(ta, lastSettledAssets);
        if (gain == 0) return 0;

        uint256 pay = gain.mulDiv(protocolRateWad, WAD);
        if (pay == 0) {
            lastSettledAssets = ta;
            return 0;
        }

        // Realize `pay` CDT out of the tranche (deflating the election pro-rata).
        uint256 have = idleLedger;
        if (have < pay) {
            _exitTrancheFor(pay - have);
        }
        uint256 actual = pay < idleLedger ? pay : idleLedger;
        if (actual > 0) {
            idleLedger -= actual;
            cdt.safeTransfer(revenueDistributor, actual);
            _recordPayment(actual);
            paidCdt = actual;
        }

        lastSettledAssets = totalAssets();
        emit ProtocolPaymentSettled(gain, paidCdt);
    }

    // =================================================================
    // Crank 3/4: AUM + declared-rate sync (permissionless)
    // =================================================================

    /// @notice PERMISSIONLESS. Report current AUM (CDT-value WAD) to the
    ///         registry so the ranking denominator tracks real capital.
    function syncAum() external {
        if (_listed()) {
            uint256 ta = totalAssets();
            ICuratorRegistryLite(registry).setAum(ta);
            emit AumSynced(ta);
        }
    }

    /// @notice PERMISSIONLESS. Push the IMMUTABLE protocol rate to the registry
    ///         (informational). Always the same value ⇒ zero discretion; the
    ///         registry's 7d gate throttles spam.
    function syncDeclaredRate() external {
        if (_listed()) {
            ICuratorRegistryLite(registry).declareRate(address(this), protocolRateWad);
        }
    }

    // =================================================================
    // Views
    // =================================================================

    function tiers() external view returns (uint256[] memory) {
        return _tiers;
    }

    function weights() external view returns (uint256[] memory) {
        return _weights;
    }

    function totalWeight() external view returns (uint256) {
        return _totalWeight;
    }

    function trancheShares() external view returns (uint256) {
        return transmuter.userTranches(address(this), trancheAsset, junior);
    }

    // =================================================================
    // Internal helpers
    // =================================================================

    function _enterTranche(uint256 amount) internal {
        if (amount == 0) return;
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _single(amount);
        transmuter.enterVault(address(this), amount, 0, a, j, v, bytes32(0));
        idleLedger -= amount; // CDT moved out of the vault into the tranche
    }

    /// @dev Exit enough tranche shares to realize at least `wantAssets` CDT,
    ///      deflating the LQ election pro-rata first. Credits `idleLedger` by
    ///      the CDT actually received.
    function _exitTrancheFor(uint256 wantAssets) internal {
        uint256 shares = transmuter.userTranches(address(this), trancheAsset, junior);
        if (shares == 0) return;
        (uint256 supply, uint256 staked) = transmuter.trancheStates(trancheAsset, junior);
        if (supply == 0 || staked == 0) return;

        // vt to burn = ceil(wantAssets × supply / staked), clamped to holdings.
        uint256 vt = wantAssets.mulDiv(supply, staked, Math.Rounding.Ceil);
        if (vt > shares) vt = shares;
        if (vt == 0) return;

        _deflateElections(vt, shares);

        uint256 pre = cdt.balanceOf(address(this));
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _single(vt);
        transmuter.exitVault(
            address(this), address(this), a, j, v, ITransmuterTranche.WithdrawAs.CDT
        );
        uint256 got = cdt.balanceOf(address(this)) - pre;
        idleLedger += got;
    }

    /// @dev Reduce each tier's election by its pro-rata share of the shares
    ///      being exited, keeping `Σ elected ≤ remaining shares`.
    function _deflateElections(uint256 vt, uint256 shares) internal {
        uint256 n = _tiers.length;
        for (uint256 i = 0; i < n; i++) {
            uint256 tier = _tiers[i];
            uint256 elected = transmuter.lqElected(address(this), trancheAsset, junior, trancheAsset, tier);
            if (elected == 0) continue;
            uint256 reduce = elected.mulDiv(vt, shares);
            if (reduce > elected) reduce = elected;
            if (reduce > 0) {
                transmuter.untoggleLqBid(trancheAsset, junior, trancheAsset, tier, reduce);
            }
        }
    }

    function _recordPayment(uint256 amount) internal {
        if (_listed()) {
            ICuratorRegistryLite(registry).recordPayment(address(this), amount);
        }
    }

    function _listed() internal view returns (bool) {
        return registry != address(0) && ICuratorRegistryLite(registry).isListed(address(this));
    }

    function _single(uint256 amount)
        internal
        view
        returns (bytes32[] memory a, bool[] memory j, uint256[] memory v)
    {
        a = new bytes32[](1);
        j = new bool[](1);
        v = new uint256[](1);
        a[0] = trancheAsset;
        j[0] = junior;
        v[0] = amount;
    }

    function _zeroFloorSub(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }
}
