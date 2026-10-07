[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$windowsRoot = Split-Path -Parent $PSScriptRoot
$project = Join-Path $windowsRoot 'src\Transcriber.App\Transcriber.App.csproj'
$source = Join-Path $windowsRoot 'src\Transcriber.App\bin\Debug\net10.0-windows10.0.19041.0\win-x64'
$destination = Join-Path $windowsRoot 'artifacts\ledger-preview'

# WinUI's compiled resource paths must be generated using its standard output layout.
# A custom dotnet build -o directory produced ledger-previewMainWindow.xbf, making
# ms-appx:///MainWindow.xaml unavailable at runtime despite a successful build.
dotnet build $project -r win-x64 --configuration Debug -t:Rebuild
if ($LASTEXITCODE -ne 0) { throw 'Preview build failed. Close any running development build before retrying.' }

$resourceList = Join-Path $windowsRoot 'src\Transcriber.App\obj\Debug\net10.0-windows10.0.19041.0\win-x64\embed\embed.resfiles'
$resources = Get-Content -LiteralPath $resourceList
foreach ($required in @('App.xbf', 'MainWindow.xbf', 'Themes\Ledger.xbf')) {
    if ($resources -notcontains $required) { throw "Missing compiled UI resource: $required" }
}
New-Item -ItemType Directory -Path $destination -Force | Out-Null
Get-ChildItem -LiteralPath $source | Copy-Item -Destination $destination -Recurse -Force
Write-Output (Join-Path $destination 'Transcriber.App.exe')
