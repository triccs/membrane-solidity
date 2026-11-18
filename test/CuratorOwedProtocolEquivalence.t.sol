// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICuratorYieldLiabilityLedger} from "../contracts/interfaces/ICuratorYieldLiabilityLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {CuratorYieldLiabilityLedger} from "../contracts/vaults/CuratorYieldLiabilityLedger.sol";

/// @dev OP1 CHARACTERIZATION ONLY. The amount journal remains dormant and has
///      no production CuratorVault/Registry caller. This suite independently
///      models the current production allowance, gain cap, native conversion,
///      high-water mark, funding debit, and NAV behavior before
///      presenting exact recognized native amounts to the replacement journal.
contract OP1Asset is ERC20 {
    uint8 private immutable _nativeDecimals;

    constructor(uint8 decimals_) ERC20("OP1 Asset", "OP1") {
        _nativeDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _nativeDecimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract OP1PhysicalHolder {
    function debit(OP1Asset asset, address recipient, uint256 requestedNative)
        external
        returns (uint256 actualDebitNative)
    {
        uint256 beforeBalance = asset.balanceOf(address(this));
        require(asset.transfer(recipient, requestedNative), "transfer failed");
        actualDebitNative = beforeBalance - asset.balanceOf(address(this));
    }
}

contract OP1Factory {
    address public immutable carryLedgerImplementation;
    address public immutable yieldLiabilityLedgerImplementation;

    constructor(address carryImplementation_, address liabilityImplementation_) {
        carryLedgerImplementation = carryImplementation_;
        yieldLiabilityLedgerImplementation = liabilityImplementation_;
    }

    function deployCarry(address vault, address asset, address registry) external returns (CuratorCarryLedger carry) {
        carry = CuratorCarryLedger(Clones.clone(carryLedgerImplementation));
        carry.initialize(vault, asset, registry);
    }

    function deployLiability(address vault, address carry, address authorized, address asset)
        external
        returns (CuratorYieldLiabilityLedger ledger)
    {
        ledger = CuratorYieldLiabilityLedger(Clones.clone(yieldLiabilityLedgerImplementation));
        ledger.initialize(vault, carry, authorized, asset);
    }
}

/// @dev Independent state model of CuratorRegistry._previewAprAllowance plus
///      CuratorVault.settleProtocolPayment's protocol-obligation portion.
///      It never reads a CuratorYieldLiabilityLedger result.
contract OP1LegacyProductionModel {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant DENOMINATOR = WAD * 365 days;

    uint8 public immutable nativeDecimals;
    uint256 public declaredRate;
    uint256 public trackedAum;
    uint256 public allowanceCanonical;
    uint256 public allowanceRemainder;
    uint64 public lastAllowanceCheckpoint;
    uint256 public lastSettledAssets;
    uint256 public owedProtocol;

    struct Settlement {
        uint256 gainNative;
        uint256 recognizedNative;
        uint256 actualDebitNative;
        uint256 grossAfterNative;
        uint256 shareholderNavAfterNative;
    }

    constructor(uint8 decimals_, uint64 start, uint256 rate, uint256 aum, uint256 baselineNative) {
        require(decimals_ <= 77, "decimals");
        nativeDecimals = decimals_;
        lastAllowanceCheckpoint = start;
        declaredRate = rate;
        trackedAum = aum;
        lastSettledAssets = baselineNative;
    }

    function checkpoint(uint64 now64) public returns (uint256) {
        if (allowanceCanonical == type(uint256).max || now64 == lastAllowanceCheckpoint) {
            return allowanceCanonical;
        }
        uint256 dt = uint256(now64 - lastAllowanceCheckpoint);
        lastAllowanceCheckpoint = now64;
        if (declaredRate == 0 || trackedAum == 0) return allowanceCanonical;

        uint256 high;
        uint256 rate = declaredRate;
        uint256 aum = trackedAum;
        assembly ("memory-safe") {
            let mm := mulmod(rate, aum, not(0))
            let low := mul(rate, aum)
            high := sub(sub(mm, low), lt(mm, low))
        }
        if (high >= DENOMINATOR) return _saturate();
        uint256 q = Math.mulDiv(rate, aum, DENOMINATOR);
        uint256 r = mulmod(rate, aum, DENOMINATOR);
        if (q != 0 && dt > (type(uint256).max - allowanceCanonical) / q) return _saturate();
        uint256 remainderTotal = r * dt + allowanceRemainder;
        uint256 integerAdd = q * dt;
        uint256 fractionalAdd = remainderTotal / DENOMINATOR;
        uint256 room = type(uint256).max - allowanceCanonical;
        if (integerAdd > room || fractionalAdd > room - integerAdd) return _saturate();
        allowanceCanonical += integerAdd + fractionalAdd;
        allowanceRemainder = remainderTotal % DENOMINATOR;
        return allowanceCanonical;
    }

    function setRate(uint64 now64, uint256 nextRate) external {
        checkpoint(now64);
        declaredRate = nextRate;
    }

    function setAum(uint64 now64, uint256 nextAum) external {
        checkpoint(now64);
        trackedAum = nextAum;
    }

    function settle(uint64 now64, uint256 grossNative, uint256 actualDebitNative)
        external
        returns (Settlement memory result)
    {
        checkpoint(now64);
        uint256 visibleBefore = shareholderNav(grossNative);
        result.gainNative = visibleBefore > lastSettledAssets ? visibleBefore - lastSettledAssets : 0;
        result.recognizedNative = _min(_fromCanonicalFloor(allowanceCanonical), result.gainNative);
        uint256 consumedCanonical = _toCanonicalFloor(result.recognizedNative);
        allowanceCanonical -= consumedCanonical;

        uint256 dueNative = owedProtocol + result.recognizedNative;
        require(actualDebitNative <= dueNative, "debit exceeds due");
        result.actualDebitNative = actualDebitNative;
        owedProtocol = dueNative - actualDebitNative;
        result.grossAfterNative = grossNative - actualDebitNative;
        result.shareholderNavAfterNative = shareholderNav(result.grossAfterNative);
        if (result.gainNative != 0) lastSettledAssets = result.shareholderNavAfterNative;
    }

    function shareholderNav(uint256 grossNative) public view returns (uint256) {
        return grossNative > owedProtocol ? grossNative - owedProtocol : 0;
    }

    function _fromCanonicalFloor(uint256 canonical) private view returns (uint256) {
        if (nativeDecimals == 18) return canonical;
        if (nativeDecimals < 18) return canonical / (10 ** uint256(18 - nativeDecimals));
        return canonical * (10 ** uint256(nativeDecimals - 18));
    }

    function _toCanonicalFloor(uint256 nativeAmount) private view returns (uint256) {
        if (nativeDecimals == 18) return nativeAmount;
        if (nativeDecimals < 18) return nativeAmount * (10 ** uint256(18 - nativeDecimals));
        return nativeAmount / (10 ** uint256(nativeDecimals - 18));
    }

    function _saturate() private returns (uint256) {
        allowanceCanonical = type(uint256).max;
        allowanceRemainder = 0;
        return allowanceCanonical;
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}

contract CuratorOwedProtocolEquivalenceTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;
    address internal constant ALICE = address(0xA11CE);

    OP1Factory internal factory;

    function setUp() public {
        factory = new OP1Factory(address(new CuratorCarryLedger()), address(new CuratorYieldLiabilityLedger()));
    }

    function _deploy(uint8 decimals_) internal returns (CuratorCarryLedger carry, CuratorYieldLiabilityLedger ledger) {
        (, carry, ledger) = _deployWithAsset(decimals_);
    }

    function _deployWithAsset(uint8 decimals_)
        internal
        returns (OP1Asset asset, CuratorCarryLedger carry, CuratorYieldLiabilityLedger ledger)
    {
        asset = new OP1Asset(decimals_);
        carry = factory.deployCarry(address(this), address(asset), address(this));
        ledger = factory.deployLiability(address(this), address(carry), address(this), address(asset));
        carry.recordCurator(ALICE);
    }

    function _recognize(CuratorYieldLiabilityLedger ledger, bytes32 key, uint256 amount)
        internal
        returns (uint256 liabilityId)
    {
        ICuratorYieldLiabilityLedger.RecognitionInput[] memory inputs =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](1);
        inputs[0] = ICuratorYieldLiabilityLedger.RecognitionInput(key, amount);
        (liabilityId,,) = ledger.recordRecognitions(ledger.liabilityCount() + 1, inputs, 1);
    }

    function _fund(CuratorYieldLiabilityLedger ledger, bytes32 key, uint256 actualDebit) internal {
        ICuratorYieldLiabilityLedger.FundingInput[] memory inputs = new ICuratorYieldLiabilityLedger.FundingInput[](1);
        inputs[0] = ICuratorYieldLiabilityLedger.FundingInput(key, actualDebit);
        ledger.recordFunding(ledger.fundingCount() + 1, inputs, 1);
    }

    function _ledgerNav(CuratorYieldLiabilityLedger ledger, uint256 grossNative) internal view returns (uint256) {
        uint256 due = ledger.lenderYieldDue();
        return grossNative > due ? grossNative - due : 0;
    }

    function _assertEquivalent(CuratorYieldLiabilityLedger ledger, OP1LegacyProductionModel legacy) internal view {
        assertEq(ledger.lenderYieldDue(), legacy.owedProtocol());
    }

    function test_IndependentLegacyMathAppliesGainCapBeforeJournalRecognition() public {
        (, CuratorYieldLiabilityLedger ledger) = _deploy(6);
        OP1LegacyProductionModel legacy = new OP1LegacyProductionModel(6, 100, 1e18, 1000e18, 1000e6);
        OP1LegacyProductionModel.Settlement memory result = legacy.settle(uint64(100 + YEAR), 1100e6, 25e6);
        assertEq(result.gainNative, 100e6);
        assertEq(result.recognizedNative, 100e6, "allowance is gain-capped");

        _recognize(ledger, keccak256("gain-cap"), result.recognizedNative);
        _fund(ledger, keccak256("gain-cap-debit"), result.actualDebitNative);
        _assertEquivalent(ledger, legacy);
        assertEq(ledger.lenderYieldDue(), 75e6);
    }

    function test_NativeFloorRoundingCarriesAllowanceAndSameTimestampDoesNotAccrue() public {
        (, CuratorYieldLiabilityLedger ledger) = _deploy(6);
        uint256 aum = YEAR * (1e12 - 1);
        OP1LegacyProductionModel legacy = new OP1LegacyProductionModel(6, 100, WAD, aum, 0);

        OP1LegacyProductionModel.Settlement memory first = legacy.settle(101, 10e6, 0);
        assertEq(first.recognizedNative, 0, "sub-native allowance stays carried");
        assertEq(legacy.allowanceCanonical(), 1e12 - 1);
        OP1LegacyProductionModel.Settlement memory sameTimestamp = legacy.settle(101, 10e6, 0);
        assertEq(sameTimestamp.recognizedNative, 0);
        assertEq(legacy.allowanceCanonical(), 1e12 - 1, "same timestamp adds no allowance");

        OP1LegacyProductionModel.Settlement memory carried = legacy.settle(102, 10e6 + 1, 0);
        assertEq(carried.recognizedNative, 1, "prior canonical dust funds one native atom later");
        uint256 id = _recognize(ledger, keccak256("native-carry"), carried.recognizedNative);
        assertEq(ledger.liability(id).recognizedNative, 1);
        _assertEquivalent(ledger, legacy);
    }

    function test_ZeroDecimalNativeConversionIsProductionFaithful() public {
        (, CuratorYieldLiabilityLedger ledger) = _deploy(0);
        OP1LegacyProductionModel legacy = new OP1LegacyProductionModel(0, 100, WAD, YEAR * WAD, 0);
        OP1LegacyProductionModel.Settlement memory result = legacy.settle(101, 1, 0);
        assertEq(result.recognizedNative, 1, "1e18 canonical atoms become one d0 native atom");
        _recognize(ledger, keccak256("d0-recognition"), result.recognizedNative);
        _assertEquivalent(ledger, legacy);
    }

    function testFuzz_EverySupportedNativeDecimalUsesTheSameExactAmountJournal(uint8 decimalsRaw) public {
        uint8 decimals_ = uint8(bound(uint256(decimalsRaw), 0, 77));
        (, CuratorYieldLiabilityLedger ledger) = _deploy(decimals_);
        OP1LegacyProductionModel legacy = new OP1LegacyProductionModel(decimals_, 100, WAD, YEAR * WAD, 0);

        uint256 grossNative = decimals_ <= 18 ? 1 : 10 ** uint256(decimals_ - 18);
        OP1LegacyProductionModel.Settlement memory result = legacy.settle(101, grossNative, 0);
        assertEq(result.recognizedNative, grossNative, "native decimal boundary changes recognized amount");

        _recognize(ledger, keccak256(abi.encode("all-decimals", decimals_)), result.recognizedNative);
        _assertEquivalent(ledger, legacy);
    }

    function test_Above18DecimalNativeConversionIsProductionFaithful() public {
        (, CuratorYieldLiabilityLedger ledger) = _deploy(77);
        OP1LegacyProductionModel legacy = new OP1LegacyProductionModel(77, 100, WAD, YEAR, 0);
        uint256 nativeScale = 1e59;
        OP1LegacyProductionModel.Settlement memory result = legacy.settle(101, 2 * nativeScale, nativeScale / 4);
        assertEq(result.recognizedNative, nativeScale, "one canonical atom becomes 1e59 d77 native atoms");

        _recognize(ledger, keccak256("d77-recognition"), result.recognizedNative);
        _fund(ledger, keccak256("d77-exact-debit"), result.actualDebitNative);
        _assertEquivalent(ledger, legacy);
        assertEq(ledger.lenderYieldDue(), nativeScale - nativeScale / 4);
    }

    function test_UnusedAllowanceCarriesForwardWithoutDoubleAccrual() public {
        (, CuratorYieldLiabilityLedger ledger) = _deploy(18);
        OP1LegacyProductionModel legacy = new OP1LegacyProductionModel(18, 100, WAD, 10e18, 100e18);
        OP1LegacyProductionModel.Settlement memory noGain = legacy.settle(uint64(100 + YEAR), 100e18, 0);
        assertEq(noGain.recognizedNative, 0);
        assertEq(legacy.allowanceCanonical(), 10e18);

        OP1LegacyProductionModel.Settlement memory gain = legacy.settle(uint64(100 + YEAR), 106e18, 0);
        assertEq(gain.recognizedNative, 6e18, "same-timestamp gain uses carried allowance");
        uint256 id = _recognize(ledger, keccak256("carried-window"), gain.recognizedNative);
        _assertEquivalent(ledger, legacy);

        OP1LegacyProductionModel.Settlement memory repeated = legacy.settle(uint64(100 + YEAR), 106e18, 0);
        assertEq(repeated.gainNative, 0);
        assertEq(repeated.recognizedNative, 0, "same settled gain cannot accrue twice");
        assertEq(ledger.liabilityCount(), 1);
        assertEq(ledger.liability(id).recognizedNative, 6e18);
        _assertEquivalent(ledger, legacy);
    }

    function test_ExactPhysicalDebitPreservesShareholderNav() public {
        (OP1Asset asset,, CuratorYieldLiabilityLedger ledger) = _deployWithAsset(18);
        OP1PhysicalHolder holder = new OP1PhysicalHolder();
        asset.mint(address(holder), 1100e18);
        uint256 physicalBefore = asset.balanceOf(address(holder));
        uint256 actualDebitNative = holder.debit(asset, address(0xFEE), 40e18);
        uint256 physicalAfter = asset.balanceOf(address(holder));
        assertEq(actualDebitNative, physicalBefore - physicalAfter);
        assertEq(actualDebitNative, 40e18);

        OP1LegacyProductionModel legacy = new OP1LegacyProductionModel(18, 100, WAD, 100e18, 1000e18);
        OP1LegacyProductionModel.Settlement memory result =
            legacy.settle(uint64(100 + YEAR), physicalBefore, actualDebitNative);
        _recognize(ledger, keccak256("nav-recognition"), result.recognizedNative);
        _fund(ledger, keccak256("nav-actual-debit"), actualDebitNative);

        assertEq(result.grossAfterNative, physicalAfter);
        assertEq(result.shareholderNavAfterNative, 1000e18);
        assertEq(_ledgerNav(ledger, result.grossAfterNative), legacy.shareholderNav(result.grossAfterNative));
        assertEq(_ledgerNav(ledger, result.grossAfterNative), 1000e18, "assets and senior debt fall equally");
        _assertEquivalent(ledger, legacy);
    }

    function test_AllowanceSaturationStillRecognizesOnlyExactGain() public {
        (, CuratorYieldLiabilityLedger ledger) = _deploy(18);
        OP1LegacyProductionModel legacy =
            new OP1LegacyProductionModel(18, 100, type(uint256).max, type(uint256).max, 1000);
        OP1LegacyProductionModel.Settlement memory first = legacy.settle(101, 1017, 7);
        assertEq(first.recognizedNative, 17);
        assertEq(legacy.allowanceCanonical(), type(uint256).max - 17);
        _recognize(ledger, keccak256("saturated-first"), first.recognizedNative);
        _fund(ledger, keccak256("saturated-first-debit"), first.actualDebitNative);

        OP1LegacyProductionModel.Settlement memory second = legacy.settle(101, 1023, 10);
        assertEq(second.recognizedNative, 13, "saturated allowance remains gain-capped");
        uint256 secondId = _recognize(ledger, keccak256("saturated-second"), second.recognizedNative);
        _fund(ledger, keccak256("saturated-aggregate-debit"), 10);
        assertEq(secondId, 2);
        _assertEquivalent(ledger, legacy);
    }

    function test_ReplayAndFailedBatchRollbackCannotDoubleRecognizeOrFund() public {
        (, CuratorYieldLiabilityLedger ledger) = _deploy(18);
        OP1LegacyProductionModel legacy = new OP1LegacyProductionModel(18, 100, WAD, 50e18, 0);
        OP1LegacyProductionModel.Settlement memory result = legacy.settle(uint64(100 + YEAR), 50e18, 0);
        bytes32 recognitionKey = keccak256("exact-cycle");
        _recognize(ledger, recognitionKey, result.recognizedNative);

        ICuratorYieldLiabilityLedger.RecognitionInput[] memory replay =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](1);
        replay[0] = ICuratorYieldLiabilityLedger.RecognitionInput(recognitionKey, result.recognizedNative);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorYieldLiabilityLedger.RecognitionSourceAlreadyUsed.selector, recognitionKey)
        );
        ledger.recordRecognitions(2, replay, 1);

        ICuratorYieldLiabilityLedger.FundingInput[] memory malformed =
            new ICuratorYieldLiabilityLedger.FundingInput[](2);
        bytes32 firstKey = keccak256("first-debit");
        malformed[0] = ICuratorYieldLiabilityLedger.FundingInput(firstKey, 10e18);
        malformed[1] = ICuratorYieldLiabilityLedger.FundingInput(keccak256("excess-debit"), 41e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorYieldLiabilityLedger.FundingExceedsLenderYieldDue.selector, uint256(41e18), uint256(40e18)
            )
        );
        ledger.recordFunding(1, malformed, 2);
        assertEq(ledger.lenderYieldDue(), 50e18);
        assertFalse(ledger.fundingSourceUsed(firstKey));
        _assertEquivalent(ledger, legacy);
    }
}
