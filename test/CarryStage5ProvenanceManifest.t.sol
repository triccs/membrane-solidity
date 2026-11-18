// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {ICarryStage5ProvenanceManifest} from "../contracts/interfaces/ICarryStage5ProvenanceManifest.sol";
import {CarryStage5ProvenanceManifest} from "../contracts/vaults/CarryStage5ProvenanceManifest.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {PendingUserYieldLedger} from "../contracts/vaults/PendingUserYieldLedger.sol";
import {CuratorYieldLiabilityLedger} from "../contracts/vaults/CuratorYieldLiabilityLedger.sol";
import {KeeperExecutionReserveLedger} from "../contracts/vaults/KeeperExecutionReserveLedger.sol";
import {LenderYieldAllocationLedger} from "../contracts/vaults/LenderYieldAllocationLedger.sol";
import {PairedRevenueCreditLedger} from "../contracts/vaults/PairedRevenueCreditLedger.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";

contract Stage5Asset {
    uint8 public immutable decimals;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }
}

contract Stage5Vault {
    address public asset;
    address public registry;
    address public drawTracker;

    constructor(address asset_, address registry_, address drawTracker_) {
        asset = asset_;
        registry = registry_;
        drawTracker = drawTracker_;
    }

    function setAsset(address next) external {
        asset = next;
    }

    function setRegistry(address next) external {
        registry = next;
    }
}

contract Stage5Transmuter {
    address public sacrificeLedger;
    address public pairedAsset;

    function setSacrificeLedger(address next) external {
        sacrificeLedger = next;
    }

    function setPairedAsset(address next) external {
        pairedAsset = next;
    }
}

contract Stage5History {
    address public transmuter;

    function setTransmuter(address next) external {
        transmuter = next;
    }
}

contract Stage5Registry {
    address public vaultFactory;
    address public transmuter;

    constructor(address vaultFactory_, address transmuter_) {
        vaultFactory = vaultFactory_;
        transmuter = transmuter_;
    }

    function setVaultFactory(address next) external {
        vaultFactory = next;
    }

    function setTransmuter(address next) external {
        transmuter = next;
    }
}

contract Stage5Authority {}

contract Stage5CreditFactory {
    address public pairedRevenueCreditLedgerImplementation;

    constructor(address implementation_) {
        pairedRevenueCreditLedgerImplementation = implementation_;
    }

    function setImplementation(address next) external {
        pairedRevenueCreditLedgerImplementation = next;
    }

    function deploy(address authority_) external returns (address clone) {
        clone = Clones.clone(pairedRevenueCreditLedgerImplementation);
        PairedRevenueCreditLedger(clone).initialize(authority_);
    }
}

contract Stage5CreditLookalike {
    address public factory;
    address public implementationSelf;
    address public authority;
    bool public initialized = true;

    constructor(address factory_, address implementation_, address authority_) {
        factory = factory_;
        implementationSelf = implementation_;
        authority = authority_;
    }
}

contract Stage5RecoveryLookalike {
    address public implementationSelf;
    address public factory;
    address public vault;
    address public authorized;
    bool public initialized = true;

    constructor(address implementation_, address factory_, address vault_, address authorized_) {
        implementationSelf = implementation_;
        factory = factory_;
        vault = vault_;
        authorized = authorized_;
    }
}

