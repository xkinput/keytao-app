param(
    [ValidateSet("x64")]
    [string]$Arch = "x64",
    [string]$MakeNsis = "makensis.exe",
    [switch]$DryRun,
    [string]$LibrimeVersion = $env:LIBRIME_VERSION
)

$ErrorActionPreference = "Stop"
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
$librimeVersions = ConvertFrom-StringData (Get-Content -LiteralPath (Join-Path $repoRoot "scripts\librime-versions.env") -Raw)
if (-not $LibrimeVersion) {
    $LibrimeVersion = $librimeVersions.LIBRIME_VERSION
}
$manifest = Get-Content -LiteralPath (Join-Path $repoRoot "Cargo.toml") -Raw
if ($manifest -notmatch '(?ms)^\[workspace\.package\]\s*.*?^version\s*=\s*"(?<version>[^"\r\n]+)"') {
    throw "Missing workspace.package.version"
}
$version = $Matches.version
if ($version -notmatch '^(\d+)\.(\d+)\.(\d+)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$') {
    throw "Invalid workspace version: $version"
}
$numericVersion = "$($Matches[1]).$($Matches[2]).$($Matches[3]).0"
$productName = "KeyTao"
$identifier = "ink.rea.keytao-app"
$releaseDir = Join-Path $repoRoot "flutter_app\build\windows\x64\runner\Release"
$workDir = Join-Path $repoRoot "target\keytao-windows-flutter"
$bundleDir = Join-Path $workDir "bundle"
$uninstallFiles = Join-Path $workDir "uninstall-files.nsh"
$installFiles = Join-Path $workDir "install-files.nsh"
$installer = Join-Path $repoRoot "target\release\bundle\nsis\keytao-app-$version-windows-$Arch-setup.exe"
$setupHelper = Join-Path $repoRoot "target\keytao-windows-tools\keytao-setup-helper-x64.exe"
$setupHelperArm64 = Join-Path $repoRoot "target\keytao-windows-tools\keytao-setup-helper-arm64.exe"

if ($DryRun) {
    Write-Host "$productName ($identifier): $version ($numericVersion); perMachine; HKLM uninstall key: $productName"
    Write-Host "IME: x86 -> x64 -> arm64 -> arm64x (scripts/build-windows-ime.ps1 + build-windows-arm64x.ps1)"
    Write-Host "Voice helper: keytao-voice.exe for x64 + arm64 (static CRT, built via cargo without cmake)"
    Write-Host "Setup helper: x64 + arm64 (static CRT, built with each IME runtime)"
    Write-Host "flutter build windows --release --build-name $version --build-number 0"
    Write-Host "Bundle: $bundleDir"
    Write-Host "makensis: packaging/windows/keytao.nsi -> $installer"
    return
}
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw "Building the Windows bundle requires Windows; use -DryRun elsewhere"
}

