<#
.SYNOPSIS
    Stops Windows Terminal and other Store (MSIX) apps from taking seconds to open on
    AMD Radeon PCs, caused by the AMD driver's HKCU\SOFTWARE\AMD\HKIDs registry list.

.DESCRIPTION
    Every process that creates a Direct3D device loads the AMD driver's amdihk64.dll,
    which adds a value for that process to HKCU\SOFTWARE\AMD\HKIDs (process id, exe
    path, start time) and reads the whole list with RegEnumValueW. A process that is
    killed instead of exiting normally never removes its value, so the list grows.

    In a normal process, reading a few hundred values takes milliseconds. In a packaged
    app (Windows Terminal, Store apps) Windows reads HKCU through a merged registry view,
    and the same read took 3.2 s for 321 values on the test PC.

    Fix backs up the list, empties it, and denies your own account permission to add
    values to that one key, so it stays empty. No administrator rights are needed.

    Run with no switch for a menu.

.EXAMPLE
    .\amd-hkids-fix.ps1 -Check
.EXAMPLE
    .\amd-hkids-fix.ps1 -Fix
.EXAMPLE
    .\amd-hkids-fix.ps1 -Undo
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Fix,
    [switch]$Undo
)

$ErrorActionPreference = 'Stop'
$Version = '1.0.0'
$SubKey  = 'SOFTWARE\AMD\HKIDs'
$KeyName = "HKCU\$SubKey"
# Adding/changing values, creating subkeys, and deleting the key (so the driver can't delete
# it and create a fresh one without the rule).
$DenyRights = [System.Security.AccessControl.RegistryRights]'SetValue, CreateSubKey, Delete'
$BackupDir  = Join-Path $env:LOCALAPPDATA 'amd-hkids-fix'
# 321 entries cost 3.2 s per packaged-app start on the test PC; below this the delay is small.
$NoticeableEntries = 50

# Parses one value of the list. Name: "<process id in hex>*<exe name>".
# Data: "ExePath?<path>*sta_lo?<low>*sta_hi?<high>*api?DX12*...", sta_lo/hi = process start FILETIME.
# Returns $null for anything that doesn't have that shape.
function ConvertFrom-HkidEntry([string]$Name, [string]$Data) {
    if ($Name -notmatch '^([0-9A-Fa-f]{1,8})\*(.+)$') { return $null }
    $entryPid = [Convert]::ToInt64($matches[1], 16)
    $exe = $matches[2]
    $fields = @{}
    foreach ($part in ([string]$Data).Split('*')) {
        $i = $part.IndexOf('?')
        if ($i -gt 0) { $fields[$part.Substring(0, $i)] = $part.Substring($i + 1) }
    }
    $start = $null
    [uint32]$lo = 0; [uint32]$hi = 0
    if ([uint32]::TryParse([string]$fields['sta_lo'], [ref]$lo) -and [uint32]::TryParse([string]$fields['sta_hi'], [ref]$hi)) {
        $ft = ([int64]$hi -shl 32) -bor [int64]$lo
        if ($ft -gt 0 -and $ft -le [DateTime]::MaxValue.ToFileTimeUtc()) { $start = [DateTime]::FromFileTimeUtc($ft) }
    }
    [pscustomobject]@{ Pid = $entryPid; Exe = $exe; Path = $fields['ExePath']; StartUtc = $start }
}

# True when the entry's process is gone (or the id now belongs to a different process).
function Test-EntryStale($Entry, [hashtable]$Running) {
    $p = $Running[[int64]$Entry.Pid]
    if (-not $p) { return $true }
    if ($Entry.StartUtc -and $p.StartUtc) {
        # A reused process id: same id, different start time.
        return [math]::Abs(($p.StartUtc - $Entry.StartUtc).TotalSeconds) -gt 2
    }
    return $false
}

# ---- System access (replaced by fakes in tests\Test-Logic.ps1) ----

function Get-UserSid { [System.Security.Principal.WindowsIdentity]::GetCurrent().User }

