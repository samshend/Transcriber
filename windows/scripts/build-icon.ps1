$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$assetDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'src\Transcriber.App\Assets'
# Preserve the approved raster artwork and its alpha channel at every Windows icon size.
$source = [Drawing.Bitmap]::FromFile((Join-Path $assetDir 'Transcriber-source.png'))
$frames=@()
foreach($size in @(16,20,24,32,40,48,64,128,256)) {
    $bitmap=New-Object Drawing.Bitmap $size,$size
    $out=[Drawing.Graphics]::FromImage($bitmap)
    $out.Clear([Drawing.Color]::Transparent)
    $out.InterpolationMode=[Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $out.PixelOffsetMode=[Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $out.DrawImage($source,0,0,$size,$size)
    $out.Dispose()
    $stream=New-Object IO.MemoryStream
    $bitmap.Save($stream,[Drawing.Imaging.ImageFormat]::Png)
    if($size -eq 256) {$bitmap.Save((Join-Path $assetDir 'Transcriber.png'),[Drawing.Imaging.ImageFormat]::Png)}
    $frames+=,@{Size=$size;Bytes=$stream.ToArray()}
    $stream.Dispose(); $bitmap.Dispose()
}
$source.Dispose()
$file=[IO.File]::Create((Join-Path $assetDir 'Transcriber.ico'))
$writer=New-Object IO.BinaryWriter $file
$writer.Write([uint16]0); $writer.Write([uint16]1); $writer.Write([uint16]$frames.Count)
$offset=6+16*$frames.Count
foreach($frame in $frames) {
    $dimension=if($frame.Size -eq 256){0}else{$frame.Size}
    $writer.Write([byte]$dimension); $writer.Write([byte]$dimension)
    $writer.Write([byte]0); $writer.Write([byte]0); $writer.Write([uint16]1); $writer.Write([uint16]32)
    $writer.Write([uint32]$frame.Bytes.Length); $writer.Write([uint32]$offset)
    $offset+=$frame.Bytes.Length
}
foreach($frame in $frames){$writer.Write([byte[]]$frame.Bytes)}
$writer.Dispose()
Write-Output 'Generated Transcriber.ico (9 sizes) and Transcriber.png'
