# End-to-end test of one-click updating: the real program, a local download server, a real swap.
# Builds three throwaway versions from a copy of the sources with a throwaway key, so nothing here can
# reach users. Uses its own profile folder. Needs a desktop session, node and python.
$ErrorActionPreference = "Stop"
$Repo = (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path
$W = Join-Path ([System.IO.Path]::GetTempPath()) ("heydive-update-" + [Guid]::NewGuid().ToString("N"))
$App = Join-Path $W "Programs\HeyDive"
$Exe = Join-Path $App "HeyDive.exe"
$UserHome = Join-Path $W "home"
$Config = Join-Path $UserHome ".config\heydive"
$Port = 18473
$Signer = Join-Path $Repo "scripts\make-update-manifest.mjs"
$Server = $null

function Native { & $args[0] @($args | Select-Object -Skip 1); if ($LASTEXITCODE -ne 0) { throw "$($args[0]) failed: $LASTEXITCODE" } }
function Stop-App { Get-Process -Name "HeyDive*" -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$W*" } | Stop-Process -Force -ErrorAction SilentlyContinue }
function Get-Log { Get-Content (Join-Path $Config "logs\heydive.log") -Raw -ErrorAction SilentlyContinue }
function Wait-Log($Pattern, $Seconds) {
  for ($i = 0; $i -lt $Seconds * 4; $i++) { if ((Get-Log) -match $Pattern) { return }; Start-Sleep -Milliseconds 250 }
  Get-Log | Write-Host; throw "FAIL: no $Pattern"
}
function Check($What, $Actual, $Expected) {
  if ("$Actual" -ne "$Expected") { Get-Log | Write-Host; throw "FAIL $What (got '$Actual', expected '$Expected')" }
  Write-Host "ok   $What"
}
function Get-Installed { ((& $Exe --doctor | Out-String) | ConvertFrom-Json).version }
function Test-Running { [bool](Get-Process -Name "HeyDive" -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Exe }) }
function Publish($Version) { Native node $Signer sign $Version (Join-Path $W "www\v$Version") (Join-Path $W "www\latest.json") }
function Start-Old {
  Stop-App; Start-Sleep -Milliseconds 500
  Remove-Item $App, $Config -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force $App, $Config | Out-Null
  Copy-Item (Join-Path $W "build\9.0.1\HeyDive.exe") $Exe
  Start-Process $Exe -ArgumentList "--update-now"
}

try {
  New-Item -ItemType Directory -Force (Join-Path $W "src"), (Join-Path $W "www"), $Config | Out-Null
  Copy-Item (Join-Path $Repo "apps\windows\Cargo.toml") (Join-Path $W "src")
  Copy-Item (Join-Path $Repo "apps\windows\src") (Join-Path $W "src") -Recurse
  $Lock = Join-Path $Repo "apps\windows\Cargo.lock"
  if (Test-Path $Lock) { Copy-Item $Lock (Join-Path $W "src") }
  $env:HEYDIVE_TEST_UPDATE_KEY = (Native node $Signer keygen (Join-Path $W "key.pem"))
  $env:HEYDIVE_TEST_UPDATE_BASE = "http://127.0.0.1:$Port"
  $env:UPDATE_SIGNING_KEY = Get-Content (Join-Path $W "key.pem") -Raw
  if (-not $env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR = Join-Path $Repo "apps\windows\target" }
  $ConfigRs = Join-Path $W "src\src\config.rs"
  $MainRs = Join-Path $W "src\src\main.rs"
  foreach ($Version in "9.0.1", "9.0.2", "9.0.3") {
    (Get-Content $ConfigRs -Raw -Encoding utf8) -replace 'pub const VERSION: &str = "[^"]*"', "pub const VERSION: &str = `"$Version`"" | Set-Content $ConfigRs -Encoding utf8NoBOM -NoNewline
    if ($Version -eq "9.0.3") {
      $Main = Get-Content $MainRs -Raw -Encoding utf8
      $Broken = $Main.Replace("    update::clean_up();", "    std::process::exit(3);")
      if ($Broken -eq $Main) { throw "could not break version 9.0.3" }
      Set-Content $MainRs $Broken -Encoding utf8NoBOM -NoNewline
    }
    Native cargo build --manifest-path (Join-Path $W "src\Cargo.toml")
    $Build = Join-Path $W "build\$Version"; $Www = Join-Path $W "www\v$Version"
    New-Item -ItemType Directory -Force $Build, $Www | Out-Null
    Copy-Item (Join-Path $env:CARGO_TARGET_DIR "debug\heydive-windows.exe") (Join-Path $Build "HeyDive.exe")
    Compress-Archive -Path (Join-Path $Build "*") -DestinationPath (Join-Path $Www "HeyDive-windows-x86_64.zip")
    Set-Content (Join-Path $Www "HeyDive-macos-arm64.zip") "unused"
  }
  $Server = Start-Process python -ArgumentList "-m", "http.server", $Port, "--bind", "127.0.0.1", "--directory", (Join-Path $W "www") -PassThru -WindowStyle Hidden
  for ($i = 0; ; $i++) {
    try { Invoke-WebRequest "http://127.0.0.1:$Port/" -TimeoutSec 2 | Out-Null; break } catch { if ($i -ge 30) { throw "download server did not start" }; Start-Sleep -Milliseconds 500 }
  }
  $env:USERPROFILE = $UserHome; $env:HOME = $UserHome; $env:APPDATA = Join-Path $W "appdata"

  Publish "9.0.2"; Start-Old
  Wait-Log "update.installed" 60; Start-Sleep 4
  Check "updates to the new version and restarts it" (Get-Installed) "9.0.2"
  Check "the new version keeps running" (Test-Running) $true
  $Sha = (Get-FileHash (Join-Path $W "www\v9.0.2\HeyDive-windows-x86_64.zip") -Algorithm SHA256).Hash.ToLowerInvariant()
  Check "records the installed package" (Get-Content (Join-Path $Config "installed-windows.sha256") -Raw).Trim() $Sha
  Check "leaves nothing next to the program" ((Get-ChildItem $App -Force).Name -join ",") "HeyDive.exe"

  Publish "9.0.3"; Start-Old
  Wait-Log "update.rolled_back" 60; Start-Sleep 3
  Check "a version that cannot start is replaced by the old one" (Get-Installed) "9.0.1"
  Check "the old version runs again" (Test-Running) $true

  Publish "9.0.2"; Add-Content (Join-Path $W "www\v9.0.2\HeyDive-windows-x86_64.zip") "x"; Start-Old
  Wait-Log "update.failed.*download_failed" 60
  Check "a damaged package is not installed" (Get-Installed) "9.0.1"
  Check "the app keeps running after a failed download" (Test-Running) $true
  Write-Host "ALL PASSED"
} finally {
  Stop-App
  if ($Server) { Stop-Process -Id $Server.Id -Force -ErrorAction SilentlyContinue }
  Remove-Item $W -Recurse -Force -ErrorAction SilentlyContinue
}
