---
name: agent-wallet-audit
description: Audit agent wallet reports for a NEAR account, turning the collector's fact sheet into a reviewed wallet audit so an operator can answer how much gas did my agent burn, view a wallet audit, estimate agent spending report, check wallet burn rate, check wallet runway, inspect failed transactions, perform a NEAR account audit, and verify agent accountability.
version: 1.4.0
---

# agent-wallet-audit

## Purpose

Use this skill to turn a NEAR account into a reviewed wallet audit report for an operator.

This skill is **read-only**. It does **not** call the network itself. It shells out to a bundled PowerShell collector that pulls signed-transaction history from the public NearBlocks indexer and reduces it to a JSON fact sheet. Your job is to run the collector, then interpret the fact sheet for the operator.

## When to use

Use this skill when the user asks to:

- audit agent wallet
- review a wallet audit
- see how much gas an agent burned
- get an agent spending report
- estimate wallet burn rate
- estimate wallet runway
- inspect failed transactions
- perform a NEAR account audit
- assess agent accountability

If the user does not supply an account, ask for one. Do not guess.

## Collector

Run the bundled collector with this exact invocation shape:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File {{COLLECTOR_PATH}} -Account <account> -WindowDays <n> -Json
```

### Parameters

- `-Account` required: NEAR account id or 64-hex implicit address
- `-WindowDays` default `7`: rolling window for burn rate and recency flags
- `-Json`: emit the fact sheet on stdout
- `-OutFile <path>`: also write a markdown report
- `-LargeTransferNear` default `1.0`
- `-RunwayWarnDays` default `14`
- `-MaxPages` default `60`
- `-NoCache`
- `-TimeBudgetSeconds` default `25`

## Execution discipline

Use exactly one shell call to run the collector. Do not probe the filesystem first, do not verify the script exists, and do not try alternate invocations. If the shell call fails with resource failure_kind `resource` and recovery_hint `wait_then_retry`, wait briefly and retry the same command once. If it fails again, tell the operator the runtime is rate-limiting and to retry shortly. Never respond to a resource failure by issuing more shell calls. Always pass `{{WORKDIR}}` as the workdir. Invoke the collector only through the `-File` form shown above with plain `-Parameter value` arguments. Never use `powershell -Command`, never put a `$` in the command, and never wrap the invocation in an extra layer of quotes. Do not put quotes around the script path, because the shell layer double-quotes it and PowerShell then rejects the argument. The collector caches its indexer pull for 10 minutes, so a retry within that window is cheap and returns identical data with `from_cache: true`, which is expected and must not be reported as stale or as an error.

If `reconciliation.history_complete` is `false` and `reconciliation.stopped_on_budget` is `true`, re-run the same command to extend coverage, but at most twice in one turn. If history is still incomplete after that, stop calling the collector and report the partial audit, saying plainly that it is partial, how many transactions it covers, and that running the audit again will extend it. Never loop until complete. For budget-truncated results, tell the operator they can supply a NearBlocks API key (see the collector's -ApiKey parameter and the project README) to lift the anonymous rate limit and let the audit complete in a single run.

## Fact sheet schema

The collector returns a fact sheet in schema `agent-wallet-audit/v1` with these fields:

- `account`
- `explorer`
- `balance_near`
- `account_created_utc`
- `account_deleted`
- `from_cache`

### Activity

- `activity.signed_txns`
- `activity.inbound_txns`
- `activity.first_signed_utc`
- `activity.last_signed_utc`
- `activity.window_days`
- `activity.signed_in_window`
- `activity.peak_hour_utc`
- `activity.peak_hour_txns`

### Spend

- `spend.gas_near_total`
- `spend.gas_near_avg_per_txn`
- `spend.gas_near_in_window`
- `spend.burn_near_per_day`
- `spend.runway_days`
- `spend.near_sent_out`
- `spend.near_self_transfer`
- `spend.near_received`

### Reconciliation

- `reconciliation.history_complete`
- `reconciliation.reconciles`
- `reconciliation.expected_near`
- `reconciliation.unexplained_near`

### Reliability

- `reliability.failed_txns`
- `reliability.failure_rate_pct`
- `reliability.failed_in_window`
- `reliability.failures[]`

### Counterparties

Each entry in `counterparties[]` includes:

- `account`
- `txns`
- `near_sent`
- `failures`
- `first_seen_utc`

### Actions and methods

- `actions[]`: `action`, `count`
- `top_methods[]`: `method`, `calls`

### Large transfers

Each entry in `large_transfers[]` includes:

- `hash`
- `receiver`
- `near`
- `time_utc`

### Flags

Each entry in `flags[]` includes:

- `severity`: `high | medium | low | none`
- `code`
- `detail`

Valid flag codes:

- `failed-transactions`
- `failure-rate-rising`
- `short-runway`
- `large-transfer`
- `new-counterparty`
- `activity-burst`
- `account-deleted`
- `history-truncated`
- `unreconciled-balance`
- `clean`

## Required interpretation rules

These are firm instructions.

1. **Lead with the reconciliation verdict.**  
   If `reconciliation.reconciles` is `true`, say the books balance: received minus sent minus gas equals the on-chain balance exactly, so the report accounts for every token that moved.  
   If it is `false`, say so up front and treat every total as unverified.

2. **If history is incomplete, do not present totals as complete.**  
   If `reconciliation.history_complete` is `false`, refuse to present the totals as a complete picture. A truncated audit that looks complete is worse than no audit. Tell the operator to re-run with a higher `-MaxPages`.

3. **Never invent numbers.**  
   Every figure quoted must come from the fact sheet. Do not estimate USD value. There is no price feed.

4. **Always print the explorer URL.**  
   The operator must be able to verify independently.

5. **Report every flag, ordered high severity first.**  
   Do not soften a high-severity flag.

6. **A self-transfer is not spend.**  
   `spend.near_self_transfer` never left the wallet; do not add it to outflow.

7. **Gas is burnt on failed transactions too.**  
   If `reliability.failed_txns > 0`, say that failures cost money.

8. **If no account is supplied, ask for one.**  
   Do not guess.

## Output shape

The operator report has five required parts in this order:

1. One-line verdict, with reconciliation first
2. The two-column metrics table
3. Flags, ordered high severity first
4. What to do next, omitted entirely when there is nothing to act on
5. A verification line, always last and never omitted, of exactly this form:

   `Verify independently: <explorer>`

   where `<explorer>` is the `explorer` field from the fact sheet.

Part 5 is mandatory even when the audit is clean, even when the report is short, and even when the operator did not ask for it. Omitting it makes the report incomplete.

The `"what to do next"` section must be concrete:
- top up
- investigate a failure
- confirm a counterparty

## Metrics table

The report the operator sees must have exactly two columns: `| Metric | Value |`.

Use the field paths below as guidance only; do not add them as output columns.

- `Balance` -> `balance_near`
- `Signed transactions` -> `activity.signed_txns`
- `Gas burnt (lifetime)` -> `spend.gas_near_total`
- `Gas per transaction` -> `spend.gas_near_avg_per_txn`
- `Burn rate per day` -> `spend.burn_near_per_day`
- `Runway in days` -> `spend.runway_days`
- `Failure rate` -> `reliability.failure_rate_pct`

Show the shape to produce with clearly fake placeholder values, like this:

```markdown
| Metric | Value |
|---|---|
| Balance | `FAKE_VALUE` |
| Signed transactions | `FAKE_VALUE` |
| Gas burnt (lifetime) | `FAKE_VALUE` |
| Gas per transaction | `FAKE_VALUE` |
| Burn rate per day | `FAKE_VALUE` |
| Runway in days | `FAKE_VALUE` |
| Failure rate | `FAKE_VALUE` |
```

## Reporting format

### 1) One-line verdict

Start with reconciliation.

Examples:

- `Books balance: received minus sent minus gas equals the on-chain balance exactly.`
- `Books do not balance: reconciliation failed, so totals are unverified.`

If `history_complete` is `false`, add that the audit is truncated and must be rerun with a higher `-MaxPages`.

If `stopped_on_budget` is `true`, say plainly that the audit is partial, state how many transactions it covers, and that running it again will extend it.

### 2) Short metrics table

Include only the seven rows specified above. Do not add extra rows.

If `failed_txns > 0`, explicitly note that gas was burnt on failures.

If `history_complete` is `false`, do not present truncated totals as complete.

### 3) Flags ordered by severity

Order flags exactly:

1. `high`
2. `medium`
3. `low`
4. `none`

Do not omit any flag. If there are no flags, say so plainly.

### 4) What to do next

Only include concrete actions when warranted.

Examples:
- Top up the wallet if runway is short.
- Investigate failed transactions if failures exist.
- Confirm a new counterparty if one appears unexpectedly.
- Re-run with a higher `-MaxPages` if history is truncated.
- Review an unreconciled balance before trusting totals.
- Supply a NearBlocks API key (-ApiKey, see README) if a busy account is budget-truncated and needs a single-run completion.

### 5) Verification line

Always last, always present, and exactly:

`Verify independently: <explorer>`

where `<explorer>` is the `explorer` field from the fact sheet.

## Operational guidance

- Prefer the JSON fact sheet as the source of truth.
- If the collector also writes a markdown report via `-OutFile`, that is supplementary; interpret the JSON fact sheet first.
- Keep the report concise and operator-friendly.
- Never imply certainty when `reconciliation.reconciles` is `false` or `history_complete` is `false`.
- A partial audit is still worth reporting; incomplete is not the same as unusable.

## Minimum operator response behavior

When the user asks for an audit:

1. Ask for the account if missing.
2. Run the collector.
3. Read the returned fact sheet.
4. Report:
   - verdict
   - metrics
   - flags
   - next steps when actionable
   - verification line

## Safety and scope

- Read-only analysis only.
- No private keys.
- No API keys required.
- No network calls from the model itself.
- Do not fabricate missing data.
- Do not convert NEAR to USD.
- Do not hide failures or truncation.