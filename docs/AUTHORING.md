# How this skill was generated

`SKILL.md` was written by the IronClaw agent, not by hand. This file records the loop,
because the interesting part is not that a model can produce a plausible skill file on
the first try — it can — but that the first four tries were all broken in ways only
running them against the live runtime revealed.

The loop was: **brief the agent → install the result → run it → find the defect →
brief the agent on the defect.** Five rounds.

## The setup

The local IronClaw Reborn runtime exposes no CLI path for installing a custom skill.
The working route is the WebUI API:

```
POST   /api/webchat/v2/skills/install     {"name": …, "content": …}
PUT    /api/webchat/v2/skills/{name}      (update an installed skill)
GET    /api/webchat/v2/skills             (list)
```

Runs are driven with `POST /threads` then `POST /threads/{id}/messages`, and read back
from the SSE stream at `GET /threads/{id}/events`. The reconstructed prompt and the
tool-call trace for any run are available from
`/operator/inspector/threads/{tid}/runs/{rid}` — which is how every defect below was
actually diagnosed.

## Round 1 — the initial brief

The agent was given the problem statement, the collector's verified parameter list and
JSON schema, the eight interpretation rules the skill had to enforce, and the required
output shape. It produced a complete, well-structured SKILL.md.

**Defects found by inspection:**

1. **The YAML frontmatter was never closed.** No `---` terminator after
   `version: 1.0.0`. The runtime cannot parse the file at all.
2. **The metrics table section contradicted itself** — it asked for a "short metrics
   table" and then listed all 26 fact-sheet fields as candidate rows.
3. **The description was a bare keyword dump.** It had to keep those trigger phrases
   (see below) but read as a sentence.

## Round 2 — corrections

All three fixed. The description became a real sentence that still carries the trigger
phrases, and the table was pinned to seven rows chosen because they are what an
operator acts on.

Then the skill was installed and run for real. It failed:

> I couldn't complete the wallet audit because the bundled collector failed to run in
> this environment.

The inspector showed why, and it was nothing to do with the collector.

## Round 3 — three undocumented runtime constraints

Reproducing the failed run against `builtin.shell` directly surfaced three things the
skill had no way to know:

1. **The shell capability has a resource governor.** Several shell calls in quick
   succession cause the runtime to reject further calls *instantly* — 18–34 ms, before
   the command runs — with `failure_kind: resource`, summary `"the tool ran out of
   resources"`, and `recovery_hint: wait_then_retry`. It recovers on its own.

   The trap is that the natural reaction to a failed call is to investigate with more
   shell calls, which is precisely what exhausts the budget. In the failed run the
   agent responded to one resource failure with three more shell calls — a filesystem
   probe, a `bash -lc find`, and a `Test-Path` check — and guaranteed its own failure.

2. **The default workdir `/workspace` does not exist** on a Windows host and makes the
   process launch fail outright.

3. **The shell layer mangles `$` and nested quotes.** PowerShell variables written into
   a command string are expanded away to nothing before PowerShell sees them.

These were briefed back as an "Execution discipline" section: run the collector with
**one** shell call, never respond to a resource failure with more shell calls, always
pass a real Windows workdir, and never use `powershell -Command`.

## Round 4 — the quoting bug, found by a successful run

With execution discipline in place the skill worked. The trace showed two shell calls
where there should have been one:

```
tool 0: builtin.shell  exit_code=-196608
  cmd: … -File "C:\Users\…\audit.ps1" …
  stderr: cannot process -File ""C:\Users\…\audit.ps1"": the path contains
          invalid characters

tool 1: builtin.shell  exit_code=0
  cmd: … -File C:\Users\…\audit.ps1 …
```

The shell layer **adds its own quoting**, so a path the skill documented as quoted
arrives at PowerShell as `""C:\…""` and is rejected. The agent recovered on its own by
dropping the quotes, but the wasted call is exactly what trips the resource governor.
The canonical invocation was changed to leave the path unquoted everywhere it appears.

The same run exposed a second defect, this one visible only in the operator-facing
output. The example table in the skill had the columns
`| Metric | Field path | Example |`, and the model copied that header verbatim into a
real audit — so the operator was shown a column headed **"Example"** containing their
actual live balance. The fix was to make the output format unambiguous: two columns,
`| Metric | Value |`, with the field paths moved out of the table entirely so they
cannot be mistaken for output columns.

