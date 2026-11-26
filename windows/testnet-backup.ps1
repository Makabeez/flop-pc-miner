<#
  flop-pc-miner - encrypted backup of the FLOP Testnet miner (https://github.com/Makabeez/flop-pc-miner, MIT)

  Runs `flop-testnet-miner.sh backup` in the flop-miner distro (it asks for your passphrase twice and checks
  the file opens), brings the encrypted file to your Downloads folder through the WSL session itself (works
  even after `harden`), compares SHA-256 on both sides, and only then deletes the copy inside Linux.

    powershell -ExecutionPolicy Bypass -File .\windows\testnet-backup.ps1
#>
$ErrorActionPreference = 'Stop'
$Distro = 'flop-miner'
function Fail($msg) { Write-Host "error: $msg" -ForegroundColor Red; exit 1 }

wsl.exe -d $Distro --cd ~ -- ./flop-testnet-miner.sh backup
if ($LASTEXITCODE -ne 0) { Fail 'backup did not complete (see above)' }

$name = ((wsl.exe -d $Distro --cd ~ -- bash -c 'ls -1t flop-testnet-backup-*.tar.gpg 2>/dev/null | head -n 1') -replace "`0", '').Trim()
if ($name -notmatch '^flop-testnet-backup-[A-Za-z0-9]+-\d{8}\.tar\.gpg$') { Fail 'no backup file found in the distro' }

$b64 = ((wsl.exe -d $Distro --cd ~ -- base64 -w0 $name) -replace "`0", '') -join ''
$dest = Join-Path ([Environment]::GetFolderPath('UserProfile')) "Downloads\$name"
[IO.File]::WriteAllBytes($dest, [Convert]::FromBase64String($b64))

$win = (Get-FileHash $dest -Algorithm SHA256).Hash.ToLower()
$lin = (((wsl.exe -d $Distro --cd ~ -- sha256sum $name) -replace "`0", '') -split '\s+')[0]
if ($win -ne $lin) { Fail "copy does not match (Windows $win, Linux $lin); the Linux copy is kept: ~/$name" }

wsl.exe -d $Distro --cd ~ -- shred -u $name
Write-Host "OK: $dest ($((Get-Item $dest).Length) bytes, SHA-256 $win)" -ForegroundColor Green
Write-Host 'Upload it to your cloud drive, then delete it from Downloads. Keep the passphrase somewhere else.'
