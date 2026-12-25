# AetExternal PowerShell launcher.
#
# One script for the repository drop: starts the AetCore kernel driver service
# (AetCore.sys), injects AetExternal.dll into GTA5.exe and keeps the driver up
# while the client runs. If the DLL is missing it falls back to AetExternal.exe.
#
# Place next to AetCore.sys, AetExternal.dll (or .exe), offsets.ini and
# configs\default.json, then:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\AetExternal.ps1
# The script self-elevates (UAC) because the driver is a kernel service.
#
# Options:
#   -Unload        gracefully unload the injected client DLL and stop the driver
#   -KeepDriver    leave the AetCore service running when the client exits
#   -SkipDriver    do not create/start/stop the service (driver already loaded)
#   -WaitGame N    seconds to wait for GTA5.exe before giving up (default 120)
#   -Dll PATH      override AetExternal.dll path
#   -Exe PATH      override AetExternal.exe path (fallback when DLL is missing)
#   -Driver PATH   override AetCore.sys path
#   -NoElevate     do not relaunch as administrator (console use / testing)
param(
    [switch]$Unload,
    [switch]$KeepDriver,
    [switch]$SkipDriver,
    [switch]$NoElevate,
    [int]$WaitGame = 120,
    [string]$Dll = '',
    [string]$Exe = '',
    [string]$Driver = ''
)
$ErrorActionPreference = 'Stop'
$ServiceName = 'AetCore'
$root = $PSScriptRoot
if (-not $Dll) { $Dll = Join-Path $root 'AetExternal.dll' }
if (-not $Exe) { $Exe = Join-Path $root 'AetExternal.exe' }
if (-not $Driver) { $Driver = Join-Path $root 'AetCore.sys' }
# Running straight from the source tree: fall back to the build output folder.
foreach ($item in @('Dll', 'Exe', 'Driver')) {
    $value = Get-Variable -Name $item -ValueOnly
    if (-not (Test-Path -LiteralPath $value -PathType Leaf)) {
        $candidate = Join-Path $root ('build\bin\' + (Split-Path $value -Leaf))
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { Set-Variable -Name $item -Value $candidate }
    }
}
if (Test-Path -LiteralPath $Dll -PathType Leaf) { $Dll = (Resolve-Path -LiteralPath $Dll).Path }
if (Test-Path -LiteralPath $Exe -PathType Leaf) { $Exe = (Resolve-Path -LiteralPath $Exe).Path }
if (Test-Path -LiteralPath $Driver -PathType Leaf) { $Driver = (Resolve-Path -LiteralPath $Driver).Path }

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Show-Failure([string]$text) {
    Write-Host "[error] $text" -ForegroundColor Red
    if (-not $NoElevate) {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [void][System.Windows.Forms.MessageBox]::Show($text, 'AetExternal', 'OK', 'Error')
        } catch { }
    }
}

