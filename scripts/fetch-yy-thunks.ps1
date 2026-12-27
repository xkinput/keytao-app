param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("x64", "x86")]
    [string]$Arch
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$yyVersion = "v1.2.3"
$yyUrl = "https://github.com/Chuyu-Team/YY-Thunks/releases/download/$yyVersion/YY-Thunks-Objs.zip"
$yySha256 = "4DC68EC8784E0AFED7284E4393AEC672873608161C3A5AE52FAF618875D95B81"

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $PSCommandPath) ".."))
$cacheRoot = if ($env:KEYTAO_WINDOWS_BUILD_CACHE) {
    [System.IO.Path]::GetFullPath($env:KEYTAO_WINDOWS_BUILD_CACHE)
} else {
    Join-Path $repoRoot ".cache"
}
$yyRoot = Join-Path $cacheRoot "yy-thunks\$yyVersion"
$objPath = Join-Path $yyRoot "objs\$Arch\YY_Thunks_for_Win7.obj"

if (-not (Test-Path -LiteralPath $objPath -PathType Leaf)) {
    New-Item -ItemType Directory -Force -Path $yyRoot | Out-Null
    $archive = Join-Path $yyRoot "YY-Thunks-Objs.zip"
    if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) {
        $part = "$archive.part"
        Remove-Item -Force -ErrorAction SilentlyContinue $part
        $curl = Get-Command "curl.exe" -ErrorAction SilentlyContinue
        if ($curl) {
            & $curl.Source --fail --location --retry 3 --retry-delay 2 --connect-timeout 30 --silent --show-error --user-agent "keytao-win7-build" --output $part $yyUrl
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to download YY-Thunks $yyVersion from $yyUrl (exit code $LASTEXITCODE)"
            }
        } else {
            Invoke-WebRequest -Uri $yyUrl -OutFile $part -Headers @{ "User-Agent" = "keytao-win7-build" }
        }
        Move-Item -Force -LiteralPath $part -Destination $archive
    }
    $actualHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actualHash -ne $yySha256) {
        Remove-Item -Force -ErrorAction SilentlyContinue $archive
        throw "YY-Thunks archive SHA-256 mismatch: expected $yySha256, got $actualHash"
    }
    $sevenZip = Get-Command "7z.exe" -ErrorAction SilentlyContinue
    if ($sevenZip) {
        & $sevenZip.Source x $archive "-o$yyRoot" -y | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to extract YY-Thunks archive with 7z.exe (exit code $LASTEXITCODE)"
        }
    } else {
        Expand-Archive -LiteralPath $archive -DestinationPath $yyRoot -Force
    }
}

if (-not (Test-Path -LiteralPath $objPath -PathType Leaf)) {
    throw "Missing expected YY-Thunks object file: $objPath"
}

Write-Output $objPath
