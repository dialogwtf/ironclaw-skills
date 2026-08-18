<#
    agent-wallet-audit -- deterministic collector.

    Pulls the complete signed-transaction history of a NEAR account from the public
    NearBlocks indexer and reduces it to an audit fact sheet: spend, failure rate,
    counterparties, burn rate, runway, and mechanically-detected anomalies.

    No API key. No private key. Read-only. Every number here can be re-derived by a
    reviewer from https://nearblocks.io/address/<account>, which is the point --
    an accountability report nobody has to take the agent's word for.

    Usage:
        powershell -File audit.ps1 -Account <near-account>
        powershell -File audit.ps1 -Account <near-account> -Json
        powershell -File audit.ps1 -Account <near-account> -WindowDays 7 -OutFile report.md
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Account,

    # Rolling window used for burn-rate, runway and "recent activity" anomalies.
    [int]$WindowDays = 7,

    # Emit the fact sheet as JSON on stdout (this is what the skill consumes).
    [switch]$Json,

    # Also write a human-readable markdown report here.
    [string]$OutFile,

    # Flag any single outbound transfer at or above this many NEAR.
    [double]$LargeTransferNear = 1.0,

    # Flag when projected runway drops below this many days.
    [int]$RunwayWarnDays = 14,

    [int]$MaxPages = 60,

    # Wall-clock budget for the indexer pull. Agent runtimes cut a shell call off at a
    # fixed timeout (30s in the IronClaw WebUI), and a busy account needs far more
    # paging than that. Rather than depend on a generous timeout we never control,
    # stop paging when the budget runs out and report the history as incomplete --
    # which the reconciliation and `history-truncated` flag already handle correctly.
    # Successive runs resume where the last one stopped, so coverage converges.
    # 18s, not 25s: the runtime's 30s ceiling has to also absorb PowerShell start-up and
    # the final request already in flight when the budget expires. Measured runs landed
    # at 26s with a 25s budget, which is too close to the edge to be reliable.
    [int]$TimeBudgetSeconds = 18,

    # NearBlocks works without a key, but the anonymous tier rate-limits hard and a
    # busy account needs many pages. Set NEARBLOCKS_API_KEY to lift the ceiling.
    [string]$ApiKey = $env:NEARBLOCKS_API_KEY,

    # Reuse a recent raw pull instead of hammering the indexer. Audits get re-run a
    # lot (that is the point), and the answer does not change minute to minute.
    [int]$CacheMinutes = 10,

    [switch]$NoCache
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$YOCTO = [double]1e24
$API   = 'https://api.nearblocks.io/v1'

$script:NbHeaders = @{ Accept = 'application/json' }
if ($ApiKey) { $script:NbHeaders['Authorization'] = "Bearer $ApiKey" }

$script:Deadline = [DateTime]::MaxValue

function Get-NbJson {
    param([string]$Uri)
    # The anonymous tier rate-limits per minute, so a 429 needs a minute-scale wait.
    # But the wait must never outlive the caller's time budget -- an earlier version
    # backed off 20/40/60s and blew a 25s budget out to 121s, which is exactly the
    # runaway that gets a shell call killed by the agent runtime. So every sleep is
    # clipped to the time actually remaining, and we give up cleanly when it is gone.
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            # Clamp to the budget too. Otherwise a request started just under the
            # deadline can still hang for its own full timeout and push the process
            # past the runtime's ceiling -- the exact failure the budget exists to stop.
            $left = [int][Math]::Ceiling(($script:Deadline - [DateTime]::UtcNow).TotalSeconds)
            $to   = [Math]::Max(3, [Math]::Min(20, $left))
            return Invoke-RestMethod -Uri $Uri -TimeoutSec $to -Headers $script:NbHeaders
        } catch {
            $code = $null
            try { $code = [int]$_.Exception.Response.StatusCode } catch {}
            if ($attempt -eq 4 -or ($code -and $code -ne 429 -and $code -lt 500)) { throw }

            $want      = if ($code -eq 429) { 20 * $attempt } else { 3 * $attempt }
            $remaining = ($script:Deadline - [DateTime]::UtcNow).TotalSeconds
            if ($remaining -le 1) {
                throw "NearBlocks is rate-limiting and the time budget is spent. Re-run to resume, or supply a NearBlocks API key via -ApiKey."
            }
            Start-Sleep -Seconds ([Math]::Max(1, [Math]::Min($want, $remaining - 1)))
        }
    }
}