function Get-AmdHookDll {
    $root = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'
    Get-ChildItem -Path $root -Filter 'amdihk64.dll' -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

function Open-Key([System.Security.AccessControl.RegistryRights]$Rights = 'ReadKey') {
    if ($Rights -eq 'ReadKey') { return [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($SubKey, $false) }
    [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($SubKey, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, $Rights)
}

function Test-KeyExists {
    $k = Open-Key
    if ($k) { $k.Dispose(); return $true }
    return $false
}

function Get-Entries {
    $k = Open-Key
    if (-not $k) { return @() }
    try {
        foreach ($n in $k.GetValueNames()) {
            $e = ConvertFrom-HkidEntry $n ([string]$k.GetValue($n))
            if ($e) { $e } else { [pscustomobject]@{ Pid = -1; Exe = $n; Path = $null; StartUtc = $null } }
        }
    } finally { $k.Dispose() }
}

function Get-RunningProcesses {
    $map = @{}
    foreach ($p in Get-Process) {
        $start = $null
        try { $start = $p.StartTime.ToUniversalTime() } catch { }
        $map[[int64]$p.Id] = [pscustomobject]@{ StartUtc = $start }
    }
    return $map
}

function Get-DenyRules {
    $k = Open-Key
    if (-not $k) { return @() }
    try {
        $sid = Get-UserSid
        $acl = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) |
            Where-Object { $_.AccessControlType -eq 'Deny' -and $_.IdentityReference -eq $sid })
    } finally { $k.Dispose() }
}

function Test-FixApplied {
    foreach ($r in Get-DenyRules) {
        if (($r.RegistryRights -band $DenyRights) -eq $DenyRights) { return $true }
    }
    return $false
}

function New-Key { [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($SubKey).Dispose() }

function Backup-Key {
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    $file = Join-Path $BackupDir ('HKIDs-{0}.reg' -f (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
    $out = & reg.exe export $KeyName $file /y 2>&1
    if ($LASTEXITCODE -ne 0) { throw "reg export failed: $out" }
    return $file
}

# Deletes every value, then adds the deny rule. Returns the number of values deleted.
function Add-Block {
    $k = Open-Key ([System.Security.AccessControl.RegistryRights]'SetValue, QueryValues, ReadPermissions, ChangePermissions')
    try {
        $names = $k.GetValueNames()
        foreach ($n in $names) { $k.DeleteValue($n, $false) }
        $acl = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        $rule = New-Object System.Security.AccessControl.RegistryAccessRule -ArgumentList (Get-UserSid), $DenyRights, 'None', 'None', 'Deny'
        $acl.AddAccessRule($rule)
        $k.SetAccessControl($acl)
        return $names.Count
    } finally { $k.Dispose() }
}

function Remove-Block {
    $rules = @(Get-DenyRules)
    # The key's owner keeps the right to change its permissions, even with the deny rule.
    $k = Open-Key ([System.Security.AccessControl.RegistryRights]'ReadPermissions, ChangePermissions')
    try {
        $acl = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        foreach ($r in $rules) { [void]$acl.RemoveAccessRuleSpecific($r) }
        $k.SetAccessControl($acl)
    } finally { $k.Dispose() }
}

# ---- Actions ----

function Show-Status {
    Write-Host ''
    Write-Host ("amd-hkids-fix {0}" -f $Version) -ForegroundColor Cyan
    $dll = Get-AmdHookDll
    if ($dll) {
        Write-Host ("  AMD hook DLL:  amdihk64.dll {0} ({1})" -f $dll.VersionInfo.FileVersion, $dll.Directory.Name)
    } else {
        Write-Host '  AMD hook DLL:  not found. Without an AMD Radeon driver this fix does nothing.'
    }
    Write-Host ("  Windows:       {0}" -f [Environment]::OSVersion.Version)
    if (-not (Test-KeyExists)) {
        Write-Host "  $KeyName does not exist yet."
    } else {
        $entries = @(Get-Entries)
        $running = Get-RunningProcesses
        $stale = @($entries | Where-Object { Test-EntryStale $_ $running }).Count
        Write-Host ("  Entries:       {0} ({1} from programs that are no longer running)" -f $entries.Count, $stale)
    }
    $applied = Test-FixApplied
    if ($applied) {
        Write-Host '  Fix:           applied (new entries are blocked)' -ForegroundColor Green
    } else {
        Write-Host '  Fix:           not applied' -ForegroundColor Yellow
        if ((Test-KeyExists) -and $entries.Count -ge $NoticeableEntries) {
            Write-Host ("  With {0} entries, Windows Terminal and other Store apps probably take a second or more to open." -f $entries.Count) -ForegroundColor Yellow
        }
    }
    Write-Host ''
    return $applied
}

function Invoke-Fix {
    if (Test-FixApplied) {
        Write-Host '  The fix is already applied. Nothing to do.' -ForegroundColor Green
        return
    }
    if (Test-KeyExists) {
        $file = Backup-Key
        Write-Host "  Backup: $file"
    } else {
        # Create the key now, so the driver can't create a fresh one without the rule later.
        New-Key
    }
    $removed = Add-Block
    if (-not (Test-FixApplied)) { throw 'The deny rule was not saved.' }
    Write-Host ("  Removed {0} entries and blocked new ones." -f $removed) -ForegroundColor Green
    Write-Host '  Programs started from now on open without the delay. It stays fixed after a reboot;'
    Write-Host '  after an AMD driver update, run Check once.'
}

function Invoke-Undo {
    if (-not (Test-FixApplied)) {
        Write-Host '  The fix is not applied. Nothing to undo.'
        return
    }
    Remove-Block
    if (Test-FixApplied) { throw 'The deny rule is still there.' }
    Write-Host '  Undone. The AMD driver can add entries to the list again.' -ForegroundColor Green
}

# Dot-sourcing (". .\amd-hkids-fix.ps1") only loads the functions, for the tests in tests\.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    if ($Check) { [void](Show-Status) }
    elseif ($Fix) { [void](Show-Status); Invoke-Fix }
    elseif ($Undo) { Invoke-Undo }
    else {
        [void](Show-Status)
        Write-Host '  [C] Check   [F] Fix   [U] Undo   [Q] Quit'
        $choice = Read-Host '  Choose'
        if ($null -eq $choice) { $choice = '' }
        switch ($choice.Trim().ToUpper()) {
            'C' { [void](Show-Status) }
            'F' { Invoke-Fix }
            'U' { Invoke-Undo }
            default { }
        }
    }
} catch {
    Write-Host ''
    Write-Host ("  Error: {0}" -f $_.Exception.Message) -ForegroundColor Red
    # Run from a file, report the failure to the caller. Pasted into a console, "exit" would
    # close the window before the error can be read.
    if ($PSCommandPath) { exit 1 }
}
