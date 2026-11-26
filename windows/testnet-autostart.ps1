<#
  flop-pc-miner - FLOP Testnet autostart (https://github.com/Makabeez/flop-pc-miner, MIT)

  Registers the "FLOP Testnet Autostart" scheduled task: at logon (and every 30 minutes if it is not
  running) it runs `flop-testnet-miner.sh keepalive` in the flop-miner distro, headless. The loop starts
  the Testnet miner whenever it is down: the first time only once the sponsor is open, afterwards after
  every reboot. "FLOP Testnet - Stop" pauses it; "FLOP Testnet - Start" resumes it.
  Log: wsl -d flop-miner -- sudo tail /opt/flop-testnet/keepalive.log  (also in FLOP Testnet - Status)

  Run in a normal PowerShell window (no admin needed):
    powershell -ExecutionPolicy Bypass -File .\windows\testnet-autostart.ps1          install / update
    powershell -ExecutionPolicy Bypass -File .\windows\testnet-autostart.ps1 -Remove  remove
#>
param([switch]$Remove)
$ErrorActionPreference = 'Stop'
$Distro = 'flop-miner'
$Task   = 'FLOP Testnet Autostart'

if ($Remove) {
  Stop-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue
  Unregister-ScheduledTask -TaskName $Task -Confirm:$false -ErrorAction SilentlyContinue
  wsl.exe -d $Distro -u root -- bash -c "pkill -f 'flop-testnet-miner.sh keepalive' || true"
  Write-Host "removed $Task (the miner itself keeps running until FLOP Testnet - Stop)"
  exit 0
}

$home_ = ((wsl.exe -d $Distro -- bash -lc 'echo $HOME') -replace "`0", '').Trim()
if (-not $home_) { Write-Host 'error: cannot reach the flop-miner distro' -ForegroundColor Red; exit 1 }
$check = ((wsl.exe -d $Distro -- bash -lc "test -x $home_/flop-testnet-miner.sh && $home_/flop-testnet-miner.sh version") -replace "`0", '').Trim()
if ($check -notmatch '^flop-testnet-miner\.sh (\d+)\.(\d+)') { Write-Host 'error: flop-testnet-miner.sh is missing: run windows\install.ps1 first' -ForegroundColor Red; exit 1 }
if ([int]$Matches[1] -eq 0 -and [int]$Matches[2] -lt 2) { Write-Host "error: $check has no keepalive: run windows\install.ps1 again" -ForegroundColor Red; exit 1 }

foreach ($old in 'FLOP Autopilot', 'FLOP Autopilot Watchdog') {
  $t = Get-ScheduledTask -TaskName $old -ErrorAction SilentlyContinue
  if ($t -and $t.State -ne 'Disabled') {
    Write-Warning "'$old' is enabled: it keeps the devnet miner on the GPU, which starves the Testnet miner. Disable it: Disable-ScheduledTask -TaskName '$old'"
  }
}

# conhost --headless: no console window flashes at logon (Windows PowerShell 5.1 -WindowStyle Hidden still flashes).
$action = New-ScheduledTaskAction -Execute 'conhost.exe' `
  -Argument "--headless wsl.exe -d $Distro -u root -- $home_/flop-testnet-miner.sh keepalive"
$logon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$again = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 30)
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
  -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $Task -Action $action -Trigger @($logon, $again) -Settings $settings -Principal $principal -Force | Out-Null
Start-ScheduledTask -TaskName $Task
Start-Sleep -Seconds 8
Get-ScheduledTask -TaskName $Task | Select-Object TaskName, State | Format-Table -AutoSize
Write-Host "Installed. It checks every 10 minutes. Log:" -ForegroundColor Green
Write-Host "  wsl -d $Distro -- sudo tail /opt/flop-testnet/keepalive.log"
