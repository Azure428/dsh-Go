<#
.SYNOPSIS
  Fast local Windows arm64 APK builder for dsh-go-custom (Plan B).
  Uses the isolated portable toolchain at D:\dev\dsh-build (zero C: bloat)
  and caches runtime/out/arm64-v8a from GitHub Release `runtime-cache-arm64`.

.EXAMPLE
  # Local fast analyze + unit tests (~15s)
  .\scripts\build-local-apk.ps1 -AnalyzeOnly

  # Local incremental arm64 release APK (~1-2 min)
  .\scripts\build-local-apk.ps1

  # Build + publish directly to GitHub Release
  .\scripts\build-local-apk.ps1 -ReleaseTag apk-v10 -ReleaseTitle "DSH-Go Custom v10"

  # Build + push straight to phone over USB/wireless ADB
  .\scripts\build-local-apk.ps1 -Install
#>
param(
    [ValidateSet('side', 'release')]
    [string]$BuildType = 'side',
    [switch]$AnalyzeOnly,
    [switch]$SkipVerify,
    [switch]$Install,
    [string]$ReleaseTag = '',
    [string]$ReleaseTitle = '',
    [string]$ToolchainRoot = 'D:\dev\dsh-build'
)

$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$AppDir = Join-Path $RepoRoot 'app'

# 1. Configure portable toolchain environment
$JdkHome     = Join-Path $ToolchainRoot 'jdk-17'
$FlutterRoot = Join-Path $ToolchainRoot 'flutter'
$AndroidHome = Join-Path $ToolchainRoot 'android-sdk'
$NdkVersion  = '28.2.13676358'
$NdkHome     = Join-Path $AndroidHome "ndk\$NdkVersion"
$GradleHome  = Join-Path $ToolchainRoot 'gradle-home'
# Keep PUB_CACHE on the same drive as the repo (C:) so Kotlin's Windows
# incremental compiler can compute relative paths to Flutter plugin sources.
$PubCache    = Join-Path $env:LOCALAPPDATA 'Pub\Cache'
$KeyProps    = Join-Path $ToolchainRoot 'keys\key.properties'

foreach ($required in @($JdkHome, $FlutterRoot, $AndroidHome)) {
    if (-not (Test-Path $required)) {
        throw "Toolchain directory missing: $required. Re-run setup first."
    }
}

$env:JAVA_HOME        = $JdkHome
$env:FLUTTER_ROOT     = $FlutterRoot
$env:ANDROID_HOME     = $AndroidHome
$env:ANDROID_SDK_ROOT = $AndroidHome
$env:ANDROID_NDK_HOME = $NdkHome
$env:GRADLE_USER_HOME = $GradleHome
$env:PUB_CACHE        = $PubCache
$env:GRADLE_OPTS      = '-Xmx4096m -XX:MaxMetaspaceSize=1024m'
$env:DSH_MAVEN_MIRRORS = '0'

$pathEntries = @(
    (Join-Path $FlutterRoot 'bin'),
    (Join-Path $JdkHome 'bin'),
    (Join-Path $AndroidHome 'platform-tools'),
    (Join-Path $AndroidHome 'cmdline-tools\latest\bin')
)
$env:PATH = ($pathEntries -join ';') + ';' + $env:PATH

$swTotal = [System.Diagnostics.Stopwatch]::StartNew()
Set-Location $RepoRoot

