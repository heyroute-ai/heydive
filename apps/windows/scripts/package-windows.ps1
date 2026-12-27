<#
.SYNOPSIS
    Build, test, verify, and package HeyDive native Windows client into dist/HeyDive-windows-x86_64.zip.
#>
[CmdletBinding()]
param(
    [string]$OutDir = "dist",
    [switch]$SkipTests
)

$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path
$ManifestPath = Join-Path $RepoRoot "apps\windows\Cargo.toml"
$TargetExe = Join-Path $RepoRoot "apps\windows\target\release\heydive-windows.exe"
$DistDir = if ([System.IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $RepoRoot $OutDir }

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null

if (-not $SkipTests) {
    Write-Host "[HeyDive] Running Windows unit tests..."
    cargo test --manifest-path $ManifestPath
    if ($LASTEXITCODE -ne 0) { throw "cargo test failed with exit code $LASTEXITCODE" }
}

Write-Host "[HeyDive] Building release binary..."
cargo build --release --manifest-path $ManifestPath
if ($LASTEXITCODE -ne 0) { throw "cargo build --release failed with exit code $LASTEXITCODE" }

if (-not (Test-Path $TargetExe)) {
    throw "Expected release binary not found at $TargetExe"
}

$StageDir = Join-Path $DistDir "HeyDive-windows-x86_64"
if (Test-Path $StageDir) {
    Remove-Item -Recurse -Force $StageDir
}
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

$HeyDiveExe = Join-Path $StageDir "HeyDive.exe"
Copy-Item -Force $TargetExe $HeyDiveExe

# Copy LICENSE if present
$LicenseSrc = Join-Path $RepoRoot "LICENSE"
if (Test-Path $LicenseSrc) {
    Copy-Item -Force $LicenseSrc (Join-Path $StageDir "LICENSE")
}

$CargoToml = Get-Content -Path $ManifestPath -Raw
if ($CargoToml -notmatch '(?m)^version\s*=\s*"([^"]+)"') {
    throw "Failed to read [package] version from $ManifestPath"
}
$ExpectedVersion = $Matches[1]

Write-Host "[HeyDive] Verifying HeyDive.exe --doctor..."
$DoctorOut = (& $HeyDiveExe --doctor | Out-String)
if ($LASTEXITCODE -ne 0) {
    throw "HeyDive.exe --doctor failed with exit code $LASTEXITCODE"
}
$DoctorJson = $DoctorOut | ConvertFrom-Json
if (-not $DoctorJson.ok) {
    throw "HeyDive.exe --doctor did not report ok=true"
}
if ($DoctorJson.version -ne $ExpectedVersion) {
    throw "HeyDive.exe --doctor version mismatch: actual=$($DoctorJson.version), expected=$ExpectedVersion"
}
Write-Host "[HeyDive] --doctor OK (version=$($DoctorJson.version), endpoint=$($DoctorJson.endpoint))"

$ZipPath = Join-Path $DistDir "HeyDive-windows-x86_64.zip"
if (Test-Path $ZipPath) {
    Remove-Item -Force $ZipPath
}
Compress-Archive -Path (Join-Path $StageDir "*") -DestinationPath $ZipPath -CompressionLevel Optimal

# Keep standalone HeyDive.exe in dist/ for local inspection; SHA256SUMS.txt only covers the uploaded zip.
Copy-Item -Force $HeyDiveExe (Join-Path $DistDir "HeyDive.exe")

# Generate SHA256SUMS.txt with strict LF line endings (UTF-8 without BOM) covering only HeyDive-windows-x86_64.zip
$ZipHash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
$SumsPath = Join-Path $DistDir "SHA256SUMS.txt"
$SumsContent = "$ZipHash  HeyDive-windows-x86_64.zip`n"
[System.IO.File]::WriteAllText($SumsPath, $SumsContent, [System.Text.UTF8Encoding]::new($false))

Write-Host "[HeyDive] Packaged successfully:"
Write-Host "  ZIP:  $ZipPath"
Write-Host "  EXE:  $(Join-Path $DistDir 'HeyDive.exe')"
Write-Host "  SHA:  $SumsPath"
