# Slither triage: TimedStakeVault (2026-11-24)

Slither (CI, 102 detectors) returned 47 results across 11 detectors. None is a bug. The five medium and high detectors below
are excluded from the CI gate for this contract, with the reason for each. Any other medium or high finding fails CI.

| Detector | Where | Why it is not a bug |
|---|---|---|
| weak-prng (high) | `nextEpochDay`, `_advance` | `% EPOCH_DAYS` places weekly epochs on the day grid. Nothing is random and nothing depends on unpredictability. |
| reentrancy-balance (high) | `deposit`, `harvest`, `withdraw` | Every external entry point holds the `guarded` lock, so nothing can re-enter the vault between the balance read and the check. The balance diffs are deliberate exactness checks: the coin must arrive whole, and a claim must pay exactly what the underlying vault reports. The only external targets are the immutable coin, quote and underlying vault. |
| reentrancy-no-eth (medium) | `claim` loop | Same lock. Each iteration settles before it pays, and nothing can call back into the vault. |
| divide-before-multiply (medium) | `deposit` (unit), `_roll` (rate) | Intended. Weight is an integer unit times (10 + steps), so the boost steps add up exactly. In `_roll`, the rounding remainder stays queued for the next epoch. The invariant tests prove payouts never exceed funding. |
| incorrect-equality (medium) | `dt == 0`, `lastDay == today`, balance diffs | Exact comparisons by design. No external party can move a compared balance mid-call: there are no callbacks, and the lock holds. |

Low and informational (not gated): calls-loop (one claim batch pays several owners; claim one id to isolate a blocked
receiver), reentrancy-benign and reentrancy-events (same lock), timestamp (the contract is a time schedule),
low-level-calls (checked token calls), missing-zero-check (the constructor calls `underlying.token()`, so a zero
address reverts).
