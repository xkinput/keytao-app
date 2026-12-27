param(
    [string]$Version = $env:LIBRIME_VERSION,
    [string]$Destination = "",
    [string]$LuaPluginRef = "",
    [ValidateSet("x64", "x86", "arm64")]
    [string]$Arch = "arm64"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

function Resolve-RepoRoot {
    $scriptDir = Split-Path -Parent $PSCommandPath
    return [System.IO.Path]::GetFullPath((Join-Path $scriptDir ".."))
}

function Invoke-GitHubApi([string]$Uri) {
    $headers = @{ "User-Agent" = "keytao-librime-windows-build" }
    if ($env:GITHUB_TOKEN) {
        $headers["Authorization"] = "Bearer $env:GITHUB_TOKEN"
    }
    Invoke-RestMethod -Uri $Uri -Headers $headers
}

function Find-VsWhere {
    $candidates = @(
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\Installer\vswhere.exe"
    )
    return $candidates |
        Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } |
        Select-Object -First 1
}

function Invoke-Checked([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Command failed with exit code $LASTEXITCODE"
    }
}

function Build-ImeLmFfi([string]$VcVars, [string]$Arch, [string]$Target, [string]$Source, [string]$Output) {
    $rustVersion = & rustc.exe -vV
    $hostLine = $rustVersion | Where-Object { $_ -match '^host: ' } | Select-Object -First 1
    $rustHost = "$hostLine" -replace '^host: ', ''
    $hostArch = switch ($rustHost) {
        "x86_64-pc-windows-msvc" { "x64" }
        "i686-pc-windows-msvc" { "x86" }
        "aarch64-pc-windows-msvc" { "arm64" }
        default { throw "Unsupported Rust build host: $rustHost" }
    }
    # Cargo builds executable build scripts for its host, even for a foreign staticlib.
    $lines = & cmd.exe /d /s /c "call `"$VcVars`" $hostArch >nul && set"
    if ($LASTEXITCODE -ne 0) { throw "Unable to initialize MSVC for $rustHost" }
    $msvc = @{}
    foreach ($line in $lines) {
        if ($line -match '^(Path|LIB|VCToolsInstallDir)=(.+)$') {
            $msvc[$Matches[1]] = $Matches[2]
        }
    }
    if (-not $msvc.Path -or -not $msvc.LIB -or -not $msvc.VCToolsInstallDir) {
        throw "MSVC did not provide its tool directory, library paths, and PATH."
    }
    $binRoot = Join-Path $msvc.VCToolsInstallDir "bin\Host$hostArch"
    $hostLinker = Join-Path $binRoot "$hostArch\link.exe"
    $targetLinker = Join-Path $binRoot "$Arch\link.exe"
    foreach ($linker in @($hostLinker, $targetLinker)) {
        if (-not (Test-Path -LiteralPath $linker -PathType Leaf)) { throw "Missing MSVC linker: $linker" }
    }
    $settings = @{
        PATH = "$(Split-Path -Parent $hostLinker);$($msvc.Path)"
        LIB = $msvc.LIB
        RUSTFLAGS = "$env:RUSTFLAGS -Ctarget-feature=+crt-static".Trim()
    }
    $settings["CARGO_TARGET_$($rustHost.ToUpperInvariant().Replace('-', '_'))_LINKER"] = $hostLinker
    $settings["CARGO_TARGET_$($Target.ToUpperInvariant().Replace('-', '_'))_LINKER"] = $targetLinker
    $previous = @{}
    try {
        foreach ($entry in $settings.GetEnumerator()) {
            $previous[$entry.Key] = [Environment]::GetEnvironmentVariable($entry.Key, "Process")
            [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, "Process")
        }
        Write-Host "Building ime_lm FFI for $Target with host linker $hostLinker and target linker $targetLinker"
        Invoke-Checked "cargo.exe" @("rustc", "--release", "--locked", "--lib", "--crate-type", "staticlib",
            "--target", $Target, "--manifest-path", (Join-Path $Source "reference\ffi\Cargo.toml"), "--target-dir", $Output)
    } finally {
        foreach ($entry in $previous.GetEnumerator()) {
            [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, "Process")
        }
    }
}

function Invoke-Download([string]$Uri, [string]$Destination) {
    $temporaryPath = "$Destination.part"
    Remove-Item -Force -ErrorAction SilentlyContinue $temporaryPath

    $curl = Get-Command "curl.exe" -ErrorAction SilentlyContinue
    if ($curl) {
        & $curl.Source `
            --fail `
            --location `
            --retry 3 `
            --retry-delay 2 `
            --connect-timeout 30 `
            --silent `
            --show-error `
            --user-agent "keytao-librime-windows-build" `
            --output $temporaryPath `
            $Uri
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to download $Uri with curl.exe (exit code $LASTEXITCODE)."
        }
    } else {
        Invoke-WebRequest `
            -Uri $Uri `
            -OutFile $temporaryPath `
            -Headers @{ "User-Agent" = "keytao-librime-windows-build" }
    }

    Move-Item -Force -LiteralPath $temporaryPath -Destination $Destination
}

