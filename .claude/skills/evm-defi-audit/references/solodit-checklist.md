
## Donation Attack
- **SOL-AM-DA-1**: Attackers can manipulate the accounting by donating tokens.

## Front-running Attack
- **SOL-AM-FrA-1**: Functions combining resource creation and interaction (like getOrCreateAndUse) are vulnerable to front-running attacks where attackers can create the resource with different parameters before the victim, potentially manipulating prices or conditions.
- **SOL-AM-FrA-2**: Actions that require two separate transactions may be at risk of frontrunning, where an attacker can intervene between the two calls.
- **SOL-AM-FrA-3**: Attackers may cause legitimate transactions to fail by front-running with transactions of negligible amounts.
- **SOL-AM-FrA-4**: Sensitive on-chain actions can be exposed in the mempool, enabling frontrunning and information exploitation. Effective commit-reveal schemes must bind commitments to specific users and transactions.

## Price Manipulation Attack
- **SOL-AM-PMA-1**: Price can be manipulated via flash loans or donations if it is derived from the ratio of token balances.
- **SOL-AM-PMA-2**: Spot price readings derived directly from DEX liquidity pools are vulnerable to manipulation through flash loans that can temporarily drain the pools.

## Reentrancy Attack
- **SOL-AM-ReentrancyAttack-1**: Read-only reentrancy. The read-only reentrancy is a reentrancy scenario where a view function is reentered, which in most cases is unguarded as it does not modify the contract's state. However, if the state is inconsistent, wrong values could be reported. Other protocols relying on a return value can be tricked into reading the wrong state to perform unwanted actions.
- **SOL-AM-ReentrancyAttack-2**: Untrusted external contract calls could callback leading to unexpected results such as multiple withdrawals or out-of-order events.

## Replay Attack
- **SOL-AM-ReplayAttack-1**: Failed transactions can be susceptible to replay attacks if not properly protected.
- **SOL-AM-ReplayAttack-2**: Signatures valid on one chain may be replayed on another, leading to potential security breaches.

## Sandwich Attack
- **SOL-AM-SandwichAttack-1**: An attacker can monitor the mempool and puts two transactions before and after the user's transaction. For example, when an attacker spots a large trade, executes their own trade first to manipulate the price, and then profits by closing their position after the user's trade is executed.

## Access Control
- **SOL-Basics-AC-1**: This is a general check item. Having a clear understanding of all relevant actors and interactions in the protocol is critical for security.
- **SOL-Basics-AC-2**: Access controls determine who can use certain functions of a contract. If these are missing or improperly implemented, it can expose the contract to unauthorized changes or withdrawals.
- **SOL-Basics-AC-3**: Whitelisting allows only a specific set of addresses to interact with the contract, offering an additional layer of security against malicious actors.
- **SOL-Basics-AC-4**: Transfer of critical privileges must be done in two-step process. A two-step transfer process, usually involving a request followed by a confirmation, adds an extra layer of security against unintentional or malicious owner changes.
- **SOL-Basics-AC-5**: The protocol needs to work consistently and reasonably even during the transfer of privileges.
- **SOL-Basics-AC-6**: If you do not override a parent contract's function explicitly, the parent's one will be exposed with its visibility and probably a wrong accessibiliy.
- **SOL-Basics-AC-7**: Use of `tx.origin` for authorization may be abused by a malicious contract forwarding calls from the legitimate user. Use `msg.sender` instead. `require( tx.origin == msg.sender)` is a useful check to ensure that the `msg.sender` is an EOA(externally owned account).

## Array / Loop
- **SOL-Basics-AL-1**: Sometimes the first and last cycles have a different logic from others and there can be problems.
- **SOL-Basics-AL-4**: `delete` does not rearrange the array but just resets the element.
- **SOL-Basics-AL-5**: If an array is supposed to be updated (removal in the middle), the indexes will change.
- **SOL-Basics-AL-6**: Direct calculation against a sum may yield different results than the sum of individual calculations, leading to precision issues.
- **SOL-Basics-AL-7**: In most cases, an array (especially an input array by users) is supposed to be unique.
- **SOL-Basics-AL-8**: The first and the last iteration in loops can sometimes have edge cases that differ from other iterations, possibly leading to vulnerabilities.
- **SOL-Basics-AL-9**: Due to the block gas limit, there is a clear limitation in the amount of operation that can be handled in a transaction.
- **SOL-Basics-AL-10**: Loops that contain external calls or are dependent on user-controlled input can be exploited to halt the contract's functions. (e.g. sending ETH to multiple users)
- **SOL-Basics-AL-11**: `msg.value` is consistent for the whole transaction. If it is used in the for loop, it is likely there is a mistake in accounting.
- **SOL-Basics-AL-12**: If there is a mechanism to transfer funds out based on some kind of shares, it is likely that there is a problem of 'dust' funds not handled correctly.
- **SOL-Basics-AL-13**: Sometimes developers overlook the edge cases that can happened due to the break or continue in the middle of the loop.