function ConvertTo-Utc {
    param($NsTimestamp)
    if (-not $NsTimestamp) { return $null }
    return [DateTimeOffset]::FromUnixTimeMilliseconds([long]([double]$NsTimestamp / 1e6)).UtcDateTime
}

# ---- 1. raw pull (cached) --------------------------------------------------

$cacheDir  = Join-Path $env:TEMP 'agent-wallet-audit'
$cacheFile = Join-Path $cacheDir ((($Account -replace '[^A-Za-z0-9._-]', '_')) + '.json')
$cached    = $null

if (-not $NoCache -and $CacheMinutes -gt 0 -and (Test-Path $cacheFile)) {
    $age = (New-TimeSpan -Start (Get-Item $cacheFile).LastWriteTimeUtc -End ([DateTime]::UtcNow)).TotalMinutes
    if ($age -lt $CacheMinutes) {
        try { $cached = Get-Content $cacheFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $cached = $null }
    }
}

$clock = [Diagnostics.Stopwatch]::StartNew()
$script:Deadline = [DateTime]::UtcNow.AddSeconds($TimeBudgetSeconds)

# A cache entry is both a fast path and a resume point: `exhausted` records whether the
# previous run reached the end of the history or merely ran out of time.
$rows      = @()
$startPage = 1
$exhausted = $false
$fromCache = $false

if ($cached) {
    $rows      = @($cached.rows)
    $startPage = [int]$cached.pages_read + 1
    $exhausted = [bool]$cached.exhausted
    $fromCache = $true
}

# Balance drives runway and the reconciliation, so it is read fresh on every run --
# one request. If even that is refused, fall back to cache and say so.
$acct         = $null
$balanceStale = $false
try {
    $acct = (Get-NbJson "$API/account/$Account").account | Select-Object -First 1
} catch {
    # Same principle as the paging loop: a rate-limited balance read is not a reason to
    # produce nothing when the history is already on disk. Fall back to the cached
    # snapshot and mark the balance stale, so runway is read with the right suspicion.
    if ($cached -and $cached.account) {
        $acct         = $cached.account
        $balanceStale = $true
    } else {
        throw ("Could not read account state for '{0}': {1}" -f $Account, $_.Exception.Message)
    }
}
if (-not $acct) { throw "Account '$Account' not found on NEAR mainnet." }

$budgetHit  = $false
$fetchError = $null
$page       = $startPage - 1

if (-not $exhausted) {
    for ($page = $startPage; $page -le $MaxPages; $page++) {
        if ($clock.Elapsed.TotalSeconds -ge $TimeBudgetSeconds) { $budgetHit = $true; break }
        try {
            $resp = Get-NbJson "$API/account/$Account/txns?per_page=25&page=$page"
        } catch {
            # Losing the indexer mid-pull is not a reason to produce nothing. Keep the
            # pages already read, mark the history incomplete, and let the caller see a
            # partial audit that says plainly that it is partial.
            $fetchError = $_.Exception.Message
            $budgetHit  = $true
            break
        }
        if (-not $resp.txns -or $resp.txns.Count -eq 0) { $exhausted = $true; break }
        $rows += $resp.txns
        if ($resp.txns.Count -lt 25) { $exhausted = $true; break }
        Start-Sleep -Milliseconds 350
    }
    if (-not $exhausted -and -not $budgetHit -and $page -gt $MaxPages) { $page = $MaxPages + 1 }
} else {
    $page = $startPage - 1
}

