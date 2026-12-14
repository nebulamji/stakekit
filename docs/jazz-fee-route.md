# Where $JAZZ creator fees go

Read from Robinhood Chain (chain id 4663) at block 137565839 (Dec 13, 2026, 10:55 PM ET). Every line below comes from a public read, and the commands at the end let anyone run the same reads again. The same facts are in [`deployments/robinhood-4663.json`](../deployments/robinhood-4663.json) under `jazzCreatorFeeRoute`.

$JAZZ is `0x1f243c6638a6BEcd787f326b240227687A3835Bc`.

## The route today

1. **Pons pays $JAZZ's creator fees to one address.** The Pons launch factory `0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e` stores it: `getLaunchedToken($JAZZ)`, 4th field, reads `0x6cF1456958a7853b4E9114e08b723745fCD857A2`.
2. **That address is a StakeSplitterV2** ([source](../src/StakeSplitterV2.sol), [verified contract](https://repo.sourcify.dev/4663/0x6cF1456958a7853b4E9114e08b723745fCD857A2)). It splits every fee that arrives:
   - **20%** (`HOLDER_BPS()` = 2000) to the $JAZZ staking vault `0x0E96f2514d87B7B48BE2E4ae506A9dc274B5183d` (`vault()`).
   - **80%** to its payee, the City wallet `0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906` (`payee()`).
   - It has no owner and no upgrade. `HOLDER_BPS` is immutable, so 20% of every fee this splitter receives goes to the vault, and nobody can change that. The payee can move its own 80% part (`setPayee`).
   - Which address receives $JAZZ's fees is set in Pons, not in this splitter. Pons's owner `0x263ed295dAFaE1d9AAdD6E56c4B6F9f38eE019Dd` can change it after a timelock. That's why step 1 of the checks below reads it first.
3. **The staking vault pays 10% of what it receives to its builder.** `builder()` reads StakeFeeRouter `0xA9Eb5e076910915Adf8F4121eBaA7C8EE0bA0298`, and `builderBps()` reads 1000. StakeFeeRouter splits each builder share 70% New Jazz City, 20% the coin's bringer, 10% QHooks.
   - For $JAZZ's vault, `bringerOf(vault)` reads the City wallet `0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906`. It's set once and can't be replaced. New Jazz City's 70% also goes to the City wallet (`NJC()`). So the City wallet gets 90% of the builder share.
   - QHooks' 10% accrues in the router (`qhooksOwed`). Once New Jazz City names QHooks' wallet, anyone can pay out what has accrued (`payQhooks`). Today `qhooks()` reads `0x0000000000000000000000000000000000000000`.

The splitter was made by StakeKitV3 `0xF13723d3Bd3455a8A0Bc240f23295564f858bA86` in tx `0x5aeb84b3c90fa65a8ed0d36aa7a8b0b0ed4978f89fe0b8e767bb131f4ab2e17d` (block 121995666). The same tx made the staking vault.

## Deployed, but not in the fee path

All of these are deployed on Robinhood Chain and verified on Sourcify. None of them receives $JAZZ creator fees today: the recipient read above is `0x6cF1456958a7853b4E9114e08b723745fCD857A2`.

| Contract | Address | Where it stands |
|---|---|---|
| JazzPayeeSplit ([source](../src/JazzPayeeSplit.sol)) | `0x9aD0d5F3aFc1920e0A702079B9c1E6920Ab648A8` | Built to be the splitter's payee. It splits the 80% part 9125/875 bps between the City wallet `0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906` and the Cats' pay wallet `0x7fe58713770D6fa2999bc7bCd9255e7a4556B09B`. **Pending:** it takes over only when the City wallet calls `setPayee` on the splitter. `payee()` still reads the City wallet. |
| JazzRevenueRouter ([source](../src/JazzRevenueRouter.sol)) | `0xde8cf7fCF15476759677A53ec120943a2041c0d0` | Not routed. No fee path points at it. |
| StakeSplitterV2 (router variant) | `0x9259Bd07f77910c0a5791321A4E8E54619937BC8` | Not the recipient. Its `vault()` is JazzRevenueRouter. |
| TimedSplitter ([source at its deploy commit](https://github.com/nebulamji/stakekit/blob/723fde0888bdec5cf2857e5dcbc7cc1c6a70dd8f/src/TimedSplitter.sol)) | `0xf51126f485Edb3a472aB8eaF2c7792A4Ea5e53B9` | Not the recipient. Its source isn't on main. |
| JazzFlywheelSplitterV3 | `0x441124cFb969cD52a5b7eC704f5C0d197B3d1Ed7` | Not the recipient. It was superseded on Nov 28. |

The full records, with deploy txs and runtime codehashes, are in [`deployments/robinhood-4663.json`](../deployments/robinhood-4663.json).

## Check it yourself

These use [Foundry](https://book.getfoundry.sh/)'s `cast`. Any Robinhood Chain RPC works.

They read the latest block, so they show the route as it stands when you run them. Step 1 checks that Pons still pays the splitter on this page; if it doesn't, the rest describes a route that is no longer live. If `payee()` reads JazzPayeeSplit `0x9aD0d5F3aFc1920e0A702079B9c1E6920Ab648A8`, the payee switch in the table above has happened since this snapshot. Any other new payee means the route changed in some other way. To read the snapshot itself, add `--block 137565839` and use an RPC that serves historical state; the public RPC below doesn't.

```sh
RPC=https://rpc.mainnet.chain.robinhood.com
JAZZ=0x1f243c6638a6BEcd787f326b240227687A3835Bc
SPLITTER=0x6cF1456958a7853b4E9114e08b723745fCD857A2
VAULT=0x0E96f2514d87B7B48BE2E4ae506A9dc274B5183d

# 1. Who receives $JAZZ creator fees? The 4th 32-byte word is the recipient.
RECIPIENT=0x$(cast call 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e "getLaunchedToken(address)" $JAZZ --rpc-url $RPC \
  | cut -c 3- | fold -w 64 | sed -n 4p | cut -c 25-)
echo $RECIPIENT   # 0x6cf1456958a7853b4e9114e08b723745fcd857a2
if [ ${#RECIPIENT} -ne 42 ]; then echo "READ ERROR: the RPC gave no recipient; nothing was checked, so try again or use another Robinhood Chain RPC"
elif [ "$RECIPIENT" = "$(echo $SPLITTER | tr 'A-F' 'a-f')" ]; then echo "Pons pays the splitter on this page"
else echo "STOP: the recipient changed since this snapshot; the reads below describe the old route"; fi

# 2. How the splitter shares each fee.
cast call $SPLITTER "HOLDER_BPS()(uint16)" --rpc-url $RPC   # 2000 = 20% to the vault
cast call $SPLITTER "vault()(address)"     --rpc-url $RPC   # 0x0E96f2514d87B7B48BE2E4ae506A9dc274B5183d, the $JAZZ staking vault
cast call $SPLITTER "payee()(address)"     --rpc-url $RPC   # 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906, the other 80%
cast call $SPLITTER "coin()(address)"      --rpc-url $RPC   # 0x1f243c6638a6BEcd787f326b240227687A3835Bc, $JAZZ

# 3. The staking vault's builder share, and who gets it.
cast call $VAULT "builder()(address)"   --rpc-url $RPC      # 0xA9Eb5e076910915Adf8F4121eBaA7C8EE0bA0298
cast call $VAULT "builderBps()(uint16)" --rpc-url $RPC      # 1000 = 10%
cast call 0xA9Eb5e076910915Adf8F4121eBaA7C8EE0bA0298 "NJC()(address)" --rpc-url $RPC                     # 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906
cast call 0xA9Eb5e076910915Adf8F4121eBaA7C8EE0bA0298 "bringerOf(address)(address)" $VAULT --rpc-url $RPC  # 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906
cast call 0xA9Eb5e076910915Adf8F4121eBaA7C8EE0bA0298 "qhooks()(address)" --rpc-url $RPC                  # 0x0000000000000000000000000000000000000000

# 4. The pending payee switch: what JazzPayeeSplit is bound to, and whether it is the payee yet.
cast call 0x9aD0d5F3aFc1920e0A702079B9c1E6920Ab648A8 "SPLITTER()(address)" --rpc-url $RPC  # 0x6cF1456958a7853b4E9114e08b723745fCD857A2
cast call $SPLITTER "payee()(address)" --rpc-url $RPC
#   0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906: no switch yet (the City wallet)
#   0x9aD0d5F3aFc1920e0A702079B9c1E6920Ab648A8: the switch to JazzPayeeSplit happened
#   any other address: the route changed some other way; re-read everything

# 5. Source: the verified source on Sourcify and this repo's file should print the same sha256.
#    Run from the repo root.
curl -s "https://sourcify.dev/server/v2/contract/4663/$SPLITTER?fields=sources" \
  | jq -j '.sources["src/StakeSplitterV2.sol"].content' | sha256sum
sha256sum src/StakeSplitterV2.sol
curl -s https://sourcify.dev/server/v2/contract/4663/$SPLITTER | jq .match   # "match": the verified source compiles to the deployed code
```

Sourcify reports these contracts as `match`: the source and the deployed code match. It does not report them as `exact_match`, because the build sets `bytecode_hash = none`, so there is no metadata hash to compare.
