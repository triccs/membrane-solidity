// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////////////////
    MAINNET DEPLOY PATH — Pocket GP / Q-Racing full stack (chain-id 1)

    This is the production counterpart to script/Deploy.s.sol. It deploys the
    IDENTICAL contract stack and wires the IDENTICAL caller / minter / author /
    writer / scheduler / trainer permissions, registers the SAME tracks, and
    writes ui/deployment.mainnet.json (same schema as ui/deployment.json).

    Both scripts run the SAME routine (script/DeployStack.sol::_deployStack),
    so the stack and its wiring cannot drift. This one differs from Deploy.s.sol
    in exactly three ways:
      1. It deploys NO mocks — the real 18-decimal CDT (`CDT`) and the real
         6-decimal USDC (`USDC`) are passed via env and used verbatim.
      2. It does NOT fund/mint to anyone.
      3. It is fully env-parameterized (CDT / USDC / OWNER, optional
         REV_DISTRIBUTOR and MANIFEST) with guard rails, and it does NOT train
         rivals (rival training is thousands of on-chain races, far too large
         for one broadcast; it runs post-deploy via scripts/train-rivals.sh).

    OWNERSHIP NOTE (read docs/MAINNET_DEPLOY_RUNBOOK.md §Post-deploy): the stack
    contracts do NOT use OpenZeppelin Ownable / Ownable2Step. Each owned
    contract (TrackManager, QRaceEngine, PocketGP, GhostPack, Tournament,
    Standings, Wagers, ...) sets `owner = msg.sender` in its constructor and exposes
    NO transferOwnership / setOwner function — ownership is fixed at deploy time
    and cannot be moved afterward. (Exception: WagerEscrow DOES expose a
    single-step transferOwnership, but it is still deployed from — and asserted
    owned by — OWNER here like the rest of the stack. Treasury's owner and
    CommunityCampaign's deployer are IMMUTABLE; the BrainStore's owner is the
    engine deployer.) Therefore the ONLY way for `OWNER` to own the
    stack is for the broadcasting deployer key to BE `OWNER`. This script
    enforces that (msg.sender == OWNER) up front and re-verifies owner() == OWNER
    on every owned contract at the end. Broadcast this script from the OWNER key
    (e.g. the multisig, via its forge-compatible signing flow).

    RUN AS SIMULATION ONLY unless you truly intend to deploy: this file is meant
    to be exercised with `forge script ... --rpc-url <rpc>` WITHOUT `--broadcast`
    first. Only add `--broadcast` for the real mainnet deploy.

    Full procedure, cost math, and verification checklist:
        docs/MAINNET_DEPLOY_RUNBOOK.md
//////////////////////////////////////////////////////////////////////////*/

import {console} from "forge-std/console.sol";
import {DeployStack} from "./DeployStack.sol";

/// Minimal decimals() probe — OZ IERC20 does not declare decimals(), so we use
/// a dedicated interface and try/catch it (verify rather than assume, and
/// tolerate tokens that omit decimals()).
interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

contract DeployMainnet is DeployStack {
    /// Guard-rail failures — fail fast and loud before any deployment.
    error CDTUnset();
    error USDCUnset();
    error OwnerUnset();
    error DeployerIsNotOwner(address deployer, address owner);
    error BadDecimals(string token, uint8 got, uint8 want);
    error NoDecimals(string token);
    error OwnershipMismatch(string contractName, address got, address expected);

    function run() external {
        // ---- Guard rails: required env vars must be set to non-zero -----------
        address cdt_ = vm.envOr("CDT", address(0));
        address usdc_ = vm.envOr("USDC", address(0));
        address owner = vm.envOr("OWNER", address(0));
        // Optional: WorldRegistry's retained creatorless-rake immutable. Nothing
        // reads or pays it any more (WagerEscrow's rake is creators-only, owner
        // ruling 2026-09-27); unset => the q-racing Treasury.
        address revDistributor = vm.envOr("REV_DISTRIBUTOR", address(0));
        string memory manifest = vm.envOr("MANIFEST", string("./ui/deployment.mainnet.json"));
        if (cdt_ == address(0)) revert CDTUnset();
        if (usdc_ == address(0)) revert USDCUnset();
        if (owner == address(0)) revert OwnerUnset();

        // Ownership is immutable in these contracts (no transferOwnership exists);
        // the deployer becomes the permanent owner. So the broadcasting key MUST
        // be OWNER, else the stack would be owned by the wrong account forever.
        if (msg.sender != owner) revert DeployerIsNotOwner(msg.sender, owner);

        // CDT must be an 18-decimal ERC20 and USDC a 6-decimal one (every
        // q-racing fee constant is 6-dec USDC: hatch 3e6, bud 1e6, breed 2e6).
        _checkDecimals("CDT", cdt_, 18);
        _checkDecimals("USDC", usdc_, 6);

        console.log("== DeployMainnet: pre-flight ==");
        console.log("  CDT             ", cdt_);
        console.log("  USDC            ", usdc_);
        console.log("  REV_DISTRIBUTOR ", revDistributor);
        console.log("  OWNER (deployer)", owner);

        vm.startBroadcast();
        _deployStack(usdc_, cdt_, revDistributor);
        // NOTE (vs Deploy.s.sol): no mocks, no funding. Rival training and the
        // Transmuter sink (treasury.setSink) are post-deploy steps.
        vm.stopBroadcast();

        _assertEngine();
        _assertWired();

        // ---- Ownership verification (immutable owner; no transfer exists) -----
        _assertOwner("trackManager", tm.owner(), owner);
        _assertOwner("engine", engine.owner(), owner);
        _assertOwner("brainStore", engine.brainStore().owner(), owner);
        _assertOwner("treasury", treasury.owner(), owner);
        _assertOwner("game", game.owner(), owner);
        _assertOwner("ghostPack", pack.owner(), owner);
        _assertOwner("worldCampaign", worldCampaign.owner(), owner);
        _assertOwner("mirrorChapter", mirrorChapter.owner(), owner);
        _assertOwner("worldLoops", worldLoops.owner(), owner);
        _assertOwner("worldDailyMaze", worldDailyMaze.owner(), owner);
        _assertOwner("genesis", genesis.owner(), owner);
        _assertOwner("tournament", cup.owner(), owner);
        _assertOwner("standings", standings.owner(), owner);
        _assertOwner("wagers", wagers.owner(), owner);
        _assertOwner("wagerEscrow", wagerEscrow.owner(), owner);
        _assertOwner("communityCampaign.deployer", communityCampaign.deployer(), owner);
        console.log("== ownership + wiring verified ==");
        console.log("  engine          ", address(engine));
        console.log("  brainStore      ", address(engine.brainStore()));
        console.log("  game            ", address(game));
        console.log("  treasury        ", address(treasury));
        console.log("  communityCampaign", address(communityCampaign));
        console.log("  invertedGhost   ", address(invertedGhost));
        console.log("  communityLoops  ", address(communityLoops));
        console.log("  wagerEscrow     ", address(wagerEscrow));
        console.log("  fieldGate       ", address(fieldGate));

        _writeManifest(manifest);
        console.log("== wrote manifest ==", manifest);
    }

    function _checkDecimals(string memory name, address t, uint8 want) internal view {
        try IERC20Decimals(t).decimals() returns (uint8 dec) {
            if (dec != want) revert BadDecimals(name, dec, want);
        } catch {
            revert NoDecimals(name);
        }
    }

    function _assertOwner(string memory name, address got, address expected) internal pure {
        if (got != expected) revert OwnershipMismatch(name, got, expected);
    }
}
