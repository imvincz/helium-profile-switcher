# Helium Profile Switcher for Windows: install or update.
#
# From GitHub (PowerShell):
#   irm https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/windows/install.ps1 | iex
# From a clone:
#   powershell -ExecutionPolicy Bypass -File windows\install.ps1
#
# Builds the app from source with the C# compiler that ships with Windows (.NET Framework 4.x),
# installs it to %LOCALAPPDATA%\HeliumProfileSwitcher, starts it, and makes it start with Windows.
# No admin rights needed. Nothing is written into Helium's own folders.

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$sourceUrl = 'https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/windows/HeliumProfileSwitcher.cs'
$dest = Join-Path $env:LOCALAPPDATA 'HeliumProfileSwitcher'
$exe = Join-Path $dest 'HeliumProfileSwitcher.exe'
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) {
    throw "The .NET Framework 4 C# compiler (csc.exe) was not found. It ships with Windows 10 and 11."
}

$helium = Join-Path $env:LOCALAPPDATA 'imput\Helium\Application\chrome.exe'
if (-not (Test-Path $helium)) {
    Write-Warning "Helium was not found at $helium. If it is installed elsewhere, set HeliumExe in $dest\settings.ini after installing."
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('helium-profile-switcher-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
try {
    # Source: next to this script when run from a clone, otherwise downloaded from GitHub.
    $source = Join-Path $work 'HeliumProfileSwitcher.cs'
    $local = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'HeliumProfileSwitcher.cs' } else { $null }
    if ($local -and (Test-Path $local)) { Copy-Item $local $source }
    else { Invoke-WebRequest -Uri $sourceUrl -OutFile $source -UseBasicParsing }

    $built = Join-Path $work 'HeliumProfileSwitcher.exe'
    & $csc /nologo /target:winexe /optimize+ "/out:$built" `
        /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Web.Extensions.dll $source
    if ($LASTEXITCODE -ne 0) { throw 'Build failed (see the compiler output above).' }

    # Stop a running copy cleanly: it puts its hidden Helium windows back before exiting.
    # Use the freshly built exe to send --quit: an older installed exe may not know the flag
    # and would start a second switcher instead.
    Start-Process -FilePath $built -ArgumentList '--quit' -Wait
    # Versions without --quit are stopped; a restarted switcher re-adopts any windows they left hidden.
    $running = @(Get-Process HeliumProfileSwitcher -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
    if ($running) { $running | Stop-Process -Force; $running | Wait-Process -Timeout 15 }

    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item $built $exe -Force
}
finally {
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}

# Start with Windows.
Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'HeliumProfileSwitcher' -Value ('"' + $exe + '"')

# Start it now, detached from this console so closing the console doesn't stop it.
$started = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine      = '"' + $exe + '"'
    CurrentDirectory = $dest
}
if ($started.ReturnValue -ne 0) { Start-Process -FilePath $exe -WorkingDirectory $dest }

Write-Host ''
Write-Host "Helium Profile Switcher is installed and running (tray icon)." -ForegroundColor Green
Write-Host "  While Helium is focused:  Ctrl+Alt+Right / Left  = next / previous profile"
Write-Host "                            Ctrl+Alt+1..9          = jump to a profile"
Write-Host "  Settings: $dest\settings.ini"
