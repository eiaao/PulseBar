# Claude Code status line for Windows: remaining quota and today's tokens from PulseBar. See docs/status-file.md.
# Reads only status.json, never goes online, and needs nothing but the Windows PowerShell 5.1 that ships with Windows.
# To read another file, pass its path as the first argument.
# Keep this file ASCII: PowerShell 5.1 reads scripts without a BOM in the system code page.
param([string]$File = "$env:LOCALAPPDATA\PulseBar\status.json")

$providers = @()   # show only these, e.g. @('claude', 'codex'); empty means all
$stale = 20        # minutes before data counts as old; PulseBar refreshes at least every 15

[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
if (-not (Test-Path -LiteralPath $File)) { 'PulseBar: no status.json'; exit }
$status = Get-Content -LiteralPath $File -Raw -Encoding UTF8 | ConvertFrom-Json
if ($status.version -ne 1) { "PulseBar: unsupported status.json version $($status.version)"; exit }

$reset, $warning, $dot = [char]0x21BB, [char]0x26A0, [char]0xB7
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$culture = [Globalization.CultureInfo]::InvariantCulture

function Span($s) {
    if ($s -ge 86400) { '{0}d{1}h' -f [Math]::Floor($s / 86400), [Math]::Floor($s % 86400 / 3600) }
    elseif ($s -ge 3600) { '{0}h{1}m' -f [Math]::Floor($s / 3600), [Math]::Floor($s % 3600 / 60) }
    else { '{0}m' -f [Math]::Floor($s / 60) }
}
function Tokens($n) {
    if ($n -ge 1e9) { ($n / 1e9).ToString('0.##', $culture) + 'B' }
    elseif ($n -ge 1e6) { ($n / 1e6).ToString('0.#', $culture) + 'M' }
    elseif ($n -ge 1e3) { ($n / 1e3).ToString('0.#', $culture) + 'K' }
    else { "$n" }
}
# Old data has to say how old it is.
function Age($at) { if ($now - $at -gt $stale * 60) { " ($(Span ($now - $at)) old)" } }
# Past the reset time, the percentage belongs to the previous cycle.
function Window($w) {
    if (-not $w.resetsAt) { "$($w.name) $($w.remaining)%" }
    elseif ($w.resetsAt -le $now) { "$($w.name) ?" }
    else { "$($w.name) $($w.remaining)% $reset$(Span ($w.resetsAt - $now))" }
}

$parts = @(foreach ($s in $status.sources) {
    if ($providers -and $providers -notcontains $s.provider) { continue }
    if (-not $s.error -and -not $s.windows) { continue }
    $text = $s.name
    if ($s.windows) { $text += ' ' + (@($s.windows | ForEach-Object { Window $_ }) -join ', ') }
    if ($s.readAt) { $text += Age $s.readAt }
    if ($s.error) { $text += " $warning $($s.error)" }
    $text
})
if ($status.today) { $parts += "Today $(Tokens $status.today.tokens)$(Age $status.today.readAt)" }
if ($parts) { $parts -join " $dot " } else { 'PulseBar: nothing to show' }
