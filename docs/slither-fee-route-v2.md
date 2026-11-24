# Slither triage: the $JAZZ fee route v2 (2026-11-24)

**Scope:** DayGridRewards, TimedStakeVaultV2, CatPot, JazzFeeRouter and TimedSplitterV2.
- Every finding was triaged fresh for these contracts. Nothing was carried over from TimedStakeVault's triage.
- The first run returned 151 results. Three of its findings led to code changes:
  - `return-bomb` in CatPot: nested-wallet reads now copy at most a fixed number of bytes back.
  - `reentrancy-no-eth` in JazzFeeRouter: every leg clears what it owes before the transfer and restores it only if the transfer fails.
  - `uninitialized-local`: the locals are now set explicitly.
- The second run returned 114 results. The four medium or high detectors left, below, were each checked by hand, instance by instance. CI excludes only these four for these files. Any other medium or high finding fails the build.

| Detector | Instances | Why it is not a bug |
|---|---|---|
| weak-prng (high) | `nextEpochDay`, `_openAt`, `_advance` | `%` puts epochs and days on the fixed grid. Nothing is random, and nothing depends on being unpredictable. |
| divide-before-multiply (medium) | `_roll` | Intended. The rate is floored. The amount taken off the queue for the epoch is rounded **up** (`ceil(rate × epoch / 1e18)`), so the stream never pays more than it took. The CatPot and V2 invariants found the earlier floor version, which double-streamed dust, and both now pass. |
| incorrect-equality (medium) | `dt == 0`, `lastDay == today`, `% EPOCH_DAYS == 0`, `amount == 0`, token-return checks | Exact comparisons by design, on values no outside party can move mid-call. |
| reentrancy-no-eth (medium) | TimedSplitterV2 `_harvest`: books are written after the escrow claim and the router `fund` | `harvest` holds the splitter's lock, so a re-entering call reverts. `exit()` takes the lock itself before moving the route, and wraps the harvest in try/catch. The only external callees are the immutable Pons escrow, the immutable router and the two tokens. A malicious callee re-entering `exit` would revert inside the caught `fund` call. |

**Low and informational, not gated:**
- `calls-loop`: CatPot `claim` pays several Cats in one call. Claim a single id to isolate a receiver that blocks the transfer.
- `reentrancy-benign`, `reentrancy-events`: covered by the same locks.
- `timestamp`: these contracts are time schedules.
- `low-level-calls`, `assembly`: checked token calls, and the capped read.
- `costly-loop`: bounded by the slot count of a single position, at most 6.
- `missing-zero-check`, `missing-inheritance`, `naming-convention`: style.

**Not in scope:** TimedSplitter (v1) `0xf511…53b9` is deployed but was never pointed at by Pons and won't be. TimedStakeVault (v1) `0x280e…f0fb` has 0 positions and is retired. It carries the old floor rounding, which can pay up to 1 base unit per epoch more than it took off the queue.
