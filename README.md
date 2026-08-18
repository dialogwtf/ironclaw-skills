# agent-wallet-audit

An IronClaw skill that turns a NEAR account into an accountability report for the
agent that controls it.

## The problem

AI agents now hold custody wallets and sign transactions unattended. Once you hand an
agent a key, you lose the thing you had with a human operator: an answer to "what did
it actually do with the money?"

A block explorer will show you a list of transactions. It will not tell you:

- how much gas the agent burnt overnight, and whether that rate is accelerating
- whether any transactions failed — **failures still burn gas**, so a broken agent
  quietly drains the wallet while appearing idle
- whether it paid an account it had never paid before
- how many days of runway are left before the wallet dies mid-task
- whether the numbers you are being shown account for *all* the money

That last one matters most. An audit you cannot check is worth nothing, so this skill
is built around a reconciliation: **received − sent − gas must equal the on-chain
balance**. When it does, the report provably accounts for every token that moved. When
it does not, the report says so and refuses to present its totals as trustworthy.

## What it does

```
$agent-wallet-audit
Audit my agent's custody wallet: 70d6bf37…50d0cf65
It ran unattended overnight. Use a 2 day window.
```

```
Books balance: received minus sent minus gas equals the on-chain balance exactly.

| Metric               | Value             |
|----------------------|-------------------|
| Balance              | 0.483583 NEAR     |
| Signed transactions  | 61                |
| Gas burnt (lifetime) | 0.011417 NEAR     |
| Gas per transaction  | 0.000187 NEAR     |
| Burn rate per day    | 0.005708 NEAR/day |
| Runway in days       | 84                |
| Failure rate         | 0%                |

Flags
  low  activity-burst: 50 transactions signed inside the single hour
       2026-08-18 10:00 UTC — check this was a batch, not a retry loop.

Verify independently: https://nearblocks.io/address/70d6bf37…50d0cf65
```

Full transcripts, including the case where the audit refuses to trust itself, are in
[docs/DEMO.md](docs/DEMO.md).

## How it is built

The split is deliberate: **the script does the arithmetic, the model does the
judgement.**

| Part | Role |
|---|---|
| [`scripts/audit.ps1`](skills/agent-wallet-audit/scripts/audit.ps1) | Pulls the account's full signed-transaction history from the public NearBlocks indexer and reduces it to a JSON fact sheet. All numbers, all anomaly detection. Deterministic. |
| [`SKILL.md`](skills/agent-wallet-audit/SKILL.md) | Tells the agent how to run the collector once, how to read the fact sheet, and — mostly — what it is *not allowed* to say. |

A language model should not be adding up yoctoNEAR. It should be telling you that a
1.4% failure rate on a payment agent is worth a look. So every figure in the report
comes from the fact sheet, and the skill forbids inventing, estimating, or
USD-converting anything.

### Detected anomalies

`failed-transactions`, `failure-rate-rising`, `short-runway`, `large-transfer`,
`new-counterparty`, `activity-burst`, `account-deleted`, `history-truncated`,
`unreconciled-balance`.

### Safety properties

- **Read-only.** No private key is involved and none is required.
- **No API key.** The public indexer tier is enough; set `NEARBLOCKS_API_KEY` only to
  lift rate limits on busy accounts.
- **Independently verifiable.** Every report ends with the explorer URL, and the
  reconciliation means a reviewer can re-derive the totals without trusting the agent.
- **Fails loud.** A truncated history is reported as a high-severity flag, not
  silently presented as a complete picture.

## Install

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

This copies the collector to `~\.ironclaw\skills\agent-wallet-audit\scripts\` and
registers `SKILL.md` with the local IronClaw runtime.

A user-installed skill gets no relative or cross-skill path resolution, so the
collector has to be named by absolute path. `SKILL.md` in this repository therefore
carries `{{COLLECTOR_PATH}}` and `{{WORKDIR}}` placeholders instead of any one
machine's paths; the installer fills them in, and refuses to register the skill if a
placeholder is left unsubstituted rather than shipping a path that does not exist.

Then, in IronClaw chat:

```
$agent-wallet-audit  audit <near-account>
```

## Standalone use

The collector is useful on its own, with no agent runtime at all:

```powershell
.\skills\agent-wallet-audit\scripts\audit.ps1 -Account <near-account>
.\skills\agent-wallet-audit\scripts\audit.ps1 -Account <near-account> -Json
.\skills\agent-wallet-audit\scripts\audit.ps1 -Account <near-account> -OutFile report.md
```

| Parameter | Default | Meaning |
|---|---|---|
| `-Account` | required | NEAR account id, or a 64-hex implicit address |
| `-WindowDays` | `7` | Rolling window for burn rate and recency flags |
| `-Json` | off | Emit the fact sheet on stdout |
| `-OutFile` | — | Also write a markdown report |
| `-LargeTransferNear` | `1.0` | Flag single outbound transfers at or above this |
| `-RunwayWarnDays` | `14` | Flag when projected runway falls below this |
| `-MaxPages` | `60` | Indexer pages to read; raise for busy accounts |
| `-TimeBudgetSeconds` | `18` | Wall-clock budget for the indexer pull (see below) |
| `-CacheMinutes` | `10` | Reuse a recent pull instead of re-hitting the indexer |
| `-NoCache` | off | Force a fresh pull |
| `-ApiKey` | `$env:NEARBLOCKS_API_KEY` | Lift the anonymous rate limit |

Sample output: [examples/report-agent-wallet.md](examples/report-agent-wallet.md),
[examples/factsheet-agent-wallet.json](examples/factsheet-agent-wallet.json).

### Time budget and resuming

Agent runtimes cut a shell call off at a fixed timeout — 30 seconds in the IronClaw
WebUI — and a busy account needs far more indexer paging than that. Asking the model
for a longer timeout does not work, because the timeout was never ours to set.

So the collector fits the limit instead of fighting it. It stops paging when
`-TimeBudgetSeconds` runs out, returns everything it has, and reports
`history_complete: false` — which the reconciliation and the high-severity
`history-truncated` flag already handle correctly. **Re-running the same command
resumes where the last run stopped**, so coverage grows monotonically:

```
run 1:  18.6s  pages=20  signed= 84
run 2:  21.6s  pages=21  signed= 84   (balance read refused -> flagged stale)
run 3:  24.0s  pages=24  signed= 99
run 4:  19.8s  pages=31  signed=148
```

The same principle applies to every failure on that path. A rate-limited page fetch,
or even a rate-limited balance read, degrades to a partial audit with an honest flag
rather than to no audit at all — the `stale-balance` flag above is that case. The one
thing the collector will not do is present a partial picture as a complete one.

The real cure for a busy account is a NearBlocks API key (`-ApiKey`, or the
`NEARBLOCKS_API_KEY` environment variable), which lifts the anonymous rate limit and
lets the audit finish in a single pass.

## Provenance

The skill definition was **generated by the IronClaw agent itself** across five
authoring rounds, each one driven by a defect found by testing the previous version
against the live runtime. [docs/AUTHORING.md](docs/AUTHORING.md) records what the agent
was asked, what it got wrong, and what testing uncovered about the runtime — including
three undocumented constraints on the shell capability that the skill now encodes.
