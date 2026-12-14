# StakeKit: staking for any coin

> **Status (2026-11-24):** New Jazz City's tools (the `stake_kit_*` MCP tools) are not preparing new setups or new stakes for now. Status, harvest, unstake, claim and exit are always prepared. The contracts are permissionless and open source and work without these tools.

Stakers of your coin receive a fixed share of its creator fees as they arrive, streamed to them over a day. Any amount depends entirely on trading, is never promised, and may be zero. It works on Pons, Ripples and FOBO, for coins paired with native ETH or with an ERC-20. Setup is two transactions, and nobody can lower the holders' share afterwards.

Built on [QHooks' open staking module](https://qhooks.com/builders) (`QStakeModule`, MIT). That is the same reviewed contract QHooks launches use, deployed at the QHooks marketplace address scheme. StakeKit checks that module's creation-code hash when it deploys.

**Live on Robinhood Chain (4663):**
- **StakeKitV3** [`0xF13723d3Bd3455a8A0Bc240f23295564f858bA86`](https://robinhoodchain.blockscout.com/address/0xF13723d3Bd3455a8A0Bc240f23295564f858bA86): V2 plus the fee router [`0xA9Eb5e076910915Adf8F4121eBaA7C8EE0bA0298`](https://robinhoodchain.blockscout.com/address/0xA9Eb5e076910915Adf8F4121eBaA7C8EE0bA0298). The vault's builder share is split 70% New Jazz City, 20% the coin's bringer and 10% QHooks. Pass `bringer`: whoever integrates a coin receives 20% of its builder share for good, recorded when the coin's fee recipient signs the setup.
- **StakeKitV2** [`0xd703c119466f217baba49812a7b042044a12f548`](https://robinhoodchain.blockscout.com/address/0xd703c119466f217baba49812a7b042044a12f548): Pons, Ripples and FOBO, paired with ETH or an ERC-20.
- **StakeKit v1** [`0xEC877E26bc5c69A1045A247b8aD9DD127cb090f5`](https://robinhoodchain.blockscout.com/address/0xEC877E26bc5c69A1045A247b8aD9DD127cb090f5): Pons coins paired with an ERC-20.

StakeKit v1, V2, V3 and the fee router are verified on Sourcify as partial matches: source and bytecode match, the metadata hash does not. The splitters and vaults the factories create are not verified separately; their code is the factory's, checked by hash at deploy.

## Launchpads (V2)

| Launchpad | `adapter` / `target` | How fees reach the splitter | Point the coin's fees at the splitter (the current recipient signs) |
|---|---|---|---|
| Pons | `1` / escrow `0xd3AF…Ac9e` | `harvest()` claims from Pons's escrow: ETH (`claim()`) or the ERC-20 (`claimToken`) | Pons factory `transferCreatorFeeRecipient(coin, splitter)` |
| Ripples | `2` / the coin's launch hook | `harvest()` calls the hook's `claimFor(quote, splitter)` | hook `setCreatorFeeRecipient(poolIdOfToken(coin), splitter)` |
| FOBO | `3` / hook `0x0Af5…28Ec` | `harvest()` calls `claimCreator(key, splitter)`; FOBO's own keeper may push in between | hook `setCreator(keyFor(quote, coin), splitter)` |
| Anything else | `0` / zero | fees paid to the splitter by transfer | set the splitter as the recipient |

- **ETH pairs:** pass `quote = address(0)`. The vault pays in WETH. The splitter wraps the stakers' share, and the creator is paid in ETH.
- **Fees already credited:** on Pons and Ripples, fees credited before the move stay with the old recipient. FOBO moves the unclaimed balance along with the role, so claim first if you want to keep it.

## How it works

```
creator fees ──► StakeSplitter ──► HOLDER_BPS ──► QStakeModule vault ──► stakers (24h stream)
                       │                              └─► builder share (10% of the vault's income) ──► New Jazz City
                       └────────► the rest ─────────► the creator (payee)
```

- **V2: `StakeKitV2.create(coin, quote, holderBps, payee, adapter, target)`.** v1: `StakeKit.create(coin, quote, holderBps, payee, usePons)`. Each one deploys the coin's staking vault, if it doesn't exist yet, and a `StakeSplitter`. It returns `(splitter, vault)`.
- **Point your coin's creator fees at the splitter.** On Pons, the current recipient calls `transferCreatorFeeRecipient(coin, splitter)` on the Pons factory `0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e`. On a launchpad that pays its recipient by transfer, just set the splitter as the recipient (`usePons = false`).
- **`harvest()`** can be called by anyone. It claims the splitter's fees from the Pons escrow, sends `holderBps` of everything new to the vault, starts the vault's stream and pays the rest to the payee.
- **Holders** call `stake(amount)`, `claim()`, `unstake(amount)` and `exit()` on the vault, at any time and with no lockup. Payouts stream over 24 hours, so staking around a payout receives almost nothing. Income that arrives while nobody is staked waits for stakers.

## What is fixed, and what isn't

- **Fixed:**
  - The holders' share (`HOLDER_BPS`) is immutable.
  - On Pons, the stream is one-way once it points at the splitter. The splitter has no function that moves the stream, so the creator can't take it back. Pons's own admin keeps its 3-day-timelocked reassignment.
- **Movable:** the payee can move its own part to a new address with `setPayee`. Nothing reaches the holders' part.
- **Nobody controls it:** no owner, no upgrade, no admin.
- **Outbound calls:** the splitter calls only the Pons escrow allowlisted in StakeKit, the two tokens and the vault's `sync()`.
- **Payee failures:** if the payee can't take a payment, its part stays owed and is paid on a later harvest. Holders are paid either way.

## The fee

The vault's builder share is 10% of what the vault receives. QHooks' module takes it, only from the holders' stream; the creator's part carries no fee, and there is no setup fee.
- **V3:** the share goes to `StakeFeeRouter`, and anyone can call `settle(vault)`. The router pays 70% to New Jazz City (`0x0C0B…2906`) and 20% to the coin's bringer, and holds 10% for QHooks until QHooks names a wallet. The split is fixed, and the router has no owner; New Jazz City's only call is naming QHooks' wallet, once.
- **v1 and V2:** the whole share goes to New Jazz City through `claimBuilder()`.

## Proof

- **V2:**
  - `forge test` runs 12 unit and fuzz tests on ETH and ERC-20 pairs for every adapter.
  - `forge test --match-contract V2Fork --fork-url https://rpc.mainnet.chain.robinhood.com -vv` covers a real Pons ETH coin, Ripples ETH market and FOBO ETH coin. In each, the creator moves the fees to a splitter, fees accrue, and `harvest()` wraps the stakers' share to WETH and pays the creator in ETH. A staker receives the stream, and the builder share is paid.

**v1:**

- `forge test` runs 12 unit and fuzz tests: exact split conservation, payouts never exceed income, just-in-time staking, a payee that refuses payment, and bounds.
- `forge test --match-contract PonsFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv` runs on a real graduated Pons coin:
  1. The creator moves the stream to a splitter.
  2. An outside trader buys 500 USDG.
  3. Pons's sweep credits 16.57 USDG.
  4. `harvest()` splits it exactly: 4.97 to stakers, 11.60 to the creator.
  5. A staker receives 4.475 USDG over the day.
  6. The builder share pays 0.497 USDG.
  7. The creator can't take the stream back.

## Run a keeper

`harvest()` and `claimBuilder()` are permissionless, so anyone can keep a coin's stream flowing. `keeper/keeper.mjs` makes one pass over every splitter on both factories:
- it harvests any splitter that has fees waiting at the splitter, Pons's escrow, a Ripples hook or a FOBO pool;
- it collects each vault's builder share.

```
STAKEKIT_KEYSTORE=~/keeper.keystore STAKEKIT_PASSWORD_FILE=~/keeper.pass node keeper/keeper.mjs   # DRY=1 to read only
*/30 * * * * STAKEKIT_KEYSTORE=… STAKEKIT_PASSWORD_FILE=… node /path/to/stakekit/keeper/keeper.mjs
```

The keeper signs with an encrypted Foundry keystore and its password file (make one with `cast wallet import`), both passed to
`cast` as paths, so the key never sits on a command line. **Existing operators:** remove `STAKEKIT_KEY_FILE` from scheduled
jobs; the keeper refuses to start while it is set. `FLYWHEEL=<splitter>:<router>` adds $JAZZ's JazzRevenueRouter (config A).

It needs Node 18+ and Foundry's `cast`. Settings: `STAKEKIT_RPC`, `HARVEST_EVERY_H` (6), `BUILDER_EVERY_H` (24). New Jazz City runs one, and gas on Robinhood Chain is a fraction of a cent per call.

## For agents

The open MCP at `njc-tx-explain.departmentofjazz.workers.dev/mcp` prepares every transaction above, unsigned, for the wallet that signs it.

MIT. Built by Jazz World Peace for New Jazz City.
