param(
  [int]$Port = 8765,
  [string]$DataDir = "$env:LOCALAPPDATA\DevinDesktop",
  [switch]$Venv,
  [switch]$Encrypted
)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
$Identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
& icacls.exe $DataDir /inheritance:r /grant:r "${Identity}:(OI)(CI)F" | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not restrict data directory ACL' }
$Python = 'python'
if ($Venv -and -not (Test-Path '.venv\Scripts\python.exe')) {
  & py -3 -m venv .venv
  if ($LASTEXITCODE -ne 0) { throw 'Could not create virtual environment' }
}
if (Test-Path '.venv\Scripts\python.exe') { $Python = Join-Path $PSScriptRoot '.venv\Scripts\python.exe' }
$Storage = if ($Encrypted) { 'fernet' } else { 'memory' }
& $Python -m server --host 127.0.0.1 --port $Port --data-dir $DataDir --storage $Storage
exit $LASTEXITCODE
