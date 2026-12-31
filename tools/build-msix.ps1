[CmdletBinding()]
param(
    [string]$Version,
    [string]$IdentityName = 'IsaiahCalvo.WinShotX',
    [string]$Publisher = 'CN=1666FAED-AF3C-418C-9176-DAED5D1E1F33',
    [string]$PublisherDisplayName = 'Kal Voe',
    [string]$OutputDir,
    [switch]$SkipPublish,
    [string]$DisplayName = 'WinShot X'
)
$ErrorActionPreference = 'Stop'
if (!$OutputDir) { $OutputDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'artifacts\msix' }
$src = (Resolve-Path "$PSScriptRoot\..\src").Path
$project = "$src\WinShot\WinShot.csproj"
if (!$Version) { $Version = ([xml](Get-Content $project -Raw)).Project.PropertyGroup[0].Version }
if (!$Version) { $Version = '1.0.0.0' }
if ($Version -notmatch '^[1-9][0-9]*\.[0-9]+\.[0-9]+(\.0)?$') { throw 'Use Major.Minor.Build or Major.Minor.Build.0.' }
$v = [version]$Version
if ([Math]::Max($v.Major, [Math]::Max($v.Minor, $v.Build)) -gt 65535) { throw 'MSIX version fields must fit in 16 bits.' }
$Version = $v.ToString(3) + '.0'
$out = (New-Item -ItemType Directory -Force -Path $OutputDir).FullName
$work = Join-Path $out ([guid]::NewGuid().ToString('N'))
$stage = "$work\stage"
$assets = "$stage\Assets"
$package = "WinShot_$($Version)_x64.msix"
$kit = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots').KitsRoot10
$packer = Get-ChildItem "$kit\bin\*\x64\makeappx.exe" | Sort-Object FullName -Descending | Select-Object -First 1
if (!$packer) { throw 'Install the Windows SDK with MakeAppx and MakePri.' }
$pri = Join-Path $packer.DirectoryName 'makepri.exe'

function Save-Logo([string]$Name, [int]$Width, [int]$Height) {
    $bitmap = [Drawing.Bitmap]::new($Width, $Height)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.PixelOffsetMode = [Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $side = [Math]::Min($Width, $Height)
        $graphics.DrawImage($image, [int](($Width-$side)/2), [int](($Height-$side)/2), $side, $side)
        $bitmap.Save("$assets\$Name.png", [Drawing.Imaging.ImageFormat]::Png)
    } finally { $graphics.Dispose(); $bitmap.Dispose() }
}

