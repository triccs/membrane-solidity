// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TraceReplay} from "./TraceReplay.t.sol";
import {ICdp} from "./interfaces/ICdp.sol";

/// @title CdpMock
/// @notice Minimal stand-in for the eventual ported CDP contract. Tracks just
///         enough state for `_stateHash` to be meaningful before the real
///         implementation lands. Replace with the real contract once the port
///         is in place.
contract CdpMock is ICdp {
    uint256 public basketCreditMinted;
    uint256 public basketPendingRevenue;
    uint256 public basketPendingBadDebt;
    uint256 public basketCurrentPositionId = 1;
    uint256 public liqFee = 50_000_000_000_000_000; // 5%

    function deposit(address, address, CollateralAsset[] calldata) external override {
        basketCurrentPositionId += 1;
    }

    function increaseDebt(address, uint256, uint256 amount) external override {
        basketCreditMinted += amount;
    }

    function repay(address, uint256, address, uint256 amount) external override {
        if (amount > basketCreditMinted) amount = basketCreditMinted;
        basketCreditMinted -= amount;
    }

    function liquidate(address, uint256, address) external override {}

    function fulfillBadDebt(address, uint256 amount) external override {
        if (amount > basketPendingBadDebt) amount = basketPendingBadDebt;
        basketPendingBadDebt -= amount;
    }

    function setAffiliate(address, uint256, address, uint256) external override {}

    function updateConfig(address, uint256 newLiqFee) external override {
        liqFee = newLiqFee;
    }

    function closePosition(address, uint256) external override {}
}

/// @title CdpTraceReplay
/// @notice Differential test that replays the ITF traces produced from
///         `specs/quint/tests/cdp_test.qnt` against the (eventually ported)
///         CDP Solidity contract.
contract CdpTraceReplay is TraceReplay {
    ICdp internal cdp;

    /// @dev Fixture path. Set per-test in test functions, then call `_replay`.
    function _runScenario(string memory scenario) internal {
        tracePath = string.concat("test/differential/traces/cdp_", scenario, ".itf.json");
        cdp = new CdpMock();
        _replay();
    }

    function test_replay_deposit_borrow_repay() public {
        // Skips cleanly when the trace fixture isn't yet generated. Once
        // `bash specs/scripts/gen_traces.sh` produces the file, this becomes
        // a real differential check.
        _runScenarioIfPresent("deposit_borrow_repay");
    }

    function test_replay_liquidate_insolvent() public {
        _runScenarioIfPresent("liquidate_insolvent");
    }

    function test_replay_bad_debt_fulfillment() public {
        _runScenarioIfPresent("bad_debt_fulfillment");
    }

    function test_replay_set_affiliate() public {
        _runScenarioIfPresent("set_affiliate");
    }

    function test_replay_governance_update_config() public {
        _runScenarioIfPresent("governance_update_config");
    }

    function _runScenarioIfPresent(string memory scenario) internal {
        string memory path = string.concat("test/differential/traces/cdp_", scenario, ".itf.json");
        try vm.readFile(path) returns (string memory) {
            _runScenario(scenario);
        } catch {
            // Trace not yet generated — emit a log so CI shows the skip but
            // doesn't fail. `gen_traces.sh` populates the fixture.
            emit log_named_string("differential trace missing (skipped)", path);
        }
    }

    // -------------------------------------------------------------------------
    // Hook implementations
    // -------------------------------------------------------------------------

    function _applyAction(string memory actionName, string memory sel) internal override {
        bytes32 a = keccak256(bytes(actionName));
        if (a == keccak256("Deposit")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            address positionOwner =
                _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".position_owner"));
            // Quint encodes the asset list as `List((denom, amount), ...)`.
            // The ITF rendering is an array of 2-element tuples; we read the
            // first one for the mock and ignore the rest.
            ICdp.CollateralAsset[] memory assets = new ICdp.CollateralAsset[](1);
            assets[0] = ICdp.CollateralAsset({denom: "atom", amount: 0});
            cdp.deposit(from, positionOwner, assets);
        } else if (a == keccak256("IncreaseDebt")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            uint256 positionId = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".position_id"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            cdp.increaseDebt(from, positionId, amount);
        } else if (a == keccak256("Repay")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            uint256 positionId = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".position_id"));
            address debtor = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".position_owner"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            cdp.repay(from, positionId, debtor, amount);
        } else if (a == keccak256("Liquidate")) {
            address liquidator = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            uint256 positionId = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".position_id"));
            address owner = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".position_owner"));
            cdp.liquidate(liquidator, positionId, owner);
        } else if (a == keccak256("FulfillBadDebt")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            cdp.fulfillBadDebt(from, amount);
        } else if (a == keccak256("SetAffiliate")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            uint256 positionId = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".position_id"));
            address aff = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".affiliate"));
            uint256 fee = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".fee"));
            cdp.setAffiliate(from, positionId, aff, fee);
        } else if (a == keccak256("UpdateConfig")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            uint256 newLiqFee = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".new_config.liq_fee"));
            cdp.updateConfig(from, newLiqFee);
        } else if (a == keccak256("ClosePosition")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            uint256 positionId = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".position_id"));
            cdp.closePosition(from, positionId);
        } else if (a == keccak256("Init")) {
            // No-op; bootstrapped in `_initFromState`.
        } else {
            revert(string.concat("CdpTraceReplay: unknown action ", actionName));
        }
    }

    function _stateHash() internal view override returns (bytes32) {
        return keccak256(
            abi.encode(
                cdp.basketCreditMinted(),
                cdp.basketPendingRevenue(),
                cdp.basketPendingBadDebt(),
                cdp.basketCurrentPositionId(),
                cdp.liqFee()
            )
        );
    }

    function _expectedStateHash(string memory sel) internal view override returns (bytes32) {
        // Pull the same shape from the trace's state vars. Quint state names
        // mirror `organs/cdp.qnt`: `basket`, plus a few scalars exposed via
        // `config.liq_fee`.
        uint256 creditMinted = _readUint(string.concat(sel, ".basket.credit_minted"));
        uint256 pendingRevenue = _readUint(string.concat(sel, ".basket.pending_revenue"));
        uint256 pendingBadDebt = _readUint(string.concat(sel, ".basket.pending_bad_debt"));
        uint256 currentPositionId = _readUint(string.concat(sel, ".basket.current_position_id"));
        uint256 fee = _readUint(string.concat(sel, ".config.liq_fee"));
        return keccak256(abi.encode(creditMinted, pendingRevenue, pendingBadDebt, currentPositionId, fee));
    }

    function _initFromState(string memory /*sel*/) internal override {
        // The CdpMock constructor already seeds `TEST_BASKET`-equivalent
        // defaults (basketCurrentPositionId=1, liqFee=5e16). If a trace's
        // initial state differs, override here using `_readUint` against `sel`.
    }
}