if ($fetchError -and $rows.Count -eq 0) {
    throw ("Could not read any transaction history for '{0}': {1}" -f $Account, $fetchError)
}

$pagesRead = [Math]::Max(0, [Math]::Min($page, $MaxPages))

if (-not $NoCache -and $CacheMinutes -gt 0) {
    try {
        if (-not (Test-Path $cacheDir)) { New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null }
        $payload = [ordered]@{ account = $acct; rows = $rows; pages_read = $pagesRead; exhausted = $exhausted }
        [System.IO.File]::WriteAllText($cacheFile, ($payload | ConvertTo-Json -Depth 12 -Compress), (New-Object System.Text.UTF8Encoding($false)))
    } catch { Write-Verbose "Cache write skipped: $_" }
}

if (-not $acct) { throw "Account '$Account' not found on NEAR mainnet." }

$balanceNear = [double]$acct.amount / $YOCTO
$createdUtc  = ConvertTo-Utc $acct.created.block_timestamp
$deleted     = [bool]$acct.deleted.block_timestamp

# The indexer returns receipts, so one transaction_hash appears several times (the
# gas-refund receipt is attributed to `system`). Collapse to transactions, keeping
# the receipt the wallet itself signed so predecessor/receiver mean what they say.
$byHash = @{}
foreach ($r in $rows) {
    $h = $r.transaction_hash
    if (-not $byHash.ContainsKey($h)) { $byHash[$h] = $r }
    elseif ($r.predecessor_account_id -eq $Account) { $byHash[$h] = $r }
}
$txns = @($byHash.Values | Sort-Object { [double]$_.block_timestamp })

$signed  = @($txns | Where-Object { $_.predecessor_account_id -eq $Account })
$inbound = @($txns | Where-Object { $_.predecessor_account_id -ne $Account -and $_.predecessor_account_id -ne 'system' -and $_.receiver_account_id -eq $Account })

# ---- 3. spend, outcome, counterparties ------------------------------------

$feeTotal     = 0.0
$depositOut   = 0.0
$depositSelf  = 0.0
$depositIn    = 0.0
$failed       = @()
$counterparty = @{}
$actionKinds  = @{}
$methods      = @{}
$largeXfers   = @()

foreach ($t in $signed) {
    $fee = 0.0
    if ($t.outcomes_agg -and $t.outcomes_agg.transaction_fee) { $fee = [double]$t.outcomes_agg.transaction_fee / $YOCTO }
    $feeTotal += $fee

    $dep = 0.0
    if ($t.actions_agg -and $t.actions_agg.deposit) { $dep = [double]$t.actions_agg.deposit / $YOCTO }
    # A transfer to itself never leaves the account -- counting it as spend would
    # overstate outflow and break the reconciliation below. Agents keep-alive/probe
    # with self-transfers often enough that this matters.
    if ($t.receiver_account_id -eq $Account) { $depositSelf += $dep } else { $depositOut += $dep }

    $ok = $true
    if ($t.outcomes -and $null -ne $t.outcomes.status) { $ok = [bool]$t.outcomes.status }
    if (-not $ok) {
        $failed += [pscustomobject]@{
            hash     = $t.transaction_hash
            receiver = $t.receiver_account_id
            time_utc = (ConvertTo-Utc $t.block_timestamp).ToString('yyyy-MM-dd HH:mm:ss')
            fee_near = [Math]::Round($fee, 6)
        }
    }

    $rcv = $t.receiver_account_id
    if (-not $counterparty.ContainsKey($rcv)) {
        $counterparty[$rcv] = [pscustomobject]@{ account = $rcv; txns = 0; near_sent = 0.0; failures = 0; first_seen = $null }
    }
    $cp = $counterparty[$rcv]
    $cp.txns++
    $cp.near_sent += $dep
    if (-not $ok) { $cp.failures++ }
    if (-not $cp.first_seen) { $cp.first_seen = (ConvertTo-Utc $t.block_timestamp) }

    foreach ($a in @($t.actions)) {
        if (-not $a) { continue }
        $kind = if ($a.action) { $a.action } else { 'UNKNOWN' }
        if (-not $actionKinds.ContainsKey($kind)) { $actionKinds[$kind] = 0 }
        $actionKinds[$kind]++
        if ($a.method) {
            $m = "$($t.receiver_account_id)::$($a.method)"
            if (-not $methods.ContainsKey($m)) { $methods[$m] = 0 }
            $methods[$m]++
        }
    }

    if ($dep -ge $LargeTransferNear -and $rcv -ne $Account) {
        $largeXfers += [pscustomobject]@{
            hash     = $t.transaction_hash
            receiver = $rcv
            near     = [Math]::Round($dep, 6)
            time_utc = (ConvertTo-Utc $t.block_timestamp).ToString('yyyy-MM-dd HH:mm:ss')
        }
    }
}

