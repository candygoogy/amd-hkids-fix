# How it works

How the slowdown was found and measured on the test PC (RX 9070 XT, Driver Only install, `amdihk64.dll` 2.00.00.1788 in driver package folder `B026806`, Windows 11 build 26300, Windows Terminal 1.25.3131), on 2026-12-10.

## The symptom

Windows Terminal showed its window and then took 4 to 5 seconds to start PowerShell in it. The Windows event log (`Microsoft-Windows-AppModel-Runtime/Admin`) showed the package activation itself finishing in milliseconds; the delay was between `WindowsTerminal.exe` starting and its first shell starting:

| Launch (local time) | Terminal start to shell start |
|---|---|
| 13:22, 13:34, 13:51, 14:36 | 0.24 to 0.67 s |
| 17:59, 18:46, 19:08 | 5.3 s, 4.6 s, 4.8 s |

The slow Terminal process had used 6.1 s of CPU time, 5.4 s of it in kernel mode, mostly in threads that had already exited. So it was busy in the kernel during start-up, not waiting.

## The trace

A Windows Performance Recorder trace (`wpr -start GeneralProfile -filemode`) of one cold Terminal start, read with Microsoft's TraceEvent library:

- Terminal started at 19:17:32.30 and its shell at 19:17:36.12.
- In between, the process got 3,888 CPU samples (1 ms each), almost all in kernel mode. 3,655 of them were on one thread, started in `Windows.UI.Xaml.dll` (the XAML UI thread).
- The user-mode part of those stacks, innermost first:

```
ntdll!NtEnumerateValueKey
KernelBase!RegEnumValueW
advapi32!RegEnumValueW
amdihk64.dll
amdxx64.dll          (AMD's Direct3D 11 user-mode driver)
d3d11.dll            (device creation)
Windows.UI.Xaml.dll
```

- The kernel-mode part of the samples was in `ntoskrnl.exe`. Without kernel symbols, the trace doesn't show which kernel functions.

Function names are the nearest exported symbol, read from the DLLs' export tables.

## The key

`amdihk64.dll` contains the strings `SOFTWARE\AMD\HKIDs`, `SOFTWARE\AMD\DVR`, `radeonsoftware.exe`, `SetWindowsHookExA` and `AMDSetHookE_%X`. `HKCU\SOFTWARE\AMD\HKIDs` held 399 values, one per process that had created a Direct3D device, for example:

```
Name: 706C*pin-96e2ee03664a6448.exe
Data: ExePath?D:\...\pin-96e2ee03664a6448.exe*sta_lo?2222519251*sta_hi?31295690*compute?*api?DX11*fsr4_upscale?*...
```

The name is the process id in hex and the exe name. `sta_lo` and `sta_hi` are the two halves of the process start time as a Windows FILETIME. All 399 entries were from test processes started between 18:15 and 19:04, 235 of them in one minute. Over the next half hour the count fell to 379 without any action, so the driver seems to expire old entries.

## The packaged-app cost

A small test program timed two things: reading all value names of the key, and `D3D11CreateDevice`. It ran once as a normal process and once inside Windows Terminal's package (`Invoke-CommandInDesktopPackage -PackageFamilyName Microsoft.WindowsTerminal_8wekyb3d8bbwe -AppId App`):

| | Normal process | In Terminal's package |
|---|---|---|
| Read 321 value names | 3 ms | 3,204 ms |
| `D3D11CreateDevice` with ~320 entries | 63 to 72 ms | 3,750 to 4,072 ms |
| `D3D11CreateDevice` after the fix | 61 ms | 50 to 57 ms |

`amdihk64.dll` was loaded in both cases. Packaged apps see `HKCU` through a merged view of the real hive and the package's private registry data, and enumerating a key value by value through that view is what costs the time.

Inside the package, the key showed one or three values more than outside (322 against 321, and 3 against 0 after the fix): the package's private copy of its own registry writes. The fix doesn't reach that copy.

## Why the fix works

With a deny rule for `SetValue`, `CreateSubKey` and `Delete` on the key, the driver's writes fail and it carries on: no errors were logged, and Direct3D device creation succeeded in every test. Reading an empty key is fast in both normal and packaged processes.

## Not explained

- Exactly when the driver expires entries.
- What the list is for. The strings suggest the Radeon Software overlay or hotkeys.
- Whether non-packaged programs are affected in other ways. The 2023 Steam report about Sniper Elite 5 (see the README) suggests the list can cause other problems too.
