# agent-wallet-audit — demonstration

Two live runs against the local IronClaw Reborn runtime
(`openai/gpt-5.4-mini` via NEAR AI), against real NEAR mainnet accounts.
Every figure below can be re-derived from the explorer links.

---

## Run A — a healthy agent wallet

The account is an OutLayer agent-custody wallet that ran unattended overnight.

### Operator input

```
$agent-wallet-audit

Audit my agent's custody wallet: 70d6bf37d86466dcd8c1cc8e1f0520b3e2e7ec64456c814a89b6b10850d0cf65

It ran unattended overnight. I want to know what it actually spent, whether anything
failed, and how long the balance lasts. Use a 2 day window.
```

### Skill output

> Books balance: received minus sent minus gas equals the on-chain balance exactly.
>
> | Metric | Value |
> |---|---|
> | Balance | `0.483583 NEAR` |
> | Signed transactions | `61` |
> | Gas burnt (lifetime) | `0.011417 NEAR` |
> | Gas per transaction | `0.000187 NEAR` |
> | Burn rate per day | `0.005708 NEAR/day` |
> | Runway in days | `84` |
> | Failure rate | `0%` |
>
> - **Flags**
>   - **low** `activity-burst`: 50 transactions signed inside the single hour
>     `2026-08-18 10:00 UTC` — check this was a batch, not a retry loop.
>
> What to do next:
> - Confirm the burst was intentional and not an automated retry loop.
> - No failures were recorded, so there's nothing to investigate there.
> - Runway is about 84 days at the current burn rate, so no immediate top-up is needed.
>
> Verify independently: https://nearblocks.io/address/70d6bf37d86466dcd8c1cc8e1f0520b3e2e7ec64456c814a89b6b10850d0cf65

### Why this run is the interesting one

The wallet received 0.5 NEAR and now holds 0.483583. The report claims 0.005 NEAR sent
out and 0.011417 NEAR burnt as gas:

```
0.5 − 0.005 − 0.011417 = 0.483583   ← exactly the on-chain balance
```

The books close to the yoctoNEAR, which is what licenses the phrase "accounts for every
token that moved".

Getting there required fixing a real accounting bug during development. 11 of the 61
transactions were **self-transfers**, and counting them as outflow overstated spend by
0.0011 NEAR and broke the reconciliation. A self-transfer never leaves the wallet;
`near_self_transfer` now tracks it separately, and the skill forbids adding it to
outflow. Without the reconciliation check, that bug would have shipped silently — the
totals looked perfectly reasonable.

The `activity-burst` flag correctly caught the 50-transaction batch that ran at
10:00 UTC. It is benign here, and the skill says so rather than escalating it.

### Execution trace

From the runtime inspector, `builtin.shell`, one call, first try:

```
tool 0: builtin.shell  ok=yes  849ms
  cmd: powershell -NoProfile -ExecutionPolicy Bypass -File
       C:\Users\Zver\.ironclaw\skills\agent-wallet-audit\scripts\audit.ps1
       -Account <account> -WindowDays 2 -Json
stats: calls=1 ok=1 failed=0
```

---

## Run B — the audit refusing to trust itself

The same skill pointed at a busy human wallet, deliberately capped at 5 pages of
indexer history so the data is incomplete. **This is the important demo**: the failure
mode of an audit tool is not being wrong, it is being confidently incomplete.

### Operator input

```
$agent-wallet-audit

Audit the account ramankuntsevich.tg over a 30 day window. Cap it at 5 pages of
indexer history with -MaxPages 5 so this stays quick.
```

### Skill output

> Books do not balance: reconciliation failed, so totals are unverified. The audit is
> truncated by the 5-page cap and must be rerun with a higher `-MaxPages`.
>
> | Metric | Value |
> |---|---|
> | Balance | `0.14021 NEAR` |
> | Signed transactions | `16` |
> | Gas burnt (lifetime) | `0.037141 NEAR` |
> | Gas per transaction | `0.002321 NEAR` |
> | Burn rate per day | `0.001238 NEAR/day` |
> | Runway in days | `113` |
> | Failure rate | `0%` |
>
> **Flags**
> - **high** — `history-truncated`: The indexer returned more than 5 pages; totals
>   cover only the most recent slice. Re-run with a higher `-MaxPages`.
> - **medium** — `large-transfer`: 4 outbound transfer(s) at or above 1 NEAR. Confirm
>   each was an intended payment.
>
> **What to do next**
> - Re-run with a higher `-MaxPages` before trusting the totals.
> - Confirm each large outbound transfer was intentional.
>
> Verify independently: https://nearblocks.io/address/ramankuntsevich.tg

