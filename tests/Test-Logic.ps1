# Tests amd-hkids-fix.ps1 without touching the real registry key: the parts that read the
# system or change permissions are replaced with fakes. Also runs the launcher's
# "zip not extracted" branch.
# Run: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Logic.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\amd-hkids-fix.ps1')

$script:failures = 0
function Pass([string]$name) { Write-Host "PASS  $name" -ForegroundColor Green }
function Fail([string]$name, [string]$why) { Write-Host "FAIL  $name  ($why)" -ForegroundColor Red; $script:failures++ }

# ---- Parser: randomized round trip (no property-testing library for PowerShell, so a seeded loop) ----

function Format-HkidEntry([int64]$EntryPid, [string]$Exe, [string]$Path, [int64]$FileTime) {
    $lo = [uint32]($FileTime -band 0xFFFFFFFFL)
    $hi = [uint32]($FileTime -shr 32)
    $name = '{0:X}*{1}' -f $EntryPid, $Exe
    $data = "ExePath?$Path*sta_lo?$lo*sta_hi?$hi*compute?*api?DX12*fsr4_upscale?*motion_boost?*scene_boost?"
    return @($name, $data)
}

$seed = Get-Random
$rng = New-Object System.Random $seed
$chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_. ()'
function Get-RandomName([int]$len) { -join (1..$len | ForEach-Object { $chars[$rng.Next($chars.Length)] }) }
$minFt = [DateTime]::new(1990, 1, 1, 0, 0, 0, [DateTimeKind]::Utc).ToFileTimeUtc()
$maxFt = [DateTime]::new(2100, 1, 1, 0, 0, 0, [DateTimeKind]::Utc).ToFileTimeUtc()
$bad = $null
for ($i = 0; $i -lt 500 -and -not $bad; $i++) {
    # Process ids are multiples of 4 up to 2^32-4; cover small, large and the edges.
    $p = switch ($i % 4) { 0 { 4 } 1 { [int64]4294967292 } default { [int64]$rng.Next(1, 1073741823) * 4 } }
    $exe = (Get-RandomName ($rng.Next(1, 40))) + '.exe'
    $path = 'C:\' + (Get-RandomName ($rng.Next(1, 60))) + '\' + $exe
    $ft = [int64]($minFt + ($rng.NextDouble() * ($maxFt - $minFt)))
    $nd = Format-HkidEntry $p $exe $path $ft
    $e = ConvertFrom-HkidEntry $nd[0] $nd[1]
    if (-not $e -or $e.Pid -ne $p -or $e.Exe -ne $exe -or $e.Path -ne $path -or $e.StartUtc.ToFileTimeUtc() -ne $ft) {
        $bad = "pid=$p exe='$exe' path='$path' ft=$ft -> $($e | Out-String)"
    }
}
if ($bad) { Fail "parser round trip (seed $seed)" $bad } else { Pass 'parser round trip, 500 random entries' }

# Malformed input never throws and never yields a wrong entry.
$malformed = @(
    @('', ''), @('notanentry', 'x'), @('ZZZ*app.exe', 'ExePath?C:\a.exe'), @('123456789*a.exe', ''),
    @('10*', 'x'), @('*a.exe', 'x')
)
$ok = $true
foreach ($m in $malformed) {
    try { if ($null -ne (ConvertFrom-HkidEntry $m[0] $m[1])) { $ok = $false; Write-Host "    parsed: '$($m[0])'" } }
    catch { $ok = $false; Write-Host "    threw on '$($m[0])': $_" }
}
if ($ok) { Pass 'malformed names give $null' } else { Fail 'malformed names give $null' 'see above' }

# A valid name with missing or broken start time still parses, with no start time.
$e = ConvertFrom-HkidEntry '1F4*app.exe' 'ExePath?C:\app.exe*sta_lo?abc*api?DX11'
if ($e -and $e.Pid -eq 500 -and $null -eq $e.StartUtc -and $e.Path -eq 'C:\app.exe') { Pass 'missing start time' } else { Fail 'missing start time' ($e | Out-String) }

# The real format seen on the test PC.
$e = ConvertFrom-HkidEntry '706C*pin-96e2ee03664a6448.exe' 'ExePath?D:\x\pin-96e2ee03664a6448.exe*sta_lo?2222519251*sta_hi?31295690*compute?*api?DX11*fsr4_upscale?'
if ($e.Pid -eq 0x706C -and $e.StartUtc.Year -eq 2026) { Pass 'real sample' } else { Fail 'real sample' ($e | Out-String) }

# ---- Stale detection ----