foreach ($t in $inbound) {
    if ($t.actions_agg -and $t.actions_agg.deposit) { $depositIn += [double]$t.actions_agg.deposit / $YOCTO }
}

# ---- 4. time window, burn rate, runway ------------------------------------

$now       = [DateTime]::UtcNow
$firstTx   = if ($signed.Count) { ConvertTo-Utc $signed[0].block_timestamp } else { $null }
$lastTx    = if ($signed.Count) { ConvertTo-Utc $signed[-1].block_timestamp } else { $null }
$windowCut = $now.AddDays(-$WindowDays)

$recent     = @($signed | Where-Object { (ConvertTo-Utc $_.block_timestamp) -ge $windowCut })
$recentFee  = 0.0
$recentFail = 0
foreach ($t in $recent) {
    if ($t.outcomes_agg -and $t.outcomes_agg.transaction_fee) { $recentFee += [double]$t.outcomes_agg.transaction_fee / $YOCTO }
    $ok = $true
    if ($t.outcomes -and $null -ne $t.outcomes.status) { $ok = [bool]$t.outcomes.status }
    if (-not $ok) { $recentFail++ }
}

$burnPerDay = if ($WindowDays -gt 0) { $recentFee / $WindowDays } else { 0.0 }
$runwayDays = if ($burnPerDay -gt 0) { [Math]::Floor($balanceNear / $burnPerDay) } else { $null }
$avgFee     = if ($signed.Count) { $feeTotal / $signed.Count } else { 0.0 }
$failRate   = if ($signed.Count) { 100.0 * $failed.Count / $signed.Count } else { 0.0 }

# Busiest single UTC hour -- an unattended agent stuck in a retry loop shows up here.
$hourBuckets = @{}
foreach ($t in $signed) {
    $k = (ConvertTo-Utc $t.block_timestamp).ToString('yyyy-MM-dd HH')
    if (-not $hourBuckets.ContainsKey($k)) { $hourBuckets[$k] = 0 }
    $hourBuckets[$k]++
}
$peakHour = $hourBuckets.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1

# ---- 4b. reconciliation ----------------------------------------------------
#
# received - sent - gas should equal the current balance, to the yocto. When it does,
# the report provably accounts for every token that moved. When it does not, value
# entered or left by a path this report did not see (staking rewards, a deleted
# account's refund, or -- the reason to care -- history the indexer did not return),
# and the totals below must not be trusted as complete.

$historyComplete = $exhausted
$expected        = $depositIn - $depositOut - $feeTotal
$unexplained     = $balanceNear - $expected
$reconciles      = ([Math]::Abs($unexplained) -lt 0.0001) -and $historyComplete

# ---- 5. anomaly flags ------------------------------------------------------

$flags = @()

