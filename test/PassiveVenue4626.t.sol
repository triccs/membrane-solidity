// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

import {PassiveVenue4626} from "../contracts/vaults/rulevaults/PassiveVenue4626.sol";
import {MockToken} from "./CuratorVault.t.sol";

/// @dev Six-decimal asset — the decimals-mirroring check below.
contract MockToken6 is ERC20 {
    constructor() ERC20("USDC6", "USDC6") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @title  PassiveVenue4626 (W7 deploy-support venue)
/// @notice A plain, standards-compliant ERC-4626 holding venue: no admin, no
///         hooks, no yield source. Tests: constructor wiring + decimals
///         mirroring, deposit/mint/withdraw/redeem round-trips and share
///         accounting, donation-driven share-rate growth (the ONLY yield
///         mechanism), allowance semantics, and the first-depositor
///         inflation profile at the OZ default decimals offset (0).
contract PassiveVenue4626Test is Test {
    MockToken internal cdt;
    PassiveVenue4626 internal venue;

    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant ATTACKER = address(0xBAD);

    function setUp() public {
        cdt = new MockToken("CDT", "CDT");
        venue = new PassiveVenue4626(IERC20(address(cdt)), "Rotation Venue A", "rvA");
        cdt.mint(ALICE, 1_000_000e18);
        cdt.mint(BOB, 1_000_000e18);
        cdt.mint(ATTACKER, 1_000_000e18);
    }

    function _deposit(address who, uint256 amount) internal returns (uint256 shares) {
        vm.startPrank(who);
        cdt.approve(address(venue), amount);
        shares = venue.deposit(amount, who);
        vm.stopPrank();
    }

    // =================================================================
    // Constructor wiring
    // =================================================================

    function test_Constructor_WiresAssetNameSymbolDecimals() public view {
        assertEq(venue.asset(), address(cdt), "asset not wired");
        assertEq(venue.name(), "Rotation Venue A");
        assertEq(venue.symbol(), "rvA");
        // Default OZ offset (0) ⇒ share decimals mirror the asset exactly.
        assertEq(venue.decimals(), cdt.decimals(), "decimals not mirrored");
        assertEq(venue.totalAssets(), 0);
        assertEq(venue.totalSupply(), 0);
    }

    function test_Constructor_MirrorsNonEighteenDecimalAssets() public {
        MockToken6 usdc6 = new MockToken6();
        PassiveVenue4626 v6 = new PassiveVenue4626(IERC20(address(usdc6)), "V6", "v6");
        assertEq(v6.decimals(), 6, "6-decimal asset not mirrored");
        assertEq(v6.asset(), address(usdc6));
    }

    /// @dev PORT-ONLY contract with NO zero-address guard: OZ's
    ///      `_tryGetAssetDecimals` staticcall simply fails over to 18, so a
    ///      mis-wired deploy produces a live-but-useless venue rather than a
    ///      revert. Asserting the REAL behaviour (deploy scripts must check).
    function test_Constructor_AcceptsZeroAssetAndDefaultsToEighteenDecimals() public {
        PassiveVenue4626 bad = new PassiveVenue4626(IERC20(address(0)), "Bad", "bad");
        assertEq(bad.asset(), address(0), "no zero-address guard exists");
        assertEq(bad.decimals(), 18, "OZ decimals fallback");
    }

    // =================================================================
    // Deposit / mint / withdraw / redeem
    // =================================================================

    function test_Deposit_FirstDepositorMintsOneToOne() public {
        uint256 shares = _deposit(ALICE, 100_000e18);

        assertEq(shares, 100_000e18, "first deposit is not 1:1");
        assertEq(venue.balanceOf(ALICE), shares);
        assertEq(venue.totalSupply(), shares);
        assertEq(venue.totalAssets(), 100_000e18, "assets not custodied");
        assertEq(cdt.balanceOf(address(venue)), 100_000e18);
        assertEq(cdt.balanceOf(ALICE), 900_000e18, "assets not pulled");
        assertEq(venue.convertToAssets(shares), 100_000e18);
    }

    function test_Deposit_ZeroAssetsMintsZeroShares() public {
        uint256 shares = _deposit(ALICE, 0);
        assertEq(shares, 0);
        assertEq(venue.balanceOf(ALICE), 0);
        assertEq(venue.totalSupply(), 0);
    }

    function test_Mint_PullsExactlyThePreviewedAssets() public {
        _deposit(ALICE, 100_000e18); // seed so the rate is meaningful

        uint256 want = 25_000e18;
        uint256 quoted = venue.previewMint(want);
        uint256 preBal = cdt.balanceOf(BOB);

        vm.startPrank(BOB);
        cdt.approve(address(venue), quoted);
        uint256 paid = venue.mint(want, BOB);
        vm.stopPrank();

        assertEq(paid, quoted, "preview/mint divergence");
        assertEq(preBal - cdt.balanceOf(BOB), paid, "asset pull mismatch");
        assertEq(venue.balanceOf(BOB), want, "shares not minted exactly");
        assertEq(venue.totalSupply(), 125_000e18);
    }

    function test_DepositWithdraw_RoundTripsExactly() public {
        uint256 shares = _deposit(ALICE, 100_000e18);
        uint256 preBal = cdt.balanceOf(ALICE);

        vm.prank(ALICE);
        uint256 burned = venue.withdraw(40_000e18, ALICE, ALICE);

        assertEq(cdt.balanceOf(ALICE) - preBal, 40_000e18, "short delivery");
        assertEq(venue.balanceOf(ALICE), shares - burned, "share burn mismatch");
        assertEq(burned, 40_000e18, "flat rate should burn 1:1");
        assertEq(venue.totalAssets(), 60_000e18);
    }

    function test_Redeem_ReturnsThePreviewedAssets() public {
        uint256 shares = _deposit(ALICE, 100_000e18);
        uint256 preview = venue.previewRedeem(shares);
        uint256 preBal = cdt.balanceOf(ALICE);

        vm.prank(ALICE);
        uint256 got = venue.redeem(shares, ALICE, ALICE);

        assertEq(got, preview, "preview/redeem divergence");
        assertEq(cdt.balanceOf(ALICE) - preBal, got);
        assertEq(got, 100_000e18, "round-trip lost value");
        assertEq(venue.balanceOf(ALICE), 0);
        assertEq(venue.totalSupply(), 0);
        assertEq(venue.totalAssets(), 0);
    }

    // =================================================================
    // Yield: donations raise the share rate (the ONLY yield mechanism)
    // =================================================================

    function test_Donation_RaisesShareRateForExistingHolders() public {
        uint256 shares = _deposit(ALICE, 100_000e18);
        uint256 rate0 = venue.convertToAssets(1e18);

        // "Yield accrues the ordinary 4626 way" — a bare transfer in.
        vm.prank(BOB);
        cdt.transfer(address(venue), 20_000e18);

        assertEq(venue.totalAssets(), 120_000e18, "donation not counted");
        assertGt(venue.convertToAssets(1e18), rate0, "share rate did not rise");
        // 1 wei short: the OZ virtual share/asset pair rounds the claim down.
        assertApproxEqAbs(
            venue.convertToAssets(shares), 120_000e18, 1, "holder did not capture the yield"
        );
        assertEq(venue.totalSupply(), shares, "donation must not mint shares");
    }

    function test_Donation_LaterDepositorGetsFewerSharesPerAsset() public {
        _deposit(ALICE, 100_000e18);
        vm.prank(BOB);
        cdt.transfer(address(venue), 100_000e18); // rate now ~2 assets/share

        uint256 bobShares = _deposit(BOB, 100_000e18);
        assertApproxEqAbs(bobShares, 50_000e18, 1, "later depositor mispriced");
        // And BOB's claim is worth what he paid — no value transfer either way.
        assertApproxEqAbs(venue.convertToAssets(bobShares), 100_000e18, 2, "claim mispriced");
        assertApproxEqAbs(
            venue.convertToAssets(venue.balanceOf(ALICE)), 200_000e18, 2, "ALICE lost yield"
        );
    }

    function test_Convert_SharesAndAssetsAreInverseUpToRounding() public {
        _deposit(ALICE, 100_000e18);
        vm.prank(BOB);
        cdt.transfer(address(venue), 33_333e18); // non-integer rate

        uint256 shares = 12_345e18;
        uint256 assets = venue.convertToAssets(shares);
        // Both directions round DOWN, so the round-trip never gains.
        assertLe(venue.convertToShares(assets), shares, "convert round-trip gained shares");
        assertApproxEqAbs(venue.convertToShares(assets), shares, 1);
    }

    // =================================================================
    // Limits + allowance semantics
    // =================================================================

    function test_MaxWithdrawAndMaxRedeem_TrackTheHoldersClaim() public {
        uint256 shares = _deposit(ALICE, 100_000e18);
        vm.prank(BOB);
        cdt.transfer(address(venue), 50_000e18);

        assertEq(venue.maxRedeem(ALICE), shares, "maxRedeem != balance");
        assertEq(venue.maxWithdraw(ALICE), venue.convertToAssets(shares));
        assertEq(venue.maxWithdraw(BOB), 0, "non-holder has a claim");
        // No cap on the way in — a passive holding venue is unbounded.
        assertEq(venue.maxDeposit(ALICE), type(uint256).max);
        assertEq(venue.maxMint(ALICE), type(uint256).max);
    }

    function test_Withdraw_RevertsAboveMax() public {
        _deposit(ALICE, 100_000e18);
        uint256 max = venue.maxWithdraw(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626.ERC4626ExceededMaxWithdraw.selector, ALICE, max + 1, max
            )
        );
        venue.withdraw(max + 1, ALICE, ALICE);
    }

    function test_Redeem_RevertsAboveShareBalance() public {
        uint256 shares = _deposit(ALICE, 100_000e18);
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626.ERC4626ExceededMaxRedeem.selector, ALICE, shares + 1, shares
            )
        );
        venue.redeem(shares + 1, ALICE, ALICE);
    }

    function test_Redeem_ThirdPartyNeedsShareAllowance() public {
        uint256 shares = _deposit(ALICE, 100_000e18);

        vm.prank(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientAllowance.selector, BOB, 0, shares
            )
        );
        venue.redeem(shares, BOB, ALICE);

        vm.prank(ALICE);
        venue.approve(BOB, shares);
        uint256 preBal = cdt.balanceOf(BOB);
        vm.prank(BOB);
        venue.redeem(shares, BOB, ALICE);

        assertEq(cdt.balanceOf(BOB) - preBal, 100_000e18, "delegated redeem short");
        assertEq(venue.balanceOf(ALICE), 0);
        assertEq(venue.allowance(ALICE, BOB), 0, "allowance not consumed");
    }

    /// @dev Unlike `CuratorVault` / `DeploymentVaultBase` (which revert on any
    ///      holder-to-holder move), this venue's shares are ordinary,
    ///      TRANSFERABLE ERC-20 — it is a plain wrapper by design.
    function test_Shares_AreFreelyTransferable() public {
        uint256 shares = _deposit(ALICE, 100_000e18);
        vm.prank(ALICE);
        venue.transfer(BOB, shares / 2);

        assertEq(venue.balanceOf(ALICE), shares / 2);
        assertEq(venue.balanceOf(BOB), shares / 2);
        assertEq(venue.maxWithdraw(BOB), 50_000e18, "transferred claim not honoured");
    }

    // =================================================================
    // First-depositor / inflation profile
    // =================================================================

    /// @dev The venue uses the OZ DEFAULT `_decimalsOffset()` of 0 (one
    ///      virtual share / one virtual asset) — weaker than `LqBidderVault`
    ///      (offset 6) or `DeploymentVaultBase` (offset 3 + factory dead
    ///      shares). MEASURED behaviour on an unseeded venue: the classic
    ///      1-wei + donation squeeze still costs the victim ~1/3 of its
    ///      principal, but the virtual share/asset pair makes it UNPROFITABLE
    ///      — the attacker ends up worse off than the 100k it donated, and the
    ///      difference is stranded in the pool rather than extracted. So this
    ///      is a griefing vector, not a theft vector; deploy scripts should
    ///      still seed the venue (see the seeded control below).
    function test_Inflation_UnseededVenueIsGriefableButNotProfitable() public {
        // 1 wei in, then donate 100k.
        vm.startPrank(ATTACKER);
        cdt.approve(address(venue), type(uint256).max);
        venue.deposit(1, ATTACKER);
        cdt.transfer(address(venue), 100_000e18);
        vm.stopPrank();

        uint256 victimShares = _deposit(ALICE, 100_000e18);
        uint256 victimClaim = venue.convertToAssets(victimShares);
        uint256 attackerClaim = venue.convertToAssets(venue.balanceOf(ATTACKER));

        assertGt(victimShares, 0, "victim minted zero shares");
        // The victim's loss is material, not dust: >10% of principal.
        assertLt(victimClaim, 100_000e18, "no value was lost (mitigation present?)");
        assertGt(100_000e18 - victimClaim, 10_000e18, "loss should be material");
        // But the attacker does NOT capture it — it is stranded in the pool.
        assertLt(attackerClaim, 100_000e18 + 1, "attack must not be profitable");
        assertLt(
            victimClaim + attackerClaim,
            venue.totalAssets(),
            "value should be stranded, not extractable"
        );
    }

    /// @dev Control: once the venue is seeded normally, the same donation is
    ///      pure yield to existing holders and steals nothing.
    function test_Inflation_SeededVenueIsImmuneToTheSameDonation() public {
        _deposit(BOB, 100_000e18); // deploy-time seed

        vm.prank(ATTACKER);
        cdt.transfer(address(venue), 100_000e18);

        uint256 victimShares = _deposit(ALICE, 100_000e18);
        assertApproxEqAbs(
            venue.convertToAssets(victimShares), 100_000e18, 2, "seeded venue mispriced"
        );
    }

    // =================================================================
    // Fuzz
    // =================================================================

    function testFuzz_DepositRedeem_NeverReturnsMoreThanDeposited(
        uint256 seed,
        uint256 amount,
        uint256 donation
    ) public {
        seed = bound(seed, 1e18, 500_000e18);
        amount = bound(amount, 1, 500_000e18);
        donation = bound(donation, 0, 500_000e18);

        _deposit(BOB, seed);
        if (donation > 0) {
            vm.prank(BOB);
            cdt.transfer(address(venue), donation);
        }

        uint256 shares = _deposit(ALICE, amount);
        uint256 preBal = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 got = venue.redeem(shares, ALICE, ALICE);

        assertEq(cdt.balanceOf(ALICE) - preBal, got);
        assertLe(got, amount, "instant round-trip extracted value from the pool");
        assertGe(venue.totalAssets(), venue.convertToAssets(venue.totalSupply()) - 1);
    }

    function testFuzz_TotalAssets_AlwaysEqualsTheTokenBalance(uint256 a, uint256 d) public {
        a = bound(a, 0, 500_000e18);
        d = bound(d, 0, 500_000e18);
        _deposit(ALICE, a);
        vm.prank(BOB);
        cdt.transfer(address(venue), d);
        assertEq(venue.totalAssets(), cdt.balanceOf(address(venue)), "totalAssets desynced");
        assertEq(venue.totalAssets(), a + d);
    }
}
