<#
.SYNOPSIS
    Stops Windows Terminal and other Store (MSIX) apps from taking seconds to open on
    AMD Radeon PCs, caused by the AMD driver's HKCU\SOFTWARE\AMD\HKIDs registry list.

.DESCRIPTION
    Every process that creates a Direct3D device loads the AMD driver's amdihk64.dll,
    which adds a value for that process to HKCU\SOFTWARE\AMD\HKIDs (process id, exe
    path, start time) and reads the whole list with RegEnumValueW. A process that is
    killed instead of exiting normally never removes its value, so the list grows, for
    example during test runs that start and kill many GPU processes.

    In a normal process, reading a few hundred values takes about 3 ms. In a packaged
    app (Windows Terminal, Store apps) Windows reads HKCU through a merged registry
    view, and the same read took 3.2 s for 321 values on the test PC. The app's window
    appears only after that, so Windows Terminal took 4-5 s to show its prompt.

    -Fix backs up the list, empties it, and denies your own account permission to add
    values to that one key, so it stays empty. No administrator rights are needed:
    the key is in your own registry hive.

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
# The rights the deny rule removes: adding/changing values, creating subkeys, deleting the key
# (so the driver can't delete it and create a fresh one without the rule).
$DenyRights = [System.Security.AccessControl.RegistryRights]'SetValue, CreateSubKey, Delete'
$BackupDir  = Join-Path $env:LOCALAPPDATA 'amd-hkids-fix'

function Get-UserSid { [System.Security.Principal.WindowsIdentity]::GetCurrent().User }

function Get-AmdHookDll {
    # amdihk64.dll ships with the display driver; its presence means the driver can write the list.
    $found = Get-ChildItem -Path (Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository') -Filter 'amdihk64.dll' -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    return $found
}

# Opens the key read-only. $null if it doesn't exist.
function Open-Key([bool]$writable = $false, [System.Security.AccessControl.RegistryRights]$rights = 'ReadKey') {
    if ($writable) {
        return [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($SubKey, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, $rights)
    }
    return [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($SubKey, $false)
}

function Get-ValueCount {
    $k = Open-Key
    if (-not $k) { return $null }
    try { return $k.ValueCount } finally { $k.Dispose() }
}

function Get-DenyRules {
    $k = Open-Key
    if (-not $k) { return @() }
    try {
        $sid = Get-UserSid
        $acl = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        return @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) |
            Where-Object { $_.AccessControlType -eq 'Deny' -and $_.IdentityReference -eq $sid })
    } finally { $k.Dispose() }
}

function Test-FixApplied {
    foreach ($r in Get-DenyRules) {
        if (($r.RegistryRights -band $DenyRights) -eq $DenyRights) { return $true }
    }
    return $false
}

function Show-Status {
    Write-Host ''
    Write-Host ("amd-hkids-fix {0}" -f $Version) -ForegroundColor Cyan
    $dll = Get-AmdHookDll
    if ($dll) {
        Write-Host ("  AMD hook DLL:   {0} ({1})" -f $dll.VersionInfo.FileVersion, $dll.Directory.Name)
    } else {
        Write-Host '  AMD hook DLL:   not found (no AMD display driver?)'
    }
    $count = Get-ValueCount
    if ($null -eq $count) { Write-Host "  $KeyName`: does not exist" }
    else { Write-Host ("  {0}: {1} entries" -f $KeyName, $count) }
    if (Test-FixApplied) {
        Write-Host '  Fix:            applied (new entries are blocked)' -ForegroundColor Green
    } else {
        Write-Host '  Fix:            not applied' -ForegroundColor Yellow
        if ($count -ge 100) {
            Write-Host ("  {0} entries: packaged apps such as Windows Terminal likely take seconds to open." -f $count) -ForegroundColor Yellow
        }
    }
    Write-Host ''
}

function Backup-Key {
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    $file = Join-Path $BackupDir ('HKIDs-{0}.reg' -f (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
    $out = & reg.exe export $KeyName $file /y 2>&1
    if ($LASTEXITCODE -ne 0) { throw "reg export failed: $out" }
    return $file
}

function Invoke-Fix {
    if (Test-FixApplied) { Write-Host 'The fix is already applied.' -ForegroundColor Green; Show-Status; return }

    $k = Open-Key
    if ($k) {
        $k.Dispose()
        $file = Backup-Key
        Write-Host "Backup: $file"
    } else {
        # Create it now, so the driver can't create a fresh one without the rule later.
        [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($SubKey).Dispose()
    }

    $k = Open-Key $true ([System.Security.AccessControl.RegistryRights]'SetValue, QueryValues, ReadPermissions, ChangePermissions')
    try {
        $names = $k.GetValueNames()
        foreach ($n in $names) { $k.DeleteValue($n, $false) }
        Write-Host ("Removed {0} entries." -f $names.Count)

        $acl = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        $rule = New-Object System.Security.AccessControl.RegistryAccessRule -ArgumentList (Get-UserSid), $DenyRights, 'None', 'None', 'Deny'
        $acl.AddAccessRule($rule)
        $k.SetAccessControl($acl)
    } finally { $k.Dispose() }

    if (-not (Test-FixApplied)) { throw 'The deny rule was not saved.' }
    Write-Host 'Blocked new entries. Applies to apps started from now on.' -ForegroundColor Green
    Show-Status
}

function Invoke-Undo {
    $rules = @(Get-DenyRules)
    if ($rules.Count -eq 0) { Write-Host 'The fix is not applied; nothing to undo.'; Show-Status; return }
    # As the key's owner you keep the right to change its permissions, even with the deny rule.
    $k = Open-Key $true ([System.Security.AccessControl.RegistryRights]'ReadPermissions, ChangePermissions')
    try {
        $acl = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        foreach ($r in $rules) { [void]$acl.RemoveAccessRuleSpecific($r) }
        $k.SetAccessControl($acl)
    } finally { $k.Dispose() }
    if (Test-FixApplied) { throw 'The deny rule is still there.' }
    Write-Host 'Removed the block. The AMD driver can add entries again.' -ForegroundColor Green
    Show-Status
}

try {
    if ($Check) { Show-Status }
    elseif ($Fix) { Invoke-Fix }
    elseif ($Undo) { Invoke-Undo }
    else {
        Show-Status
        Write-Host '  1  Apply the fix'
        Write-Host '  2  Undo the fix'
        Write-Host '  Q  Quit'
        $choice = Read-Host 'Choose'
        switch ($choice) {
            '1' { Invoke-Fix }
            '2' { Invoke-Undo }
            default { }
        }
    }
} catch {
    Write-Host ("Error: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
