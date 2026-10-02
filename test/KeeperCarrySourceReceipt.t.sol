// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {KeeperCarrySourceReceipt} from "../contracts/lib/KeeperCarrySourceReceipt.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";

contract KeeperCarryAsset is ERC20 {
    constructor() ERC20("Non-paired Carry asset", "RAW") {}
}

contract KeeperPairedAsset is ERC20 {
    constructor() ERC20("Paired settlement asset", "PAIR") {}
}

contract KeeperCarryCloneFactory {
    address public immutable carryLedgerImplementation;

    constructor(address implementation_) {
        carryLedgerImplementation = implementation_;
    }

    function deploy(address vault, address asset, address registry) external returns (CuratorCarryLedger ledger) {
        ledger = CuratorCarryLedger(Clones.clone(carryLedgerImplementation));
        ledger.initialize(vault, asset, registry);
    }
}

contract KeeperCarrySourceReceiptHarness {
    address public immutable trustedCarry;

    constructor(address trustedCarry_) {
        trustedCarry = trustedCarry_;
    }

    function verify(
        ICuratorCarryLedger carry,
        address expectedVault,
        uint256 lotIndex,
        ICuratorCarryLedger.WithdrawalReceipt calldata receipt
    ) external view returns (KeeperCarrySourceReceipt.SourceFact memory) {
        return KeeperCarrySourceReceipt.verify(carry, trustedCarry, expectedVault, lotIndex, receipt);
    }
}