$t = [DateTime]::new(2026, 12, 10, 18, 0, 0, [DateTimeKind]::Utc)
$entry = [pscustomobject]@{ Pid = 100; StartUtc = $t }
$cases = @(
    @('gone', @{}, $true),
    @('running, same start', @{ [int64]100 = [pscustomobject]@{ StartUtc = $t.AddSeconds(1) } }, $false),
    @('id reused', @{ [int64]100 = [pscustomobject]@{ StartUtc = $t.AddMinutes(5) } }, $true),
    @('running, start unknown', @{ [int64]100 = [pscustomobject]@{ StartUtc = $null } }, $false)
)
foreach ($c in $cases) {
    if ((Test-EntryStale $entry $c[1]) -eq $c[2]) { Pass "stale: $($c[0])" } else { Fail "stale: $($c[0])" "expected $($c[2])" }
}

# ---- Fix / Undo decisions with a fake key ----

function New-State([bool]$exists, [int]$values, [bool]$applied) {
    $script:S = @{ Exists = $exists; Values = $values; Applied = $applied; Backups = 0; Created = 0; Blocks = 0; Unblocks = 0 }
}
function Test-KeyExists      { $script:S.Exists }
function Get-Entries         { @(1..$script:S.Values | Where-Object { $script:S.Values -gt 0 } | ForEach-Object { [pscustomobject]@{ Pid = $_ * 4; Exe = 'a.exe'; Path = $null; StartUtc = $null } }) }
function Get-RunningProcesses { @{} }
function Get-AmdHookDll      { $null }
function Test-FixApplied     { $script:S.Applied }
function Backup-Key          { $script:S.Backups++; 'backup.reg' }
function New-Key             { $script:S.Created++; $script:S.Exists = $true }
function Add-Block           { $script:S.Blocks++; $n = $script:S.Values; $script:S.Values = 0; $script:S.Applied = $true; $n }
function Remove-Block        { $script:S.Unblocks++; $script:S.Applied = $false }
function Run([scriptblock]$action) { (& $action 6>&1 | Out-String) }

function Expect([string]$name, [string]$out, [string[]]$has, [hashtable]$counts) {
    $why = @()
    foreach ($h in $has) { if ($out -notlike "*$h*") { $why += "missing '$h'" } }
    foreach ($k in $counts.Keys) { if ($script:S[$k] -ne $counts[$k]) { $why += "$k=$($script:S[$k]), expected $($counts[$k])" } }
    if ($why) { Fail $name ($why -join '; ') } else { Pass $name }
}

New-State $true 321 $false
$o = Run { Invoke-Fix }
Expect 'fix: full list is backed up, emptied, blocked' $o @('Backup:', 'Removed 321 entries') @{ Backups = 1; Blocks = 1; Created = 0; Values = 0 }

New-State $false 0 $false
$o = Run { Invoke-Fix }
Expect 'fix: missing key is created, then blocked' $o @('Removed 0 entries') @{ Backups = 0; Created = 1; Blocks = 1 }

New-State $true 0 $true
$o = Run { Invoke-Fix }
Expect 'fix: already applied changes nothing' $o @('already applied') @{ Backups = 0; Blocks = 0 }

New-State $true 0 $true
$o = Run { Invoke-Undo }
Expect 'undo: removes the block' $o @('Undone') @{ Unblocks = 1; Applied = $false }

New-State $true 5 $false
$o = Run { Invoke-Undo }
Expect 'undo: not applied changes nothing' $o @('Nothing to undo') @{ Unblocks = 0 }

New-State $true 120 $false
$o = Run { [void](Show-Status) }
Expect 'status: warns at 120 entries' $o @('Entries:       120 (120 from programs', 'probably take a second') @{}

New-State $true 3 $false
$o = Run { [void](Show-Status) }
if ($o -like '*probably take*') { Fail 'status: no warning at 3 entries' 'warned' } else { Pass 'status: no warning at 3 entries' }

New-State $false 0 $false
$o = Run { [void](Show-Status) }
Expect 'status: key missing' $o @('does not exist yet', 'not applied') @{}

# ---- Launcher: zip not extracted ----

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("amd-hkids-fix-test-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    Copy-Item (Join-Path $PSScriptRoot '..\Fix-Slow-Apps.cmd') $tmp
    $o = (cmd.exe /c "echo.| `"$tmp\Fix-Slow-Apps.cmd`"" 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 1 -and $o -like '*Extract the whole zip first*') { Pass 'launcher: zip not extracted' } else { Fail 'launcher: zip not extracted' "exit $LASTEXITCODE" }
} finally { Remove-Item -Recurse -Force $tmp }

Write-Host ''
if ($script:failures) { Write-Host "$($script:failures) test(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All tests passed' -ForegroundColor Green
exit 0
