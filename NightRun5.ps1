# NightRun5 one-command loader.
#
# Publish in the repository root (branch main):
#   NightRun5.ps1
#   NightRun5.dll
#   NightRun5_shadow.dll
#
# Then run:
#   powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $u='https://raw.githubusercontent.com/ga8ba/zapret-youtube/refs/heads/main/NightRun5.ps1'; $p=Join-Path $env:TEMP ('NightRun5-' + [guid]::NewGuid().ToString('N') + '.ps1'); try { iwr -UseBasicParsing $u -OutFile $p; & $p } finally { Remove-Item $p -Force -ErrorAction SilentlyContinue }"
#
# Shadow build: add -Shadow to the loader.
# The driver and mapper are embedded in both DLLs.

[CmdletBinding()]
param(
    # Repository and branch that host NightRun5.dll / NightRun5_shadow.dll.
    [string]$Repo = 'ga8ba/zapret-youtube',
    [string]$Branch = 'main',
    # Explicit DLL URL. Overrides -Repo/-Branch and -Shadow.
    [string]$DllUrl = '',
    # Download the shadow-style build instead of the classic one.
    [switch]$Shadow,
    # Local test path, for example: -DllPath .\build\NightRun5.dll
    [string]$DllPath = '',
    [switch]$KeepConsole,
    # Download and validate the DLL, then exit without launching rundll32.
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$dllName = if ($Shadow) { 'NightRun5_shadow.dll' } else { 'NightRun5.dll' }
if (-not $DllUrl) {
    $DllUrl = "https://github.com/$Repo/raw/refs/heads/$Branch/$dllName"
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Detach-Console {
    # Do not hide the whole terminal window (it may be shared with the user's
    # shell). Detaching only this PowerShell process gives the same "no console"
    # result without hiding other tabs/windows.
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NightRunConsole {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool FreeConsole();
}
'@ -ErrorAction SilentlyContinue
        [NightRunConsole]::FreeConsole() | Out-Null
    } catch {
    }
}

function Close-LaunchConsole {
    # When the loader was started from cmd.exe (including a downloaded .cmd
    # wrapper), close that window instead of leaving an empty prompt behind.
    # PowerShell has already detached, so killing the parent cmd cannot stop
    # the injection. Other console tabs are not affected.
    try {
        $self = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue
        if (-not $self) { return }
        $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($self.ParentProcessId)" -ErrorAction SilentlyContinue
        if (-not $parent -or $parent.Name -ne 'cmd.exe') { return }
        Start-Process -FilePath "$env:SystemRoot\System32\taskkill.exe" `
            -ArgumentList @('/PID', "$($parent.ProcessId)", '/F') `
            -WindowStyle Hidden | Out-Null
    } catch {
    }
}

# Do not force-kill an existing overlay: if silent aim is patched, killing
# rundll32 leaves modified bytes in the game. F10 restores them first.
$existing = @(
    Get-CimInstance Win32_Process -Filter "Name='rundll32.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -match '(?i)NightRun5' }
)
if (-not $VerifyOnly -and $existing.Count -gt 0) {
    Write-Host 'NightRun5 уже запущен. Нажми F10 в игре и запусти команду снова.' -ForegroundColor Yellow
    if ($KeepConsole) { Read-Host 'Enter для выхода' }
    exit 1
}

$tempDll = Join-Path $env:TEMP ('NightRun5-' + [Guid]::NewGuid().ToString('N') + '.dll')
$localDll = ''
if ($PSScriptRoot) {
    # Prefer a local DLL only when the loader is not running from %TEMP%.
    # The one-command loader saves the script there, and an old NightRun5.dll
    # in %TEMP% must never mask the fresh download.
    $scriptRoot = [IO.Path]::GetFullPath($PSScriptRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $scriptRootCmp = $scriptRoot.TrimEnd('\')
    $tempRootCmp = $tempRoot.TrimEnd('\')
    $inTemp = (
        $scriptRootCmp.Equals($tempRootCmp, [StringComparison]::OrdinalIgnoreCase) -or
        $scriptRootCmp.StartsWith($tempRootCmp + '\', [StringComparison]::OrdinalIgnoreCase)
    )
    if (-not $inTemp) {
        foreach ($candidate in @(
            (Join-Path $scriptRoot $dllName),
            (Join-Path $scriptRoot ('build\' + $dllName)),
            (Join-Path $scriptRoot ('publish\' + $dllName))
        )) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $localDll = $candidate
                break
            }
        }
    }
}
$explicitUrl = $PSBoundParameters.ContainsKey('DllUrl')

if ($DllPath) {
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) {
        Write-Host ('Не найден DLL: ' + $DllPath) -ForegroundColor Red
        if ($KeepConsole) { Read-Host 'Enter для выхода' }
        exit 1
    }
    Copy-Item -LiteralPath $DllPath -Destination $tempDll -Force
} elseif ($localDll -and -not $explicitUrl) {
    # Local build: useful before publishing to GitHub and while testing a
    # freshly compiled NightRun5.dll.
    Copy-Item -LiteralPath $localDll -Destination $tempDll -Force
} else {
    try {
        $client = [System.Net.WebClient]::new()
        $client.Headers['User-Agent'] = 'NightRun5'
        $client.DownloadFile($DllUrl, $tempDll)
    } catch {
        Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
        Write-Host ('Не удалось скачать ' + $dllName + ': ' + $_.Exception.Message) -ForegroundColor Red
        Write-Host "URL: $DllUrl" -ForegroundColor DarkGray
        if ($DllUrl -match 'CHANGE_ME') {
            Write-Host 'Укажи реальную ссылку в $DllUrl (начало NightRun5.ps1).' -ForegroundColor Yellow
        }
        if ($Shadow) {
            Write-Host 'Для shadow-сборки нужен NightRun5_shadow.dll в репозитории или -DllUrl.' -ForegroundColor Yellow
        }
        if ($KeepConsole) { Read-Host 'Enter для выхода' }
        exit 1
    }
}

$downloaded = Get-Item -LiteralPath $tempDll -ErrorAction SilentlyContinue
if (-not $downloaded -or $downloaded.Length -lt 300000) {
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    Write-Host ('Скачанный файл не похож на ' + $dllName + '. Проверь DllUrl.') -ForegroundColor Red
    if ($KeepConsole) { Read-Host 'Enter для выхода' }
    exit 1
}

if ($VerifyOnly) {
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $tempDll).Hash
    $source = if ($DllPath) {
        'DllPath: ' + $DllPath
    } elseif ($localDll -and -not $explicitUrl) {
        'local: ' + $localDll
    } else {
        'URL: ' + $DllUrl
    }
    Write-Host ('OK: ' + $source)
    Write-Host ('DLL: ' + $tempDll)
    Write-Host ('Size: ' + $downloaded.Length)
    Write-Host ('SHA256: ' + $hash)
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    exit 0
}

if (-not $KeepConsole) {
    Detach-Console
}

$admin = Test-Admin
$argument = '"' + $tempDll + '",Run'

try {
    if ($admin) {
        $process = Start-Process -FilePath 'rundll32.exe' -ArgumentList $argument -PassThru -WindowStyle Hidden
    } else {
        # The driver needs administrator rights: show the UAC prompt.
        $process = Start-Process -FilePath 'rundll32.exe' -ArgumentList $argument -Verb RunAs -PassThru
    }
} catch {
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    $message = 'Не удалось запустить rundll32: ' + $_.Exception.Message
    if ($KeepConsole) {
        Write-Host $message -ForegroundColor Red
    } else {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [System.Windows.Forms.MessageBox]::Show($message, 'NightRun5') | Out-Null
        } catch {
        }
    }
    exit 1
}

# The DLL stays locked by Windows while rundll32 has it loaded, so deleting
# it here would leave one 1 MB temp copy per launch. Wait for the overlay to
# exit (F10) in a hidden process and remove the file only then.
$cleanup = "Wait-Process -Id $($process.Id) -ErrorAction SilentlyContinue; " +
    "Remove-Item -LiteralPath '$tempDll' -Force -ErrorAction SilentlyContinue"
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cleanup))
try {
    Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-WindowStyle', 'Hidden', '-EncodedCommand', $encoded
    ) -WindowStyle Hidden | Out-Null
} catch {
}

if (-not $KeepConsole) {
    Close-LaunchConsole
}
