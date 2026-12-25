[CmdletBinding()]
param(
    [string]$AndroidSdk = $env:ANDROID_HOME,
    [ValidateRange(30, 36)] [int]$Api = 31
)

# A diagnostic only: never starts an AVD, ADB, or an installer.
$ErrorActionPreference = "Stop"
if (-not $AndroidSdk) { $AndroidSdk = $env:ANDROID_SDK_ROOT }
if (-not $AndroidSdk) { throw "Pass -AndroidSdk or set ANDROID_HOME in this shell." }

$emulator = Join-Path $AndroidSdk "emulator/emulator.exe"
$systemRoot = Join-Path $AndroidSdk "system-images/android-$Api/default/x86_64"
foreach ($file in $emulator, (Join-Path $systemRoot "system.img"), (Join-Path $systemRoot "source.properties")) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Required emulator file missing: $file" }
}

function Read-Emulator([string]$Option) {
    # Windows PowerShell represents native stderr as nonterminating error objects.
    $ErrorActionPreference = "Continue"
    $PSNativeCommandUseErrorActionPreference = $false
    $lines = & $emulator $Option 2>&1
    $code = $LASTEXITCODE
    @{ ExitCode = $code; Lines = @($lines | ForEach-Object { $_.ToString() }) }
}

$version = Read-Emulator "-version"
$version.Lines | Where-Object { $_ -like "Android emulator version*" } | Select-Object -First 1
if ($version.ExitCode -ne 0) { exit $version.ExitCode }
"AOSP x86_64 API $Api image present."
$accel = Read-Emulator "-accel-check"
$accel.Lines
if ($accel.ExitCode -ne 0) {
    "No usable accelerator was reported. No emulator or ADB session was started."
} else {
    "Hardware acceleration reported usable. A guest boot is not verified."
}
exit $accel.ExitCode