contract Stage5FactoryHarness {
    address public carryLedgerImplementation;
    address public pendingUserYieldLedgerImplementation;
    address public yieldLiabilityLedgerImplementation;
    address public keeperExecutionReserveLedgerImplementation;
    address public lenderYieldAllocationLedgerImplementation;
    address public bridgeRecoveryLedgerImplementation;

    mapping(address => bool) public isFactoryVault;
    mapping(address => address) public carryLedgerOf;
    mapping(address => address) public pendingUserYieldLedgerOf;
    mapping(address => address) public yieldLiabilityLedgerOf;
    mapping(address => address) public keeperExecutionReserveLedgerOf;
    mapping(address => address) public lenderYieldAllocationLedgerOf;
    mapping(address => address) public liabilityAuthorityOf;
    mapping(address => bytes32) public liabilityAuthorityCodehashOf;
    mapping(address => address) public bridgeRecoveryLedgerOf;
    mapping(address => address) public bondEscrowOf;

    constructor(
        address carry_,
        address pending_,
        address liability_,
        address keeper_,
        address allocation_,
        address recovery_
    ) {
        carryLedgerImplementation = carry_;
        pendingUserYieldLedgerImplementation = pending_;
        yieldLiabilityLedgerImplementation = liability_;
        keeperExecutionReserveLedgerImplementation = keeper_;
        lenderYieldAllocationLedgerImplementation = allocation_;
        bridgeRecoveryLedgerImplementation = recovery_;
    }

    function setRecognized(address vault_, bool recognized) external {
        isFactoryVault[vault_] = recognized;
    }

    function setCarryImplementation(address next) external {
        carryLedgerImplementation = next;
    }

    function setCarry(address vault_, address next) external {
        carryLedgerOf[vault_] = next;
    }

    function setPending(address vault_, address next) external {
        pendingUserYieldLedgerOf[vault_] = next;
    }

    function setLiability(address vault_, address next) external {
        yieldLiabilityLedgerOf[vault_] = next;
    }

    function setKeeper(address vault_, address next) external {
        keeperExecutionReserveLedgerOf[vault_] = next;
    }

    function setAllocation(address vault_, address next) external {
        lenderYieldAllocationLedgerOf[vault_] = next;
    }

    function setRecovery(address vault_, address next) external {
        bridgeRecoveryLedgerOf[vault_] = next;
    }

    function setEscrow(address vault_, address next) external {
        bondEscrowOf[vault_] = next;
    }

    function setRecoveryImplementation(address next) external {
        bridgeRecoveryLedgerImplementation = next;
    }

    function setLiabilityAuthority(address vault_, address next) external {
        liabilityAuthorityOf[vault_] = next;
    }

    function deployCarry(address vault_, address asset_, address registry_) public returns (address clone) {
        clone = Clones.clone(carryLedgerImplementation);
        CuratorCarryLedger(clone).initialize(vault_, asset_, registry_);
    }

    function deployPending(address vault_, address carry_) public returns (address clone) {
        clone = Clones.clone(pendingUserYieldLedgerImplementation);
        PendingUserYieldLedger(clone).initialize(vault_, carry_);
    }

    function deployLiability(address vault_, address carry_, address authorized_, address asset_)
        public
        returns (address clone)
    {
        clone = Clones.clone(yieldLiabilityLedgerImplementation);
        CuratorYieldLiabilityLedger(clone).initialize(vault_, carry_, authorized_, asset_);
    }

    function deployKeeper(address vault_, address carry_) public returns (address clone) {
        clone = Clones.clone(keeperExecutionReserveLedgerImplementation);
        KeeperExecutionReserveLedger(clone).initialize(vault_, carry_);
    }

    function deployAllocation(address vault_, address history_) public returns (address clone) {
        clone = Clones.clone(lenderYieldAllocationLedgerImplementation);
        LenderYieldAllocationLedger(clone).initialize(vault_, history_);
    }

    function deployGraph(
        address vault_,
        address asset_,
        address registry_,
        address history_,
        address liabilityAuthority_
    ) external {
        address carry = deployCarry(vault_, asset_, registry_);
        carryLedgerOf[vault_] = carry;
        pendingUserYieldLedgerOf[vault_] = deployPending(vault_, carry);
        yieldLiabilityLedgerOf[vault_] = deployLiability(vault_, carry, liabilityAuthority_, asset_);
        liabilityAuthorityOf[vault_] = liabilityAuthority_;
        liabilityAuthorityCodehashOf[vault_] = liabilityAuthority_.codehash;
        keeperExecutionReserveLedgerOf[vault_] = deployKeeper(vault_, carry);
        lenderYieldAllocationLedgerOf[vault_] = deployAllocation(vault_, history_);
        address recovery = Clones.clone(bridgeRecoveryLedgerImplementation);
        address escrow = address(new CuratorBondEscrow(vault_, registry_, asset_, recovery));
        BridgeRecoveryLedger(recovery).initialize(vault_, escrow);
        bridgeRecoveryLedgerOf[vault_] = recovery;
        bondEscrowOf[vault_] = escrow;
        isFactoryVault[vault_] = true;
    }
}

