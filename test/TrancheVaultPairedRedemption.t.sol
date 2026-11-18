// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {TrancheVault, ITransmuterTranche} from "../contracts/vaults/TrancheVault.sol";
import {TrancheShareHistory} from "../contracts/vaults/TrancheShareHistory.sol";

contract PairedRedemptionToken is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract PairedRedemptionRegistry {
    function pointsSystem() external pure returns (address) {
        return address(0);
    }

    function bondOf(address) external pure returns (uint256) {
        return 0;
    }

    function slashOnLoss(address, uint256) external pure returns (uint256) {
        return 0;
    }
}

contract PairedRedemptionTransmuter is ITransmuterTranche {
    using Math for uint256;

    IERC20 public immutable cdt;
    PairedRedemptionToken public immutable paired;
    uint256 public maxService = type(uint256).max;

    mapping(address user => mapping(bytes32 asset => mapping(bool junior => uint256))) public override userTranches;
    mapping(bytes32 asset => mapping(bool junior => uint256)) public supply;
    mapping(bytes32 asset => mapping(bool junior => uint256)) public staked;

    error MockSlippage(uint256 served, uint256 minimum);

    constructor(IERC20 cdt_, PairedRedemptionToken paired_) {
        cdt = cdt_;
        paired = paired_;
    }

    function setMaxService(uint256 next) external {
        maxService = next;
    }

    function addRevenue(bytes32 asset, bool junior, uint256 amount) external {
        staked[asset][junior] += amount;
    }

    function seedTrancheHolder(address user, bytes32 asset, bool junior, uint256 shares, uint256 stakeValue) external {
        userTranches[user][asset][junior] += shares;
        supply[asset][junior] += shares;
        staked[asset][junior] += stakeValue;
    }

    function enterVault(
        address recipient,
        uint256 fundsCdt,
        uint256,
        bytes32[] calldata trancheAssets,
        bool[] calldata trancheJunior,
        uint256[] calldata trancheAmounts,
        bytes32
    ) external {
        cdt.transferFrom(msg.sender, address(this), fundsCdt);
        for (uint256 i; i < trancheAssets.length; ++i) {
            bytes32 asset = trancheAssets[i];
            bool junior = trancheJunior[i];
            uint256 amount = trancheAmounts[i];
            userTranches[recipient][asset][junior] += amount;
            supply[asset][junior] += amount;
            staked[asset][junior] += amount;
        }
    }

    function exitVault(address, address, bytes32[] calldata, bool[] calldata, uint256[] calldata, WithdrawAs)
        external
        pure
    {
        revert("unused");
    }

    // Q89 merge: `ITransmuterTranche` carries `master`'s R40 delayed move
    // (request / execute / cancel). This double never moves tranches.
    function requestTrancheUpdate(bytes32, bool, bytes32, bool, uint256) external pure returns (uint256) {
        revert("unused");
    }

    function executeSwitch(uint256) external pure {
        revert("unused");
    }

    function cancelSwitch(uint256) external pure {
        revert("unused");
    }

    function previewSettledBalance(address user, bytes32 asset, bool junior)
        external
        view
        returns (uint256 vtBalance, uint256 stakeValue, uint256 pendingBurnVt)
    {
        vtBalance = userTranches[user][asset][junior];
        uint256 sideSupply = supply[asset][junior];
        stakeValue = sideSupply == 0 ? 0 : vtBalance.mulDiv(staked[asset][junior], sideSupply);
        pendingBurnVt = 0;
    }

    function redeemTrancheShares(
        bytes32 asset,
        bool junior,
        uint256 vtAmount,
        address recipient,
        uint256 minPairedOut,
        uint256
    ) external returns (uint256 pairedOut, uint256 trancheSharesBurned, uint256 canonicalServed) {
        uint256 userBal = userTranches[msg.sender][asset][junior];
        uint256 sideSupply = supply[asset][junior];
        uint256 sideStaked = staked[asset][junior];
        uint256 fullClaim = userBal.mulDiv(sideStaked, sideSupply);
        uint256 routeAmount = fullClaim.mulDiv(vtAmount, userBal);
        canonicalServed = routeAmount < maxService ? routeAmount : maxService;
        pairedOut = canonicalServed;
        if (pairedOut < minPairedOut) revert MockSlippage(pairedOut, minPairedOut);
        if (canonicalServed == 0) return (0, 0, 0);

        trancheSharesBurned = canonicalServed.mulDiv(sideSupply, sideStaked, Math.Rounding.Ceil);
        userTranches[msg.sender][asset][junior] = userBal - trancheSharesBurned;
        supply[asset][junior] = sideSupply - trancheSharesBurned;
        staked[asset][junior] = sideStaked - canonicalServed;
        paired.mint(recipient, pairedOut);
    }
}

    contract TrancheVaultPairedRedemptionTest is Test {
        using Math for uint256;

        uint256 internal constant OFFSET = 1e6;
        bytes32 internal constant TRANCHE_ASSET = bytes32("wstETH");
        address internal constant OWNER = address(0xA11CE);
        address internal constant ALICE = address(0xA1CE);
        address internal constant BOB = address(0xB0B);

        PairedRedemptionToken internal cdt;
        PairedRedemptionToken internal paired;
        PairedRedemptionToken internal mbrn;
        PairedRedemptionTransmuter internal transmuter;
        TrancheVault internal vault;
        TrancheShareHistory internal shareHistory;

        function setUp() public {
            cdt = new PairedRedemptionToken("CDT", "CDT");
            paired = new PairedRedemptionToken("Paired", "PAIR");
            mbrn = new PairedRedemptionToken("MBRN", "MBRN");
            transmuter = new PairedRedemptionTransmuter(IERC20(address(cdt)), paired);
            PairedRedemptionRegistry registry = new PairedRedemptionRegistry();
            vault = new TrancheVault(
                TrancheVault.CoreParams({
                    owner: OWNER,
                    cdt: address(cdt),
                    name: "Senior Tranche Wrapper",
                    symbol: "stCDT",
                    registry: address(registry),
                    transmuter: address(transmuter),
                    mbrn: address(mbrn),
                    trancheAsset: TRANCHE_ASSET
                })
            );
            shareHistory = new TrancheShareHistory();
            shareHistory.initialize(address(vault));
            vault.setShareHistory(address(shareHistory));

            cdt.mint(ALICE, 1000e18);
            vm.startPrank(ALICE);
            cdt.approve(address(vault), type(uint256).max);
            vault.deposit(1000e18, ALICE);
            vm.stopPrank();
        }

        function test_FullPairedRedemptionBurnsAllWrapperShares() public {
            uint256 maxShares = vault.balanceOf(ALICE);
            vm.prank(ALICE);
            (uint256 pairedOut, uint256 burned, uint256 canonicalServed) =
                vault.redeemForPaired(maxShares, ALICE, 1000e18, 1);

            assertEq(pairedOut, 1000e18);
            assertEq(canonicalServed, 1000e18);
            assertEq(burned, maxShares);
            assertEq(vault.balanceOf(ALICE), 0);
            assertEq(vault.totalSupply(), 0);
            assertEq(vault.totalAssets(), 0);
            assertEq(vault.lastSettledAssets(), 0);
            assertEq(paired.balanceOf(ALICE), 1000e18);
            assertEq(shareHistory.userShares(ALICE), 0, "wrapper history follows paired redemption burn");
            assertEq(shareHistory.totalShares(), 0, "wrapper total history follows paired redemption burn");
            assertFalse(vault.redemptionCapable(), "registry classification changed");
        }

        function test_PartialServiceBurnsOnlyServedValue() public {
            transmuter.setMaxService(400e18);
            uint256 maxShares = vault.balanceOf(ALICE);
            uint256 assetsPre = vault.totalAssets();
            uint256 supplyPre = vault.totalSupply();
            uint256 expectedBurn = uint256(400e18).mulDiv(supplyPre + OFFSET, assetsPre + 1, Math.Rounding.Ceil);

            vm.prank(ALICE);
            (uint256 pairedOut, uint256 burned, uint256 canonicalServed) = vault.redeemForPaired(maxShares, ALICE, 0, 8);

            assertEq(pairedOut, 400e18);
            assertEq(canonicalServed, 400e18);
            assertEq(burned, expectedBurn);
            assertEq(vault.balanceOf(ALICE), supplyPre - expectedBurn);
            assertEq(vault.totalAssets(), 600e18);
            assertEq(vault.lastSettledAssets(), 600e18);
            assertEq(paired.balanceOf(ALICE), 400e18);
        }

        function test_ZeroServiceBurnsNothing() public {
            transmuter.setMaxService(0);
            uint256 sharesBefore = vault.balanceOf(ALICE);
            uint256 assetsBefore = vault.totalAssets();
            uint256 baselineBefore = vault.lastSettledAssets();
            uint256 trancheBefore = transmuter.userTranches(address(vault), TRANCHE_ASSET, false);

            vm.prank(ALICE);
            (uint256 pairedOut, uint256 burned, uint256 canonicalServed) =
                vault.redeemForPaired(sharesBefore, ALICE, 0, 1);

            assertEq(pairedOut, 0);
            assertEq(burned, 0);
            assertEq(canonicalServed, 0);
            assertEq(vault.balanceOf(ALICE), sharesBefore);
            assertEq(vault.totalAssets(), assetsBefore);
            assertEq(vault.lastSettledAssets(), baselineBefore);
            assertEq(transmuter.userTranches(address(vault), TRANCHE_ASSET, false), trancheBefore);
        }

        function test_MinOutFailureRollsBackTransmuterAndWrapper() public {
            transmuter.setMaxService(400e18);
            uint256 sharesBefore = vault.balanceOf(ALICE);
            uint256 assetsBefore = vault.totalAssets();
            uint256 baselineBefore = vault.lastSettledAssets();
            uint256 trancheBefore = transmuter.userTranches(address(vault), TRANCHE_ASSET, false);

            vm.prank(ALICE);
            vm.expectRevert(abi.encodeWithSelector(PairedRedemptionTransmuter.MockSlippage.selector, 400e18, 500e18));
            vault.redeemForPaired(sharesBefore, ALICE, 500e18, 1);

            assertEq(vault.balanceOf(ALICE), sharesBefore);
            assertEq(vault.totalAssets(), assetsBefore);
            assertEq(vault.lastSettledAssets(), baselineBefore);
            assertEq(transmuter.userTranches(address(vault), TRANCHE_ASSET, false), trancheBefore);
            assertEq(paired.balanceOf(ALICE), 0);
        }

        function test_RoundingUsesCeilInverseOfPreCallVirtualOffset() public {
            transmuter.addRevenue(TRANCHE_ASSET, false, 137e18 + 17);
            transmuter.setMaxService(333e18 + 7);
            uint256 assetsPre = vault.totalAssets();
            uint256 supplyPre = vault.totalSupply();
            uint256 expectedBurn = uint256(333e18 + 7).mulDiv(supplyPre + OFFSET, assetsPre + 1, Math.Rounding.Ceil);
            uint256 maxShares = vault.balanceOf(ALICE);

            vm.prank(ALICE);
            (, uint256 burned, uint256 canonicalServed) = vault.redeemForPaired(maxShares, ALICE, 0, 4);

            assertEq(canonicalServed, 333e18 + 7);
            assertEq(burned, expectedBurn);
            assertLt(
                (burned - 1).mulDiv(assetsPre + 1, supplyPre + OFFSET),
                canonicalServed,
                "one fewer share would cover the served value"
            );
            assertEq(vault.lastSettledAssets(), 1000e18 - canonicalServed);
        }

        function test_CeilInnerBurnChargesRepresentabilityLossToExitingWrapperUser() public {
            cdt.mint(BOB, 1000e18);
            vm.startPrank(BOB);
            cdt.approve(address(vault), type(uint256).max);
            vault.deposit(1000e18, BOB);
            vm.stopPrank();

            transmuter.addRevenue(TRANCHE_ASSET, false, 2000e18);
            transmuter.seedTrancheHolder(OWNER, TRANCHE_ASSET, false, 1, 2);
            transmuter.setMaxService(1);

            uint256 assetsPre = vault.totalAssets();
            uint256 supplyPre = vault.totalSupply();
            uint256 baselinePre = vault.lastSettledAssets();
            uint256 bobClaimPre = vault.previewRedeem(vault.balanceOf(BOB));
            uint256 maxShares = vault.previewWithdraw(2);
            assertEq(vault.previewRedeem(maxShares), 2, "fixture must authorize a two-atom claim");

            uint256 oldCanonicalPricedBurn = uint256(1).mulDiv(supplyPre + OFFSET, assetsPre + 1, Math.Rounding.Ceil);
            uint256 expectedActualLossBurn = uint256(2).mulDiv(supplyPre + OFFSET, assetsPre + 1, Math.Rounding.Ceil);

            vm.prank(ALICE);
            (uint256 pairedOut, uint256 burned, uint256 canonicalServed) = vault.redeemForPaired(maxShares, ALICE, 0, 1);

            assertEq(pairedOut, 1, "paired output remains canonical service");
            assertEq(canonicalServed, 1, "canonical settlement remains separate");
            assertEq(burned, expectedActualLossBurn, "outer burn prices actual senior-claim loss");
            assertGt(burned, oldCanonicalPricedBurn, "pre-fix burn shifted rounding loss to holders");
            assertEq(vault.lastSettledAssets(), baselinePre - 2, "baseline follows actual claim loss");
            assertEq(vault.totalAssets(), assetsPre - 2, "wrapper senior claim fell by two atoms");
            assertEq(
                vault.previewRedeem(vault.balanceOf(BOB)),
                bobClaimPre,
                "remaining wrapper holder must not absorb representability loss"
            );
        }

        function test_MaxWrapperSharesCapsCanonicalService() public {
            uint256 maxShares = vault.balanceOf(ALICE) / 4;
            uint256 maxClaim = vault.previewRedeem(maxShares);

            vm.prank(ALICE);
            (, uint256 burned, uint256 canonicalServed) = vault.redeemForPaired(maxShares, ALICE, 0, 1);

            assertLe(canonicalServed, maxClaim);
            assertLe(burned, maxShares);
            assertGt(canonicalServed, 0);
        }

        function test_RecipientMustBeCaller() public {
            uint256 maxShares = vault.balanceOf(ALICE);
            vm.prank(ALICE);
            vm.expectRevert(TrancheVault.ReceiverMustBeSender.selector);
            vault.redeemForPaired(maxShares, BOB, 0, 1);
        }
    }
