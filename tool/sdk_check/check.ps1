[CmdletBinding()]
param(
    [string]$AndroidSdk = $env:ANDROID_HOME,
    [string]$JavaHome = $env:JAVA_HOME,
    [string]$Platform = "36",
    [string]$BuildTools = "36.0.0",
    [string]$Ndk = "28.2.13676358",
    [string]$CMake = "3.22.1"
)

$ErrorActionPreference = "Stop"
if (-not $AndroidSdk) { $AndroidSdk = $env:ANDROID_SDK_ROOT }
if (-not $AndroidSdk -or -not $JavaHome) {
    throw "Pass -AndroidSdk and -JavaHome or set ANDROID_HOME and JAVA_HOME in this shell."
}
foreach ($pin in $Platform, $BuildTools, $Ndk, $CMake) {
    if ($pin -notmatch "^[0-9]+([.][0-9]+){0,2}$") { throw "Invalid numeric SDK version: $pin" }
}

function Assert-File([string]$Root, [string]$Relative) {
    $path = Join-Path $Root $Relative
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Missing required Android build input: $Relative"
    }
    $path
}

function Get-Revision([string]$Relative) {
    $path = Assert-File $AndroidSdk "$Relative/source.properties"
    foreach ($line in [System.IO.File]::ReadLines($path)) {
        if ($line -match "^\s*Pkg[.]Revision\s*=\s*(.+?)\s*$") { return $Matches[1] }
    }
    throw "Missing package revision: $Relative"
}

function Assert-Revision([string]$Relative, [string]$Expected) {
    $actual = Get-Revision $Relative
    if ($actual -ne $Expected) { throw "$Relative revision is $actual; expected $Expected" }
}

function Invoke-Version([string]$Executable, [string[]]$VersionArgs) {
    # Java and aapt2 may print their versions on stderr even when successful.
    $ErrorActionPreference = "Continue"
    $PSNativeCommandUseErrorActionPreference = $false
    $output = & $Executable @VersionArgs 2>&1
    $status = $LASTEXITCODE
    if ($status -ne 0) { throw "$(Split-Path $Executable -Leaf) exited with status $status" }
    ($output | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
}

$java = Assert-File $JavaHome "bin/java.exe"
$javac = Assert-File $JavaHome "bin/javac.exe"
$aapt = Assert-File $AndroidSdk "build-tools/$BuildTools/aapt2.exe"
$cmakeExe = Assert-File $AndroidSdk "cmake/$CMake/bin/cmake.exe"
$clang = Assert-File $AndroidSdk "ndk/$Ndk/toolchains/llvm/prebuilt/windows-x86_64/bin/clang.exe"
$adb = Assert-File $AndroidSdk "platform-tools/adb.exe"
$null = Assert-File $AndroidSdk "build-tools/$BuildTools/lib/apksigner.jar"
$null = Assert-File $AndroidSdk "cmake/$CMake/bin/ninja.exe"
$null = Assert-File $AndroidSdk "platforms/android-$Platform/android.jar"
$null = Assert-File $AndroidSdk "cmdline-tools/latest/bin/sdkmanager.bat"

Assert-Revision "build-tools/$BuildTools" $BuildTools
Assert-Revision "cmake/$CMake" $CMake
Assert-Revision "ndk/$Ndk" $Ndk
$javacVersion = Invoke-Version $javac @("--version")
if ($javacVersion -notmatch "^javac 21([.]|$)") { throw "Expected JDK 21; received $javacVersion" }
Invoke-Version $java @("--version")
$javacVersion
Invoke-Version $aapt @("version")
Invoke-Version $cmakeExe @("--version")
Invoke-Version $clang @("--version")
Invoke-Version $adb @("version")
"Android API $Platform (SDK package revision $(Get-Revision "platforms/android-$Platform")) is available."
"Android command-line tools $(Get-Revision "cmdline-tools/latest") are available."
"Build inputs present (does not build the app, accept licenses, or start ADB)."