if ($failed.Count -gt 0) {
    $sev = if ($failRate -ge 10) { 'high' } elseif ($failRate -ge 2) { 'medium' } else { 'low' }
    $flags += [pscustomobject]@{
        severity = $sev
        code     = 'failed-transactions'
        detail   = ("{0} of {1} signed transactions failed on chain ({2:N1}%). Gas is still burnt on failure." -f $failed.Count, $signed.Count, $failRate)
    }
}
if ($recentFail -gt 0 -and $recent.Count -gt 0 -and (100.0 * $recentFail / $recent.Count) -gt [Math]::Max(5, $failRate)) {
    $flags += [pscustomobject]@{
        severity = 'high'
        code     = 'failure-rate-rising'
        detail   = ("Failure rate over the last {0}d ({1:N1}%) is worse than the lifetime rate ({2:N1}%)." -f $WindowDays, (100.0 * $recentFail / $recent.Count), $failRate)
    }
}
if ($null -ne $runwayDays -and $runwayDays -lt $RunwayWarnDays) {
    $sev = if ($runwayDays -lt 3) { 'high' } else { 'medium' }
    $flags += [pscustomobject]@{
        severity = $sev
        code     = 'short-runway'
        detail   = ("At the last {0}d burn rate ({1:N6} NEAR/day) the balance of {2:N4} NEAR lasts about {3} more days." -f $WindowDays, $burnPerDay, $balanceNear, $runwayDays)
    }
}
if ($largeXfers.Count -gt 0) {
    $flags += [pscustomobject]@{
        severity = 'medium'
        code     = 'large-transfer'
        detail   = ("{0} outbound transfer(s) at or above {1} NEAR. Confirm each was an intended payment." -f $largeXfers.Count, $LargeTransferNear)
    }
}
$newCps = @($counterparty.Values | Where-Object { $_.first_seen -and $_.first_seen -ge $windowCut })
if ($newCps.Count -gt 0 -and $signed.Count -gt $recent.Count) {
    $flags += [pscustomobject]@{
        severity = 'medium'
        code     = 'new-counterparty'
        detail   = ("{0} account(s) received funds from this wallet for the first time in the last {1}d: {2}." -f $newCps.Count, $WindowDays, (($newCps | ForEach-Object { $_.account }) -join ', '))
    }
}
if ($peakHour -and $peakHour.Value -ge 20) {
    $flags += [pscustomobject]@{
        severity = 'low'
        code     = 'activity-burst'
        detail   = ("{0} transactions signed inside the single hour {1}:00 UTC -- check this was a batch, not a retry loop." -f $peakHour.Value, $peakHour.Key)
    }
}
if ($balanceStale) {
    $flags += [pscustomobject]@{
        severity = 'medium'
        code     = 'stale-balance'
        detail   = 'The indexer refused the balance read, so the balance came from cache. Runway and reconciliation may be out of date.'
    }
}
if ($deleted) {
    $flags += [pscustomobject]@{ severity = 'high'; code = 'account-deleted'; detail = 'This account has been deleted on chain.' }
}
if (-not $historyComplete) {
    $why = if ($fetchError) {
        ("the indexer stopped responding after {0} pages ({1})" -f $pagesRead, $fetchError)
    } elseif ($budgetHit) {
        ("the {0}s time budget ran out after {1} pages" -f $TimeBudgetSeconds, $pagesRead)
    } else {
        ("the {0}-page cap was reached" -f $MaxPages)
    }
    $how = if ($budgetHit) {
        'Re-run the same command: each run resumes where the last one stopped, so repeat until this flag clears.'
    } else {
        'Re-run with a higher -MaxPages.'
    }
    $flags += [pscustomobject]@{
        severity = 'high'
        code     = 'history-truncated'
        detail   = ("Totals cover only the most recent {0} transactions because {1}. {2}" -f $signed.Count, $why, $how)
    }
} elseif (-not $reconciles) {
    $flags += [pscustomobject]@{
        severity = 'medium'
        code     = 'unreconciled-balance'
        detail   = ("{0:N6} NEAR of the balance is not explained by the indexed transfers and gas. Value moved by a path this report cannot see." -f $unexplained)
    }
}
if ($flags.Count -eq 0) {
    $flags += [pscustomobject]@{ severity = 'none'; code = 'clean'; detail = 'No anomalies detected by the mechanical checks.' }
}