# The driver service needs administrator rights: restart this script elevated.
if (-not $NoElevate -and -not (Test-Admin)) {
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Key -eq 'NoElevate') { continue }
        if ($entry.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($entry.Value.IsPresent) { $arguments += "-$($entry.Key)" }
        } elseif ($entry.Value -ne '') {
            $arguments += "-$($entry.Key)"
            $arguments += "`"$($entry.Value)`""
        }
    }
    try {
        $elevated = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -Verb RunAs -Wait -PassThru
        exit $elevated.ExitCode
    } catch {
        Show-Failure "Administrator rights are required (UAC cancelled or failed): $($_.Exception.Message)"
        exit 1
    }
}

$nativeSource = @'
using System;
using System.Runtime.InteropServices;

public static class AetNative {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAllocEx(IntPtr process, IntPtr address, UIntPtr size, uint type, uint protect);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool VirtualFreeEx(IntPtr process, IntPtr address, UIntPtr size, uint type);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteProcessMemory(IntPtr process, IntPtr address, byte[] data, UIntPtr size, out UIntPtr written);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] data, UIntPtr size, out UIntPtr read);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateRemoteThread(IntPtr process, IntPtr attributes, UIntPtr stack, IntPtr start, IntPtr parameter, uint flags, out uint tid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetExitCodeThread(IntPtr thread, out uint code);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr GetModuleHandleW(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    static extern IntPtr GetProcAddress(IntPtr module, string name);

    const uint Access = 0x0002 | 0x0008 | 0x0010 | 0x0020 | 0x0400; // CREATE_THREAD|VM_OPERATION|VM_WRITE|VM_READ|QUERY_INFORMATION

    public static bool DeviceReady() {
        foreach (string name in new string[] { @"\\.\dxgsync", @"\\.\AetCore" }) {
            IntPtr handle = CreateFileW(name, 0xC0000000, 3, IntPtr.Zero, 3, 0x80, IntPtr.Zero);
            if (handle != new IntPtr(-1)) { CloseHandle(handle); return true; }
        }
        return false;
    }

    // LoadLibraryW(dllPath) in the target process. Returns the remote HMODULE
    // low 32 bits, or 0xFFFFFFF1..0xFFFFFFF6 on failure.
    public static uint Inject(int pid, string dllPath) {
        IntPtr process = OpenProcess(Access, false, pid);
        if (process == IntPtr.Zero) return 0xFFFFFFF1;
        IntPtr memory = IntPtr.Zero;
        IntPtr thread = IntPtr.Zero;
        try {
            byte[] bytes = System.Text.Encoding.Unicode.GetBytes(dllPath + "\0");
            memory = VirtualAllocEx(process, IntPtr.Zero, (UIntPtr)bytes.Length, 0x3000, 0x04);
            if (memory == IntPtr.Zero) return 0xFFFFFFF2;
            UIntPtr written;
            if (!WriteProcessMemory(process, memory, bytes, (UIntPtr)bytes.Length, out written)) return 0xFFFFFFF3;
            IntPtr loadLibrary = GetProcAddress(GetModuleHandleW("kernel32.dll"), "LoadLibraryW");
            uint tid;
            thread = CreateRemoteThread(process, IntPtr.Zero, UIntPtr.Zero, loadLibrary, memory, 0, out tid);
            if (thread == IntPtr.Zero) return 0xFFFFFFF4;
            if (WaitForSingleObject(thread, 15000) != 0) return 0xFFFFFFF5;
            uint code;
            if (!GetExitCodeThread(thread, out code)) return 0xFFFFFFF6;
            return code;
        } finally {
            if (thread != IntPtr.Zero) CloseHandle(thread);
            if (memory != IntPtr.Zero) VirtualFreeEx(process, memory, UIntPtr.Zero, 0x8000);
            CloseHandle(process);
        }
    }

    // Calls a DWORD WINAPI fn(void*) export in the target process and returns
    // its return value (thread exit code), or 0xFFFFFFF1..0xFFFFFFF6 on failure.
    public static uint CallRemote(int pid, long entry, long argument) {
        IntPtr process = OpenProcess(Access, false, pid);
        if (process == IntPtr.Zero) return 0xFFFFFFF1;
        IntPtr thread = IntPtr.Zero;
        try {
            uint tid;
            thread = CreateRemoteThread(process, IntPtr.Zero, UIntPtr.Zero, new IntPtr(entry), new IntPtr(argument), 0, out tid);
            if (thread == IntPtr.Zero) return 0xFFFFFFF4;
            if (WaitForSingleObject(thread, 15000) != 0) return 0xFFFFFFF5;
            uint code;
            if (!GetExitCodeThread(thread, out code)) return 0xFFFFFFF6;
            return code;
        } finally {
            if (thread != IntPtr.Zero) CloseHandle(thread);
            CloseHandle(process);
        }
    }

    static bool Read(IntPtr process, long address, byte[] buffer) {
        UIntPtr read;
        return ReadProcessMemory(process, new IntPtr(address), buffer, (UIntPtr)buffer.Length, out read) && (int)read == buffer.Length;
    }

    // Resolves an export RVA from the PE export table of a module mapped in
    // another process (no local copy of the DLL required). Returns 0 if absent.
    public static long RemoteExport(int pid, long moduleBase, string exportName) {
        IntPtr process = OpenProcess(0x0010 | 0x0400, false, pid);
        if (process == IntPtr.Zero) return 0;
        try {
            byte[] dos = new byte[64];
            if (!Read(process, moduleBase, dos) || dos[0] != (byte)'M' || dos[1] != (byte)'Z') return 0;
            int lfanew = BitConverter.ToInt32(dos, 0x3C);
            if (lfanew <= 0) return 0;
            byte[] nt = new byte[0x100];
            if (!Read(process, moduleBase + lfanew, nt)) return 0;
            if (BitConverter.ToUInt32(nt, 0) != 0x00004550 || BitConverter.ToUInt16(nt, 0x18) != 0x20B) return 0;
            int exportRva = BitConverter.ToInt32(nt, 0x88);
            int exportSize = BitConverter.ToInt32(nt, 0x8C);
            if (exportRva <= 0 || exportSize < 40) return 0;
            byte[] directory = new byte[40];
            if (!Read(process, moduleBase + exportRva, directory)) return 0;
            int functionCount = BitConverter.ToInt32(directory, 20);
            int nameCount = BitConverter.ToInt32(directory, 24);
            int functionsRva = BitConverter.ToInt32(directory, 28);
            int namesRva = BitConverter.ToInt32(directory, 32);
            int ordinalsRva = BitConverter.ToInt32(directory, 36);
            if (functionCount <= 0 || nameCount <= 0 || functionCount > 65536 || nameCount > 65536) return 0;
            byte[] functions = new byte[functionCount * 4];
            byte[] names = new byte[nameCount * 4];
            byte[] ordinals = new byte[nameCount * 2];
            if (!Read(process, moduleBase + functionsRva, functions) ||
                !Read(process, moduleBase + namesRva, names) ||
                !Read(process, moduleBase + ordinalsRva, ordinals)) return 0;
            byte[] text = new byte[256];
            for (int i = 0; i < nameCount; ++i) {
                int nameRva = BitConverter.ToInt32(names, i * 4);
                if (nameRva <= 0 || !Read(process, moduleBase + nameRva, text)) continue;
                int length = Array.IndexOf(text, (byte)0);
                if (length < 0) continue;
                if (System.Text.Encoding.ASCII.GetString(text, 0, length) != exportName) continue;
                int ordinal = BitConverter.ToUInt16(ordinals, i * 2);
                if (ordinal < 0 || ordinal >= functionCount) return 0;
                int rva = BitConverter.ToInt32(functions, ordinal * 4);
                if (rva <= 0 || (rva >= exportRva && rva < exportRva + exportSize)) return 0;
                return moduleBase + (uint)rva;
            }
            return 0;
        } finally {
            CloseHandle(process);
        }
    }
}
'@
Add-Type -TypeDefinition $nativeSource

function Get-GameProcesses {
    return @(Get-Process -Name 'GTA5' -ErrorAction SilentlyContinue | Where-Object { -not $_.HasExited })
}

function Wait-Game([int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ($true) {
        $games = Get-GameProcesses
        if ($games.Count -gt 0) { return $games }
        if ((Get-Date) -ge $deadline) { return @() }
        Start-Sleep -Milliseconds 500
    }
}

function Get-ModuleList([int]$processId, [string]$pattern) {
    try {
        $process = Get-Process -Id $processId -ErrorAction Stop
        return @($process.Modules | Where-Object { $_.ModuleName -like $pattern })
    } catch {
        return @()
    }
}

function Ensure-Driver {
    if ([AetNative]::DeviceReady()) {
        Write-Host '[+] AetCore device is already available'
        return
    }
    if (-not (Test-Path -LiteralPath $Driver -PathType Leaf)) {
        throw "Driver file not found: $Driver"
    }
    if (-not (Test-Admin)) {
        throw 'Administrator rights are required to install and start the AetCore driver (or pass -SkipDriver).'
    }
    $sc = Join-Path $env:SystemRoot 'System32\sc.exe'
    & $sc query $ServiceName *> $null
    if ($LASTEXITCODE -eq 0) {
        & $sc config $ServiceName binPath= "`"$Driver`"" type= kernel start= demand *> $null
    } else {
        & $sc create $ServiceName binPath= "`"$Driver`"" type= kernel start= demand DisplayName= 'AetCore memory driver' *> $null
    }
    $startOutput = (& $sc start $ServiceName 2>&1 | Out-String).Trim()
    for ($i = 0; $i -lt 50; $i++) {
        if ([AetNative]::DeviceReady()) {
            Write-Host '[+] AetCore driver started'
            return
        }
        Start-Sleep -Milliseconds 100
    }
    throw "AetCore driver did not start. Check test signing / driver signature enforcement and administrator rights. sc: $startOutput"
}

function Stop-Driver {
    if (-not (Test-Admin)) { return }
    $sc = Join-Path $env:SystemRoot 'System32\sc.exe'
    & $sc stop $ServiceName *> $null
    if ($LASTEXITCODE -eq 0) {
        Write-Host '[+] AetCore driver stopped'
        Start-Sleep -Milliseconds 300
    }
}

function Get-ClientModulePattern {
    $stem = [IO.Path]::GetFileNameWithoutExtension($Dll)
    $patterns = @("$stem*.dll")
    if ($stem -notlike 'AetExternal*') { $patterns += 'AetExternal*.dll' }
    return $patterns
}

function Invoke-Unload {
    $games = Get-GameProcesses
    if ($games.Count -eq 0) {
        Write-Host '[!] GTA5.exe is not running; nothing to unload'
        return $true
    }
    $patterns = Get-ClientModulePattern
    $ok = $true
    foreach ($game in $games) {
        $modules = @()
        foreach ($pattern in $patterns) {
            $modules += Get-ModuleList $game.Id $pattern
        }
        $modules = @($modules | Sort-Object ModuleName -Unique)
        if ($modules.Count -eq 0) {
            Write-Host "[!] GTA5.exe (PID $($game.Id)) has no AetExternal module loaded"
            continue
        }
        foreach ($module in $modules) {
            $base = $module.BaseAddress.ToInt64()
            $entry = [AetNative]::RemoteExport($game.Id, $base, 'GeassRequestUnload')
            if ($entry -eq 0) {
                Write-Host "[!] $($module.ModuleName) has no GeassRequestUnload export"
                $ok = $false
                continue
            }
            [uint32]$result = [AetNative]::CallRemote($game.Id, $entry, 0)
            if ($result -eq 0 -or $result -eq 997) {  # ERROR_SUCCESS / ERROR_IO_PENDING
                Write-Host "[+] Unload requested: $($module.ModuleName) in GTA5.exe (PID $($game.Id))"
            } elseif ($result -eq 21) {  # ERROR_NOT_READY: DLL still starting
                Write-Host "[!] $($module.ModuleName) is still starting; try -Unload again in a second"
                $ok = $false
            } else {
                Write-Host ("[!] Unload request for {0} failed (result 0x{1:X8})" -f $module.ModuleName, $result)
                $ok = $false
            }
        }
        $deadline = (Get-Date).AddSeconds(15)
        while ($true) {
            $left = @()
            foreach ($pattern in $patterns) {
                $left += Get-ModuleList $game.Id $pattern
            }
            if ($left.Count -eq 0) {
                Write-Host "[+] Client DLL unloaded from GTA5.exe (PID $($game.Id))"
                break
            }
            if ((Get-Date) -ge $deadline) {
                Write-Host "[!] Client DLL is still loaded in GTA5.exe (PID $($game.Id)); use Unload/Panic in its menu"
                $ok = $false
                break
            }
            Start-Sleep -Milliseconds 300
        }
    }
    return $ok
}

$manageDriver = -not $SkipDriver
$failed = $false
try {
  if ($Unload) {
    if (-not (Invoke-Unload)) { $failed = $true }
  } else {
    if ($manageDriver) { Ensure-Driver }
    elseif (-not [AetNative]::DeviceReady()) {
        Write-Host '[!] -SkipDriver: AetCore device is not available; the client will not be able to read memory'
    }

    if (Test-Path -LiteralPath $Dll -PathType Leaf) {
        $games = Wait-Game $WaitGame
        if ($games.Count -eq 0) {
            throw "GTA5.exe was not found within $WaitGame s. Start the game and run the script again."
        }
        $game = $games[0]
        if ($games.Count -gt 1) {
            $withWindow = @($games | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero })
            if ($withWindow.Count -gt 0) { $game = $withWindow[0] }
            Write-Host "[!] Multiple GTA5.exe processes found; using PID $($game.Id)"
        }
        $processId = $game.Id
        $pattern = "$([IO.Path]::GetFileNameWithoutExtension($Dll))*.dll"
        $existing = @(Get-ModuleList $processId $pattern)
        if ($existing.Count -gt 0) {
            Write-Host "[*] $($existing[0].ModuleName) is already loaded in GTA5.exe (PID $processId); watching it"
        } else {
            [uint32]$module = [AetNative]::Inject($processId, $Dll)
            if ([uint64]$module -eq 0 -or [uint64]$module -ge [uint64]4294967281) {
                throw ("DLL injection failed (result 0x{0:X8}). Run the script as administrator." -f $module)
            }
            Write-Host ("[+] Injected {0} into GTA5.exe (PID {1}, remote HMODULE 0x{2:X8})" -f (Split-Path $Dll -Leaf), $processId, $module)
            Start-Sleep -Milliseconds 700
        }

        # Stay in the foreground while the client is alive; Press Ctrl+C or use
        # Unload/Panic in the menu (or run the script with -Unload) to stop.
        Write-Host '[*] Client is running (F4 toggles the menu). Waiting for it to exit...'
        while ($true) {
            Start-Sleep -Milliseconds 700
            $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
            if (-not $process -or $process.HasExited) {
                Write-Host '[*] GTA5.exe exited'
                break
            }
            $modules = @(Get-ModuleList $processId $pattern)
            if ($modules.Count -eq 0) {
                Write-Host '[*] Client DLL unloaded'
                break
            }
        }
    } else {
        if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) {
            throw "AetExternal.dll not found: $Dll (and no AetExternal.exe fallback)"
        }
        Write-Host "[*] $(Split-Path $Dll -Leaf) not found; starting $(Split-Path $Exe -Leaf)"
        $client = Start-Process -FilePath $Exe -WorkingDirectory (Split-Path $Exe -Parent) -PassThru
        $client.WaitForExit()
        Write-Host "[*] Client exited (code $($client.ExitCode))"
        if ($client.ExitCode -ne 0) { $failed = $true }
    }
  }
} catch {
    Show-Failure $_.Exception.Message
    $failed = $true
} finally {
    if ($manageDriver -and -not $KeepDriver) { Stop-Driver }
}
exit $(if ($failed) { 1 } else { 0 })