Note what did *not* happen: the model had a clean-looking table in front of it — 16
transactions, zero failures, 113 days of runway — and still led with the fact that the
numbers are unverified. The reconciliation and truncation checks are structural, so
there is no reading of the fact sheet in which a partial audit looks complete.

### The same account, read in full

Run directly, with the page cap raised, the picture is completely different:

```
  account   : ramankuntsevich.tg
  signed    : 417 transactions (139 in the last 30d)
  gas burnt : 0.741790 NEAR lifetime, 0.001779 avg/txn
  failures  : 6 (1.44%)

  Flags:
    [low]    failed-transactions: 6 of 417 signed transactions failed on chain (1.4%).
             Gas is still burnt on failure.
    [medium] large-transfer: 30 outbound transfer(s) at or above 1 NEAR.
    [medium] new-counterparty: 14 account(s) received funds from this wallet for the
             first time in the last 30d: grecha.tkn.near, usmen.hot.tg,
             dca.deltatrade.near, stake.dao, meta-pool.near, …
    [low]    activity-burst: 29 transactions signed inside the single hour
             2026-08-13 21:00 UTC
    [high]   history-truncated: The indexer returned more than 60 pages.
```

16 transactions versus 417; zero failures versus six. Had the skill presented Run B's
truncated slice as a finished audit, the operator would have walked away believing a
wallet with a 1.4% failure rate had a perfect record.

Even at 60 pages this account is still truncated — it is a heavily-used human wallet,
not an agent one — and the flag stays high-severity until the history is genuinely
complete.

---

## Run C — an account with nothing to do with either of the above

`root.near`, to show the skill is not tuned to one wallet. Nothing about it was
prepared: the account was named for the first time in the prompt.

```
$agent-wallet-audit
Audit the NEAR account root.near with a 7 day window and -MaxPages 3.
```

> Books do not balance: reconciliation failed, so totals are unverified. The audit is
> truncated and must be rerun with a higher `-MaxPages`.
>
> | Metric | Value |
> |---|---|
> | Balance | `2860.165514 NEAR` |
> | Signed transactions | `63` |
> | Gas burnt (lifetime) | `0.01125 NEAR` |
> | Gas per transaction | `0.000179 NEAR` |
> | Burn rate per day | `0 NEAR/day` |
> | Runway in days | `null` |
> | Failure rate | `3.17%` |
>
> Gas was burnt on failed transactions.
>
> - **high** `history-truncated`: the indexer returned more than 3 pages.
> - **medium** `failed-transactions`: 2 of 63 signed transactions failed on chain
>   (3.17%). Gas is still burnt on failure.
> - **medium** `large-transfer`: 4 outbound transfer(s) at or above 1 NEAR.
> - **low** `activity-burst`: 55 transactions signed inside the single hour
>   2026-04-29 15:00 UTC.
>
> Verify independently: https://nearblocks.io/address/root.near

Two things worth noting. The `failed-transactions` flag fires here for the first time
across these runs — 2 of 63, and the report says plainly that the gas was spent anyway.
And the account has been idle recently, so burn rate is `0` and `runway_days` comes back
`null`; the skill reports the null rather than dividing by zero or inventing an
"infinite runway".

---

## Standalone collector

No agent runtime required:

```
$ ./audit.ps1 -Account 70d6bf37…50d0cf65 -WindowDays 2

Agent wallet audit
  account   : 70d6bf37d86466dcd8c1cc8e1f0520b3e2e7ec64456c814a89b6b10850d0cf65
  balance   : 0.483583 NEAR
  signed    : 61 transactions (61 in the last 2d)
  gas burnt : 0.011417 NEAR lifetime, 0.000187 avg/txn
  sent out  : 0.005000 NEAR   received: 0.500000 NEAR   self: 0.001100 NEAR
  books     : balanced
  burn rate : 0.005708 NEAR/day -> runway 84 days
  failures  : 0 (0.00%)

  Flags:
    [low] activity-burst: 50 transactions signed inside the single hour
          2026-08-18 10:00 UTC -- check this was a batch, not a retry loop.
```

Machine-readable output for the same run is in
[../examples/factsheet-agent-wallet.json](../examples/factsheet-agent-wallet.json);
the markdown report is in
[../examples/report-agent-wallet.md](../examples/report-agent-wallet.md).
