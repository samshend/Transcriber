[CmdletBinding()]
param(
    [switch]$SkipPublish
)

$ErrorActionPreference = 'Stop'

$windowsRoot = Split-Path -Parent $PSScriptRoot
$publishDir = Join-Path $windowsRoot 'artifacts\friend-test\publish-0.1.2'
$project = Join-Path $windowsRoot 'src\Transcriber.App\Transcriber.App.csproj'
$installerScript = Join-Path $windowsRoot 'installer\Transcriber.iss'
$setupExe = Join-Path $windowsRoot 'artifacts\friend-test\Transcriber-Windows-0.1.2-Friend-Test-Setup.exe'
$iscc = Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'

if (-not $SkipPublish) {
    dotnet publish $project `
        --configuration FriendTest `
        --runtime win-x64 `
        -p:Platform=x64 `
        --self-contained true `
        -p:SelfContained=true `
        -p:PublishSingleFile=false `
        -p:DebugType=None `
        -p:DebugSymbols=false

    if ($LASTEXITCODE -ne 0) {
        throw "dotnet publish failed with exit code $LASTEXITCODE."
    }
    # WinUI needs its standard build paths for correct embedded XBF resource names.
    $standardPublish = Join-Path $windowsRoot 'src\Transcriber.App\bin\x64\FriendTest\net10.0-windows10.0.19041.0\win-x64\publish'
    $resources = Join-Path $windowsRoot 'src\Transcriber.App\obj\x64\FriendTest\net10.0-windows10.0.19041.0\win-x64\embed\embed.resfiles'
    if (-not ((Get-Content -LiteralPath $resources) -contains 'MainWindow.xbf')) {
        throw 'The main window XBF resource is missing or incorrectly named.'
    }
    New-Item -ItemType Directory -Path $publishDir -Force | Out-Null
    Copy-Item -Path (Join-Path $standardPublish '*') -Destination $publishDir -Recurse -Force
}

if (-not (Test-Path -LiteralPath (Join-Path $publishDir 'Transcriber.App.exe'))) {
    throw "Publish output is missing. Run without -SkipPublish first."
}

if (-not (Test-Path -LiteralPath $iscc)) {
    throw "Inno Setup 6 was not found at '$iscc'. Install it with: winget install JRSoftware.InnoSetup"
}

# Transcriber.iss excludes publish\models and downloads verified models during installation.
& $iscc $installerScript
if ($LASTEXITCODE -ne 0) {
    throw "Inno Setup compilation failed with exit code $LASTEXITCODE."
}

$setup = Get-Item -LiteralPath $setupExe
$hash = Get-FileHash -Algorithm SHA256 -LiteralPath $setup.FullName

[pscustomobject]@{
    Installer = $setup.FullName
    SizeMiB = [math]::Round($setup.Length / 1MB, 1)
    SHA256 = $hash.Hash
}
