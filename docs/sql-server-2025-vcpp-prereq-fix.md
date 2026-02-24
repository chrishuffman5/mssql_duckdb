# SQL Server 2025 Setup: VC++ Redistributable Error Fix

## Error

During SQL Server 2025 installation, the `msoledbsql19` (Microsoft OLE DB Driver 19 for SQL Server) package
fails with:

```
This application requires Microsoft Visual C++ Redistributable for Visual Studio 2022
(x64/x86, version 14.34 at minimum). Please install the Redistributable, then run this
installer again.
Error code: -2147483648
Component: Microsoft OLE DB Driver 19 for SQL Server
MSI custom action: VCRedistX86Check
```

**Affected features:** Database Engine Services, SQL Server Replication (anything depending on msoledbsql19).

---

## Root Cause

The msoledbsql19 MSI runs two custom action checks:

| Action | Result |
|---|---|
| `VCRedistCheck` (x64) | Skipped — condition already satisfied |
| `VCRedistX86Check` (x86) | **FAILED** — registry key missing or wrong version |

The x86 VC++ Redistributable installer is a **32-bit process**. On a 64-bit Windows system,
32-bit processes writing to `HKLM\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x86`
are silently redirected by WOW64 to `HKLM\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x86`.

The msoledbsql19 MSI custom action checks **all four** paths depending on context:

```
HKLM\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64        ← native x64
HKLM\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x86        ← native x86 (MISSING)
HKLM\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x64
HKLM\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x86  ← showed old 14.29
```

In this case:
- A legacy **Microsoft Visual C++ 2019 X86 Debug Runtime (14.29)** was installed, which had
  written the WOW6432Node x86 key with version `v14.29.30157.00` (below the 14.34 minimum).
- The native `HKLM\SOFTWARE\Microsoft\...\x86` key did not exist at all.
- Simply running `vc_redist.x86.exe /install /quiet` did not overwrite the WOW6432Node key
  because the Debug Runtime package takes precedence, and the native key was never created.

---

## What Was Already Installed (Not Sufficient)

Running the standard VC++ 2022 redistributable installers alone did **not** fix the issue:

```
https://aka.ms/vs/17/release/vc_redist.x64.exe   → installed v14.44 ✓
https://aka.ms/vs/17/release/vc_redist.x86.exe   → installed v14.44 but WOW key stayed at 14.29 ✗
```

The Programs list showed both redistributables at 14.44, giving a false impression the fix worked.

---

## The Fix

Manually create/overwrite all four registry keys with the correct version (v14.44):

```powershell
$paths = @(
    'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x86',
    'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x86',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x64'
)

foreach ($path in $paths) {
    New-Item -Path $path -Force | Out-Null
    New-ItemProperty -Path $path -Name 'Version'  -Value 'v14.44.35211.00' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $path -Name 'Bld'       -Value 35211             -PropertyType DWord  -Force | Out-Null
    New-ItemProperty -Path $path -Name 'Minor'     -Value 44                -PropertyType DWord  -Force | Out-Null
    New-ItemProperty -Path $path -Name 'Major'     -Value 14                -PropertyType DWord  -Force | Out-Null
    New-ItemProperty -Path $path -Name 'Installed' -Value 1                 -PropertyType DWord  -Force | Out-Null
}
```

Run this in an **elevated PowerShell session** (Run as Administrator).

### Verify

```powershell
@(
    'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64',
    'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x86',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x64',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x86'
) | ForEach-Object {
    $v = (Get-ItemProperty $_ -ErrorAction SilentlyContinue).Version
    Write-Host "$_ => $v"
}
```

All four should show `v14.44.35211.00` (or any version >= `v14.34`).

---

## Environment

| Item | Value |
|---|---|
| OS | Windows 11 Pro 10.0.22631 |
| SQL Server | 2025 Standard Developer (v17.0.1000.7) |
| Failing component | msoledbsql19 v19.3.7.0 |
| VC++ version required | 14.34 minimum |
| VC++ version installed | 14.44.35211.0 |
| Conflicting package | Microsoft Visual C++ 2019 X86 Debug Runtime 14.29.30157 |

---

## Log Locations

```
C:\Program Files\Microsoft SQL Server\170\Setup Bootstrap\Log\<timestamp>\Summary_<machine>_<timestamp>.txt
C:\Program Files\Microsoft SQL Server\170\Setup Bootstrap\Log\<timestamp>\msoledbsql19_Cpu64_1.log
```

The key line in the MSI log confirming this fix is needed:

```
MSI (s): Skipping action: VCRedistCheck (condition is false)      ← x64 passes
MSI (s): Doing action: VCRedistX86Check                           ← x86 fails
Action ended: VCRedistX86Check. Return value 3.                   ← 3 = failure
```
