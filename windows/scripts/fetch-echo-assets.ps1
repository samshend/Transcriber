$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$cache = Join-Path $root 'assets/speexdsp-1.2.1'
$bin = Join-Path $root 'bin'
New-Item -ItemType Directory -Force $cache, $bin | Out-Null
$archive = Join-Path $cache 'speexdsp.pkg.tar.zst'
# Pinned MSYS2 UCRT x64 package; dependencies are Windows system DLLs only.
$url = 'https://mirror.msys2.org/mingw/ucrt64/mingw-w64-ucrt-x86_64-speexdsp-1.2.1-1-any.pkg.tar.zst'
if (-not (Test-Path $archive)) { Invoke-WebRequest $url -OutFile $archive }
$expected = '0e6997193ba7be890e2ccc80a3cfa8a7a46af53e76a8b355d474a0bb59d260e4'
if ((Get-FileHash $archive -Algorithm SHA256).Hash -ne $expected) { throw 'SpeexDSP checksum mismatch.' }
tar -xf $archive -C $cache
if ($LASTEXITCODE -ne 0) { throw 'Could not extract SpeexDSP.' }
Copy-Item -LiteralPath (Join-Path $cache 'ucrt64/bin/libspeexdsp-1.dll') -Destination $bin -Force
Copy-Item -LiteralPath (Join-Path $cache 'ucrt64/share/licenses/speexdsp/LICENSE') -Destination (Join-Path $bin 'SpeexDSP-LICENSE.txt') -Force
