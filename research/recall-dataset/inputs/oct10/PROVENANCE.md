# Oct 10 2025 raw pull (owner delivery)

Uploaded by the owner on 2026-10-04 from `~/Downloads/oct10_delivery` on their machine. membrane-app's
scripts (`scripts/build-evidence.ts`, `scripts/oct10-decompose.ts`, branch `evm-migration` @ `28c674d`)
read the first two from `~/Downloads/oct10_data`. These are the inputs the spec calls the raw E1 pull
(§8.1, OQ-14): with them, validation gate 1 can run at `tier = raw`.

| file | rows | sha256 | contents |
| --- | --- | --- | --- |
| `aave_liquidations_enriched.csv` | 3,111 | `6c103a21d83956dad9917a125697a31f59d40ca639d07d4b6cd5e2b9f7a209c2` | Aave v3 LiquidationCall events on mainnet (902), Arbitrum (938), Optimism (801) and Base (470), with the pre-liquidation position read, health factor and USD totals |
| `chainlink_rounds.csv` | 343 | `a87b9f193ce0d1263ff6f3c288fe7e054ecb912daf7f77b9a4baa44278f0e922` | Chainlink rounds on mainnet: ETH/USD (195), BTC/USD (124), wstETH/ETH (24) |
| `morpho_liquidations.csv` | 886 | `8e5b0bc2062554ed82ff53de6413c242c1e650ab3333f09a6cdee83e9bf51f5e` | Morpho Blue Liquidate events on Base (618) and mainnet (268), with market params and the pre-liquidation position read |

All rows are public on-chain data. Wallet addresses appear in clear here; the dataset tables built
from them carry only salted hashes.
