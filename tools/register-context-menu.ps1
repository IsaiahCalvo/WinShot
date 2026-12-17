# No arguments builds and validates only. After installing WinShot, pass -InstallDir
# for loose registration (Developer Mode), or add -SignedPackage <trusted MSIX>.
# This script never changes policy, installs certificates, or restarts Explorer.
[CmdletBinding()]
param(
    [string]$InstallDir,
    [string]$SignedPackage,
    [switch]$Test,
    [string]$OutputDir = "$PSScriptRoot\..\src\WinShot.ShellExt\bin\Release"
)
$ErrorActionPreference = 'Stop'
$source = (Resolve-Path "$PSScriptRoot\..\src\WinShot.ShellExt").Path
$out = (New-Item -ItemType Directory -Force -Path $OutputDir).FullName
$stage = (New-Item -ItemType Directory -Force -Path "$out\Package").FullName
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (!$vs) { throw 'Install the Visual Studio x64 C++ build tools.' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
$kit = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots').KitsRoot10
$makeappx = Get-ChildItem "$kit\bin\*\x64\makeappx.exe" | Sort-Object FullName -Descending | Select-Object -First 1
if (!$makeappx) { throw 'Windows SDK MakeAppx.exe is missing.' }

Push-Location $out
try {
    & cmd.exe /d /c ('call "{0}" >nul && cl /nologo /EHsc /std:c++17 /O1 /MT /W4 /WX /LD "{1}\ExplorerCommand.cpp" /link /out:WinShot.ShellExt.dll /def:"{1}\ExplorerCommand.def" shlwapi.lib ole32.lib runtimeobject.lib' -f $vcvars, $source)
    if ($LASTEXITCODE) { throw 'Shell extension build failed.' }
}
finally { Pop-Location }

Copy-Item -LiteralPath "$source\AppxManifest.xml" -Destination $stage -Force
Add-Type -AssemblyName PresentationCore
$icon = [System.Windows.Media.Imaging.IconBitmapDecoder]::new(
    [Uri]::new("$source\..\WinShot\Assets\winshot.ico"),
    [System.Windows.Media.Imaging.BitmapCreateOptions]::None,
    [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
$image = $icon.Frames | Sort-Object PixelWidth -Descending | Select-Object -First 1
foreach ($size in 44, 50, 150) {
    $name = if ($size -eq 50) { 'Logo' } else { "Square$size" }
    $scale = [System.Windows.Media.ScaleTransform]::new($size / $image.PixelWidth, $size / $image.PixelHeight)
    $bitmap = [System.Windows.Media.Imaging.TransformedBitmap]::new($image, $scale)
    $png = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
    $png.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [System.IO.File]::Create("$stage\$name.png")
    try { $png.Save($stream) }
    finally { $stream.Dispose() }
}

# Sparse MSIX references the executable and COM server outside its payload.
& $makeappx.FullName pack /o /d $stage /p "$out\WinShot.Explorer.msix" /nv
if ($LASTEXITCODE) { throw 'Sparse MSIX packaging failed.' }
if ($Test) {
    # Check the complete manifest with the external references present. Keep
    # the test executable separate from both the real editor and sparse MSIX.
    $testRoot = (New-Item -ItemType Directory -Force -Path "$out\Smoke test #1").FullName
    $assets = New-Item -ItemType Directory -Force -Path "$testRoot\Package"
    Copy-Item -Path "$stage\*" -Destination $assets -Force
    Copy-Item -Path "$stage\*", "$out\WinShot.ShellExt.dll" -Destination $testRoot -Force
    Push-Location $testRoot
    try {
        & cmd.exe /d /c ('call "{0}" >nul && cl /nologo /std:c++17 /EHsc /MT "{1}\SmokeTest.cpp" /Fe:WinShot.exe /link shell32.lib ole32.lib' -f $vcvars, $source)
        if ($LASTEXITCODE) { throw 'Smoke test build failed.' }
        & "$testRoot\WinShot.exe"
        if ($LASTEXITCODE) { throw 'Explorer command smoke test failed.' }
        & $makeappx.FullName pack /o /d $testRoot /p "$out\ManifestValidation.msix"
        if ($LASTEXITCODE) { throw 'Manifest validation failed.' }
    }
    finally { Pop-Location }
}
if (!$InstallDir) {
    if ($SignedPackage) { throw '-SignedPackage requires -InstallDir.' }
    Write-Output "Built in $out. No registration changes."
    return
}

$InstallDir = (Resolve-Path -LiteralPath $InstallDir).Path
if (!(Test-Path -LiteralPath "$InstallDir\WinShot.exe" -PathType Leaf)) { throw 'Install WinShot first.' }
if ($SignedPackage) {
    $SignedPackage = (Resolve-Path -LiteralPath $SignedPackage).Path
    if ((Get-AuthenticodeSignature $SignedPackage).Status -ne 'Valid') { throw 'Use a trusted signed WinShot Explorer MSIX.' }
}
Copy-Item -LiteralPath "$out\WinShot.ShellExt.dll" -Destination $InstallDir -Force
if ($SignedPackage) {
    Add-AppxPackage -Path $SignedPackage -ExternalLocation $InstallDir
} else {
    # Loose registrations must keep their manifest and logos after build cleanup.
    $packageDir = (New-Item -ItemType Directory -Force -Path "$InstallDir\ExplorerPackage").FullName
    Copy-Item -Path "$stage\*" -Destination $packageDir -Force
    Add-AppxPackage -Register "$packageDir\AppxManifest.xml" -ExternalLocation $InstallDir
}
$package = Get-AppxPackage -Name WinShot.Explorer
if (!$package -or $package.Status -ne 'Ok') { throw 'WinShot Explorer package did not register.' }
$package | Select-Object Name, PackageFullName, Status