## Math
- **SOL-Basics-Math-1**: Ensure that the logic behind any mathematical operation is correctly implemented.
- **SOL-Basics-Math-2**: Loss of precision can lead to significant errors over time or frequent calculations.
- **SOL-Basics-Math-3**: Operations with certain expressions might lead to unintended data type conversions.
- **SOL-Basics-Math-4**: Multiplying before division is generally better to keep the precision.
- **SOL-Basics-Math-5**: Rounding direction often matters when the accounting relies on user's shares.
- **SOL-Basics-Math-6**: Division by zero will revert the transaction.
- **SOL-Basics-Math-7**: Variables can sometimes exceed their bounds, causing reverts.
- **SOL-Basics-Math-8**: Unsigned integers cannot hold negative values.
- **SOL-Basics-Math-9**: Arithmetics do not overflow inside the `unchecked{}` block.
- **SOL-Basics-Math-10**: Usage of incorrect inequality can cause unexpected behavior for the edge values.
- **SOL-Basics-Math-11**: Inline assembly can behave differently than high-level language constructs. (division by zero, overflow/underflow do not revert!)
- **SOL-Basics-Math-12**: If the calculation includes numerous terms, you need to confirm all edge cases where each term has the possible min/max values.

## AMM/Swap
- **SOL-Defi-AS-1**: Using hardcoded slippage can lead to poor trades and freezing user funds during times of high volatility.
- **SOL-Defi-AS-2**: Without deadline protection, user transactions are vulnerable to sandwich attacks.
- **SOL-Defi-AS-3**: Protocols may face risks if reserves are not validated and can be lent out, affecting the system's solvency.
- **SOL-Defi-AS-4**: Using forked code, especially from known projects like Uniswap, can introduce known vulnerabilities if not updated or audited properly.
- **SOL-Defi-AS-5**: Rounding issues in the formulas can lead to inaccuracies or imbalances in token swaps and liquidity provisions.
- **SOL-Defi-AS-6**: Allowing arbitrary calls based on user input can expose the contract to various vulnerabilities.
- **SOL-Defi-AS-7**: Without slippage protection, traders might experience unexpected losses due to large price deviations during a trade.
- **SOL-Defi-AS-8**: If the AMM doesn't support tokens with varying decimals or types, it might lead to incorrect calculations and potential losses.
- **SOL-Defi-AS-9**: Fee-on-transfer tokens can cause problems because the sending amount and the received amount do not match.
- **SOL-Defi-AS-10**: Rebasing tokens can change the actual balance.
- **SOL-Defi-AS-11**: Protocols integrating AMMs should determine the `minAmountOut` prior to swaps to avoid unfavorable rates. The source of the rates and potential for manipulation should also be considered.
- **SOL-Defi-AS-12**: Callback functions can be manipulated if they don't validate the calling contract's address. This is especially crucial for functions like `swap()` that involve tokens or assets.
- **SOL-Defi-AS-13**: ON-chain slippage calculation can be manipulated.
- **SOL-Defi-AS-14**: Enforcing slippage parameters for intermediate swaps but not the final step can result in users receiving less tokens than their specified minimum

## FlashLoan
- **SOL-Defi-FlashLoan-1**: Allowing withdrawals within the same block as other interactions may enable attackers to exploit flashloan vulnerabilities.
- **SOL-Defi-FlashLoan-2**: ERC4626, the tokenized vault standard, could be susceptible to flashloan attacks if the underlying mechanisms do not adequately account for such threats.

## Lending
- **SOL-Defi-Lending-1**: Failure to liquidate positions during sharp price drops can result in substantial platform losses.
- **SOL-Defi-Lending-2**: If positions cannot be liquidated under these circumstances, it poses a risk to lenders who might not recover their funds.
- **SOL-Defi-Lending-3**: Self-liquidation profit loopholes can lead to potential system abuse and unintended financial consequences.
- **SOL-Defi-Lending-4**: Unexpected pauses can place users at risk of unwarranted liquidations, despite their willingness to increase collateral.
- **SOL-Defi-Lending-5**: Pausing liquidations can increase the solvency risk and lead to unpredictable behaviors upon resumption.
- **SOL-Defi-Lending-6**: Lenders must be prevented from griefing via front-running the liquidation.
- **SOL-Defi-Lending-7**: Without proper incentives, small positions might be overlooked, leading to inefficiencies.
- **SOL-Defi-Lending-8**: Omitting interest in LTV calculations can result in inaccurate credit assessments.
- **SOL-Defi-Lending-9**: Protocols might need to ensure that liquidation and repaying mechanisms are either both active or inactive to maintain consistency.
- **SOL-Defi-Lending-10**: Protocols that allow the same token to be lent and borrowed in a single transaction may be vulnerable to attacks that exploit rapid price inflation or flash loans to manipulate the system.
- **SOL-Defi-Lending-11**: Discrepancies in liquidation returns can discourage liquidators and impact system stability.
- **SOL-Defi-Lending-12**: Certain scenarios or conditions might prevent a user from repaying their loan, causing them to be perpetually in debt. This can be due to factors such as excessive collateralization, high fees, fluctuating token values, or other unforeseen events.

