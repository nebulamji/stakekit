# StakeKit: staking for any coin

Holders stake your coin and earn a fixed share of its creator fees, streamed to them over a day. It works for coins on launchpads that have no staking of their own. Setup is two transactions, and nobody can lower the holders' share afterwards.

Built on [QHooks' open staking module](https://qhooks.com/builders) (`QStakeModule`, MIT). That is the same reviewed contract QHooks launches use, deployed at the QHooks marketplace address scheme. StakeKit checks that module's creation-code hash when it deploys.

**Live on Robinhood Chain (4663):** StakeKit is [`0xEC877E26bc5c69A1045A247b8aD9DD127cb090f5`](https://robinhoodchain.blockscout.com/address/0xEC877E26bc5c69A1045A247b8aD9DD127cb090f5). Its source is verified on Sourcify (exact match).

## How it works

```
creator fees ──► StakeSplitter ──► HOLDER_BPS ──► QStakeModule vault ──► stakers (24h stream)
                       │                              └─► builder share (10% of the vault's income) ──► New Jazz City
                       └────────► the rest ─────────► the creator (payee)
```

- **`StakeKit.create(coin, quote, holderBps, payee, usePons)`** deploys the coin's staking vault, if it doesn't exist yet, and a `StakeSplitter`. It returns `(splitter, vault)`.
- **Point your coin's creator fees at the splitter.** On Pons, the current recipient calls `transferCreatorFeeRecipient(coin, splitter)` on the Pons factory `0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e`. On a launchpad that pays its recipient by transfer, just set the splitter as the recipient (`usePons = false`).
- **`harvest()`** can be called by anyone. It claims the splitter's fees from the Pons escrow, sends `holderBps` of everything new to the vault, starts the vault's stream and pays the rest to the payee.
- **Holders** call `stake(amount)`, `claim()`, `unstake(amount)` and `exit()` on the vault, at any time and with no lockup. Payouts stream over 24 hours, so staking around a payout earns almost nothing. Income that arrives while nobody is staked waits for stakers.

## What is fixed, and what isn't

- **Fixed:**
  - The holders' share (`HOLDER_BPS`) is immutable.
  - On Pons, the stream is one-way once it points at the splitter. The splitter has no function that moves the stream, so the creator can't take it back. Pons's own admin keeps its 3-day-timelocked reassignment.
- **Movable:** the payee can move its own part to a new address with `setPayee`. Nothing reaches the holders' part.
- **Nobody controls it:** no owner, no upgrade, no admin.
- **Outbound calls:** the splitter calls only the Pons escrow allowlisted in StakeKit, the two tokens and the vault's `sync()`.
- **Payee failures:** if the payee can't take a payment, its part stays owed and is paid on a later harvest. Holders are paid either way.

## The fee

The vault's builder share is 10% of what the vault receives. It's taken by QHooks' module itself, only from the holders' stream, and paid to New Jazz City (`0x0C0B…2906`) whenever anyone calls `claimBuilder()`. The creator's part carries no fee, and there is no setup fee.

## Proof

- `forge test` runs 12 unit and fuzz tests: exact split conservation, payouts never exceed income, just-in-time staking, a payee that refuses payment, and bounds.
- `forge test --match-contract PonsFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv` runs on a real graduated Pons coin:
  1. The creator moves the stream to a splitter.
  2. An outside trader buys 500 USDG.
  3. Pons's sweep credits 16.57 USDG.
  4. `harvest()` splits it exactly: 4.97 to stakers, 11.60 to the creator.
  5. A staker earns 4.475 USDG over the day.
  6. The builder share pays 0.497 USDG.
  7. The creator can't take the stream back.

## For agents

The open MCP at `njc-tx-explain.departmentofjazz.workers.dev/mcp` prepares every transaction above, unsigned, for the wallet that signs it.

MIT. Built by Jazz World Peace for New Jazz City.
