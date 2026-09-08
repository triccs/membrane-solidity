// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorRegistry, IFactoryView, IRevDistRevenueRouter} from "../../contracts/CuratorRegistry.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

contract Bug08MockFactory is IFactoryView {
    mapping(address => bool) public recognized;

    function setVault(address v, bool ok) external {
        recognized[v] = ok;
    }

    function isFactoryVault(address v) external view returns (bool) {
        return recognized[v];
    }
}

contract Bug08MockRevDist is IRevDistRevenueRouter {
    uint256 public totalRecorded;

    function recordRevenue(bytes32, uint256 amount) external {
        totalRecorded += amount;
    }
}

/// @title Bug08 — dust-AUM bucket-index blowup bricks the registry
/// @notice `realizedRate` divides by the vault's AUM denominator. A vault with
///         dust AUM and any recorded payment gets an astronomical rate,
///         so `bucketOf` maps it to a bucket index around 1e27. `_bucketAdd`
///         latches that into `_maxSeenBucket`, and every later
///         `_findMinNonEmpty` / `_refreshAvoidanceRate` walks the index range
///         slot-by-slot — out-of-gas on mainnet (permanent DoS: one dust vault
///         poisons the walk bound for every registry op that follows), and an
///         unbounded revm-journal memory blowup under the invariant fuzzer.
///         Fix: `bucketOf` clamps to `MAX_BUCKET_INDEX`; all runaway rates
///         collapse into one top bucket and the walk stays bounded.
contract Bug08_DustAumBucketIndexBlowup is Test {
    CuratorRegistry internal reg;
    MembraneToken internal cdt;
    Bug08MockFactory internal factory;
    Bug08MockRevDist internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ENGINE = address(0xE491E);
    address internal constant V1 = address(0xA011);
    address internal constant V2 = address(0xA022);

    /// @dev The `CuratorAllocator` organ, stubbed as a bare EOA. Tracked AUM is
    ///      now written ONLY by `msg.sender == curatorAllocator`, so an EOA
    ///      exercises the whole write policy — and Bug08 is about the BUCKET
    ///      WALK, not about how principal is routed, so a real allocator (and
    ///      the ERC-4626 vault it would need) would add nothing this regression
    ///      measures.
    address internal constant ALLOCATOR = address(0xA110C);

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        reg = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        factory = new Bug08MockFactory();
        revdist = new Bug08MockRevDist();

        factory.setVault(V1, true);
        factory.setVault(V2, true);

        vm.prank(OWNER);
        reg.initialize(address(revdist), address(factory), ENGINE, ALLOCATOR);

        reg.list(V1);
        reg.list(V2);
    }

    /// @dev Seed tracked AUM as the allocator organ — the only caller the
    ///      registry accepts on the ledger.
    function _credit(address vault, uint256 amount) internal {
        vm.prank(ALLOCATOR);
        reg.creditAum(vault, amount);
    }

    /// @dev Instance regression (fails on the bug, fast — pure view math, no
    ///      bucket walk): a dust-AUM vault with one recorded payment must not
    ///      map beyond the top bucket.
    ///
    ///      T3/R15 NOTE: the dust must be 1 wei of TRACKED AUM, not 0. Post-R15
    ///      a zero denominator short-circuits `realizedRate` to 0 (bucket 0), so
    ///      seeding 0 would make this assertion vacuous and stop exercising the
    ///      clamp. 1 wei is the smallest denominator that still produces the
    ///      runaway rate Bug08 is about.
    function test_bucketOf_dustAum_clampedToMaxBucket() public {
        _credit(V1, 1);
        vm.prank(V1);
        reg.recordPayment(V1, 100_000e18);

        assertLe(
            reg.bucketOf(V1),
            reg.MAX_BUCKET_INDEX(),
            "dust-AUM vault escaped the top bucket: index unbounded"
        );
    }

    /// @dev DoS closure: after the dust vault is IN the (clamped) top bucket,
    ///      a second vault's ordinary operation — which triggers the
    ///      min-bucket walk and avoidance-rate refresh — must complete within
    ///      a mainnet-realistic gas budget. Pre-fix this path walks ~1e27
    ///      slots and can never complete on-chain.
    function test_registryOpsBoundedAfterDustPoisoning() public {
        _credit(V1, 1); // dust denominator ⇒ runaway rate (see note above)
        vm.prank(V1);
        reg.recordPayment(V1, 100_000e18);

        // Keep the ordinary vault at the bond-free 100k cap. Scaling its
        // payment by the same factor preserves its realized rate and bucket.
        _credit(V2, 100_000e18);
        uint256 gasBefore = gasleft();
        vm.prank(V2);
        reg.recordPayment(V2, 100e18);
        uint256 used = gasBefore - gasleft();

        assertLt(used, 5_000_000, "post-poisoning registry op exceeds 5M gas");
        assertLe(reg.highestSeenBucket(), reg.MAX_BUCKET_INDEX(), "walk bound unbounded");
    }
}
