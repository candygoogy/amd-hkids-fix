# amd-hkids-fix

Fixes Windows Terminal and other Store apps taking several seconds to open on PCs with an AMD Radeon driver. One PowerShell script, no administrator rights, and you can undo it.

**Status:** works on the PC it was built on (RX 9070 XT, Windows 11). The bug is in AMD's driver and isn't fixed as of `amdihk64.dll` 2.00.00.1788 (2026-12-10). Reports from other PCs are welcome.

## Am I affected?

You may be if all of these are true:

- You have an AMD Radeon GPU with its driver installed.
- Windows Terminal, or another app from the Microsoft Store, sometimes takes 3 to 5 seconds or more to show its window, then works normally.
- You often kill programs that use the GPU: crashing or force-closed apps, or test runners that start and kill many GPU processes.

Paste this into PowerShell to count the entries the driver has piled up:

```powershell
(Get-Item HKCU:\SOFTWARE\AMD\HKIDs -ErrorAction SilentlyContinue).ValueCount
```

A few entries are normal. On the test PC, 321 entries made every packaged app start about 4 seconds slower. Nothing prints if the key doesn't exist, so you're not affected.

## Fix it

1. Download [amd-hkids-fix.zip](https://github.com/candygoogy/amd-hkids-fix/releases/latest/download/amd-hkids-fix.zip) and extract it (right-click > Extract All).
2. Double-click `Fix-Slow-Apps.cmd`.
3. Press **F** to fix. **C** shows the status, **U** undoes the fix.

Or from PowerShell, in the extracted folder:

```powershell
powershell -ExecutionPolicy Bypass -File .\amd-hkids-fix.ps1 -Check   # status
powershell -ExecutionPolicy Bypass -File .\amd-hkids-fix.ps1 -Fix
powershell -ExecutionPolicy Bypass -File .\amd-hkids-fix.ps1 -Undo
```

Apps you start after the fix open at normal speed. Nothing needs to restart.

## What's going on

Every program that uses the GPU through Direct3D loads the driver's `amdihk64.dll`. The DLL adds an entry for the program to the registry key `HKCU\SOFTWARE\AMD\HKIDs` (process id, exe path, start time), then reads every entry in the key, one at a time.

A program that exits normally removes its entry. A program that gets killed doesn't, so the list grows. On the test PC, a few test runs added about 400 entries in an hour, 235 of them in a single minute. Old entries seem to expire after a while, so the slowdown comes and goes.

In a normal program, reading the list is cheap. Store apps (MSIX packages, including Windows Terminal) see the registry through a merged view, and reading the same list one entry at a time is much slower there:

| On the test PC, 321 entries | Normal program | Inside Windows Terminal's package |
|---|---|---|
| Reading the list | 3 ms | 3,204 ms |
| Creating a Direct3D 11 device | 63 ms | 3,877 to 4,072 ms |
| Creating a Direct3D 11 device, after the fix | 61 ms | 50 to 57 ms |

A Windows Performance Recorder trace of a slow Windows Terminal start showed its UI thread spending 3.66 s in the kernel under `d3d11.dll` > `amdxx64.dll` > `amdihk64.dll` > `RegEnumValueW`. Details: [docs/how-it-works.md](docs/how-it-works.md).

## What the fix changes

1. It exports the key to `%LOCALAPPDATA%\amd-hkids-fix\HKIDs-<date>.reg`.
2. It deletes every entry in the key.
3. It denies your own account permission to add values to that one key, to create subkeys in it, or to delete it. The driver fails to add entries, so the list stays empty.

Only this key changes. **Undo** removes the deny rule, and the driver adds entries again. You don't need the backup to undo: the entries only describe programs that have already exited.

## What you might lose

The DLL's strings point to Radeon Software's window hooks (`radeonsoftware.exe`, `SetWindowsHookEx`), so the list probably serves the Adrenalin overlay or its hotkeys. On the test PC (Driver Only install, no Adrenalin app) nothing stopped working. If you use the full Adrenalin app, check that the overlay and hotkeys still work, and run **Undo** if they don't. Please [open an issue](https://github.com/candygoogy/amd-hkids-fix/issues/new/choose) either way.

## Reboots and driver updates

The fix survives reboots. A driver reinstall, a factory reset in the AMD installer, or AMD's Cleanup Utility can delete the key and create it again without the block. After a driver update, run **Check**: if it says "not applied", run **Fix** again.

## Limits

- Store apps keep a private copy of their own registry writes. A few entries can still collect there, outside this key. On the test PC, Windows Terminal's copy held 3.
- This works around AMD's bug. It doesn't stop programs from being killed, and it doesn't speed up anything other than the list read.
- Tested on one PC: RX 9070 XT, Driver Only install with `amdihk64.dll` 2.00.00.1788, Windows 11 build 26300.

## Credits

In April 2023, Steam user tthiele65 [reported](https://steamcommunity.com/app/1029690/discussions/1/3823035608243777314/) that Sniper Elite 5 wouldn't load until they deleted the entries AMD had created in this key (AMD driver 23.4.1). So the list has existed since at least then, and it may affect more than Store apps.

## Not affiliated with AMD

This is an independent workaround, not an AMD product. Use it at your own risk; **Undo** puts everything back.

## Saying thanks

The fix is free and stays free. If it helped and you want to say thanks, there's a Sponsor button at the top of this page. It's never expected.

## License

[MIT](LICENSE)