function Invoke-Checked([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program failed with exit code $LASTEXITCODE" }
}

$flutter = (Get-Command flutter -ErrorAction Stop).Source
$powershell = (Get-Command powershell.exe -ErrorAction Stop).Source
$python = (Get-Command python.exe -ErrorAction Stop).Source
# Keep dumpbin and the matching x64 CRT tools available to final verification,
# even when invoked from a plain CI PowerShell session.
$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
# Do not pipe into Select-Object: stopping the pipeline early can kill vswhere
# and leave a non-zero $LASTEXITCODE.
$vsInstall = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ($LASTEXITCODE -ne 0 -or -not $vsInstall) { throw "Visual Studio C++ tools were not found" }
$vsInstall = @($vsInstall)[0]
$vcvars = Join-Path $vsInstall "VC\Auxiliary\Build\vcvarsall.bat"
$buildEnvironment = & cmd.exe /d /s /c "call `"$vcvars`" x64 >nul && set"
if ($LASTEXITCODE -ne 0) { throw "Unable to initialize the x64 MSVC environment" }
foreach ($line in $buildEnvironment) {
    $separator = $line.IndexOf("=")
    if ($separator -gt 0) {
        [Environment]::SetEnvironmentVariable($line.Substring(0, $separator), $line.Substring($separator + 1), "Process")
    }
}
if (-not (Get-Command $MakeNsis -ErrorAction SilentlyContinue)) {
    $MakeNsis = Join-Path ${env:ProgramFiles(x86)} "NSIS\makensis.exe"
}
if (-not (Test-Path -LiteralPath $MakeNsis) -and -not (Get-Command $MakeNsis -ErrorAction SilentlyContinue)) {
    throw "Install NSIS 3 (including its standard plugins), or pass -MakeNsis"
}

Push-Location $repoRoot
try {
    # Separate processes prevent cross-architecture MSVC/RIME environment leaks.
    foreach ($imeArch in @("x86", "x64", "arm64")) {
        $imeArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "scripts\build-windows-ime.ps1", "-Arch", $imeArch, "-Version", $LibrimeVersion)
        if ($imeArch -ne "x64") { $imeArgs += "-SkipAppRuntime" }
        Invoke-Checked $powershell $imeArgs
    }
    Invoke-Checked $powershell @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "scripts\build-windows-arm64x.ps1")
    $imeRuntime = Join-Path $repoRoot "target\keytao-windows-ime-runtime"
    $x64Runtime = Join-Path $imeRuntime "current"
    $arm64Runtime = Join-Path $imeRuntime "arm64x"
    $bundleEngine = Join-Path $PSScriptRoot "bundle-libjd-engine.py"
    Invoke-Checked $python @($bundleEngine, "windows-x86_64", $x64Runtime, $x64Runtime)
    Invoke-Checked $python @($bundleEngine, "windows-arm64", $arm64Runtime, $arm64Runtime)
    Copy-Item -Force -Path (Join-Path $x64Runtime "libjd-engine*") `
        -Destination (Join-Path $repoRoot "target\keytao-windows-app-runtime")

    # Remove only this build's replaceable output, avoiding stale native assets.
    if (Test-Path -LiteralPath $releaseDir) { Remove-Item -LiteralPath $releaseDir -Recurse -Force }
    Push-Location (Join-Path $repoRoot "flutter_app")
    try {
        Invoke-Checked $flutter @("build", "windows", "--release", "--build-name", $version, "--build-number", "0")
    } finally { Pop-Location }

    if (Test-Path -LiteralPath $bundleDir) { Remove-Item -LiteralPath $bundleDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $bundleDir | Out-Null
    Copy-Item -Path (Join-Path $releaseDir "*") -Destination $bundleDir -Recurse -Force
    Invoke-Checked $python @((Join-Path $PSScriptRoot "prune-unused-flutter-fonts.py"), (Join-Path $bundleDir "data\flutter_assets"))

    # Generate exact owned paths for safe uninstall, including future Flutter
    # native assets. Reject NSIS metacharacters instead of interpolating them.
    $lines = @()
    $installLines = @()
    foreach ($file in Get-ChildItem -LiteralPath $bundleDir -Recurse -File | Sort-Object FullName) {
        $relative = $file.FullName.Substring($bundleDir.Length + 1)
        if ($relative -match '[\r\n$"`]') { throw "Unsafe NSIS payload filename: $relative" }
        $lines += 'Delete "$INSTDIR\' + $relative + '"'
        $installLines += '!insertmacro InstallPayloadFile "' + $relative + '"'
    }
    foreach ($directory in Get-ChildItem -LiteralPath $bundleDir -Recurse -Directory | Sort-Object { $_.FullName.Length } -Descending) {
        $relative = $directory.FullName.Substring($bundleDir.Length + 1)
        if ($relative -match '[\r\n$"`]') { throw "Unsafe NSIS payload directory: $relative" }
        $lines += 'RMDir "$INSTDIR\' + $relative + '"'
    }
    $lines | Set-Content -LiteralPath $uninstallFiles -Encoding UTF8
    $installLines | Set-Content -LiteralPath $installFiles -Encoding UTF8
    & (Join-Path $PSScriptRoot "verify-windows-bundle.ps1") -ReleaseDir $bundleDir -SkipInstaller -LayoutOnly

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $installer) | Out-Null
    if (Test-Path -LiteralPath $installer) { Remove-Item -LiteralPath $installer -Force }
    Invoke-Checked $MakeNsis @("/INPUTCHARSET", "UTF8", "/V3", "/DVERSION=$version", "/DVERSION_NUMERIC=$numericVersion",
        "/DREPO_ROOT=$repoRoot", "/DBUNDLE_DIR=$bundleDir", "/DUNINSTALL_FILES=$uninstallFiles", "/DINSTALL_FILES=$installFiles",
        "/DSETUP_HELPER=$setupHelper", "/DSETUP_HELPER_ARM64=$setupHelperArm64",
        "/DOUTPUT_FILE=$installer", (Join-Path $repoRoot "packaging\windows\keytao.nsi"))
    & (Join-Path $PSScriptRoot "verify-windows-bundle.ps1") -ReleaseDir $bundleDir -InstallerPath $installer
    Write-Host "Windows Flutter installer ready: $installer"
} finally { Pop-Location }
