// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {MockExternalVenue} from "../DeploymentVault/MockExternalVenue.sol";

/// @notice Stateful invariant handler for the CDT DeploymentVault: random
///         interleavings of depositors, withdrawals, LE recalls, venue
///         yield/loss/pause, cranks and divest — asserting the §11.8.8
///         ghost invariants after every sequence. Mirrors
///         specs/quint/solidity_lift/deployment_vault.qnt.
contract DVHandler is Test {
    DeploymentVault4626 public vault;
    MockExternalVenue public venue;
    MembraneToken public cdt;
    address public le;

    address[3] public users = [address(0x1101), address(0x1102), address(0x1103)];

    // ghosts
    uint256 public gIn;
    uint256 public gOut; // withdrawals + recalls + fees paid out
    uint256 public gYield;
    uint256 public gLoss;

    constructor(DeploymentVault4626 vault_, MockExternalVenue venue_, MembraneToken cdt_, address le_) {
        vault = vault_;
        venue = venue_;
        cdt = cdt_;
        le = le_;
    }

    function deposit(uint256 userSeed, uint256 amount) external {
        address u = users[userSeed % 3];
        amount = bound(amount, 1e18, 1_000_000e18);
        if (vault.divested() || vault.depositsPaused()) return;
        deal_(u, amount);
        vm.startPrank(u);
        cdt.approve(address(vault), amount);
        try vault.deposit(amount, u) {
            gIn += amount;
        } catch {}
        vm.stopPrank();
    }

    function withdraw(uint256 userSeed, uint256 amount) external {
        address u = users[userSeed % 3];
        uint256 maxW = vault.maxWithdraw(u);
        if (maxW == 0) return;
        amount = bound(amount, 1, maxW);
        vm.prank(u);
        try vault.withdraw(amount, u, u) {
            gOut += amount;
        } catch {}
    }

    function recall(uint256 userSeed, uint256 amount) external {
        address u = users[userSeed % 3];
        amount = bound(amount, 1, 1_000_000e18);
        uint256 pre = cdt.balanceOf(le);
        vm.prank(le);
        try vault.repayUserDebt(u, amount) {
            gOut += cdt.balanceOf(le) - pre;
        } catch {
            revert("repayUserDebt must never revert for the LE");
        }
    }

    function venueYield(uint256 amount) external {
        amount = bound(amount, 1e18, 50_000e18);
        if (venue.bookAssets() == 0) return;
        cdt.mint(address(venue), amount);
        venue.accrueYield(amount);
        gYield += amount;
    }

    function venueLoss(uint256 amount) external {
        uint256 book = venue.bookAssets();
        uint256 real = cdt.balanceOf(address(venue));
        uint256 cap = book < real ? book : real;
        if (cap < 2) return;
        amount = bound(amount, 1, cap / 2);
        venue.rug(address(0xdead), amount);
        gLoss += amount;
    }

    function togglePause(bool paused) external {
        venue.setPaused(paused);
    }

    function crank() external {
        try vault.crankRealizedAPR() {} catch {}
        try vault.rebalanceBuffer() {} catch {}
        vault.pokeVenueProbe();
    }

    function hopTime(uint256 by) external {
        vm.warp(block.timestamp + bound(by, 1 hours, 3 days));
    }

    function deal_(address to, uint256 amount) internal {
        cdt.mint(to, amount);
    }

    function sumClaims() external view returns (uint256 s) {
        for (uint256 i = 0; i < 3; i++) {
            s += vault.convertToAssets(vault.balanceOf(users[i]));
        }
    }

    function userAt(uint256 i) external view returns (address) {
        return users[i];
    }
}

contract DeploymentVaultInvariantTest is Test {
    DeploymentVault4626 internal vault;
    MockExternalVenue internal venue;
    MembraneToken internal cdt;
    MembraneToken internal usdc;
    DVHandler internal handler;
    DeploymentVaultFactory internal factoryRef;

    address internal constant OWNER = address(0xA11CE);
    address internal constant LE = address(0x1E1E);
    address internal constant CREATOR = address(0xC0DE);

    function setUp() public {
        vm.warp(30 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        usdc = new MembraneToken("USDC", "USDC", OWNER);
        DeploymentVaultFactory factory = new DeploymentVaultFactory(
            OWNER,
            address(0xB0B),
            address(cdt),
            address(usdc),
            address(0xBEEF),
            LE,
            address(0xCDD),
            address(0x50aa)
        );
        factoryRef = factory;
        DeploymentVault4626 impl = new DeploymentVault4626();
        vm.prank(OWNER);
        factory.registerImplementation(bytes32("erc4626"), address(impl));
        venue = new MockExternalVenue(IERC20(address(cdt)));

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(CREATOR, 1_000_000e18);
        vm.stopPrank();

        vm.startPrank(CREATOR);
        cdt.approve(address(factory), type(uint256).max);
        vault = DeploymentVault4626(
            factory.createVault(
                bytes32("erc4626"), address(cdt), "dv", "dv", abi.encode(address(venue)), 10_000e18
            )
        );
        vm.stopPrank();

        handler = new DVHandler(vault, venue, cdt, LE);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(handler));

        targetContract(address(handler));
    }

    /// §11.8.8 inv_ledgers_backed
    function invariant_ledgersBackedByBalances() public view {
        assertLe(
            vault.idleLedger() + vault.cdtBufferLedger(),
            cdt.balanceOf(address(vault)),
            "ledger exceeds real balance"
        );
    }

    /// Quint inv_claims_covered: floor claims never over-promise the pool.
    function invariant_claimsCovered() public view {
        uint256 claims = handler.sumClaims()
            + vault.convertToAssets(vault.balanceOf(address(factoryRef))); // dead shares
        assertLe(claims, vault.totalAssets() + 10, "claims exceed assets");
    }

    /// Quint inv_retrievable_le_claim.
    function invariant_retrievableNeverExceedsClaim() public view {
        for (uint256 i = 0; i < 3; i++) {
            address u = handler.userAt(i);
            assertLe(
                vault.retrievableCdt(u),
                vault.convertToAssets(vault.balanceOf(u)) + 2,
                "retrievable > claim"
            );
        }
    }

    /// Quint inv_value_conservation (≤ direction: nothing minted from
    /// nowhere; venue rounding gives the pool the slack side).
    function invariant_noValueCreation() public view {
        uint256 ta = vault.totalAssets();
        assertLe(
            ta + handler.gOut(),
            handler.gIn() + handler.gYield() + 10_000e18 /* factory seed */ + 100,
            "value created from nothing"
        );
    }

    /// Buffer bounds hold at rest.
    function invariant_bufferBoundsHold() public view {
        assertGe(vault.bufferBps(), 200);
        assertLe(vault.bufferBps(), 2500);
    }

    /// Every address recorded by this factory is terminally ownerless and
    /// upgrade-frozen.
    function invariant_everyAdmittedVaultIsOwnerlessAndFrozen() public view {
        uint256 len = factoryRef.allVaultsLength();
        for (uint256 i = 0; i < len; ++i) {
            address admitted = factoryRef.allVaults(i);
            DeploymentVaultBase admittedVault = DeploymentVaultBase(admitted);
            assertTrue(factoryRef.isFactoryVault(admitted), "allVaults entry lacks provenance");
            assertEq(admittedVault.owner(), address(0), "admitted vault retains owner");
            assertTrue(admittedVault.upgradesRenounced(), "admitted vault remains upgradeable");
        }
    }
}