## Oracle
- **SOL-Defi-Oracle-1**: Usage of deprecated Chainlink functions like latestRoundData() might return stale or incorrect data, affecting the integrity of smart contracts.
- **SOL-Defi-Oracle-2**: Price feed might return zero and this must be handled as invalid.
- **SOL-Defi-Oracle-3**: Price feeds might not be supported in the future. To ensure accurate price usage, it's vital to regularly check the last update timestamp against a predefined delay.
- **SOL-Defi-Oracle-4**: The rollup sequencer can become offline, which can lead to potential vulnerabilities due to stale price.
- **SOL-Defi-Oracle-5**: An inadequately set TWAP (Time-Weighted Average Price) period could be exploited to manipulate prices.
- **SOL-Defi-Oracle-6**: In multi-chain deployments, it's crucial to ensure the desired price feed pair is available and consistent across all chains.
- **SOL-Defi-Oracle-7**: A price feed heartbeat that's too slow might not be suitable for some use cases.
- **SOL-Defi-Oracle-8**: Different price feeds might have varying decimal precisions, which can lead to inaccuracies.
- **SOL-Defi-Oracle-9**: Hard-coded price feed addresses can be problematic, especially if they become deprecated or if they're not accurate in the first place.
- **SOL-Defi-Oracle-10**: Oracle price updates can be front-run and cause various problems.
- **SOL-Defi-Oracle-11**: Unanticipated oracle reverts can lead to Denial-Of-Service.
- **SOL-Defi-Oracle-12**: Using an ETH price feed for stETH or a BTC price feed for WBTC can introduce risks associated with the underlying assets deviating from their pegs.
- **SOL-Defi-Oracle-13**: Reliance on AMM spot prices as oracles can be manipulated via flashloan.
- **SOL-Defi-Oracle-14**: During flash crashes, oracles might return inaccurate prices.

## AAVE / Compound
- **SOL-Integrations-AC-1**: The absence of the `underlying()` function in the cETH token contract can cause integration issues.
- **SOL-Integrations-AC-2**: A high utilization rate can potentially mean that there aren't enough assets in the pool to allow users to withdraw their collateral.
- **SOL-Integrations-AC-3**: If the AAVE protocol is paused, the protocol can not interact with it.
- **SOL-Integrations-AC-4**: Pools can be deprecated.
- **SOL-Integrations-AC-5**: Lending and borrowing assets within the same eMode category might have rules or limitations.
- **SOL-Integrations-AC-6**: Flash loans can influence the pool index (a maximum of 180 flashloans can be performed within a block).
- **SOL-Integrations-AC-7**: Misimplementation of reward claims can lead to users not receiving their correct rewards.
- **SOL-Integrations-AC-8**: Reaching the maximum debt on an isolated asset can result in denial-of-service or other limitations on user actions.
- **SOL-Integrations-AC-9**: Borrowing a siloed asset on Aave will prohibit users from borrowing other assets.

## Fungible : ERC20
- **SOL-Token-FE-1**: Not all ERC20 tokens are compliant to the EIP20 standard. Some do not return boolean flag, some do not revert on failure.
- **SOL-Token-FE-2**: Race condition for approvals can cause an unexpected loss of funds to the signer.
- **SOL-Token-FE-3**: Different decimals in ERC20 tokens can cause incorrect calculations or interpretations.
- **SOL-Token-FE-4**: Tokens that have address checks can lead to various problems.
- **SOL-Token-FE-5**: Some tokens have multiple addresses and this can introduce vulnerabilities.
- **SOL-Token-FE-6**: Some tokens charge fee on transfer and the receiver gets less amount than specified.
- **SOL-Token-FE-7**: ERC777 tokens have hooks that execute code before and after transfers, which might lead to reentrancy.
- **SOL-Token-FE-8**: Solmate `ERC20.safeTransferLib` do not check the contract existence and this opens up a possibility for a honeypot attack.
- **SOL-Token-FE-9**: Flash mints can drastically increase token supply temporarily, leading to potential abuse.
- **SOL-Token-FE-10**: Some tokens revert on transfer of zero amount and can cause issues in certain integrations and operations.
- **SOL-Token-FE-11**: Missing `DOMAIN_SEPARATOR()` can lead to vulnerabilities in the ERC2612 permit functionality.
- **SOL-Token-FE-12**: Certain addresses might be blocked or restricted to receive tokens (e.g. LUSD).
- **SOL-Token-FE-13**: Some ERC20 tokens do not work when changing the allowance from an existing non-zero allowance value. For example Tether (USDT)'s approve() function will revert if the current approval is not zero, to protect against front-running changes of approvals.
- **SOL-Token-FE-14**: Some tokens don't support approve `type(uint256).max` amount and revert.
- **SOL-Token-FE-15**: Some ERC20 tokens can be paused by the contract owner.
- **SOL-Token-FE-16**: Allowance should not be decreased in a transferFrom() call if the sender is the same as the caller, to prevent incorrect balance and allowance tracking.
