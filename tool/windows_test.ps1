# Windows x64; requires Python 3.10+, initialized Flutter and VS C++ tools.
# First run flutter pub get. Install official 7-Zip from https://www.7-zip.org/.
# Examples (from project root); prefer Python directly for all wrapper options:
#   python tool/windows_test.py --check-only
#   python tool/windows_test.py --prepare-only --offline --archive <pinned-libmpv.7z>
#   python tool/windows_test.py -- --reporter expanded test/enhanced
# --check-only is read-only; --prepare-only can repair caches. Do not run concurrently with Flutter.
# New ECH caches may be configured on a single retry if the first build reports CA header C2026.
# If native tools fail on Unicode/long paths, use a short ASCII checkout consistently, including pub get.
# The PowerShell compatibility entry point takes Flutter test arguments only.
$ErrorActionPreference = 'Stop'
$python = Get-Command python.exe -CommandType Application -ErrorAction Stop
& $python.Source -B (Join-Path $PSScriptRoot 'windows_test.py') -- @args
exit $LASTEXITCODE
