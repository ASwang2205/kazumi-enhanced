param(
    [string]$Java = "java.exe",
    [string]$Ffmpeg = "ffmpeg.exe",
    [string]$MpvDll = "",
    [string]$Python = "python.exe",
    [switch]$ProtocolOnly
)
$ErrorActionPreference = "Stop"
$root = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$javaCmd = (Get-Command $Java -ErrorAction Stop).Source
if (!$ProtocolOnly) {
    $ffmpegCmd = (Get-Command $Ffmpeg -ErrorAction Stop).Source
    if ($MpvDll) {
        $MpvDll = (Resolve-Path $MpvDll).Path
        $pythonCmd = (Get-Command $Python -ErrorAction Stop).Source
    }
}
Push-Location $root
try {
    $depsDir = (New-Item -ItemType Directory -Force "build/range/deps").FullName
    $base = "https://repo.maven.apache.org/maven2"
    $dependencies = @(
        "org/jetbrains/kotlin/kotlin-compiler-embeddable/2.4.20",
        "org/jetbrains/kotlin/kotlin-stdlib/2.4.20",
        "org/jetbrains/kotlin/kotlin-script-runtime/2.4.20",
        "org/jetbrains/kotlin/kotlin-daemon-embeddable/2.4.20",
        "org/jetbrains/kotlin/kotlin-reflect/1.6.10",
        "org/jetbrains/kotlinx/kotlinx-coroutines-core-jvm/1.8.0",
        "org/jetbrains/annotations/13.0"
    )
    if (!$ProtocolOnly) {
        $dependencies += "org/libtorrent4j/libtorrent4j/2.1.0-39"
        $dependencies += "org/libtorrent4j/libtorrent4j-windows/2.1.0-39"
    }
    $jars = foreach ($dependency in $dependencies) {
        $parts = $dependency.Split("/")
        $name = $parts[-2] + "-" + $parts[-1] + ".jar"
        $jar = Join-Path $depsDir $name
        if (!(Test-Path $jar)) {
            Write-Host "Downloading $name"
            $uri = "$base/$dependency/$name"
            # Keep partial files out of the compiler classpath.
            Invoke-WebRequest -UseBasicParsing $uri -OutFile "$jar.tmp"
            $hashResponse = Invoke-WebRequest -UseBasicParsing "$uri.sha1"
            $expected = [string]$hashResponse.Content
            if ((Get-FileHash -Algorithm SHA1 "$jar.tmp").Hash -ne $expected.Trim()) {
                throw "Download integrity check failed for $name"
            }
            Move-Item -LiteralPath "$jar.tmp" -Destination $jar
        }
        $jar
    }
    $native = "android/app/src/main/kotlin/com/example/kazumi/torrent"
    $tests = "android/app/src/test/kotlin/range"
    $sources = @(Get-ChildItem "$native/range/*.kt", "$tests/RangeServerTest.kt" | ForEach-Object FullName)
    if (!$ProtocolOnly) {
        $sources += @(Get-ChildItem "$native/engine/*.kt", "$tests/NativePlaybackTest.kt" | ForEach-Object FullName)
        $sources += (Resolve-Path "android/app/src/test/kotlin/engine/NativeTorrentEngineTest.kt").Path
    }
    $classpath = $jars -join [System.IO.Path]::PathSeparator
    $output = (Join-Path $root "build/range/stream-test.jar")
    Write-Host "Compiling Kotlin stream tests"
    & $javaCmd -cp $classpath org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect `
        -classpath $classpath -jvm-target 17 -d $output $sources
    if ($LASTEXITCODE) { throw "Kotlin compilation failed" }
    $testClasspath = $output + [System.IO.Path]::PathSeparator + $classpath
    & $javaCmd -cp $testClasspath com.example.kazumi.torrent.RangeServerTest
    if ($LASTEXITCODE) { throw "Range protocol and lifecycle tests failed" }
    if (!$ProtocolOnly) {
        Write-Host "Testing loopback-only native seed/leecher and media decoding"
        $jarCmd = Join-Path (Split-Path -Parent $javaCmd) "jar.exe"
        if (!(Test-Path $jarCmd)) { $jarCmd = (Get-Command jar.exe -ErrorAction Stop).Source }
        $nativePath = (New-Item -ItemType Directory -Force "build/range/libtorrent-windows").FullName
        Push-Location $nativePath
        try {
            & $jarCmd xf (Join-Path $depsDir "libtorrent4j-windows-2.1.0-39.jar") lib/x86_64/libtorrent4j.dll
            if ($LASTEXITCODE) { throw "Windows libtorrent DLL extraction failed" }
        } finally {
            Pop-Location
        }
        $dllSearch = Join-Path $nativePath "lib/x86_64"
        & $javaCmd "-Djava.library.path=$dllSearch" -cp $testClasspath com.example.kazumi.torrent.NativeTorrentEngineTest
        if ($LASTEXITCODE) { throw "Native engine recovery and transfer tests failed" }
        $decoder = @($ffmpegCmd)
        if ($MpvDll) { $decoder += @($pythonCmd, $MpvDll) }
        & $javaCmd "-Djava.library.path=$dllSearch" -cp $testClasspath com.example.kazumi.torrent.NativePlaybackTest @decoder
        if ($LASTEXITCODE) { throw "Native loopback playback tests failed" }
    }
} finally {
    Pop-Location
}
