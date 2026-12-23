<#
.SYNOPSIS
    Incremental Windows development build without link-time optimization.
.EXAMPLE
    .\tools\build-local.ps1 -QtDir 'C:\Qt\6.12.1\msvc2022_64'
.EXAMPLE
    .\tools\build-local.ps1 -Test -Package
#>
[CmdletBinding()]
param(
    [string]$QtDir = $env:GS_QT_DIR,
    [string]$AndroidSdk = $env:ANDROID_HOME,
    [string]$JavaHome = $env:JAVA_HOME,
    [ValidateRange(0, 128)][int]$Jobs = 0,
    [switch]$Test,
    [switch]$Package
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

function Assert-ExitCode([string]$Stage) {
    if ($LASTEXITCODE -ne 0) {
        throw "$Stage failed with exit code $LASTEXITCODE"
    }
}

if (-not $QtDir) { $QtDir = 'C:\Qt\6.12.1\msvc2022_64' }
if (-not (Test-Path -LiteralPath (Join-Path $QtDir 'lib\cmake\Qt6\Qt6Config.cmake'))) {
    throw 'Qt 6.12.1 MSVC 2022 x64 kit not found. Install Qt with Qt Shader Tools and Qt TaskTree, then pass -QtDir.'
}
if (-not $AndroidSdk) { $AndroidSdk = $env:ANDROID_SDK_ROOT }
if (-not $AndroidSdk -and $env:LOCALAPPDATA) {
    $AndroidSdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
}
if (-not $AndroidSdk -or -not (Test-Path -LiteralPath (Join-Path $AndroidSdk 'platforms\android-36\android.jar'))) {
    throw 'Android SDK platform 36 not found. Install platforms 35/36 and build-tools 35/36, then pass -AndroidSdk.'
}

$env:ANDROID_HOME = (Resolve-Path -LiteralPath $AndroidSdk).Path
$env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
if ($JavaHome) { $env:JAVA_HOME = $JavaHome }

Push-Location $root
try {
    . .\tools\dev-env.ps1 -QtDir $QtDir
    if (-not $env:JAVA_HOME -or -not (Test-Path -LiteralPath (Join-Path $env:JAVA_HOME 'bin\java.exe'))) {
        throw 'JDK 17 not found. Install it or pass -JavaHome.'
    }
    $env:PATH = "$(Join-Path $env:JAVA_HOME 'bin');$env:PATH"
    $platformTools = Join-Path $env:ANDROID_HOME 'platform-tools'
    if (Test-Path -LiteralPath (Join-Path $platformTools 'adb.exe')) {
        $env:PATH = "$platformTools;$env:PATH"
    }
    foreach ($tool in @('cl.exe', 'cmake.exe', 'ninja.exe', 'python.exe')) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "$tool is not available. Install the required development tools and retry."
        }
    }

    Write-Host 'Building Android server and companion (Gradle incremental cache)'
    Push-Location (Join-Path $root 'android')
    try {
        & .\gradlew.bat :server:assembleRelease :companion:assembleDebug :server:writeInteropArguments --console=plain
        Assert-ExitCode 'Android build'
    } finally {
        Pop-Location
    }

    Write-Host 'Building Windows (incremental CI preset, no LTO)'
    & cmake --preset ci
    Assert-ExitCode 'CMake configure'
    $buildArgs = @('--build', '--preset', 'ci')
    if ($Jobs -gt 0) { $buildArgs += @('--parallel', "$Jobs") }
    & cmake @buildArgs
    Assert-ExitCode 'Windows build'

    $bin = Join-Path $root 'build\ci\bin'
    foreach ($required in @('GameScrcpy.exe', 'gs-server.apk', 'gs-companion.apk', 'gs-companion.json')) {
        if (-not (Test-Path -LiteralPath (Join-Path $bin $required))) {
            throw "$required was not produced in $bin"
        }
    }

    if ($Test) {
        & ctest --preset ci --output-on-failure
        Assert-ExitCode 'CTest'
        $lint = & cmake --build --preset ci --target all_qmllint 2>&1
        $code = $LASTEXITCODE
        $lint
        if ($code -ne 0 -or ($lint | Select-String -Pattern '^(Warning|Error):')) {
            throw 'QML lint failed'
        }
    }

    if ($Package) {
        & .\tools\package.ps1 -BuildDir (Join-Path $root 'build\ci') -OutDir (Join-Path $root 'dist\local') -NoSetup
        Write-Host "Portable ZIP: $root\dist\local"
    }

    Write-Host "Executable: $bin\GameScrcpy.exe"
    Write-Host 'Build complete. Re-run this script after source changes to reuse the build cache.'
} finally {
    Pop-Location
}