# 2. Write app/android/local.properties (escaped for Java properties)
$escAndroid = $AndroidHome.Replace('\', '\\')
$escFlutter = $FlutterRoot.Replace('\', '\\')
$localPropsPath = Join-Path $AppDir 'android\local.properties'
Set-Content -Path $localPropsPath -Encoding ASCII -Value @(
    "sdk.dir=$escAndroid",
    "flutter.sdk=$escFlutter"
)

# 3. Flutter pub get + Fast Verify (analyze + protocol unit tests)
Set-Location $AppDir
Write-Host "[1/5] flutter pub get..." -ForegroundColor Cyan
flutter pub get --enforce-lockfile
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

if (-not $SkipVerify) {
    Write-Host "[2/5] flutter analyze + protocol tests..." -ForegroundColor Cyan
    flutter analyze --no-pub
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    flutter test test/remote_agents/remote_agents_protocol_test.dart
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

if ($AnalyzeOnly) {
    Write-Host ("Done (analyze + tests) in {0:N1}s" -f $swTotal.Elapsed.TotalSeconds) -ForegroundColor Green
    exit 0
}

# 4. Ensure arm64 PRoot runtime bundle is present & SHA-256 verified
Set-Location $RepoRoot
Write-Host "[3/5] Verifying arm64 runtime bundle..." -ForegroundColor Cyan
python -I tooling/check_runtime_bundle.py arm64 2>$null
if ($LASTEXITCODE -ne 0) {
    $rtKey = (python scripts/runtime_cache_key.py).Trim()
    $asset = "runtime-out-arm64-$rtKey.tar"
    Write-Host "Runtime missing locally; downloading $asset from runtime-cache-arm64 Release..." -ForegroundColor Yellow
    $tmpTarDir = Join-Path $env:TEMP 'dsh-rt-dl'
    New-Item -ItemType Directory -Force -Path $tmpTarDir | Out-Null
    gh release download runtime-cache-arm64 --repo Azure428/dsh-Go --pattern $asset --dir $tmpTarDir --clobber
    if ($LASTEXITCODE -ne 0) { throw "Failed to download $asset from runtime-cache-arm64" }
    tar -xf (Join-Path $tmpTarDir $asset)
    Remove-Item -Recurse -Force $tmpTarDir -ErrorAction SilentlyContinue
    python -I tooling/check_runtime_bundle.py arm64
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

# Ensure libtawcroot.so exists (use cached copy or build via NDK)
$tawcSo = Join-Path $RepoRoot 'runtime\out-tawcroot\jniLibs\arm64-v8a\libtawcroot.so'
if (-not (Test-Path $tawcSo)) {
    Write-Host "Building libtawcroot.so with local NDK..." -ForegroundColor Yellow
    python -I runtime/tawcroot/build.py
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

# Optional persistent local signing key
$targetKeyProps = Join-Path $AppDir 'android\key.properties'
$copiedKeyProps = $false
if ((Test-Path $KeyProps) -and (-not (Test-Path $targetKeyProps))) {
    Copy-Item $KeyProps $targetKeyProps
    $copiedKeyProps = $true
}

try {
    # 5. Compute versionName & buildMinute versionCode (matching tooling/build-apk.sh)
    $pubspec = Get-Content (Join-Path $AppDir 'pubspec.yaml') -Raw
    if ($pubspec -match '(?m)^version:\s*([^+\s]+)') {
        $verName = $Matches[1].Trim()
    } else {
        throw 'Cannot parse version from app/pubspec.yaml'
    }
    $verCode = (python tooling/build_number.py).Trim()
    $shortSha = (git rev-parse --short=7 HEAD).Trim()

    if ($BuildType -eq 'side') {
        $env:DSH_SIDE_BUILD = '1'
        Remove-Item Env:DSH_RUN_BUILD -ErrorAction SilentlyContinue
    } else {
        Remove-Item Env:DSH_SIDE_BUILD -ErrorAction SilentlyContinue
        Remove-Item Env:DSH_RUN_BUILD -ErrorAction SilentlyContinue
    }

    Write-Host "[4/5] Building arm64 release APK ($verName+$verCode, $BuildType, sha=$shortSha)..." -ForegroundColor Cyan
    Set-Location $AppDir
    flutter build apk --release --no-pub `
        --flavor arm64 `
        --target-platform android-arm64 `
        --build-name $verName `
        --build-number $verCode `
        "--dart-define=DSH_APP_VERSION=$verName+$verCode"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    Set-Location $RepoRoot
    $builtApk = Join-Path $AppDir 'build\app\outputs\flutter-apk\app-arm64-release.apk'
    if (-not (Test-Path $builtApk)) { throw "Built APK not found: $builtApk" }

    Write-Host "[5/5] Verifying JNI symbols & packaging..." -ForegroundColor Cyan
    python -I tooling/check_apk_jni.py $builtApk
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    $outDir = Join-Path $RepoRoot 'dist-apk\local'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $apkName = "dsh-go-custom-$shortSha-arm64.apk"
    $destApk = Join-Path $outDir $apkName
    Copy-Item -Force $builtApk $destApk

    $sha256 = (Get-FileHash -Path $destApk -Algorithm SHA256).Hash.ToLower()
    $sumsPath = Join-Path $outDir 'SHA256SUMS.txt'
    Set-Content -Path $sumsPath -Encoding ASCII -Value "$sha256  $apkName"

    $sizeMb = [math]::Round((Get-Item $destApk).Length / 1MB, 2)
    Write-Host ("Built OK in {0:N1}s: {1} ({2} MB)" -f $swTotal.Elapsed.TotalSeconds, $destApk, $sizeMb) -ForegroundColor Green
    Write-Host "SHA-256: $sha256"

    if ($Install) {
        Write-Host "Installing to connected Android device via ADB..." -ForegroundColor Cyan
        adb install -r $destApk
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }

    if ($ReleaseTag -ne '') {
        $title = if ($ReleaseTitle -ne '') { $ReleaseTitle } else { "DSH-Go Custom $ReleaseTag" }
        Write-Host "Publishing GitHub Release $ReleaseTag..." -ForegroundColor Cyan
        gh release view $ReleaseTag --repo Azure428/dsh-Go 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            gh release upload $ReleaseTag $destApk $sumsPath --repo Azure428/dsh-Go --clobber
        } else {
            gh release create $ReleaseTag $destApk $sumsPath `
                --repo Azure428/dsh-Go `
                --target HEAD `
                --title $title `
                --notes "Local fast build from commit ``$shortSha``."
        }
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        Write-Host "Direct download: https://github.com/Azure428/dsh-Go/releases/download/$ReleaseTag/$apkName" -ForegroundColor Green
    }
} finally {
    if ($copiedKeyProps -and (Test-Path $targetKeyProps)) {
        Remove-Item -Force $targetKeyProps -ErrorAction SilentlyContinue
    }
}