function Expand-ZipArchive([string]$Archive, [string]$Destination) {
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    $sevenZip = Get-Command "7z.exe" -ErrorAction SilentlyContinue
    if ($sevenZip) {
        Invoke-Checked $sevenZip.Source @("x", $Archive, "-o$Destination", "-y")
        return
    }
    Expand-Archive -LiteralPath $Archive -DestinationPath $Destination -Force
}

function Find-LuaPluginRefInVersionInfo([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    $lines = @(Get-Content -LiteralPath $Path)
    for ($index = 0; $index -lt $lines.Count - 1; $index++) {
        if ($lines[$index].Trim() -eq "hchunhui/librime-lua") {
            $ref = $lines[$index + 1].Trim()
            if ($ref) {
                return $ref
            }
        }
    }
    return $null
}

$repoRoot = Resolve-RepoRoot
$cmakeArch, $vcArch, $rustTarget, $dllBase = switch ($Arch) {
    x64   { "x64", "amd64", "x86_64-pc-windows-msvc", "rime" }
    x86   { "Win32", "amd64_x86", "i686-pc-windows-msvc", "rime" }
    arm64 { "ARM64", "amd64_arm64", "aarch64-pc-windows-msvc", "rime-arm64" }
}
$vcComponent = if ($Arch -eq "arm64") {
    "Microsoft.VisualStudio.Component.VC.Tools.ARM64"
} else {
    "Microsoft.VisualStudio.Component.VC.Tools.x86.x64"
}
$librimeVersions = ConvertFrom-StringData (Get-Content -LiteralPath (Join-Path $repoRoot "scripts\librime-versions.env") -Raw)
if (-not $Version) {
    $Version = $librimeVersions.LIBRIME_VERSION
}
$resolvedVersion = if ($Version -eq "latest") {
    (Invoke-GitHubApi "https://api.github.com/repos/rime/librime/releases/latest").tag_name
} else {
    $Version
}
if (-not $resolvedVersion) {
    throw "Unable to resolve the librime release tag for '$Version'."
}

if (-not $Destination) {
    $Destination = Join-Path $repoRoot "vendor\librime\windows-$Arch"
}
$Destination = [System.IO.Path]::GetFullPath($Destination)

if (-not $LuaPluginRef) {
    $LuaPluginRef = $env:KEYTAO_LIBRIME_LUA_REF
}
if (-not $LuaPluginRef) {
    $LuaPluginRef = $env:LIBRIME_LUA_REF
}
if (-not $LuaPluginRef) {
    $vendorRoot = Split-Path -Parent $Destination
    foreach ($versionInfo in @(
        (Join-Path $vendorRoot "windows-x64\librime-version-info.txt"),
        (Join-Path $vendorRoot "windows-x86\librime-version-info.txt")
    )) {
        $LuaPluginRef = Find-LuaPluginRefInVersionInfo $versionInfo
        if ($LuaPluginRef) {
            break
        }
    }
}
if (-not $LuaPluginRef) {
    $LuaPluginRef = $librimeVersions.LIBRIME_LUA_REF
}
if (-not $LuaPluginRef) {
    throw "Unable to resolve a librime-lua revision for the $Arch build."
}
$octagramPluginRef = $librimeVersions.LIBRIME_OCTAGRAM_REF
if (-not $octagramPluginRef) {
    throw "Unable to resolve a librime-octagram revision for the $Arch build."
}

$cacheRoot = if ($env:KEYTAO_WINDOWS_BUILD_CACHE) {
    [System.IO.Path]::GetFullPath($env:KEYTAO_WINDOWS_BUILD_CACHE)
} else {
    Join-Path $repoRoot ".cache"
}
$cacheDir = Join-Path $cacheRoot "librime\$resolvedVersion\windows-msvc-$Arch-source"
$sourceDir = Join-Path $cacheDir "source"
$buildDir = Join-Path $sourceDir "build-$Arch"
$depsPrefix = Join-Path $cacheDir "deps-install"
$distDir = Join-Path $cacheDir "dist"
New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null

if (-not (Test-Path -LiteralPath (Join-Path $sourceDir ".git") -PathType Container)) {
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $sourceDir
    Invoke-Checked "git" @(
        "clone",
        "--branch", $resolvedVersion,
        "--depth", "1",
        "--recurse-submodules",
        "--shallow-submodules",
        "https://github.com/rime/librime.git",
        $sourceDir
    )
} else {
    Push-Location $sourceDir
    try {
        Invoke-Checked "git" @("submodule", "update", "--init", "--recursive", "--depth", "1")
    } finally {
        Pop-Location
    }
}

$luaPluginDir = Join-Path $sourceDir "plugins\lua"
if (-not (Test-Path -LiteralPath (Join-Path $luaPluginDir ".git") -PathType Container)) {
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $luaPluginDir
    Invoke-Checked "git" @(
        "clone",
        "--no-checkout",
        "https://github.com/hchunhui/librime-lua.git",
        $luaPluginDir
    )
}
$checkoutRef = $LuaPluginRef
& git -C $luaPluginDir cat-file -e "$LuaPluginRef`^{commit}" 2>$null
if ($LASTEXITCODE -ne 0) {
    Invoke-Checked "git" @("-C", $luaPluginDir, "fetch", "--depth", "1", "origin", $LuaPluginRef)
    $checkoutRef = "FETCH_HEAD"
}
Invoke-Checked "git" @("-C", $luaPluginDir, "checkout", "--detach", $checkoutRef)
$resolvedLuaPluginRef = (& git -C $luaPluginDir rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or -not $resolvedLuaPluginRef) {
    throw "Unable to resolve the checked-out librime-lua revision."
}

$luaModulesSource = Join-Path $luaPluginDir "src\modules.cc"
$luaModulesText = Get-Content -LiteralPath $luaModulesSource -Raw
if ($luaModulesText -notmatch 'keytao_librime_lua_feature_markers') {
    $luaFeatureMarkers = @'

#if defined(_WIN32)
extern "C" __declspec(dllexport) const char* keytao_librime_lua_feature_markers() {
  return "lua_translator,lua_filter,lua_processor";
}
#endif
'@
    Set-Content `
        -LiteralPath $luaModulesSource `
        -Encoding UTF8 `
        -NoNewline `
        -Value ($luaModulesText.TrimEnd() + $luaFeatureMarkers + "`n")
}

$luaHeader = Join-Path $luaPluginDir "thirdparty\lua5.4\lua.h"
if (-not (Test-Path -LiteralPath $luaHeader -PathType Leaf)) {
    Push-Location $luaPluginDir
    try {
        & cmd.exe /d /s /c "call action-install.bat"
        if ($LASTEXITCODE -ne 0) {
            throw "librime-lua third-party source installation failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
}
if (-not (Test-Path -LiteralPath $luaHeader -PathType Leaf)) {
    throw "librime-lua did not install its bundled Lua source at $luaHeader."
}

$octagramPluginDir = Join-Path $sourceDir "plugins\octagram"
if (-not (Test-Path -LiteralPath (Join-Path $octagramPluginDir ".git") -PathType Container)) {
    Invoke-Checked "git" @(
        "clone", "--no-checkout",
        "https://github.com/lotem/librime-octagram.git",
        $octagramPluginDir
    )
}
Invoke-Checked "git" @("-C", $octagramPluginDir, "fetch", "--depth", "1", "origin", $octagramPluginRef)
Invoke-Checked "git" @("-C", $octagramPluginDir, "checkout", "--detach", "FETCH_HEAD")
$resolvedOctagramPluginRef = (& git -C $octagramPluginDir rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or -not $resolvedOctagramPluginRef) {
    throw "Unable to resolve the checked-out librime-octagram revision."
}

$imeLmSource = Join-Path $cacheDir "chinese-ime-lm"
$imeLmTarget = Join-Path $cacheDir "ime-lm-target"
Invoke-Checked "rustup" @("target", "add", $rustTarget)
# A one-command Git alias uses Git for Windows' own shell, including when git
# itself is reached through a package manager shim or a portable installation.
Invoke-Checked "git" @(
    "-C", $repoRoot, "-c", "alias.build-ime-lm=!bash scripts/build-windows-ime-lm.sh",
    "build-ime-lm", $imeLmSource
)
$ffiLibrary = (Join-Path $imeLmTarget "$rustTarget\release\chinese_ime_lm_ffi.lib").Replace('\', '/')
$imeLmCmakeSource = (Join-Path $imeLmSource "integrations\rime").Replace('\', '/')
$ffiInclude = (Join-Path $imeLmSource "reference\ffi\include").Replace('\', '/')
$imeLmPlugin = Join-Path $sourceDir "plugins\ime-lm"
New-Item -ItemType Directory -Force -Path $imeLmPlugin | Out-Null
$yyThunksPluginObj = ""
if ($Arch -in @("x64", "x86")) {
    $yyThunksObj = & (Join-Path $repoRoot "scripts\fetch-yy-thunks.ps1") -Arch $Arch
    if ($LASTEXITCODE -ne 0 -or -not $yyThunksObj) {
        throw "Failed to fetch YY-Thunks for Windows 7 ($Arch)."
    }
    $yyThunksLocal = Join-Path $imeLmPlugin "YY_Thunks_for_Win7.obj"
    Copy-Item -Force -LiteralPath "$yyThunksObj" -Destination $yyThunksLocal
    $yyThunksPluginObj = "`"$($yyThunksLocal.Replace('\', '/'))`""
}
# Keep upstream's object and module declarations and include rustc's Windows
# native-static-libs when linking the plugin directly into librime.
@"
set(CIMELM_FFI_LIBRARY "$ffiLibrary" CACHE FILEPATH "" FORCE)
set(CIMELM_FFI_INCLUDE_DIR "$ffiInclude" CACHE PATH "" FORCE)
add_subdirectory("$imeLmCmakeSource" upstream)
set(plugin_name `${plugin_name} PARENT_SCOPE)
set(plugin_objs `${plugin_objs} $yyThunksPluginObj PARENT_SCOPE)
set(plugin_modules `${plugin_modules} PARENT_SCOPE)
set(plugin_deps `${plugin_deps} kernel32 ntdll userenv ws2_32 dbghelp PARENT_SCOPE)
"@ | Set-Content -LiteralPath (Join-Path $imeLmPlugin "CMakeLists.txt") -Encoding UTF8

$boostVersion = "1.84.0"
$boostFolder = "boost_" + $boostVersion.Replace(".", "_")
$boostCacheDir = Join-Path $cacheRoot "boost"
$boostRoot = Join-Path $boostCacheDir $boostFolder
if (-not (Test-Path -LiteralPath (Join-Path $boostRoot "boost") -PathType Container)) {
    New-Item -ItemType Directory -Force -Path $boostCacheDir | Out-Null
    $boostArchive = Join-Path $boostCacheDir "$boostFolder.zip"
    if (-not (Test-Path -LiteralPath $boostArchive -PathType Leaf)) {
        $boostUrl = "https://archives.boost.io/release/$boostVersion/source/$boostFolder.zip"
        Write-Host "Downloading Boost $boostVersion headers"
        Invoke-Download -Uri $boostUrl -Destination $boostArchive
    }
    Expand-ZipArchive -Archive $boostArchive -Destination $boostCacheDir
}

$pythonVersion = "3.12.10"
$pythonRoot = Join-Path $cacheRoot "python\$pythonVersion-amd64"
$pythonExecutable = Join-Path $pythonRoot "python.exe"
if (-not (Test-Path -LiteralPath $pythonExecutable -PathType Leaf)) {
    New-Item -ItemType Directory -Force -Path $pythonRoot | Out-Null
    $pythonArchive = Join-Path $pythonRoot "python-embed-amd64.zip"
    if (-not (Test-Path -LiteralPath $pythonArchive -PathType Leaf)) {
        $pythonUrl = "https://www.python.org/ftp/python/$pythonVersion/python-$pythonVersion-embed-amd64.zip"
        Write-Host "Downloading Python $pythonVersion build interpreter"
        Invoke-Download -Uri $pythonUrl -Destination $pythonArchive
    }
    Expand-ZipArchive -Archive $pythonArchive -Destination $pythonRoot
}

$pythonPathFile = Join-Path $pythonRoot "python312._pth"
$openccScripts = [System.IO.Path]::GetFullPath((Join-Path $sourceDir "deps\opencc\data\scripts"))
if (-not (Test-Path -LiteralPath $pythonPathFile -PathType Leaf)) {
    throw "Embedded Python path configuration was not found at $pythonPathFile."
}
$pythonPathEntries = @(Get-Content -LiteralPath $pythonPathFile)
if ($pythonPathEntries -notcontains $openccScripts) {
    $pythonPathEntries += $openccScripts
    Set-Content -LiteralPath $pythonPathFile -Encoding ASCII -Value $pythonPathEntries
}

$vswhere = Find-VsWhere
if (-not $vswhere) {
    throw "vswhere.exe was not found. Install Visual Studio Build Tools."
}
$vsInstall = & $vswhere -latest -products * -requires $vcComponent -property installationPath |
    Select-Object -First 1
if (-not $vsInstall) {
    throw "Visual Studio Build Tools does not include the $Arch C++ toolchain."
}
$vsInstallationVersion = & $vswhere -latest -products * -requires $vcComponent -property installationVersion |
    Select-Object -First 1
$vsMajorVersion = 0
if (-not $vsInstallationVersion -or
    -not [int]::TryParse(($vsInstallationVersion -split '\.')[0], [ref]$vsMajorVersion)) {
    throw "Unable to determine the Visual Studio version at $vsInstall."
}
$vcvarsall = Join-Path $vsInstall "VC\Auxiliary\Build\vcvarsall.bat"
$cmakeBin = Join-Path $vsInstall "Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin"
$cmakeExecutable = Join-Path $cmakeBin "cmake.exe"
if (-not (Test-Path -LiteralPath $vcvarsall -PathType Leaf)) {
    throw "vcvarsall.bat was not found under $vsInstall."
}
Build-ImeLmFfi $vcvarsall $Arch $rustTarget $imeLmSource $imeLmTarget
if (-not (Test-Path -LiteralPath $ffiLibrary -PathType Leaf)) {
    throw "Missing $rustTarget ime-lm static library: $ffiLibrary"
}
if (-not (Test-Path -LiteralPath $cmakeExecutable -PathType Leaf)) {
    throw "Visual Studio CMake was not found under $vsInstall."
}
$cmakeHelp = (& $cmakeExecutable --help 2>&1 | Out-String)
$generatorMatch = [regex]::Match(
    $cmakeHelp,
    "(?m)^\*?\s*(Visual Studio $vsMajorVersion \d{4})\s*="
)
if (-not $generatorMatch.Success) {
    throw "Visual Studio $vsMajorVersion is installed, but its bundled CMake does not provide a matching generator."
}
$cmakeGenerator = $generatorMatch.Groups[1].Value
Write-Host "Using CMake generator '$cmakeGenerator' from Visual Studio $vsInstallationVersion"

$openccSourceDir = Join-Path $sourceDir "deps\opencc"
$openccHostBuildDir = Join-Path $cacheDir "opencc-host-build"
Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $openccHostBuildDir
Invoke-Checked $cmakeExecutable @(
    "-S", $openccSourceDir,
    "-B", $openccHostBuildDir,
    "-G", $cmakeGenerator,
    "-A", "x64",
    "-DBUILD_SHARED_LIBS:BOOL=OFF",
    "-DBUILD_TESTING:BOOL=OFF",
    "-DENABLE_GTEST:BOOL=OFF",
    "-DENABLE_BENCHMARK:BOOL=OFF",
    "-DBUILD_PYTHON:BOOL=OFF",
    "-DPYTHON_EXECUTABLE:FILEPATH=$pythonExecutable"
)
Invoke-Checked $cmakeExecutable @(
    "--build", $openccHostBuildDir,
    "--config", "Release",
    "--target", "opencc_dict", "opencc"
)
$openccHostDict = Get-ChildItem -LiteralPath $openccHostBuildDir -Recurse -File -Filter "opencc_dict.exe" |
    Select-Object -First 1
if (-not $openccHostDict) {
    throw "The OpenCC host build did not produce opencc_dict.exe."
}
$openccHostBin = Get-ChildItem -LiteralPath $openccHostBuildDir -Recurse -File -Filter "opencc.exe" |
    Select-Object -First 1
if (-not $openccHostBin) {
    throw "The OpenCC host build did not produce opencc.exe."
}

$openccDataCmake = Join-Path $openccSourceDir "data\CMakeLists.txt"
$openccDataText = Get-Content -LiteralPath $openccDataCmake -Raw
if ($openccDataText -notmatch 'OPENCC_HOST_DICT_BIN') {
    $openccDictNeedle = 'set(OPENCC_DICT_BIN opencc_dict)'
    if (-not $openccDataText.Contains($openccDictNeedle)) {
        throw "Unable to patch the OpenCC dictionary generator in $openccDataCmake."
    }
    $openccDictReplacement = @'
if(DEFINED ENV{OPENCC_HOST_DICT_BIN})
  add_executable(opencc_host_dict IMPORTED GLOBAL)
  set_target_properties(
    opencc_host_dict
    PROPERTIES IMPORTED_LOCATION "$ENV{OPENCC_HOST_DICT_BIN}"
  )
  set(OPENCC_DICT_BIN opencc_host_dict)
else()
  set(OPENCC_DICT_BIN opencc_dict)
endif()
'@
    $openccDataText = $openccDataText.Replace($openccDictNeedle, $openccDictReplacement)
    Set-Content -LiteralPath $openccDataCmake -Encoding UTF8 -NoNewline -Value $openccDataText
}
if ($openccDataText -notmatch 'OPENCC_HOST_BIN') {
    $openccNeedle = 'set(OPENCC_BIN opencc)'
    if (-not $openccDataText.Contains($openccNeedle)) {
        throw "Unable to patch the OpenCC executable in $openccDataCmake."
    }
    $openccReplacement = @'
if(DEFINED ENV{OPENCC_HOST_BIN})
  add_executable(opencc_host IMPORTED GLOBAL)
  set_target_properties(
    opencc_host
    PROPERTIES IMPORTED_LOCATION "$ENV{OPENCC_HOST_BIN}"
  )
  set(OPENCC_BIN opencc_host)
else()
  set(OPENCC_BIN opencc)
endif()
'@
    $openccDataText = $openccDataText.Replace($openccNeedle, $openccReplacement)
    Set-Content -LiteralPath $openccDataCmake -Encoding UTF8 -NoNewline -Value $openccDataText
}

$sourceCmake = Join-Path $sourceDir "src\CMakeLists.txt"
$cmakeText = Get-Content -LiteralPath $sourceCmake -Raw
if ($Arch -eq "arm64" -and $cmakeText -notmatch 'OUTPUT_NAME\s+"rime-arm64"') {
    $needle = '    DEFINE_SYMBOL "RIME_EXPORTS"'
    if (-not $cmakeText.Contains($needle)) {
        throw "Unable to patch librime output name in $sourceCmake."
    }
    $cmakeText = $cmakeText.Replace(
        $needle,
        "$needle`r`n    OUTPUT_NAME `"rime-arm64`""
    )
    Set-Content -LiteralPath $sourceCmake -Encoding UTF8 -NoNewline -Value $cmakeText
}

$buildConfig = Join-Path $sourceDir "src\rime\build_config.h.in"
$buildConfigText = Get-Content -LiteralPath $buildConfig -Raw
if ($buildConfigText -cnotmatch '(?m)^#include <rime_api\.h>\r?$') {
    $guardLine = '(?m)^(#define RIME_BUILD_CONFIG_H_)(\r?\n)'
    if ($buildConfigText -cnotmatch $guardLine) {
        throw "Unable to patch the librime build configuration in $buildConfig."
    }
    $buildConfigText = $buildConfigText -creplace $guardLine, '$1$2#include <rime_api.h>$2'
    Set-Content -LiteralPath $buildConfig -Encoding UTF8 -NoNewline -Value $buildConfigText
}

Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $buildDir, $distDir
New-Item -ItemType Directory -Force -Path $depsPrefix, $distDir | Out-Null

$oldEnvironment = @{}
foreach ($name in @(
    "ARCH",
    "BOOST_ROOT",
    "DEVTOOLS_PATH",
    "RIME_ROOT",
    "CMAKE_GENERATOR",
    "OPENCC_HOST_DICT_BIN",
    "OPENCC_HOST_BIN",
    "PYTHON_EXECUTABLE",
    "RIME_PLUGINS",
    "common_cmake_flags",
    "build_dir",
    "deps_install_prefix",
    "rime_install_prefix"
)) {
    $oldEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, "Process")
}

try {
    $env:ARCH = $cmakeArch
    $env:BOOST_ROOT = $boostRoot
    $env:DEVTOOLS_PATH = $cmakeBin
    $env:RIME_ROOT = $sourceDir
    $env:CMAKE_GENERATOR = $cmakeGenerator
    $env:OPENCC_HOST_DICT_BIN = $openccHostDict.FullName
    $env:OPENCC_HOST_BIN = $openccHostBin.FullName
    $env:PYTHON_EXECUTABLE = $pythonExecutable
    $env:RIME_PLUGINS = "hchunhui/librime-lua@$resolvedLuaPluginRef lotem/librime-octagram@$resolvedOctagramPluginRef ime-lm"
    $env:common_cmake_flags = "-DPYTHON_EXECUTABLE:FILEPATH=$pythonExecutable -DBUILD_TOOLS=OFF"
    $env:build_dir = "build-$Arch"
    $env:deps_install_prefix = $depsPrefix
    $env:rime_install_prefix = $distDir

    @"
set RIME_ROOT=$sourceDir
set BOOST_ROOT=$boostRoot
set ARCH=$cmakeArch
set CMAKE_GENERATOR="$cmakeGenerator"
set PYTHON_EXECUTABLE=$pythonExecutable
set RIME_PLUGINS=$env:RIME_PLUGINS
"@ | Set-Content -LiteralPath (Join-Path $sourceDir "env.bat") -Encoding ASCII

    Push-Location $sourceDir
    try {
        $command = "call `"$vcvarsall`" $vcArch >nul && call build.bat deps librime shared nologging"
        & cmd.exe /d /s /c $command
        if ($LASTEXITCODE -ne 0) {
            throw "librime $Arch source build failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
} finally {
    foreach ($entry in $oldEnvironment.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, "Process")
    }
}

$rimeDll = Get-ChildItem -Path @($distDir, $buildDir) -Recurse -File -Filter "$dllBase.dll" |
    Select-Object -First 1
$rimeLib = Get-ChildItem -Path @($distDir, $buildDir) -Recurse -File -Filter "$dllBase.lib" |
    Select-Object -First 1
$rimeHeader = Get-ChildItem -Path @($distDir, $sourceDir) -Recurse -File -Filter "rime_api.h" |
    Select-Object -First 1
if (-not $rimeDll -or -not $rimeLib -or -not $rimeHeader) {
    throw "The librime $Arch build did not produce $dllBase.dll, $dllBase.lib, and rime_api.h."
}

$rimeDllText = [System.Text.Encoding]::ASCII.GetString(
    [System.IO.File]::ReadAllBytes($rimeDll.FullName)
)
foreach ($marker in @(
    "keytao_librime_lua_feature_markers",
    "lua_translator",
    "lua_filter",
    "lua_processor",
    "ime_lm_filter"
)) {
    if (-not $rimeDllText.Contains($marker)) {
        throw "The librime $Arch build is missing merged component '$marker'."
    }
}
if (-not $rimeDllText.Contains("grammar/language")) {
    throw "The librime $Arch build is missing the merged librime-octagram grammar component."
}

$includeDir = Join-Path $Destination "include"
$libDir = Join-Path $Destination "lib"
$binDir = Join-Path $Destination "bin"
Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $Destination
New-Item -ItemType Directory -Force -Path $includeDir, $libDir, $binDir | Out-Null

$headerDir = Split-Path -Parent $rimeHeader.FullName
Get-ChildItem -LiteralPath $headerDir -File -Filter "rime*.h" |
    Copy-Item -Force -Destination $includeDir
Copy-Item -Force -LiteralPath $rimeLib.FullName -Destination $libDir
Copy-Item -Force -LiteralPath $rimeDll.FullName -Destination $binDir
Set-Content -LiteralPath (Join-Path $Destination "librime-release.txt") -Encoding ASCII -Value $resolvedVersion
@(
    "librime=$resolvedVersion",
    "librime-lua=merged",
    "librime-lua-ref=$resolvedLuaPluginRef",
    "librime-octagram=merged",
    "librime-octagram-ref=$resolvedOctagramPluginRef",
    "librime-ime-lm=merged",
    "librime-ime-lm-ref=$($librimeVersions.CHINESE_IME_LM_REF)"
) | Set-Content -LiteralPath (Join-Path $Destination "librime-features.txt") -Encoding ASCII

Write-Host ""
Write-Host "librime $Arch SDK is ready:"
Write-Host "  $Destination"