New-Item -ItemType Directory -Path $assets | Out-Null
try {
    $manifest = [xml](Get-Content "$src\WinShot.Package\AppxManifest.template.xml" -Raw)
    $manifest.Package.Identity.Name = $IdentityName
    $manifest.Package.Identity.Publisher = $Publisher
    $manifest.Package.Identity.Version = $Version
    $manifest.Package.Properties.PublisherDisplayName = $PublisherDisplayName
    $manifest.Package.Properties.DisplayName = $DisplayName
    $app = $manifest.Package.Applications.Application
    $app.VisualElements.DisplayName = $DisplayName
    # Start and sign-in launch the lightweight tray. The worker ships alongside it.
    $hostExecutable = 'WinShot.Host.exe'
    $app.SetAttribute('Executable', $hostExecutable)
    $app.SelectSingleNode("*[local-name()='Extensions']/*[@Category='windows.startupTask']").SetAttribute('Executable', $hostExecutable)
    $manifest.Save("$stage\AppxManifest.xml")

    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName PresentationCore
    $decoder = [Windows.Media.Imaging.IconBitmapDecoder]::new(
        [Uri]::new("$src\WinShot\Assets\winshot.ico"), 'None', 'OnLoad')
    $encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
    $encoder.Frames.Add(($decoder.Frames | Sort-Object PixelWidth -Descending | Select-Object -First 1))
    $stream = [IO.MemoryStream]::new()
    $encoder.Save($stream)
    $stream.Position = 0
    $image = [Drawing.Bitmap]::new($stream)
    try {
        Save-Logo StoreLogo 50 50
        foreach ($size in 44,71,150,310) { Save-Logo "Square$($size)x$($size)Logo" $size $size }
        Save-Logo Wide310x150Logo 310 150
        foreach ($size in 16,24,32,48,256) {
            Save-Logo "Square44x44Logo.targetsize-$size" $size $size
            Save-Logo "Square44x44Logo.targetsize-$($size)_altform-unplated" $size $size
        }
    } finally { $image.Dispose(); $stream.Dispose() }

    # Index just the visual resources before adding the runtime payload.
    & $pri createconfig /cf "$work\pri.xml" /dq en-US /o
    if ($LASTEXITCODE) { throw 'MakePri configuration failed.' }
    & $pri new /pr $stage /cf "$work\pri.xml" /mn "$stage\AppxManifest.xml" /of "$stage\resources.pri" /o
    if ($LASTEXITCODE) { throw 'Resource indexing failed.' }
    if ($SkipPublish) {
        Write-Host 'Manifest rendered and assets indexed. Skipped compilation and package validation.'
        return
    }

    # WinShot.csproj builds this target before publish. Use the same Cargo cache
    # and verify that publish did not keep an older DLL with a newer timestamp.
    $rustDir = "$src\WinShot\obj\winshot-rust"
    & cargo build --locked --release -p winshot-ffi --manifest-path "$src\..\Cargo.toml" --target x86_64-pc-windows-msvc --target-dir $rustDir
    if ($LASTEXITCODE) { throw 'Rust scroll library build failed.' }
    $ffi = "$rustDir\x86_64-pc-windows-msvc\release\winshot_ffi.dll"
    & dotnet publish $project -c Release -r win-x64 --self-contained true -p:PublishReadyToRun=false -p:PublishSingleFile=false "-p:Version=$($v.ToString(3))" -o $stage
    if ($LASTEXITCODE) { throw 'WinShot publish failed.' }
    if ((Get-FileHash -LiteralPath "$stage\winshot_ffi.dll").Hash -ne (Get-FileHash -LiteralPath $ffi).Hash) {
        throw 'Published winshot_ffi.dll does not match the Release build.'
    }
    & "$PSScriptRoot\build-host.ps1" -OutputDir $stage -Version $v
    Get-ChildItem -LiteralPath $stage -File -Recurse -Filter '*.pdb' | Remove-Item
    # SatelliteResourceLanguages already limits managed translations to English.
    Get-ChildItem -LiteralPath $stage -Directory | Where-Object {
        $_.Name -cmatch '^[a-z]{2}(-[A-Za-z]+)?$' -and $_.Name -notmatch '^en'
    } | Remove-Item -Recurse

    $vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (!$vs) { throw 'Install the Visual Studio x64 C++ build tools.' }
    $vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
    Push-Location $work
    try {
        & cmd.exe /d /c ('call "{0}" >nul && cl /nologo /EHsc /std:c++17 /O1 /MT /W4 /WX /LD "{1}\ExplorerCommand.cpp" /link /out:WinShot.ShellExt.dll /def:"{1}\ExplorerCommand.def" shlwapi.lib ole32.lib runtimeobject.lib' -f $vcvars, "$src\WinShot.ShellExt")
        if ($LASTEXITCODE) { throw 'Shell extension build failed.' }
    } finally { Pop-Location }
    Move-Item -LiteralPath "$work\WinShot.ShellExt.dll" -Destination $stage
    & $packer.FullName pack /o /d $stage /p "$work\$package"
    if ($LASTEXITCODE) { throw 'MakeAppx validation or packaging failed.' }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead("$work\$package")
    try {
        $required = @($hostExecutable,'WinShot.exe','WinShot.ShellExt.dll','AppxManifest.xml','resources.pri','coreclr.dll','winshot_ffi.dll')
        foreach ($png in Get-ChildItem -LiteralPath $assets -Filter '*.png') { $required += "Assets/$($png.Name)" }
        foreach ($file in $required) {
            if (!$zip.GetEntry($file).Length) { throw "Missing or empty package file $file" }
        }
    } finally { $zip.Dispose() }
    Move-Item -LiteralPath "$work\$package" -Destination "$out\$package" -Force
    $file = Get-Item -LiteralPath "$out\$package"
    Write-Host ('{0} ({1:N2} MiB)' -f $file.FullName, ($file.Length / 1MB))
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