# ---- 6. fact sheet ---------------------------------------------------------

$topCps = @($counterparty.Values | Sort-Object txns -Descending | Select-Object -First 10 | ForEach-Object {
    $fs = if ($_.first_seen) { $_.first_seen.ToString('yyyy-MM-dd HH:mm:ss') } else { $null }
    [pscustomobject]@{
        account        = $_.account
        txns           = $_.txns
        near_sent      = [Math]::Round($_.near_sent, 6)
        failures       = $_.failures
        first_seen_utc = $fs
    }
})

$topMethods = @($methods.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 10 | ForEach-Object {
    [pscustomobject]@{ method = $_.Key; calls = $_.Value }
})

$actionSummary = @($actionKinds.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object {
    [pscustomobject]@{ action = $_.Key; count = $_.Value }
})

$report = [ordered]@{
    schema              = 'agent-wallet-audit/v1'
    generated_utc       = $now.ToString('yyyy-MM-ddTHH:mm:ssZ')
    account             = $Account
    explorer            = "https://nearblocks.io/address/$Account"
    account_created_utc = $(if ($createdUtc) { $createdUtc.ToString('yyyy-MM-dd HH:mm:ss') } else { $null })
    account_deleted     = $deleted
    balance_near        = [Math]::Round($balanceNear, 6)
    from_cache          = $fromCache
    balance_stale       = $balanceStale
    activity = [ordered]@{
        signed_txns      = $signed.Count
        inbound_txns     = $inbound.Count
        first_signed_utc = $(if ($firstTx) { $firstTx.ToString('yyyy-MM-dd HH:mm:ss') } else { $null })
        last_signed_utc  = $(if ($lastTx)  { $lastTx.ToString('yyyy-MM-dd HH:mm:ss') }  else { $null })
        window_days      = $WindowDays
        signed_in_window = $recent.Count
        peak_hour_utc    = $(if ($peakHour) { $peakHour.Key } else { $null })
        peak_hour_txns   = $(if ($peakHour) { $peakHour.Value } else { 0 })
    }
    spend = [ordered]@{
        gas_near_total       = [Math]::Round($feeTotal, 6)
        gas_near_avg_per_txn = [Math]::Round($avgFee, 6)
        gas_near_in_window   = [Math]::Round($recentFee, 6)
        burn_near_per_day    = [Math]::Round($burnPerDay, 6)
        runway_days          = $runwayDays
        near_sent_out        = [Math]::Round($depositOut, 6)
        near_self_transfer   = [Math]::Round($depositSelf, 6)
        near_received        = [Math]::Round($depositIn, 6)
    }
    reconciliation = [ordered]@{
        history_complete    = $historyComplete
        reconciles          = $reconciles
        expected_near       = [Math]::Round($expected, 6)
        unexplained_near    = [Math]::Round($unexplained, 6)
        pages_read          = $pagesRead
        stopped_on_budget   = $budgetHit
        elapsed_seconds     = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
    }
    reliability = [ordered]@{
        failed_txns      = $failed.Count
        failure_rate_pct = [Math]::Round($failRate, 2)
        failed_in_window = $recentFail
        failures         = @($failed | Select-Object -First 15)
    }
    counterparties  = $topCps
    actions         = $actionSummary
    top_methods     = $topMethods
    large_transfers = @($largeXfers | Select-Object -First 15)
    flags           = @($flags)
}

# ---- 7. output -------------------------------------------------------------