contract HostileStaticGetter {
    enum Mode {
        MALFORMED,
        REVERTING,
        BURNING,
        OVERSIZED
    }
    Mode internal immutable mode;

    constructor(Mode mode_) {
        mode = mode_;
    }

    fallback() external {
        if (mode == Mode.REVERTING) revert();
        if (mode == Mode.BURNING) {
            assembly { for {} 1 {} {} }
        }
        if (mode == Mode.OVERSIZED) {
            assembly {
                mstore(0, 1)
                mstore(0x20, 2)
                return(0, 0x40)
            }
        }
        assembly {
            mstore(0, 1)
            return(0, 1)
        }
    }
}

contract CarryStage5ProvenanceManifestTest is Test {
    CuratorCarryLedger internal carryImpl;
    PendingUserYieldLedger internal pendingImpl;
    CuratorYieldLiabilityLedger internal liabilityImpl;
    KeeperExecutionReserveLedger internal keeperImpl;
    LenderYieldAllocationLedger internal allocationImpl;
    BridgeRecoveryLedger internal recoveryImpl;
    PairedRevenueCreditLedger internal creditImpl;

    Stage5FactoryHarness internal factory;
    Stage5CreditFactory internal creditFactory;
    Stage5Transmuter internal transmuter;
    Stage5History internal history;
    Stage5Registry internal registry;
    Stage5Authority internal authority;
    Stage5Authority internal liabilityAuthority;
    Stage5Asset internal asset;
    Stage5Vault internal vault;
    PairedRevenueCreditLedger internal credit;
    CarryStage5ProvenanceManifest internal manifest;

    function setUp() public {
        carryImpl = new CuratorCarryLedger();
        pendingImpl = new PendingUserYieldLedger();
        liabilityImpl = new CuratorYieldLiabilityLedger();
        keeperImpl = new KeeperExecutionReserveLedger();
        allocationImpl = new LenderYieldAllocationLedger();
        recoveryImpl = new BridgeRecoveryLedger();
        creditImpl = new PairedRevenueCreditLedger();
        factory = new Stage5FactoryHarness(
            address(carryImpl),
            address(pendingImpl),
            address(liabilityImpl),
            address(keeperImpl),
            address(allocationImpl),
            address(recoveryImpl)
        );
        transmuter = new Stage5Transmuter();
        history = new Stage5History();
        transmuter.setSacrificeLedger(address(history));
        history.setTransmuter(address(transmuter));
        registry = new Stage5Registry(address(factory), address(transmuter));
        authority = new Stage5Authority();
        liabilityAuthority = new Stage5Authority();
        creditFactory = new Stage5CreditFactory(address(creditImpl));
        credit = PairedRevenueCreditLedger(creditFactory.deploy(address(authority)));
        asset = new Stage5Asset(6);
        transmuter.setPairedAsset(address(asset));
        vault = new Stage5Vault(address(asset), address(registry), address(transmuter));
        factory.deployGraph(
            address(vault), address(asset), address(registry), address(history), address(liabilityAuthority)
        );
        manifest = _newManifest();
    }

    function _newManifest() internal returns (CarryStage5ProvenanceManifest deployed) {
        return _newManifestWithCredit(address(credit));
    }

    function _newManifestWithCredit(address credit_) internal returns (CarryStage5ProvenanceManifest deployed) {
        deployed = new CarryStage5ProvenanceManifest(
            address(factory),
            address(transmuter),
            address(history),
            address(registry),
            credit_,
            address(creditFactory),
            address(creditImpl),
            address(authority),
            address(carryImpl),
            address(pendingImpl),
            address(liabilityImpl),
            address(keeperImpl),
            address(allocationImpl),
            address(recoveryImpl)
        );
    }

    function _status() internal view returns (ICarryStage5ProvenanceManifest.Status memory) {
        return manifest.verify(address(vault));
    }

    function test_ExactCanonicalGraphPasses() public view {
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.recoveryImplementation);
        assertTrue(s.recoveryCodehash);
        assertTrue(s.recoveryIdentity);
        assertTrue(s.recoveryInitialized);
        assertTrue(s.recoveryEscrowLink);
        assertTrue(s.escrowVaultLink);
        assertTrue(s.escrowRegistryLink);
        assertTrue(s.escrowAssetLink);
        assertTrue(s.escrowRecoveryLink);
        assertTrue(s.valid);
    }

    function test_UnmappedRecoveryFails() public {
        factory.setRecovery(address(vault), address(0));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.recoveryCodehash);
        assertFalse(s.recoveryIdentity);
        assertFalse(s.escrowRecoveryLink);
        assertFalse(s.valid);
    }

    function test_RecoveryLookalikeWithCorrectGettersFailsRuntimeProof() public {
        address lookalike = address(
            new Stage5RecoveryLookalike(
                address(recoveryImpl), address(factory), address(vault), factory.bondEscrowOf(address(vault))
            )
        );
        factory.setRecovery(address(vault), lookalike);
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.recoveryCodehash);
        assertTrue(s.recoveryIdentity);
        assertTrue(s.recoveryEscrowLink);
        assertFalse(s.valid);
    }

    function test_ForeignRecoveryCloneFailsDespiteMatchingRuntime() public {
        Stage5FactoryHarness foreignFactory = new Stage5FactoryHarness(
            address(carryImpl),
            address(pendingImpl),
            address(liabilityImpl),
            address(keeperImpl),
            address(allocationImpl),
            address(recoveryImpl)
        );
        foreignFactory.deployGraph(
            address(vault), address(asset), address(registry), address(history), address(liabilityAuthority)
        );
        factory.setRecovery(address(vault), foreignFactory.bridgeRecoveryLedgerOf(address(vault)));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.recoveryCodehash);
        assertTrue(s.recoveryInitialized);
        assertFalse(s.recoveryIdentity);
        assertFalse(s.valid);
    }

    function test_RecoveryImplementationMismatchFails() public {
        factory.setRecoveryImplementation(address(new BridgeRecoveryLedger()));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.recoveryImplementation);
        assertFalse(s.valid);
    }

    function test_RecoveryCloneRuntimeMutationFails() public {
        vm.etch(factory.bridgeRecoveryLedgerOf(address(vault)), hex"00");
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.recoveryCodehash);
        assertFalse(s.recoveryIdentity);
        assertFalse(s.valid);
    }

    function test_WrongEscrowMappingFailsBidirectionalLink() public {
        address wrong = address(
            new CuratorBondEscrow(
                address(vault), address(registry), address(asset), factory.bridgeRecoveryLedgerOf(address(vault))
            )
        );
        factory.setEscrow(address(vault), wrong);
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.escrowVaultLink);
        assertTrue(s.escrowAssetLink);
        assertTrue(s.escrowRecoveryLink);
        assertFalse(s.recoveryEscrowLink);
        assertFalse(s.valid);
    }

    function test_EscrowWrongVaultOrAssetFails() public {
        address wrong = address(
            new CuratorBondEscrow(
                address(authority),
                address(registry),
                address(new Stage5Asset(6)),
                factory.bridgeRecoveryLedgerOf(address(vault))
            )
        );
        factory.setEscrow(address(vault), wrong);
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.escrowVaultLink);
        assertFalse(s.escrowAssetLink);
        assertFalse(s.valid);
    }

    function test_EscrowWrongRegistryFails() public {
        address wrong = address(
            new CuratorBondEscrow(
                address(vault), address(authority), address(asset), factory.bridgeRecoveryLedgerOf(address(vault))
            )
        );
        factory.setEscrow(address(vault), wrong);
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.escrowRegistryLink);
        assertFalse(s.valid);
    }

    function test_RecoveryFactoryMappingMalformedIsFailContained() public {
        vm.mockCall(
            address(factory), abi.encodeWithSignature("bridgeRecoveryLedgerOf(address)", address(vault)), hex"01"
        );
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.recoveryCodehash);
        assertFalse(s.valid);
    }

    function test_RecoveryGetterRevertIsFailContained() public {
        address recovery = factory.bridgeRecoveryLedgerOf(address(vault));
        vm.mockCallRevert(recovery, abi.encodeWithSignature("authorized()"), "getter reverted");
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.recoveryEscrowLink);
        assertFalse(s.valid);
    }

    function test_RecoveryGetterMalformedIsFailContained() public {
        address recovery = factory.bridgeRecoveryLedgerOf(address(vault));
        vm.mockCall(recovery, abi.encodeWithSignature("authorized()"), hex"01");
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.recoveryEscrowLink);
        assertFalse(s.valid);
    }

    function test_UnrecognizedVaultFails() public {
        factory.setRecognized(address(vault), false);
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.factoryRecognizesVault);
        assertFalse(s.valid);
    }

    function test_UnmappedLedgerFails() public {
        factory.setPending(address(vault), address(0));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.pendingCodehash);
        assertFalse(s.pendingIdentity);
        assertFalse(s.valid);
    }

    function test_ForeignCloneFailsDespitePinnedRuntime() public {
        Stage5FactoryHarness foreignFactory = new Stage5FactoryHarness(
            address(carryImpl),
            address(pendingImpl),
            address(liabilityImpl),
            address(keeperImpl),
            address(allocationImpl),
            address(recoveryImpl)
        );
        address foreignCarry = foreignFactory.deployCarry(address(vault), address(asset), address(this));
        address foreign = foreignFactory.deployPending(address(vault), foreignCarry);
        factory.setPending(address(vault), foreign);
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.pendingCodehash);
        assertFalse(s.pendingIdentity);
        assertFalse(s.valid);
    }

    function test_DirectImplementationLookalikeFails() public {
        factory.setCarry(address(vault), address(carryImpl));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.carryCodehash);
        assertFalse(s.carryIdentity);
        assertFalse(s.valid);
    }

    function test_WrongVaultBindingFails() public {
        Stage5Vault other = new Stage5Vault(address(asset), address(this), address(transmuter));
        address otherCarry = factory.deployCarry(address(other), address(asset), address(this));
        factory.setCarry(address(vault), otherCarry);
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.carryCodehash);
        assertFalse(s.carryIdentity);
        assertFalse(s.valid);
    }

    function test_WrongCarryLinkFails() public {
        address otherCarry = factory.deployCarry(address(vault), address(asset), address(this));
        factory.setPending(address(vault), factory.deployPending(address(vault), otherCarry));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.pendingIdentity);
        assertFalse(s.pendingCarryLink);
        assertFalse(s.valid);
    }

    function test_WrongLiabilityAssetFails() public {
        vault.setAsset(address(new Stage5Asset(18)));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.carryAsset);
        assertFalse(s.liabilityAsset);
        assertFalse(s.vaultPairedAsset);
        assertFalse(s.valid);
    }

    function test_WrongTransmuterPairedAssetFails() public {
        transmuter.setPairedAsset(address(authority));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.vaultPairedAsset);
        assertFalse(s.valid);
    }

    function test_WrongLiabilityAuthorityFails() public {
        address carry = factory.carryLedgerOf(address(vault));
        address wrong = factory.deployLiability(address(vault), carry, address(authority), address(asset));
        factory.setLiability(address(vault), wrong);
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.liabilityIdentity);
        assertTrue(s.liabilityAsset);
        assertFalse(s.liabilityAuthority);
        assertFalse(s.valid);
    }

    function test_LiabilityAuthorityRuntimeMutationFails() public {
        vm.etch(address(liabilityAuthority), hex"00");
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.liabilityAuthority);
        assertFalse(s.liabilityAuthorityCodehash);
        assertFalse(s.valid);
    }

    function test_WrongRegistryFails() public {
        vault.setRegistry(address(authority));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.carryRegistry);
        assertFalse(s.valid);
    }

    function test_BrokenRegistryBindingsFail() public {
        registry.setVaultFactory(address(authority));
        registry.setTransmuter(address(authority));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.registryFactoryBinding);
        assertFalse(s.registryTransmuterBinding);
        assertFalse(s.valid);
    }

    function test_WrongHistoryFails() public {
        Stage5History other = new Stage5History();
        factory.setAllocation(address(vault), factory.deployAllocation(address(vault), address(other)));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertTrue(s.allocationIdentity);
        assertFalse(s.allocationHistory);
        assertFalse(s.valid);
    }

    function test_ChangedImplementationMappingFails() public {
        factory.setCarryImplementation(address(new CuratorCarryLedger()));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.carryImplementation);
        assertFalse(s.valid);
    }

    function test_CodehashMutationFails() public {
        vm.etch(factory.carryLedgerOf(address(vault)), hex"00");
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.carryCodehash);
        assertFalse(s.valid);
    }

    function test_FactoryCodehashMutationFails() public {
        vm.etch(address(factory), hex"00");
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.factoryCodehash);
        assertFalse(s.valid);
    }

    function test_BrokenTransmuterHistoryBindingsFail() public {
        transmuter.setSacrificeLedger(address(authority));
        history.setTransmuter(address(authority));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.transmuterHistoryBinding);
        assertFalse(s.historyTransmuterBinding);
        assertFalse(s.valid);
    }

    function test_ChangedCreditAuthorityFails() public {
        vm.store(address(credit), bytes32(uint256(1)), bytes32(uint256(uint160(address(history)))));
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.creditAuthority);
        assertFalse(s.valid);
    }

    function test_CreditSelfReportingLookalikeFailsExactRuntimeProof() public {
        Stage5CreditLookalike lookalike =
            new Stage5CreditLookalike(address(creditFactory), address(creditImpl), address(authority));
        vm.expectPartialRevert(CarryStage5ProvenanceManifest.InvalidProvenance.selector);
        _newManifestWithCredit(address(lookalike));
    }

    function test_ChangedCreditAuthorityCodehashFails() public {
        vm.etch(address(authority), hex"00");
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.creditAuthorityCodehash);
        assertFalse(s.valid);
    }

    function test_ChangedCreditLedgerCodehashFails() public {
        vm.etch(address(credit), hex"00");
        ICarryStage5ProvenanceManifest.Status memory s = _status();
        assertFalse(s.creditLedgerCodehash);
        assertFalse(s.valid);
    }

    function test_MalformedGetterIsFailContained() public {
        factory.setPending(address(vault), address(new HostileStaticGetter(HostileStaticGetter.Mode.MALFORMED)));
        assertFalse(_status().valid);
    }

    function test_RevertingGetterIsFailContained() public {
        factory.setPending(address(vault), address(new HostileStaticGetter(HostileStaticGetter.Mode.REVERTING)));
        assertFalse(_status().valid);
    }

    function test_GasBurningGetterIsFailContained() public {
        factory.setPending(address(vault), address(new HostileStaticGetter(HostileStaticGetter.Mode.BURNING)));
        assertFalse(_status().valid);
    }

    function test_OversizedGetterIsFailContained() public {
        factory.setPending(address(vault), address(new HostileStaticGetter(HostileStaticGetter.Mode.OVERSIZED)));
        assertFalse(_status().valid);
    }

    function test_ConstructorRejectsBrokenPinnedBinding() public {
        history.setTransmuter(address(authority));
        vm.expectPartialRevert(CarryStage5ProvenanceManifest.InvalidBinding.selector);
        _newManifest();
    }

    function test_ConstructorRejectsPrimaryImplementationMismatch() public {
        factory.setCarryImplementation(address(new CuratorCarryLedger()));
        vm.expectPartialRevert(CarryStage5ProvenanceManifest.InvalidBinding.selector);
        _newManifest();
    }

    function test_ConstructorRejectsZeroOrNonCodeProvenance() public {
        vm.expectRevert(
            abi.encodeWithSelector(CarryStage5ProvenanceManifest.InvalidProvenance.selector, address(0xBEEF))
        );
        new CarryStage5ProvenanceManifest(
            address(0xBEEF),
            address(transmuter),
            address(history),
            address(registry),
            address(credit),
            address(creditFactory),
            address(creditImpl),
            address(authority),
            address(carryImpl),
            address(pendingImpl),
            address(liabilityImpl),
            address(keeperImpl),
            address(allocationImpl),
            address(recoveryImpl)
        );
    }

    function test_NoStateCustodyOrArbitraryCallSurface() public {
        uint256 beforeBalance = address(manifest).balance;
        assertTrue(_status().valid);
        assertEq(address(manifest).balance, beforeBalance);

        (bool paid,) = address(manifest).call{value: 1}("");
        assertFalse(paid);
        (bool arbitrary,) = address(manifest).call(abi.encodeWithSignature("execute(address,bytes)", address(this), ""));
        assertFalse(arbitrary);
        assertEq(address(manifest).balance, beforeBalance);
    }
}
