# Helium Profile Switcher for Windows: uninstall.
#
#   irm https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/windows/uninstall.ps1 | iex
#
# Quits the switcher (which puts every hidden Helium window back), removes the
# start-with-Windows entry and deletes %LOCALAPPDATA%\HeliumProfileSwitcher.

$ErrorActionPreference = 'Stop'
$dest = Join-Path $env:LOCALAPPDATA 'HeliumProfileSwitcher'
$exe = Join-Path $dest 'HeliumProfileSwitcher.exe'

$running = @(Get-Process HeliumProfileSwitcher -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
if ($running) {
    # Only while one is running: launching the exe with --quit otherwise does nothing useful.
    Start-Process -FilePath $exe -ArgumentList '--quit' -Wait
    $running = @($running | Where-Object { -not $_.HasExited })
    if ($running) { $running | Stop-Process -Force; $running | Wait-Process -Timeout 15 }
}

Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'HeliumProfileSwitcher' -ErrorAction SilentlyContinue
if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }

Write-Host 'Helium Profile Switcher was removed.' -ForegroundColor Green