if ($OutFile) {
    $md = New-Object System.Text.StringBuilder
    [void]$md.AppendLine("# Agent wallet audit -- ``$Account``")
    [void]$md.AppendLine()
    [void]$md.AppendLine("Generated $($report.generated_utc) from the public NearBlocks indexer.")
    [void]$md.AppendLine("Verify independently: <$($report.explorer)>")
    [void]$md.AppendLine()
    [void]$md.AppendLine("| Metric | Value |")
    [void]$md.AppendLine("|---|---|")
    [void]$md.AppendLine("| Balance | $($report.balance_near) NEAR |")
    [void]$md.AppendLine("| Signed transactions | $($report.activity.signed_txns) |")
    [void]$md.AppendLine("| Gas burnt (lifetime) | $($report.spend.gas_near_total) NEAR |")
    [void]$md.AppendLine("| Gas per transaction | $($report.spend.gas_near_avg_per_txn) NEAR |")
    [void]$md.AppendLine("| NEAR sent out | $($report.spend.near_sent_out) NEAR |")
    [void]$md.AppendLine("| Burn rate (last $WindowDays d) | $($report.spend.burn_near_per_day) NEAR/day |")
    [void]$md.AppendLine("| Runway | $($report.spend.runway_days) days |")
    [void]$md.AppendLine("| Failure rate | $($report.reliability.failure_rate_pct)% ($($report.reliability.failed_txns) failed) |")
    $recCell = if ($reconciles) { 'balanced -- received - sent - gas equals the on-chain balance' } else { "$([Math]::Round($unexplained,6)) NEAR unexplained" }
    [void]$md.AppendLine("| Books | $recCell |")
    [void]$md.AppendLine()
    [void]$md.AppendLine("## Counterparties")
    [void]$md.AppendLine()
    [void]$md.AppendLine("| Account | Txns | NEAR sent | Failures | First seen (UTC) |")
    [void]$md.AppendLine("|---|---|---|---|---|")
    foreach ($c in $topCps) { [void]$md.AppendLine("| ``$($c.account)`` | $($c.txns) | $($c.near_sent) | $($c.failures) | $($c.first_seen_utc) |") }
    [void]$md.AppendLine()
    [void]$md.AppendLine("## Flags")
    [void]$md.AppendLine()
    foreach ($f in $flags) { [void]$md.AppendLine("- **$($f.severity)** ``$($f.code)`` -- $($f.detail)") }
    [void]$md.AppendLine()
    [System.IO.File]::WriteAllText($OutFile, $md.ToString(), (New-Object System.Text.UTF8Encoding($false)))
}

if ($Json) {
    $report | ConvertTo-Json -Depth 8 -Compress
    return
}

Write-Host ""
Write-Host "Agent wallet audit" -ForegroundColor Cyan
Write-Host ("  account   : {0}" -f $Account)
Write-Host ("  balance   : {0:N6} NEAR" -f $balanceNear)
Write-Host ("  signed    : {0} transactions ({1} in the last {2}d)" -f $signed.Count, $recent.Count, $WindowDays)
Write-Host ("  gas burnt : {0:N6} NEAR lifetime, {1:N6} avg/txn" -f $feeTotal, $avgFee)
Write-Host ("  sent out  : {0:N6} NEAR   received: {1:N6} NEAR   self: {2:N6} NEAR" -f $depositOut, $depositIn, $depositSelf)
$recTxt = if ($reconciles) { 'balanced' } else { ("{0:N6} NEAR unexplained" -f $unexplained) }
Write-Host ("  books     : {0}" -f $recTxt) -ForegroundColor $(if ($reconciles) { 'Green' } else { 'Yellow' })
Write-Host ("  burn rate : {0:N6} NEAR/day -> runway {1} days" -f $burnPerDay, $runwayDays)
Write-Host ("  failures  : {0} ({1:N2}%)" -f $failed.Count, $failRate) -ForegroundColor $(if ($failed.Count) { 'Yellow' } else { 'Green' })
Write-Host ""
Write-Host "  Flags:" -ForegroundColor Cyan
foreach ($f in $flags) {
    $col = switch ($f.severity) { 'high' { 'Red' } 'medium' { 'Yellow' } 'low' { 'DarkYellow' } default { 'Green' } }
    Write-Host ("    [{0}] {1}: {2}" -f $f.severity, $f.code, $f.detail) -ForegroundColor $col
}
Write-Host ""
if ($OutFile) { Write-Host ("  Markdown report written to {0}" -f $OutFile) -ForegroundColor Cyan }