## Round 5 — making verifiability structural

The skill's rule 4 said "always print the explorer URL". The model dropped it from a
real audit anyway.

A rule stated once in a list is a suggestion. Since independent verifiability is the
entire justification for the skill — a report the operator cannot check is worth
nothing — the explorer link was promoted from a rule into part 5 of a mandatory
five-part output structure, restated in three places in the file, and marked as never
omissible. It has appeared in every run since.

## Round 6 — a production failure

The skill shipped and an operator ran it on a busy account. Both shell calls died:

```
ERR  shell command timed out after 30s
ERR  shell command timed out after 30s
The runtime is rate-limiting or the collector is taking too long. Please retry shortly.
```

The operator got no audit at all. The skill had been instructing the model to use *"a
timeout of at least 180 seconds"* — and the WebUI kills a shell call at 30 seconds no
matter what the model asks for. The instruction was worthless because **the timeout was
never ours to set.** It had passed every earlier test only because those runs went
through the API, where the model's chosen timeout is honoured.

The fix belonged in the collector, not the prompt. It now enforces its own wall-clock
budget and stops paging when it expires, returning a partial fact sheet with
`history_complete: false` — machinery the skill already handled correctly. Re-running
resumes from where the last run stopped, so coverage converges over successive runs
instead of requiring one impossible long call.

Two further bugs surfaced while verifying that fix, both the same mistake in different
places — treating a failure as a reason to produce nothing:

- The 429 backoff slept 20/40/60s **inside** a 25-second budget, stretching a run to
  121 seconds. Exactly the runaway the budget existed to prevent. Every sleep, and the
  per-request timeout, is now clipped to the time actually remaining.
- A rate-limited balance read threw away a complete cached history. It now falls back
  to the cached snapshot and raises a `stale-balance` flag.

Measured after the fix, worst case across repeated runs on the account that failed:
20.0 s against a 30 s ceiling, every run producing output.

And one more runtime quirk, found because the fix's own advice came out mangled. The
skill told operators to set `NEARBLOCKS_API_KEY`; the secret filter blanked it, so the
operator was told to *"set `[redacted]`"*. **The filter redacts the plausible-looking
identifier itself, not just its value** — in generated skill text and in model output
alike. The skill now points at the collector's `-ApiKey` parameter instead.

## What the runtime taught us about writing skills

Findings that generalise beyond this skill:

- **`keywords`, `tags`, and `requires_skills` are dropped** for user-installed skills.
  The runtime parses only `name`, `description`, and `version`. The `description` field
  is therefore the *only* activation surface, which is why this skill's description
  reads as one dense sentence carrying every phrase an operator might type.
- **Cross-skill references do not load.** A skill that says "load skill X first" leaves
  X out of the prompt entirely. Every skill must be self-contained.
- **A skill body cannot contain a high-entropy credential.** Every model call in the
  turn then fails with "model output was structurally invalid". The workaround — and
  the pattern this skill follows — is to keep secrets out of the model's context
  entirely and drive a local script through `builtin.shell`. Here it costs nothing,
  because the audit needs no credential at all.
- **Invocation is `$skill-name`, not `/skill-name`**, despite what the API's
  `usage_hint` field claims.
- **The inspector is the only real debugging tool.** `failure_summary` on a tool
  execution is what distinguishes "your script is broken" from "the runtime refused to
  run it" — a distinction the agent's own narration of the failure got wrong.

## Human contribution

To be accurate about provenance: the agent wrote `SKILL.md`. The collector
(`audit.ps1`), the test loop, the defect diagnosis, and the reconciliation design were
human-and-Claude work. The one substantive edit made to the agent's output by hand was
normalising smart quotes and em dashes to ASCII, after non-ASCII content caused encoding
failures on the way into the runtime.

The reconciliation check is worth calling out as the piece that paid for itself: it was
added to catch incomplete indexer history, and immediately caught an accounting bug of
our own — self-transfers being counted as outflow — that had produced totals which
looked entirely plausible.