contract KeeperCarrySourceReceiptTest is Test {
    address internal constant VENUE_A = address(0xBEE1);
    address internal constant VENUE_B = address(0xBEE2);

    KeeperCarryCloneFactory internal factory;
    KeeperCarryAsset internal asset;
    CuratorCarryLedger internal carry;
    KeeperCarrySourceReceiptHarness internal verifier;

    function setUp() public {
        vm.warp(100);
        factory = new KeeperCarryCloneFactory(address(new CuratorCarryLedger()));
        asset = new KeeperCarryAsset();
        carry = factory.deploy(address(this), address(asset), address(this));
        verifier = new KeeperCarrySourceReceiptHarness(address(carry));
    }

    function test_PartialYieldUsesExactReceiptAndStableK2Identity() public {
        carry.recordVenueSupply(VENUE_A, 100, 0, 3, 100);
        carry.recordVenueWithdrawal(VENUE_A, 40, 3, 1, 100);
        ICuratorCarryLedger.WithdrawalReceipt memory receipt = _receipt(VENUE_A, 3, 1, 100, 33, 40, 7);

        assertEq(carry.rawObservationLotCount(), 1);
        KeeperCarrySourceReceipt.SourceFact memory first = _verify(carry, 0, receipt);
        KeeperCarrySourceReceipt.SourceFact memory replay = _verify(carry, 0, receipt);
        ICuratorCarryLedger.RawObservationLot memory lot = carry.rawObservationLotAt(0);
        bytes32 coordinates = keccak256(abi.encode(address(carry), uint64(0), uint32(0), lot.receiptHash));
        assertEq(first.lotId, keccak256(abi.encode(keccak256("membrane.k2.carry.source-lot.v1"), coordinates)));
        assertEq(first.recognitionId, keccak256(abi.encode(keccak256("membrane.k2.carry.recognition.v1"), coordinates)));
        assertEq(replay.lotId, first.lotId);
        assertEq(replay.recognitionId, first.recognitionId);
        assertEq(first.venue, VENUE_A);
        assertEq(first.asset, address(asset));
        assertEq(first.grossYieldNative, 7);
        assertEq(first.observedAt, 100);
        assertTrue(carry.verifyRawObservationLot(0, receipt));
    }

    function test_DonatedClaimsExcludeTheirValueFromPositiveSourceYield() public {
        carry.recordVenueSupply(VENUE_A, 100, 0, 100, 100);
        // 100 donated units retire first; the remaining 50 authenticated units yield 10.
        carry.recordVenueWithdrawal(VENUE_A, 180, 200, 150, 100);
        ICuratorCarryLedger.WithdrawalReceipt memory receipt = _receipt(VENUE_A, 200, 150, 100, 50, 60, 10);
        receipt.donatedReceived = 120;
        assertTrue(carry.verifyRawObservationLot(0, receipt));
        KeeperCarrySourceReceipt.SourceFact memory fact = _verify(carry, 0, receipt);
        assertEq(fact.grossYieldNative, 10);
        assertEq(fact.asset, address(asset));
        assertEq(fact.venue, VENUE_A);
    }

    function test_SourceFactReportsCarryDenominationWhenPairedAssetDiffers() public {
        KeeperPairedAsset pairedAsset = new KeeperPairedAsset();
        carry.recordVenueSupply(VENUE_A, 100, 0, 100, 100);
        carry.recordVenueWithdrawal(VENUE_A, 110, 100, 100, 100);
        ICuratorCarryLedger.WithdrawalReceipt memory receipt = _receipt(VENUE_A, 100, 100, 100, 100, 110, 10);

        KeeperCarrySourceReceipt.SourceFact memory fact = _verify(carry, 0, receipt);
        assertEq(fact.asset, carry.asset());
        assertEq(fact.asset, address(asset));
        assertTrue(fact.asset != address(pairedAsset));
        assertEq(fact.grossYieldNative, 10); // No conversion to paired units or fee allowance.
    }

    function test_BatchEntriesGetDistinctCoordinatesAndExactLotIndices() public {
        carry.recordVenueSupply(VENUE_A, 100, 0, 100, 100);
        carry.recordVenueSupply(VENUE_B, 100, 0, 100, 100);
        ICuratorCarryLedger.WithdrawalFact[] memory input = new ICuratorCarryLedger.WithdrawalFact[](2);
        input[0] = ICuratorCarryLedger.WithdrawalFact(VENUE_A, 110, 100, 100, 100);
        input[1] = ICuratorCarryLedger.WithdrawalFact(VENUE_B, 120, 100, 100, 100);
        carry.recordVenueWithdrawalBatch(input);
        ICuratorCarryLedger.WithdrawalReceipt memory firstReceipt = _receipt(VENUE_A, 100, 100, 100, 100, 110, 10);
        ICuratorCarryLedger.WithdrawalReceipt memory secondReceipt = _receipt(VENUE_B, 100, 100, 100, 100, 120, 20);
        KeeperCarrySourceReceipt.SourceFact memory first = _verify(carry, 0, firstReceipt);
        KeeperCarrySourceReceipt.SourceFact memory second = _verify(carry, 1, secondReceipt);
        assertEq(carry.rawObservationLotCount(), 2);
        assertEq(carry.rawObservationLotAt(0).batchEntryIndex, 0);
        assertEq(carry.rawObservationLotAt(1).batchEntryIndex, 1);
        assertTrue(first.lotId != second.lotId);
        assertTrue(first.recognitionId != second.recognitionId);
        assertEq(first.grossYieldNative, 10);
        assertEq(second.grossYieldNative, 20);
        assertEq(first.asset, address(asset));
        assertEq(second.asset, address(asset));

        vm.expectRevert(
            abi.encodeWithSelector(KeeperCarrySourceReceipt.InvalidRawObservationLot.selector, address(carry), 1)
        );
        verifier.verify(carry, address(this), 1, firstReceipt);
        vm.expectRevert(
            abi.encodeWithSelector(KeeperCarrySourceReceipt.InvalidRawObservationLot.selector, address(carry), 0)
        );
        verifier.verify(carry, address(this), 0, secondReceipt);

        secondReceipt.globalShareSeconds = 1; // Even an allocation-field change breaks the full preimage.
        vm.expectRevert(
            abi.encodeWithSelector(KeeperCarrySourceReceipt.InvalidRawObservationLot.selector, address(carry), 1)
        );
        verifier.verify(carry, address(this), 1, secondReceipt);
    }

    function test_WrongVaultCarryAndReplayAcrossCarryAddressesAreRejectedOrSeparated() public {
        carry.recordVenueSupply(VENUE_A, 100, 0, 100, 100);
        carry.recordVenueWithdrawal(VENUE_A, 110, 100, 100, 100);
        ICuratorCarryLedger.WithdrawalReceipt memory receipt = _receipt(VENUE_A, 100, 100, 100, 100, 110, 10);
        vm.expectRevert(
            abi.encodeWithSelector(KeeperCarrySourceReceipt.WrongCarryVault.selector, address(this), address(0xBAD))
        );
        verifier.verify(carry, address(0xBAD), 0, receipt);

        CuratorCarryLedger other = factory.deploy(address(this), address(asset), address(this));
        vm.expectRevert(
            abi.encodeWithSelector(KeeperCarrySourceReceipt.WrongCarryAddress.selector, address(other), address(carry))
        );
        verifier.verify(other, address(this), 0, receipt);

        other.recordVenueSupply(VENUE_A, 100, 0, 100, 100);
        other.recordVenueWithdrawal(VENUE_A, 110, 100, 100, 100);
        KeeperCarrySourceReceipt.SourceFact memory original = _verify(carry, 0, receipt);
        KeeperCarrySourceReceiptHarness otherVerifier = new KeeperCarrySourceReceiptHarness(address(other));
        KeeperCarrySourceReceipt.SourceFact memory duplicate = otherVerifier.verify(other, address(this), 0, receipt);
        assertTrue(original.lotId != duplicate.lotId);
        assertTrue(original.recognitionId != duplicate.recognitionId);
    }

    function test_ZeroYieldHasNoRawObservationLot() public {
        carry.recordVenueSupply(VENUE_A, 100, 0, 100, 100);
        carry.recordVenueWithdrawal(VENUE_A, 100, 100, 100, 100);
        ICuratorCarryLedger.WithdrawalReceipt memory receipt = _receipt(VENUE_A, 100, 100, 100, 100, 100, 0);
        assertEq(carry.rawObservationLotCount(), 0);
        vm.expectRevert(
            abi.encodeWithSelector(KeeperCarrySourceReceipt.InvalidRawObservationLot.selector, address(carry), 0)
        );
        verifier.verify(carry, address(this), 0, receipt);
    }

    function _verify(CuratorCarryLedger target, uint256 index, ICuratorCarryLedger.WithdrawalReceipt memory receipt)
        internal
        view
        returns (KeeperCarrySourceReceipt.SourceFact memory)
    {
        return verifier.verify(target, address(this), index, receipt);
    }

    function _receipt(
        address venue,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        uint256 basisBefore,
        uint256 retiredBasis,
        uint256 authenticatedReceived,
        uint256 realizedYield
    ) internal pure returns (ICuratorCarryLedger.WithdrawalReceipt memory receipt) {
        receipt = ICuratorCarryLedger.WithdrawalReceipt({
            venue: venue,
            observationFrom: 100,
            observedAt: 100,
            claimUnitsBefore: claimUnitsBefore,
            claimUnitsBurned: claimUnitsBurned,
            basisBeforeNative: basisBefore,
            retiredBasis: retiredBasis,
            basisAfterNative: basisBefore - retiredBasis,
            authenticatedReceived: authenticatedReceived,
            donatedReceived: 0,
            roundingUnclassified: 0,
            principalRecovery: retiredBasis,
            realizedYield: realizedYield,
            realizedLoss: 0,
            globalShareSeconds: 0,
            venueBasisSeconds: 0
        });
    }
}
