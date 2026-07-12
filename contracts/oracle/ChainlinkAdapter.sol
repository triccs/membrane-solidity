// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IOracleSource} from "../interfaces/IOracleSource.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

/// @title  ChainlinkAdapter
/// @notice IOracleSource adapter over Chainlink price feeds. SECONDARY ONLY:
///         `canBePrimary() == false`. Used solely to (a) route an asset price
///         to USD and (b) BOOST a median that already has at least one primary
///         (LP) survivor. Collateral assets do not price without an LP source.
/// @dev    Voting/registration for Chainlink supplies the per-asset aggregator
///         address (Chainlink's asset identifier), unlike LP sources which are
///         identified by pool routes.
contract ChainlinkAdapter is IOracleSource {
    uint8 internal constant KIND = 1; // Chainlink
    uint256 internal constant ONE = 1e18;

    /// @notice H13 — grace period after an L2 sequencer restart during which
    ///         prices are still considered unreliable (Chainlink standard: 1h).
    uint256 internal constant SEQ_GRACE_PERIOD = 3600;

    address public immutable admin;

    /// @notice H13 — optional L2 sequencer-uptime feed. When set (non-zero, i.e.
    ///         the adapter is deployed on an L2 such as Arbitrum/Optimism),
    ///         `readPrice` rejects answers while the sequencer is down or within
    ///         the post-restart grace window — during which a Chainlink feed's
    ///         `updatedAt` can look fresh even though the true price moved during
    ///         the outage. Left as `address(0)` on L1/mainnet (check skipped).
    address public sequencerUptimeFeed;

    struct Feed {
        address aggregator; // Chainlink AggregatorV3 address (asset identifier)
        uint8 feedDecimals; // feed's answer decimals (e.g. 8)
        uint64 maxStaleness; // max age in seconds before the answer is rejected
    }

    mapping(bytes32 => Feed) internal _feed;

    error NotAdmin();
    error ZeroAddress();

    event FeedSet(bytes32 indexed asset, address aggregator, uint8 feedDecimals, uint64 maxStaleness);

    constructor(address admin_) {
        if (admin_ == address(0)) revert ZeroAddress();
        admin = admin_;
    }

    /// @notice Register / update the Chainlink feed for `asset`.
    function setFeed(bytes32 asset, address aggregator, uint8 feedDecimals, uint64 maxStaleness) external {
        if (msg.sender != admin) revert NotAdmin();
        _feed[asset] = Feed(aggregator, feedDecimals, maxStaleness);
        emit FeedSet(asset, aggregator, feedDecimals, maxStaleness);
    }

    /// @notice H13 — set (or clear, with `address(0)`) the L2 sequencer-uptime
    ///         feed. Admin-only. Set on L2 deployments; leave zero on L1.
    function setSequencerUptimeFeed(address feed) external {
        if (msg.sender != admin) revert NotAdmin();
        sequencerUptimeFeed = feed;
    }

    /// @inheritdoc IOracleSource
    /// @return price 1e18-scaled feed answer; `ok=false` on unset feed, revert,
    ///         non-positive answer, zero/stale timestamp.
    function readPrice(bytes32 asset) external view returns (uint256 price, bool ok) {
        Feed memory f = _feed[asset];
        if (f.aggregator == address(0)) return (0, false);

        // H13: on an L2, reject prices while the sequencer is down or inside the
        // post-restart grace window (a feed's `updatedAt` can read fresh even
        // though the price moved during the outage). Skipped on L1 (feed unset).
        if (sequencerUptimeFeed != address(0)) {
            try IAggregatorV3(sequencerUptimeFeed).latestRoundData() returns (
                uint80, int256 seqAnswer, uint256 seqStartedAt, uint256, uint80
            ) {
                // answer == 0 ⇒ sequencer up; == 1 ⇒ down.
                if (seqAnswer != 0) return (0, false);
                if (seqStartedAt == 0 || block.timestamp - seqStartedAt < SEQ_GRACE_PERIOD) {
                    return (0, false);
                }
            } catch {
                return (0, false);
            }
        }

        try IAggregatorV3(f.aggregator).latestRoundData() returns (
            uint80 roundId,
            int256 answer,
            uint256,
            uint256 updatedAt,
            uint80 answeredInRound
        ) {
            if (answer <= 0 || updatedAt == 0) return (0, false);
            if (block.timestamp - updatedAt > f.maxStaleness) return (0, false);
            // H13: reject a carried-forward stale round (answer from an earlier
            // round reported as current).
            if (answeredInRound < roundId) return (0, false);

            uint256 raw = uint256(answer);
            if (f.feedDecimals < 18) {
                price = raw * (10 ** (18 - f.feedDecimals));
            } else if (f.feedDecimals > 18) {
                price = raw / (10 ** (f.feedDecimals - 18));
            } else {
                price = raw;
            }
            ok = price != 0;
        } catch {
            return (0, false);
        }
    }

    /// @inheritdoc IOracleSource
    function sourceKind() external pure returns (uint8) {
        return KIND;
    }

    /// @inheritdoc IOracleSource
    function canBePrimary() external pure returns (bool) {
        return false;
    }
}
