# amd-hkids-fix

On a PC with an AMD Radeon driver, Windows Terminal and other Store (MSIX) apps can take 4 to 5 seconds to open. This script fixes that.

## The problem

Every program that uses the GPU through Direct3D loads the driver's `amdihk64.dll`. That DLL adds an entry for the program to `HKCU\SOFTWARE\AMD\HKIDs` (process id, exe path, start time), then reads every entry in the key with `RegEnumValueW`.

A program that exits normally removes its entry. A program that is killed doesn't, so the list grows. Test runs that start and kill many GPU processes add hundreds of entries in a few minutes. The driver seems to drop old entries over time, so the slowdown comes and goes.

In a normal program, reading the list is cheap. Packaged apps (Windows Terminal, Store apps) see the registry through a merged view, and there the same read is very slow:

| Reading 321 entries | Time |
|---|---|
| In a normal process | 3 ms |
| In Windows Terminal's package | 3,204 ms |

Creating a Direct3D 11 device inside Windows Terminal's package took 3.9 to 4.1 s with that list, and 50 to 57 ms with it empty. A trace of a slow Windows Terminal start showed the UI thread spending 3.66 s in the kernel under `d3d11.dll` > `amdxx64.dll` > `amdihk64.dll` > `RegEnumValueW`.

Tested on an RX 9070 XT, driver package with `amdihk64.dll` 2.00.00.1788, Windows 11 build 26300.

## The fix

The script empties the list, then denies your own account permission to add values to that one key, so it stays empty. It needs no administrator rights, because the key is in your own registry hive.

```powershell
.\amd-hkids-fix.ps1 -Check   # show the entry count and whether the fix is applied
.\amd-hkids-fix.ps1 -Fix     # back up, empty and block the list
.\amd-hkids-fix.ps1 -Undo    # remove the block
```

With no switch, it shows the status and a menu. If Windows blocks the script, run it with `powershell -ExecutionPolicy Bypass -File .\amd-hkids-fix.ps1`.

Backups go to `%LOCALAPPDATA%\amd-hkids-fix\`. You don't need them to undo: the entries only describe programs that have already exited.

## What you might lose

The DLL's strings refer to `radeonsoftware.exe` and window hooks, so the list probably serves the Adrenalin overlay or hotkeys. On a Driver Only install (no Adrenalin app) nothing changed in testing. With the full Adrenalin app, check that the overlay and hotkeys still work. If they don't, run `-Undo`.

A driver update or a reset of the key can remove the block. Run `-Check` after updating the driver.

## Limits

- Packaged apps keep a private copy of their own registry writes. A few entries can still appear there, outside this key. In testing there were 3.
- The cause is in AMD's driver. This works around it until AMD fixes it.

## License

MIT
