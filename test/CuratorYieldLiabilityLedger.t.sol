// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {ICuratorYieldLiabilityLedger} from "../contracts/interfaces/ICuratorYieldLiabilityLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {CuratorYieldLiabilityLedger} from "../contracts/vaults/CuratorYieldLiabilityLedger.sol";

contract LiabilityAsset is ERC20 {
    uint8 private immutable _decimals;

    constructor(uint8 decimals_) ERC20("Liability Asset", "LA") {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract LiabilityLedgerFactoryHarness {
    address public immutable carryLedgerImplementation;
    address public immutable yieldLiabilityLedgerImplementation;

    constructor(address carryImplementation_, address liabilityImplementation_) {
        carryLedgerImplementation = carryImplementation_;
        yieldLiabilityLedgerImplementation = liabilityImplementation_;
    }

    function deployCarry(address vault, address asset, address registry) external returns (CuratorCarryLedger ledger) {
        ledger = CuratorCarryLedger(Clones.clone(carryLedgerImplementation));
        ledger.initialize(vault, asset, registry);
    }

    function deployLiability(address vault, address carry, address authorized, address asset)
        external
        returns (CuratorYieldLiabilityLedger ledger)
    {
        ledger = CuratorYieldLiabilityLedger(Clones.clone(yieldLiabilityLedgerImplementation));
        ledger.initialize(vault, carry, authorized, asset);
    }
}

contract LiabilitySourceHarness {
    address public immutable vault;
    address public immutable factory;
    address public immutable asset;

    constructor(address vault_, address factory_, address asset_) {
        vault = vault_;
        factory = factory_;
        asset = asset_;
    }
}

contract CuratorYieldLiabilityLedgerTest is Test {
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant STRANGER = address(0xBAD);

    LiabilityAsset internal asset;
    CuratorCarryLedger internal carry;
    CuratorYieldLiabilityLedger internal ledger;
    CuratorYieldLiabilityLedger internal liabilityImplementation;
    LiabilityLedgerFactoryHarness internal factory;

    function setUp() public {
        asset = new LiabilityAsset(6);
        CuratorCarryLedger carryImplementation = new CuratorCarryLedger();
        liabilityImplementation = new CuratorYieldLiabilityLedger();
        factory = new LiabilityLedgerFactoryHarness(address(carryImplementation), address(liabilityImplementation));
        carry = factory.deployCarry(address(this), address(asset), address(this));
        ledger = factory.deployLiability(address(this), address(carry), address(this), address(asset));
        carry.recordCurator(ALICE);
    }

    function _recognize(bytes32 key, uint256 amount) internal returns (uint256 liabilityId) {
        ICuratorYieldLiabilityLedger.RecognitionInput[] memory inputs =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](1);
        inputs[0] = ICuratorYieldLiabilityLedger.RecognitionInput(key, amount);
        (liabilityId,,) = ledger.recordRecognitions(ledger.liabilityCount() + 1, inputs, 1);
    }

    function _fund(bytes32 key, uint256 actualDebit) internal {
        ICuratorYieldLiabilityLedger.FundingInput[] memory inputs = new ICuratorYieldLiabilityLedger.FundingInput[](1);
        inputs[0] = ICuratorYieldLiabilityLedger.FundingInput(key, actualDebit);
        ledger.recordFunding(ledger.fundingCount() + 1, inputs, 1);
    }

    function _cancel(bytes32 key, uint256 amount) internal {
        ICuratorYieldLiabilityLedger.CancellationInput[] memory inputs =
            new ICuratorYieldLiabilityLedger.CancellationInput[](1);
        inputs[0] = ICuratorYieldLiabilityLedger.CancellationInput(key, amount);
        ledger.recordCancellations(ledger.cancellationCount() + 1, inputs, 1);
    }

    function test_InitializationBindsCloneFactoryVaultSourceAuthorizedAndAsset() public view {
        assertEq(ledger.factory(), address(factory));
        assertEq(ledger.vault(), address(this));
        assertEq(ledger.carryLedger(), address(carry));
        assertEq(ledger.authorized(), address(this));
        assertEq(ledger.liabilityAsset(), address(asset));
        assertEq(ledger.implementationSelf(), address(liabilityImplementation));
    }

    function test_InitializationAcceptsPredictedVaultAndRejectsCounterfeitProvenance() public {
        address predictedVault = address(0xC0FFEE);
        CuratorCarryLedger predictedCarry = factory.deployCarry(predictedVault, address(asset), address(this));
        CuratorYieldLiabilityLedger predicted =
            factory.deployLiability(predictedVault, address(predictedCarry), address(this), address(asset));
        assertEq(predicted.vault(), predictedVault);

        vm.expectRevert(CuratorYieldLiabilityLedger.DirectImplementationCall.selector);
        liabilityImplementation.initialize(address(this), address(carry), address(this), address(asset));

        CuratorYieldLiabilityLedger bareClone =
            CuratorYieldLiabilityLedger(Clones.clone(address(liabilityImplementation)));
        vm.expectRevert(CuratorYieldLiabilityLedger.UnauthorizedFactory.selector);
        bareClone.initialize(address(this), address(carry), address(this), address(asset));

        LiabilityAsset otherAsset = new LiabilityAsset(77);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorYieldLiabilityLedger.InvalidCarryLedgerAsset.selector, address(otherAsset), address(asset)
            )
        );
        factory.deployLiability(address(this), address(carry), address(this), address(otherAsset));

        LiabilityLedgerFactoryHarness counterfeit =
            new LiabilityLedgerFactoryHarness(factory.carryLedgerImplementation(), address(liabilityImplementation));
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorYieldLiabilityLedger.InvalidCarryLedgerFactory.selector, address(counterfeit), address(factory)
            )
        );
        counterfeit.deployLiability(address(this), address(carry), address(this), address(asset));

        LiabilitySourceHarness wrongVault = new LiabilitySourceHarness(address(1), address(factory), address(asset));
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorYieldLiabilityLedger.InvalidCarryLedgerVault.selector, address(this), address(1)
            )
        );
        factory.deployLiability(address(this), address(wrongVault), address(this), address(asset));
    }

    function test_JournalsExactNativeAmountsAndHasNoCustody() public {
        asset.mint(address(ledger), 77);
        uint256 id = _recognize(keccak256("recognized"), 100);
        _fund(keccak256("actual-debit"), 40);
        _cancel(keccak256("cancel"), 15);

        ICuratorYieldLiabilityLedger.Liability memory facts = ledger.liability(id);
        assertEq(facts.recognizedNative, 100);
        assertEq(ledger.lenderYieldDue(), 45);
        assertEq(asset.balanceOf(address(ledger)), 77, "journaling cannot move donated custody");

        ICuratorYieldLiabilityLedger.FundingRecord memory funding = ledger.fundingRecord(1);
        assertEq(funding.actualDebitNative, 40);
        ICuratorYieldLiabilityLedger.CancellationRecord memory cancellation = ledger.cancellationRecord(1);
        assertEq(cancellation.cancelledNative, 15);
    }

    function test_CancellationOnlyConsumesRecognizedUnfundedLiability() public {
        _recognize(keccak256("cap"), 100);
        _fund(keccak256("paid"), 70);

        ICuratorYieldLiabilityLedger.CancellationInput[] memory inputs =
            new ICuratorYieldLiabilityLedger.CancellationInput[](1);
        inputs[0] = ICuratorYieldLiabilityLedger.CancellationInput(keccak256("too-much"), 31);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorYieldLiabilityLedger.CancellationExceedsLenderYieldDue.selector, uint256(31), uint256(30)
            )
        );
        ledger.recordCancellations(1, inputs, 1);

        _cancel(keccak256("exact-rest"), 30);
        assertEq(ledger.lenderYieldDue(), 0);
        assertEq(ledger.liability(1).recognizedNative, 100, "cancellation never rewrites recognition history");
    }

    function test_CuratorSuccessionAndAbsenceCannotResetVaultLiability() public {
        _recognize(keccak256("vault-level"), 100);
        carry.recordCurator(address(0));
        assertEq(ledger.lenderYieldDue(), 100);
        _fund(keccak256("while-absent"), 25);
        assertEq(ledger.lenderYieldDue(), 75, "settlement remains live without curator");

        carry.recordCurator(BOB);
        assertEq(ledger.lenderYieldDue(), 75);
        _cancel(keccak256("after-succession"), 5);
        assertEq(ledger.lenderYieldDue(), 70);
        assertEq(ledger.vault(), address(this));
    }

    function test_AllMutationsRequireAuthorizedCoordinator() public {
        ICuratorYieldLiabilityLedger.RecognitionInput[] memory recognitions =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](1);
        recognitions[0] = ICuratorYieldLiabilityLedger.RecognitionInput(keccak256("r"), 1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(CuratorYieldLiabilityLedger.NotAuthorized.selector, STRANGER));
        ledger.recordRecognitions(1, recognitions, 1);

        _recognize(keccak256("authorized"), 2);
        ICuratorYieldLiabilityLedger.FundingInput[] memory funding = new ICuratorYieldLiabilityLedger.FundingInput[](1);
        funding[0] = ICuratorYieldLiabilityLedger.FundingInput(keccak256("f"), 1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(CuratorYieldLiabilityLedger.NotAuthorized.selector, STRANGER));
        ledger.recordFunding(1, funding, 1);

        ICuratorYieldLiabilityLedger.CancellationInput[] memory cancellations =
            new ICuratorYieldLiabilityLedger.CancellationInput[](1);
        cancellations[0] = ICuratorYieldLiabilityLedger.CancellationInput(keccak256("c"), 1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(CuratorYieldLiabilityLedger.NotAuthorized.selector, STRANGER));
        ledger.recordCancellations(1, cancellations, 1);
    }

    function test_BoundedEnumerationAndExactCursors() public {
        ICuratorYieldLiabilityLedger.RecognitionInput[] memory page =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](32);
        for (uint256 i; i < page.length; ++i) {
            page[i] = ICuratorYieldLiabilityLedger.RecognitionInput(keccak256(abi.encode("page", i)), i + 1);
        }
        (uint256 first, uint256 processed, uint256 added) = ledger.recordRecognitions(1, page, 32);
        assertEq(first, 1);
        assertEq(processed, 32);
        assertEq(added, 528);

        ICuratorYieldLiabilityLedger.RecognitionInput[] memory tail =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](8);
        for (uint256 i; i < tail.length; ++i) {
            tail[i] = ICuratorYieldLiabilityLedger.RecognitionInput(keccak256(abi.encode("tail", i)), 1);
        }
        ledger.recordRecognitions(33, tail, 8);
        assertEq(ledger.liabilityCount(), 40);
        _fund(keccak256("one-aggregate-debit"), 536);
        assertEq(ledger.lenderYieldDue(), 0, "one debit settles more than 32 recognition facts");
        assertEq(ledger.fundingCount(), 1);

        vm.expectRevert(
            abi.encodeWithSelector(CuratorYieldLiabilityLedger.InvalidLiabilityCursor.selector, uint256(41), uint256(1))
        );
        ledger.recordRecognitions(1, page, 32);
        vm.expectRevert(abi.encodeWithSelector(CuratorYieldLiabilityLedger.InvalidMaxLots.selector, uint256(33)));
        ledger.recordRecognitions(33, page, 33);
    }

    function test_SourceReplayAndFailedBatchRollbackAreAtomic() public {
        bytes32 shared = keccak256("shared");
        ICuratorYieldLiabilityLedger.RecognitionInput[] memory duplicate =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](2);
        duplicate[0] = ICuratorYieldLiabilityLedger.RecognitionInput(shared, 40);
        duplicate[1] = ICuratorYieldLiabilityLedger.RecognitionInput(shared, 60);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorYieldLiabilityLedger.RecognitionSourceAlreadyUsed.selector, shared)
        );
        ledger.recordRecognitions(1, duplicate, 2);
        assertEq(ledger.liabilityCount(), 0);
        assertEq(ledger.lenderYieldDue(), 0);
        assertFalse(ledger.recognitionSourceUsed(shared));

        _recognize(keccak256("one"), 50);
        bytes32 firstFunding = keccak256("first-funding");
        ICuratorYieldLiabilityLedger.FundingInput[] memory funding = new ICuratorYieldLiabilityLedger.FundingInput[](2);
        funding[0] = ICuratorYieldLiabilityLedger.FundingInput(firstFunding, 10);
        funding[1] = ICuratorYieldLiabilityLedger.FundingInput(keccak256("overflow-funding"), 41);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorYieldLiabilityLedger.FundingExceedsLenderYieldDue.selector, uint256(41), uint256(40)
            )
        );
        ledger.recordFunding(1, funding, 2);
        assertEq(ledger.fundingCount(), 0);
        assertEq(ledger.lenderYieldDue(), 50);
        assertFalse(ledger.fundingSourceUsed(firstFunding));

        bytes32 firstCancellation = keccak256("first-cancellation");
        ICuratorYieldLiabilityLedger.CancellationInput[] memory cancellations =
            new ICuratorYieldLiabilityLedger.CancellationInput[](2);
        cancellations[0] = ICuratorYieldLiabilityLedger.CancellationInput(firstCancellation, 20);
        cancellations[1] = ICuratorYieldLiabilityLedger.CancellationInput(keccak256("overflow-cancellation"), 31);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorYieldLiabilityLedger.CancellationExceedsLenderYieldDue.selector, uint256(31), uint256(30)
            )
        );
        ledger.recordCancellations(1, cancellations, 2);
        assertEq(ledger.cancellationCount(), 0);
        assertEq(ledger.lenderYieldDue(), 50);
        assertFalse(ledger.cancellationSourceUsed(firstCancellation));
    }

    function test_RecognitionFundingAndCancellationSourcesCannotReplay() public {
        bytes32 recognitionKey = keccak256("permanent-recognition");
        _recognize(recognitionKey, 3);
        ICuratorYieldLiabilityLedger.RecognitionInput[] memory recognition =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](1);
        recognition[0] = ICuratorYieldLiabilityLedger.RecognitionInput(recognitionKey, 3);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorYieldLiabilityLedger.RecognitionSourceAlreadyUsed.selector, recognitionKey)
        );
        ledger.recordRecognitions(2, recognition, 1);

        bytes32 fundingKey = keccak256("permanent-funding");
        _fund(fundingKey, 1);
        ICuratorYieldLiabilityLedger.FundingInput[] memory funding = new ICuratorYieldLiabilityLedger.FundingInput[](1);
        funding[0] = ICuratorYieldLiabilityLedger.FundingInput(fundingKey, 1);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorYieldLiabilityLedger.FundingSourceAlreadyUsed.selector, fundingKey)
        );
        ledger.recordFunding(2, funding, 1);

        bytes32 cancellationKey = keccak256("permanent-cancellation");
        _cancel(cancellationKey, 1);
        ICuratorYieldLiabilityLedger.CancellationInput[] memory cancellation =
            new ICuratorYieldLiabilityLedger.CancellationInput[](1);
        cancellation[0] = ICuratorYieldLiabilityLedger.CancellationInput(cancellationKey, 1);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorYieldLiabilityLedger.CancellationSourceAlreadyUsed.selector, cancellationKey)
        );
        ledger.recordCancellations(2, cancellation, 1);

        assertEq(ledger.lenderYieldDue(), 1);
        assertEq(ledger.liabilityCount(), 1);
        assertEq(ledger.fundingCount(), 1);
        assertEq(ledger.cancellationCount(), 1);
    }

    function test_MaxDebtCanClearAndLaterRecognizeAgainWithoutLifetimeOverflow() public {
        _recognize(keccak256("saturated"), type(uint256).max);
        assertEq(ledger.lenderYieldDue(), type(uint256).max);
        _fund(keccak256("clear-max"), type(uint256).max);
        assertEq(ledger.lenderYieldDue(), 0);
        _recognize(keccak256("later-cycle"), 1);
        assertEq(ledger.lenderYieldDue(), 1);
        assertEq(ledger.liabilityCount(), 2);
        assertEq(ledger.fundingCount(), 1);
    }

    function test_CurrentOutstandingOverflowRollsBackSourceAndRecord() public {
        _recognize(keccak256("max"), type(uint256).max);
        bytes32 overflowKey = keccak256("overflow");
        ICuratorYieldLiabilityLedger.RecognitionInput[] memory next =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](1);
        next[0] = ICuratorYieldLiabilityLedger.RecognitionInput(overflowKey, 1);
        vm.expectRevert(stdError.arithmeticError);
        ledger.recordRecognitions(2, next, 1);
        assertEq(ledger.lenderYieldDue(), type(uint256).max);
        assertEq(ledger.liabilityCount(), 1);
        assertFalse(ledger.recognitionSourceUsed(overflowKey));
    }

    function testFuzz_ConservationAcrossFundingAndCancellation(uint128 dueRaw, uint128 fundedRaw, uint128 cancelRaw)
        public
    {
        uint256 due = bound(uint256(dueRaw), 1, type(uint128).max);
        uint256 funded = bound(uint256(fundedRaw), 0, due);
        uint256 cancelled = bound(uint256(cancelRaw), 0, due - funded);
        _recognize(keccak256(abi.encode("fuzz-due", due)), due);
        if (funded != 0) _fund(keccak256(abi.encode("fuzz-fund", funded)), funded);
        if (cancelled != 0) _cancel(keccak256(abi.encode("fuzz-cancel", cancelled)), cancelled);

        assertEq(ledger.lenderYieldDue(), due - funded - cancelled);
    }
}
