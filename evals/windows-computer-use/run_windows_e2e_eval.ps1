#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Executable = 'apps/windows-native/out/round14/verified/MT-Size-Rust/WinShotX.Native.exe',
    [string]$VideoFixture,
    [switch]$NoComparisons,
    [string[]]$Only,
    [string]$ReportPath = (Join-Path $PSScriptRoot 'windows-e2e-results.json')
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
if (![IO.Path]::IsPathRooted($Executable)) { $Executable = Join-Path $repo $Executable }
$report = $ReportPath
$work = (New-Item -ItemType Directory -Force (Join-Path $repo ('apps/windows-native/out/windows-e2e/' + [guid]::NewGuid().ToString('N')))).FullName
$evidenceDir = (New-Item -ItemType Directory -Force (Join-Path $work 'evidence')).FullName
$comparisonDir = Join-Path $repo 'artifacts/evals/windows-native-visual'
$referenceDir = Join-Path $repo 'artifacts/real-ui-reference'
$results = [ordered]@{}
$comparisons = [ordered]@{}
$failures = @{}
$owned = New-Object 'System.Collections.Generic.List[System.Diagnostics.Process]'
$idle = $null
$hostProcess = $null
$fixture = $null
$clipboard = $null
$restoreClipboard = $false
$baselineForeground = [IntPtr]::Zero
$prefix = 'WinShotX.Native.'
$workRoaming = (New-Item -ItemType Directory -Force (Join-Path $work 'roaming/WinShot')).FullName
$workLocal = (New-Item -ItemType Directory -Force (Join-Path $work 'local/WinShot')).FullName
$exports = (New-Item -ItemType Directory -Force (Join-Path $work 'captures')).FullName
$nativeIni = Join-Path $workRoaming 'Native.ini'
@"
[Native]
Folder=$exports
Name=Windows E2E
ShowIcon=1
PlaySounds=0
Screenshot0=1
Screenshot1=0
Screenshot2=0
Screenshot3=0
RecordMic=0
RecordSystemAudio=0
RecordCamera=0
RecordClicks=0
RecordKeystrokes=0
RecordingCursor=0
RecordingRate=1
QuickCorner=3
QuickDismiss=0
AdjustSelection=0
OcrDetectLinks=1
QuickSaveImmediately=1
HistoryEnabled=1
Hotkey0=Ctrl+Alt+Shift+F8
Hotkey1=Unassigned
Hotkey2=Ctrl+Alt+Shift+F9
Hotkey3=Unassigned
Hotkey4=Ctrl+Alt+Shift+F10
Hotkey5=Unassigned
Hotkey6=Unassigned
Hotkey7=Unassigned
"@ | Set-Content -LiteralPath $nativeIni -Encoding Unicode

function Record($Name,$Status,$Evidence) {
    $results[$Name] = [ordered]@{ status=$Status; evidence=$Evidence }
    Write-Host "$Status $Name"
}
function Block([string]$Reason) { throw [System.OperationCanceledException]::new($Reason) }
function Check($Condition,[string]$Reason) { if (!$Condition) { throw $Reason } }
function Case($Name,[scriptblock]$Test,[string[]]$Requires=@()) {
    if ($Only -and $Name -notin $Only) { return }
    foreach ($required in $Requires) {
        if (!$results.Contains($required) -or $results[$required].status -ne 'PASS') {
            Record $Name 'BLOCKED' "Requires $required."
            return
        }
    }
    try { Record $Name 'PASS' (& $Test) }
    catch [System.OperationCanceledException] { Record $Name 'BLOCKED' $_.Exception.Message }
    catch {
        $failures[$Name] = $_.ScriptStackTrace
        $partial=$_.Exception.Data['partialEvidence']
        if ($partial) { Record $Name 'FAIL' @{ reason=$_.Exception.Message; completed=$partial } }
        else { Record $Name 'FAIL' $_.Exception.Message }
    }
}
function Wait-Live([scriptblock]$Query,[string]$Description,[int]$Millis=6500) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        [Windows.Forms.Application]::DoEvents()
        $result = & $Query
        if ($result) { return $result }
        Start-Sleep -Milliseconds 45
    } while ($watch.ElapsedMilliseconds -lt $Millis)
    throw "Timed out waiting for $Description."
}
function Clipboard-Text {
    try { [Windows.Forms.Clipboard]::GetText() }
    catch {
        if ($_.Exception.GetBaseException() -isnot [Runtime.InteropServices.ExternalException]) { throw }
    }
}
function Clipboard-Image {
    # The producer can still hold the clipboard when the first poll arrives.
    # Retry only transient clipboard access errors in the caller's Wait-Live.
    try { [Windows.Forms.Clipboard]::GetImage() }
    catch {
        if ($_.Exception.GetBaseException() -isnot [Runtime.InteropServices.ExternalException]) { throw }
    }
}
function Start-Native([string]$arguments='') {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    $start.Arguments = $arguments
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $work
    $start.EnvironmentVariables['WINSHOT_X_ROAMING_ROOT'] = Split-Path $workRoaming
    $start.EnvironmentVariables['WINSHOT_X_LOCAL_ROOT'] = Split-Path $workLocal
    $start.EnvironmentVariables['TEMP'] = $work
    $start.EnvironmentVariables['TMP'] = $work
    $p = [Diagnostics.Process]::Start($start)
    $owned.Add($p)
    return $p
}
function Surface([string]$Class,[string]$Title='', [int]$Owner=$hostProcess.Id) {
    $titleFilter = if ($Title) { $Title } else { $null }
    Wait-Live { ([WindowsInput]::Windows($Owner,$Class,$titleFilter) | Select-Object -First 1) } "$Class $Title"
}
function Invoke-Action([string]$Action) {
    $child=Start-Native ('--action "'+$Action+'"')
    Check ($child.WaitForExit(4000) -and $child.ExitCode -eq 0) "The action $Action did not reach the eval host."
}
function Click-Point([IntPtr]$Window,[double]$X,[double]$Y,[switch]$Right) {
    $r=[WindowsInput]::Bounds($Window,$true)
    [WindowsInput]::Click(($r.X+[int]($r.Width*$X)),($r.Y+[int]($r.Height*$Y)),[bool]$Right)
    Start-Sleep -Milliseconds 120
}
function Focus-Surface([IntPtr]$Window) {
    [void][WindowsInput]::SetForegroundWindow($Window)
    Wait-Live { [WindowsInput]::GetForegroundWindow() -eq $Window } "eval window focus" 1400 | Out-Null
}
function Media-Control([IntPtr]$Window,[int]$Id) {
    $child=[WindowsInput]::GetDlgItem($Window,$Id)
    Check ($child -ne [IntPtr]::Zero) "Media control $Id is missing."
    $child
}
function Focus-MediaWindow([IntPtr]$Window) {
    try { Focus-Surface $Window }
    catch {
        $bounds=[WindowsInput]::Bounds($Window,$false)
        $x=$bounds.Left+[int]($bounds.Width/2)
        $y=$bounds.Top+[int](18*[WindowsInput]::GetDpiForWindow($Window)/96)
        if (![WindowsInput]::IsWindowAt($Window,$x,$y)) { throw }
        [WindowsInput]::Click($x,$y,$false)
        Focus-Surface $Window
    }
}
function Set-MediaNumber([IntPtr]$Window,[int]$Id,[int]$Value) {
    $field=Media-Control $Window $Id
    Click-Point $field .5 .5
    [WindowsInput]::Press([uint16[]]@(0x24))
    [WindowsInput]::Press([uint16[]]@(0x10,0x23))
    [WindowsInput]::Type([string]$Value)
    Wait-Live { [WindowsInput]::ControlText($field) -eq [string]$Value } "media field $Id to accept $Value" | Out-Null
}
function Select-MediaOption([IntPtr]$Window,[int]$Id,[int]$Index) {
    Click-Point (Media-Control $Window $Id) .9 .5
    [WindowsInput]::Press([uint16[]]@(0x24))
    for ($i=0;$i -lt $Index;$i++) { [WindowsInput]::Press([uint16[]]@(0x28)) }
    [WindowsInput]::Press([uint16[]]@(0x0D))
}
function Save-Media([IntPtr]$Window,[int]$Owner,[string]$Path) {
    Click-Point (Media-Control $Window 3) .5 .5
    $dialog=Wait-Live {
        [WindowsInput]::Windows($Owner,'#32770',$null) |
            Where-Object { [WindowsInput]::GetWindow($_,4) -eq $Window } | Select-Object -First 1
    } 'the media export destination dialog'
    if ($Path) {
        [WindowsInput]::Press([uint16[]]@(0x11,0x41))
        [WindowsInput]::Type($Path)
        [WindowsInput]::Press([uint16[]]@(0x0D))
    } else { [WindowsInput]::Press([uint16[]]@(0x1B)) }
    Wait-Live { ![WindowsInput]::IsWindow($dialog) } 'the destination dialog to close' | Out-Null
}
function Media-Status([IntPtr]$Window,[string]$Pattern) {
    Wait-Live {
        foreach ($name in Automation-Names $Window) {
            if ($name -match $Pattern) { return $name }
            if ($name -eq 'Could not export the media.') { throw $name }
        }
    } "media status $Pattern" 20000
}
function Read-MediaStreams([string]$Path) {
    $data=& ffprobe -v error -count_frames -show_entries stream=codec_name,width,height,r_frame_rate,channels,bit_rate,nb_read_frames -of json $Path
    Check ($LASTEXITCODE -eq 0) "ffprobe could not decode $Path."
    ($data | ConvertFrom-Json).streams
}
function Round17-VideoFixture {
    $path=Join-Path $work 'Round 17 five timestamp colors.mp4'
    if (Test-Path -LiteralPath $path) { return $path }
    $palette=@('red','lime','blue','yellow','magenta')
    $filter=@(for ($i=0;$i -lt 5;$i++) { "color=c=$($palette[$i]):s=320x180:r=30:d=1.6[c$i]" })
    $filter+='[c0][c1][c2][c3][c4]concat=n=5:v=1:a=0'
    & ffmpeg -v error -nostdin -y -f lavfi -i ($filter -join ';') -f lavfi -i 'aevalsrc=0.4*sin(2*PI*444*t)|0.2*sin(2*PI*888*t):s=48000:d=8' -c:v libx264 -c:a aac -shortest $path
    Check ($LASTEXITCODE -eq 0) 'Could not create the five-color video fixture.'
    $path
}
function Capture([string]$Name,[IntPtr]$Window,[switch]$Client,[Drawing.Rectangle]$Rectangle=[Drawing.Rectangle]::Empty) {
    if ($Rectangle.IsEmpty) { $Rectangle=[WindowsInput]::Bounds($Window,[bool]$Client) }
    $path=Join-Path $evidenceDir ($Name+'.png')
    $bitmap=[WindowsInput]::Screenshot($Rectangle)
    try { $bitmap.Save($path,[Drawing.Imaging.ImageFormat]::Png) }
    finally { $bitmap.Dispose() }
    return $path
}
function Write-Comparison([string]$Name,[string]$Reference,[string]$Live) {
    if ($NoComparisons) { return }
    $left=[Drawing.Image]::FromFile((Join-Path $referenceDir $Reference))
    $right=[Drawing.Image]::FromFile($Live)
    $canvas=[Drawing.Bitmap]::new(($left.Width+$right.Width+36),([Math]::Max($left.Height,$right.Height)+46))
    $graphics=[Drawing.Graphics]::FromImage($canvas)
    $font=[Drawing.Font]::new('Segoe UI',12)
    try {
        $graphics.Clear([Drawing.Color]::FromArgb(32,33,36))
        $graphics.DrawString('Shipped reference',$font,[Drawing.Brushes]::White,12,8)
        $graphics.DrawString('Native live capture',$font,[Drawing.Brushes]::White,($left.Width+24),8)
        $leftBox=[Drawing.Rectangle]::new(12,34,$left.Width,$left.Height)
        $rightBox=[Drawing.Rectangle]::new(($left.Width+24),34,$right.Width,$right.Height)
        $graphics.DrawImage($left,$leftBox,0,0,$left.Width,$left.Height,[Drawing.GraphicsUnit]::Pixel)
        $graphics.DrawImage($right,$rightBox,0,0,$right.Width,$right.Height,[Drawing.GraphicsUnit]::Pixel)
        $path=Join-Path $comparisonDir ($Name+'-comparison.png')
        $canvas.Save($path,[Drawing.Imaging.ImageFormat]::Png)
        $comparisons[$Name]=$path
    } finally { $font.Dispose(); $graphics.Dispose(); $canvas.Dispose(); $right.Dispose(); $left.Dispose() }
}
function Different($First,$Second,[string]$Context) {
    Check ((Get-FileHash -LiteralPath $First).Hash -ne (Get-FileHash -LiteralPath $Second).Hash) "$Context did not change the rendered pixels."
}
function Owned-Close([IntPtr]$Window) {
    if ([WindowsInput]::IsWindow($Window)) {
        [WindowsInput]::Close($Window)
        Wait-Live { ![WindowsInput]::IsWindow($Window) } "eval window to close" 2200 | Out-Null
    }
}
function Prepare-Selector {
    if ([WindowsInput]::GetForegroundWindow() -ne $fixture.Handle) {
        Click-Point $fixture.Handle .025 .10
        Focus-Surface $fixture.Handle
    }
    Check ([WindowsInput]::AllowSetForegroundWindow($hostProcess.Id)) 'Could not grant the eval host foreground access.'
}
function Open-Selector([string]$Action) {
    Prepare-Selector
    Invoke-Action $Action
    $selectionWindow=Surface ($prefix+'Selector')
    Focus-Surface $selectionWindow
}
function New-Card([switch]$UseHotkey) {
    $existing=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access'))
    [void][WindowsInput]::SetForegroundWindow($fixture.Handle)
    $fixture.Invalidate()
    $fixture.Update()
    Start-Sleep -Milliseconds 170
    if ($UseHotkey) {
        Prepare-Selector
        [WindowsInput]::Press([uint16[]]@(0x11,0x12,0x10,0x77))
        $selectionWindow=Surface ($prefix+'Selector')
        Focus-Surface $selectionWindow
    } else { Open-Selector 'region' }
    [WindowsInput]::Drag($sample.X,$sample.Y,$sample.Right,$sample.Bottom)
    $candidate = Wait-Live {
        [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access') |
            Where-Object { $_ -notin $existing } | Select-Object -First 1
    } 'Quick Access after region selection' 4500
    return $candidate
}
function Card-Body([IntPtr]$Window) {
    Start-Sleep -Milliseconds ([WindowsInput]::GetDoubleClickTime()+150)
    Click-Point $Window .43 .28
    Focus-Surface $Window
}
function Menu([int]$Owner) { Surface '#32768' '' $Owner }
function Drop-CardFile([IntPtr]$Window,[string]$ExpectedPath) {
    $fixture.Activate()
    [Windows.Forms.Application]::DoEvents()
    $bounds=[WindowsInput]::Bounds($Window,$true)
    $dropProbe.Reset()
    $startX=$bounds.X+[int]($bounds.Width*.44); $startY=$bounds.Y+[int]($bounds.Height*.31)
    $endX=$sample.X+180; $endY=$sample.Y+125
    Check ([WindowsInput]::IsWindowAt($Window,$startX,$startY)) 'The drag start is outside the Quick Access card.'
    Check ([WindowsInput]::IsWindowAt($fixture.Handle,$endX,$endY)) 'The receiver is covered by another window.'
    $drag=[WindowsInput]::DropFile($startX,$startY,$endX,$endY)
    Wait-Live { $drag.IsCompleted } 'the file drag to finish' 8000 | Out-Null
    $drag.GetAwaiter().GetResult()
    $received=@($dropProbe.Paths)
    Check ($received.Count -eq 1 -and $received[0]) "The receiver did not get one real shell file. DragEnter events: $($dropProbe.Entered)."
    Check (!$ExpectedPath -or $received[0] -eq $ExpectedPath) "The receiver got a different file: $($received[0])"
    Check ([IO.File]::Exists($received[0])) 'The received file does not exist.'
    $received[0]
}
function Menu-Equals([IntPtr]$Popup,[string[]]$Expected) {
    $actual=[WindowsInput]::MenuRows($Popup)
    Check (($actual -join '|') -ceq ($Expected -join '|')) ("Menu rows differ. Expected: "+($Expected -join ' | ')+"; actual: "+($actual -join ' | '))
    return $actual
}
function Choose-CardAction([IntPtr]$Window,[string]$Label,[int]$OwnerProcess=$hostProcess.Id) {
    Click-Point $Window .42 .34 -Right
    $popup=Menu $OwnerProcess
    $rows=[WindowsInput]::MenuRows($popup)
    $index=[Array]::IndexOf($rows,$Label)
    if ($index -lt 0) {
        [WindowsInput]::Press([uint16[]]@(0x1B))
        throw "The live Quick Access menu has no $Label row."
    }
    [WindowsInput]::ChooseMenuRow($popup,$index)
}
function Choose-MenuLabel([IntPtr]$Menu,[string]$Label) {
    $index=[Array]::IndexOf([WindowsInput]::MenuRows($Menu),$Label)
    if ($index -lt 0) { throw "The native menu has no $Label row. Rows: $([WindowsInput]::MenuRows($Menu) -join ' | ')" }
    [WindowsInput]::ChooseMenuRow($Menu,$index)
}
function Choose-HistoryAction([IntPtr]$Window,[string]$Label,[int]$Y=144) {
    $bounds=[WindowsInput]::Bounds($Window,$true)
    [WindowsInput]::Click(($bounds.X+112),($bounds.Y+$Y),$true)
    $popup=Menu $hostProcess.Id
    Choose-MenuLabel $popup $Label
    Wait-Live { ![WindowsInput]::IsPresented($popup) } "the $Label context menu to close" | Out-Null
}
function Wait-HistoryEmpty([IntPtr]$Window,[int]$PreviewWidth=0) {
    $client=[WindowsInput]::Bounds($Window,$true)
    $area=[Drawing.Rectangle]::new(($client.X+[int](($client.Width-$PreviewWidth)/2)-25),($client.Y+148),50,58)
    Wait-Live { ![WindowsInput]::FindColor($area,0xBABABB).IsEmpty } 'the History empty-state artwork to paint' | Out-Null
}
function Set-HistoryFixture([string[]]$Paths) {
    $index=Join-Path $workLocal 'NativeHistory.txt'
    $backup=Join-Path $work 'history-original.txt'
    if ([IO.File]::Exists($index)) { [IO.File]::Copy($index,$backup,$true) }
    else { [IO.File]::Delete($backup) }
    [IO.File]::WriteAllText($index,($Paths -join "`n"),[Text.Encoding]::Unicode)
}
function Restore-HistoryFixture {
    $index=Join-Path $workLocal 'NativeHistory.txt'
    $backup=Join-Path $work 'history-original.txt'
    if ([IO.File]::Exists($backup)) {
        [IO.File]::Copy($backup,$index,$true)
        [IO.File]::Delete($backup)
    } else { [IO.File]::Delete($index) }
}
function New-CardFile([IntPtr]$Window) {
    $before=@(Get-ChildItem -LiteralPath $exports -Filter '*.png' | Select-Object -ExpandProperty FullName)
    Choose-CardAction $Window "Save`tCtrl+S"
    Wait-Live {
        Get-ChildItem -LiteralPath $exports -Filter '*.png' |
            Where-Object FullName -notin $before | Select-Object -First 1
    } 'the individual card PNG' 10000
}
function Card-Dialog([IntPtr]$Owner,[string]$Title,[int]$Millis=6500) {
    Wait-Live {
        [WindowsInput]::Windows($hostProcess.Id,'#32770',$null) |
            Where-Object { [WindowsInput]::Title($_) -eq $Title -and [WindowsInput]::GetWindow($_,4) -eq $Owner } |
            Select-Object -First 1
    } "the card-owned $Title dialog" $Millis
}
function Automation-Names([IntPtr]$Window) {
    $element=[Windows.Automation.AutomationElement]::FromHandle($Window)
    $element.Current.Name
    $element.FindAll([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name }
}
function Has-AutomationName([IntPtr]$Window,[string[]]$Names) {
    try {
        $root=[Windows.Automation.AutomationElement]::FromHandle($Window)
        $scope=[Windows.Automation.TreeScope]::Descendants
        $name=[Windows.Automation.AutomationElement]::NameProperty
        $conditions=[Windows.Automation.Condition[]]@(foreach ($item in $Names) {
            [Windows.Automation.PropertyCondition]::new($name,$item)
        })
        $condition=if ($conditions.Count -eq 1) { $conditions[0] } else { [Windows.Automation.OrCondition]::new($conditions) }
        return $root.Current.Name -in $Names -or $null -ne $root.FindFirst($scope,$condition)
    } catch {
        $cause=$_.Exception.GetBaseException()
        if ($cause -isnot [Windows.Automation.ElementNotAvailableException] -and
            $cause -isnot [TimeoutException]) { throw }
        return $false
    }
}
function Test-BlipFallback([IntPtr]$Dialog,[IO.FileInfo]$File) {
    $process=$null
    try {
        $names=@(Automation-Names $Dialog)
        Check ($names -contains "Windows Share did not respond. Choose a recipient in Blip for $($File.Name)?") 'No Blip fallback for the selected file.'
        $existing=@(Get-Process Blip -ErrorAction SilentlyContinue | ForEach-Object Id)
        Click-Point (Media-Control $Dialog 6) .5 .5
        $process=Wait-Live {
            Get-CimInstance Win32_Process -Filter "Name='Blip.exe'" | Where-Object {
                $_.ProcessId -notin $existing -and $_.CommandLine.Contains('--file "'+$File.FullName+'"')
            } | Select-Object -First 1
        } 'Blip receiving the selected file' 9000
        $picker=Wait-Live {
            [WindowsInput]::Windows($process.ProcessId,$null,'Blip') |
                Where-Object { [WindowsInput]::IsPresented($_) } | Select-Object -First 1
        } 'the Blip picker' 15000
        $proof=@{windowsShare='No DataRequested callback';destination='Blip';file=$File.FullName;pid=$process.ProcessId;window=[WindowsInput]::Class($picker)}
        Owned-Close $picker
        $proof
    } finally {
        if ([WindowsInput]::IsWindow($Dialog)) { Owned-Close $Dialog }
        if ($process) {
            $remaining=Get-CimInstance Win32_Process -Filter ("ProcessId="+$process.ProcessId)
            if ($remaining -and $remaining.CommandLine -eq $process.CommandLine -and $remaining.CreationDate -eq $process.CreationDate) {
                Stop-Process -Id $process.ProcessId
            }
        }
    }
}
function Find-ShareSurface([IntPtr[]]$Before,[string[]]$FileNames,[IntPtr]$Owner) {
    $seen=[System.Collections.Generic.HashSet[string]]::new()
    try { Wait-Live {
        foreach ($window in [WindowsInput]::Windows(0,$null,$null)) {
            if (![WindowsInput]::IsPresented($window)) { continue }
            $process=Get-Process -Id ([WindowsInput]::ProcessId($window)) -ErrorAction SilentlyContinue
            $class=[WindowsInput]::Class($window)
            $existing=$window -in $Before
            if ($class -eq 'CabinetWClass' -or ($existing -and $process.Name -eq 'explorer')) { continue }
            if ($class -eq '#32770' -and [WindowsInput]::GetWindow($window,4) -eq $Owner -and
                [WindowsInput]::Title($window) -eq 'Share capture') {
                return @{fallback=$window}
            }
            if (!$existing) { [void]$seen.Add("$($process.Name) [$class] '$([WindowsInput]::Title($window))'") }
            if ($window -ne $Owner -and
                $process.Name -notmatch '^(ShellExperienceHost|ApplicationFrameHost|ShellHost|ShareHost|(?:Microsoft\.)?Windows\.Share|explorer)$') { continue }
            if ([WindowsInput]::Bounds($window,$false).Width -lt 100) { continue }
            try {
                if ((Has-AutomationName $window @('Share')) -and
                    (!$existing -or (Has-AutomationName $window $FileNames))) {
                    return @{ window=$window; hosted=$existing }
                }
            }
            catch {
                $cause=$_.Exception.GetBaseException()
                if ($cause -isnot [Windows.Automation.ElementNotAvailableException] -and
                    $cause -isnot [TimeoutException] -and $cause.HResult -ne -2146233083) { throw }
            }
        }
    } 'the Windows Share window' 12000 }
    catch {
        $surfaces=if ($seen.Count) { $seen -join '; ' } else { 'none' }
        throw "$($_.Exception.Message) Newly visible windows: $surfaces."
    }
}
function Dismiss-ShellSurface([IntPtr]$Window,[switch]$Share) {
    if (![WindowsInput]::IsPresented($Window)) { return }
    if ($Share) {
        try {
            Focus-Surface $Window
            [WindowsInput]::Press([uint16[]]@(0x1B))
            Wait-Live { ![WindowsInput]::IsPresented($Window) } 'Escape to dismiss Windows Share' 1200 | Out-Null
            return
        } catch {
            [WindowsInput]::Close($Window)
            try {
                Wait-Live { ![WindowsInput]::IsPresented($Window) } 'Windows Share to close' 1200 | Out-Null
                return
            } catch {
                $bounds=[WindowsInput]::Bounds($Window,$false)
                $x=$bounds.X+[int]($bounds.Width*.952)
                $y=$bounds.Y+[int]($bounds.Height*.044)
                if ([WindowsInput]::IsWindowAt($Window,$x,$y)) {
                    [WindowsInput]::Click($x,$y,$false)
                }
            }
        }
        Wait-Live { ![WindowsInput]::IsPresented($Window) } 'the Share window to close' | Out-Null
        return
    }
    Focus-Surface $Window
    [WindowsInput]::Press([uint16[]]@(0x1B))
    try {
        Wait-Live { ![WindowsInput]::IsPresented($Window) } 'Escape to dismiss the system surface' 900 | Out-Null
    } catch {
        [WindowsInput]::Close($Window)
        Wait-Live { ![WindowsInput]::IsPresented($Window) } 'the system surface to close' | Out-Null
    }
}
function Wait-Notification([string]$Message,[string]$Name,[int]$Millis=8000) {
    $toast=Wait-Live {
        [WindowsInput]::Windows($hostProcess.Id,$prefix+'Toast',$Message) | Select-Object -First 1
    } "the notification '$Message'" $Millis
    Start-Sleep -Milliseconds 250
    $bounds=[WindowsInput]::Bounds($toast,$false)
    Check (![WindowsInput]::FindColor([Drawing.Rectangle]::new($bounds.X,($bounds.Y+[int]($bounds.Height/2)),3,3),0x0A84FF).IsEmpty) "The notification '$Message' exists but is not visible on screen."
    Capture $Name $toast
}
function Close-Cards {
    foreach ($card in @([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard',$null))) { Owned-Close $card }
}
function Wait-Card([IntPtr[]]$Before,[int]$Millis=9000) {
    Wait-Live {
        [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access') |
            Where-Object { $_ -notin $Before } | Select-Object -First 1
    } 'the Quick Access card' $Millis
}
function Card-Pixels([IntPtr]$Card) {
    $file=New-CardFile $Card
    Start-Sleep -Milliseconds 200
    $stream=[IO.MemoryStream]::new([IO.File]::ReadAllBytes($file.FullName))
    [Drawing.Bitmap]::new($stream)
}
function Near-Color([Drawing.Color]$Actual,[int]$R,[int]$G,[int]$B) {
    [Math]::Abs($Actual.R-$R) -le 6 -and [Math]::Abs($Actual.G-$G) -le 6 -and [Math]::Abs($Actual.B-$B) -le 6
}
function Set-NativeKey([string]$Key,[string]$Value) {
    $text=Get-Content -LiteralPath $nativeIni -Raw
    if ($text -match "(?m)^$Key=") { $text=$text -replace "(?m)^$Key=[^\r\n]*","$Key=$Value" }
    else { $text=$text.TrimEnd()+"`r`n$Key=$Value`r`n" }
    Set-Content -LiteralPath $nativeIni -Value $text -Encoding Unicode -NoNewline
}
function Stop-Host {
    Invoke-Action 'exit'
    Check ($hostProcess.WaitForExit(6000)) 'The eval host did not exit.'
}
function Start-Host {
    $script:hostProcess=Start-Native
    Wait-Live { [WindowsInput]::ProcessId([WindowsInput]::NativeHost()) -eq $hostProcess.Id } 'the restarted eval host' 15000 | Out-Null
}
function Color-Panel([Drawing.Rectangle]$Screen,[Drawing.Color]$Color) {
    $panel=[Windows.Forms.Panel]::new()
    $panel.BackColor=$Color
    $panel.SetBounds(($Screen.X-$fixture.Left),($Screen.Y-$fixture.Top),$Screen.Width,$Screen.Height)
    $fixture.Controls.Add($panel)
    $panel.BringToFront()
    $panel.Refresh()
    $panel
}
function Plain-Form([string]$Title,[Drawing.Rectangle]$Bounds,[Drawing.Color]$Color) {
    $form=[Windows.Forms.Form]::new()
    $form.Text=$Title; $form.FormBorderStyle='None'; $form.StartPosition='Manual'; $form.ShowInTaskbar=$false
    $form.Bounds=$Bounds; $form.BackColor=$Color
    $form.Show(); $form.Bounds=$Bounds; $form.Refresh()
    $form
}
function Check-MenuCommand($Errors,[string]$Name,[scriptblock]$Test) {
    try { & $Test }
    catch {
        $reason="$Name. $($_.Exception.Message)"
        $Errors.Add($reason)
        Write-Host $reason
    }
}
function Draw-Mark([IntPtr]$Window,[int]$Index) {
    $r=[WindowsInput]::Bounds($Window,$true)
    $x=$r.X+[int]($r.Width*(.22+.085*($Index%5)))
    $y=$r.Y+[int]($r.Height*(.32+.1*[Math]::Floor($Index/5)))
    [WindowsInput]::Drag($x,$y,($x+90),($y+42))
    Start-Sleep -Milliseconds 135
}

try {
    Add-Type -AssemblyName System.Windows.Forms,System.Drawing,UIAutomationClient,UIAutomationTypes
    Add-Type -Path (Join-Path $PSScriptRoot 'WindowsInput.cs') -ReferencedAssemblies System.Drawing,System.Windows.Forms
    [void][WindowsInput]::SetProcessDpiAwarenessContext([IntPtr](-4))
    $baselineForeground=[WindowsInput]::GetForegroundWindow()
    Case 'isolated-app' {
        Check ([IO.File]::Exists($Executable)) "Executable is missing: $Executable"
        $binaryText=[Text.Encoding]::Unicode.GetString([IO.File]::ReadAllBytes($Executable))
        Check ($binaryText.Contains('WINSHOT_X_ROAMING_ROOT') -and $binaryText.Contains('WINSHOT_X_LOCAL_ROOT')) 'Build an executable that supports isolated WinShot profile roots before running this suite.'
        Check ([Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA') 'Run the suite with PowerShell -STA.'
        if (@(Get-Process 'WinShotX.Native' -ErrorAction SilentlyContinue).Count) { Block 'Another WinShotX.Native process is running. The single-instance pipe would forward into it.' }
        $script:hostProcess=Start-Native
        Wait-Live {
            if ($hostProcess.HasExited) { throw "The eval host exited during startup with code $($hostProcess.ExitCode)." }
            [WindowsInput]::ProcessId([WindowsInput]::NativeHost()) -eq $hostProcess.Id
        } 'the eval-owned tray host' 15000 | Out-Null
        Start-Sleep -Seconds 10
        $hostProcess.Refresh()
        Check (!$hostProcess.HasExited) 'The app closed during startup.'
        $script:idle=[ordered]@{ workingSetBytes=$hostProcess.WorkingSet64; privateBytes=$hostProcess.PrivateMemorySize64; settleSeconds=10 }
        $script:clipboard=[Windows.Forms.Clipboard]::GetDataObject()
        $script:restoreClipboard=$true
        $script:fixture=[Windows.Forms.Form]::new()
        $fixture.Text='WinShot computer-use fixture'
        $fixture.FormBorderStyle='None'
        $fixture.StartPosition='Manual'
        $fixture.Bounds=[Windows.Forms.Screen]::PrimaryScreen.Bounds
        $fixture.BackColor=[Drawing.Color]::FromArgb(228,234,241)
        $script:fixtureClicks=0
        $script:dropProbe=[FileDropProbe]::new($fixture)
        $fixture.Add_MouseDown({ $script:fixtureClicks++ })
        $fixture.Add_Paint({
            param($sender,$e)
            $fonts=@([Drawing.Font]::new('Segoe UI',32),[Drawing.Font]::new('Segoe UI',18))
            try {
                $e.Graphics.FillRectangle([Drawing.Brushes]::MidnightBlue,90,90,640,84)
                $e.Graphics.DrawString('Sample project board',$fonts[0],[Drawing.Brushes]::White,105,105)
                $e.Graphics.DrawString('WINSHOT TEST CAPTURE',$fonts[1],[Drawing.Brushes]::Black,120,205)
                $e.Graphics.DrawString('PRIVATE FIXTURE 074162',$fonts[1],[Drawing.Brushes]::Black,120,250)
                $e.Graphics.FillRectangle([Drawing.Brushes]::SteelBlue,120,310,260,90)
                $e.Graphics.FillRectangle([Drawing.Brushes]::SeaGreen,418,310,282,90)
            } finally { foreach ($font in $fonts) { $font.Dispose() } }
        })
        $fixture.TopMost=$true
        $fixture.Show()
        $fixture.Activate()
        [Windows.Forms.Application]::DoEvents()
        $b=$fixture.Bounds
        Check ($b.Width -ge 900 -and $b.Height -ge 650) 'The primary display is too small for the test fixture.'
        $script:sample=[Drawing.Rectangle]::new(($b.X+90),($b.Y+90),640,360)
        Wait-Live { ![WindowsInput]::FindColor($sample,0x4682B4).IsEmpty } 'the rendered synthetic source' | Out-Null
        $fixture.TopMost=$false
        $script:sourceImage=Join-Path $work ('Editor source '+[char]0x00E9+'.png')
        $render=[Drawing.Bitmap]::new($fixture.ClientSize.Width,$fixture.ClientSize.Height)
        try {
            $fixture.DrawToBitmap($render,$fixture.ClientRectangle)
            $inputImage=$render.Clone([Drawing.Rectangle]::new(90,90,640,360),$render.PixelFormat)
            try { $inputImage.Save($sourceImage,[Drawing.Imaging.ImageFormat]::Png) }
            finally { $inputImage.Dispose() }
        } finally { $render.Dispose() }
        @{ executable=$Executable; processId=$hostProcess.Id; fixture=$sample.ToString(); isolatedSettings=$nativeIni; idle=$idle }
    }
    Case 'global-hotkey-and-region' {
        $script:card=New-Card -UseHotkey
        $rect=[WindowsInput]::Bounds($card,$true)
        $color=[WindowsInput]::FindColor($rect,0xE4EAF1)
        $shot=Capture 'hotkey-first-region' $card
        Check (!$color.IsEmpty) "The first capture lacks the known fixture background. Evidence: $shot"
        @{ handle=$card.ToInt64(); shortcut='Ctrl+Alt+Shift+F8'; input='SendInput keyboard and region drag'; screenshot=$shot }
    } 'isolated-app'
    Case 'region-frozen-exact-pixels' {
        Focus-Surface $fixture.Handle
        $fixture.Refresh()
        $before=Capture 'region-source-pixels' $fixture.Handle -Rectangle $sample
        $known=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access'))
        $background=$fixture.BackColor
        try {
            Open-Selector 'region'
            $fixture.BackColor=[Drawing.Color]::Magenta
            $fixture.Refresh()
            [WindowsInput]::Drag($sample.Left,$sample.Top,($sample.Right-1),($sample.Bottom-1))
            $capture=Wait-Live {
                [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access') |
                    Where-Object { $_ -notin $known } | Select-Object -First 1
            } 'the frozen region card'
            try {
                $file=New-CardFile $capture
                Check ([WindowsInput]::SameImagePixels($before,$file.FullName)) 'The export differs from the exact selected physical pixels before the desktop changed.'
                $changed=Capture 'region-changed-desktop' $fixture.Handle -Rectangle $sample
                Different $before $changed 'Live fixture changed during selection'
                @{ before=$before; after=$changed; output=$file.FullName; physicalWidth=$sample.Width; physicalHeight=$sample.Height }
            } finally { Owned-Close $capture }
        } finally { $fixture.BackColor=$background; $fixture.Refresh() }
    } 'isolated-app'
    Case 'quick-access-fixture-card' {
        if ($card) {
            $bounds=[WindowsInput]::Bounds($card,$true)
            if ([WindowsInput]::FindColor($bounds,0xE4EAF1).IsEmpty) {
                Owned-Close $card
                $script:card=$null
            }
        }
        if (!$card) { $script:card=New-Card }
        $bounds=[WindowsInput]::Bounds($card,$true)
        Check (![WindowsInput]::FindColor($bounds,0xE4EAF1).IsEmpty) 'The region card does not show the known fixture color.'
        $card.ToInt64()
    } 'isolated-app'
    Case 'quick-access-hover' {
        $initial=Capture 'quick-access-idle' $card
        $b=[WindowsInput]::Bounds($card,$true)
        [WindowsInput]::Move(($b.X+$b.Width/2),($b.Y+$b.Height/2))
        Start-Sleep -Milliseconds 220
        $hover=Capture 'quick-access-hover' $card
        Different $initial $hover 'Quick Access hover'
        Write-Comparison 'quick-access' 'quick-access-hover.png' $hover
        @($initial,$hover)
    } 'quick-access-fixture-card'
    Case 'quick-access-menu' {
        Click-Point $card .42 .34 -Right
        $popup=Menu $hostProcess.Id
        try {
            $m=[WindowsInput]::Bounds($popup,$false)
            $c=[WindowsInput]::Bounds($card,$false)
            $shot=Capture 'quick-access-menu' $popup
            Write-Comparison 'quick-access-menu' 'quick-access-menu.png' $shot
            $ellipsis=[char]0x2026
            $expected=@("Open Annotate tool`tCtrl+E","Pin to the screen`tP","Extract text`tO","Add background`tB",'---',
                'Rotate left','Rotate right','Flip horizontal','Flip vertical',"Resize$ellipsis",'---',
                "Print$ellipsis","Save`tCtrl+S","Save as$ellipsis",'---',"Open with$ellipsis",
                'Show in folder','Move to Recycle Bin','---',"Share$ellipsis",'---',"Save all$ellipsis",
                'Close all','Temporarily hide',"Close`tCtrl+W")
            $rows=Menu-Equals $popup $expected
            $dpi=[WindowsInput]::GetDpiForWindow($card)
            $faceBottom=$c.Bottom-[int](15*$dpi/96)
            Check ($m.Right -lt ($c.Left+[int](15*$dpi/96)) -and [Math]::Abs($m.Bottom-$faceBottom) -le [int](24*$dpi/96)) "Menu does not sit inboard and bottom-aligned: menu $m, card $c."
            $before=Capture 'card-before-rotate' $card
            [WindowsInput]::ChooseMenuRow($popup,5)
            Wait-Live { ![WindowsInput]::IsWindow($popup) -or [WindowsInput]::Windows($hostProcess.Id,'#32768',$null).Count -eq 0 } 'menu selection to finish' | Out-Null
            Focus-Surface $card
            $known=@(Get-ChildItem $exports -Filter '*.png' | Select-Object -ExpandProperty FullName)
            [WindowsInput]::Press([uint16[]]@(0x11,0x53))
            $rotatedFile=Wait-Live { Get-ChildItem $exports -Filter '*.png' | Where-Object FullName -notin $known | Select-Object -First 1 } 'rotated PNG'
            $rotatedBitmap=[Drawing.Bitmap]::new($rotatedFile.FullName)
            try {
                Check ($rotatedBitmap.Width -lt $rotatedBitmap.Height) 'Rotate left did not swap the landscape fixture dimensions.'
                $dimensions=$rotatedBitmap.Size.ToString()
            } finally { $rotatedBitmap.Dispose() }
            Click-Point $card .42 .34 -Right
            $next=Menu $hostProcess.Id
            $after=Capture 'card-after-rotate' $card
            [WindowsInput]::ChooseMenuRow($next,6)
            @{ screenshot=$shot; labels=$rows; command='Rotate left then rotate right'; before=$before; after=$after;
                rotatedExport=$rotatedFile.FullName; rotatedDimensions=$dimensions; menu=$m.ToString(); card=$c.ToString() }
        } finally {
            if ([WindowsInput]::Windows($hostProcess.Id,'#32768',$null).Count) { [WindowsInput]::Press([uint16[]]@(0x1B)) }
        }
    } 'quick-access-fixture-card'
    Case 'quick-access-double-click' {
        Owned-Close $card
        $script:card=New-Card
        $r=[WindowsInput]::Bounds($card,$true)
        [WindowsInput]::DoubleClick(($r.X+[int]($r.Width*.43)),($r.Y+[int]($r.Height*.28)))
        $script:editor=Surface ($prefix+'Editor') 'WinShot X Editor'
        Focus-Surface $editor
        Start-Sleep -Milliseconds 300
        $path=Capture 'editor' $editor
        Write-Comparison 'editor' 'editor.png' $path
        $path
    } 'quick-access-fixture-card'
    Case 'editor-arrow-and-properties' {
        Focus-Surface $editor
        [WindowsInput]::Press([uint16[]]@(0x41))
        $selected=Capture 'editor-arrow-properties' $editor
        Draw-Mark $editor 0
        $arrow=Capture 'editor-arrow' $editor
        Write-Comparison 'editor-arrow' 'editor-arrow.png' $arrow
        Different $selected $arrow 'Arrow drawing'
        @($selected,$arrow)
    } 'quick-access-double-click'
    $toolKeys=[ordered]@{ pen=0x50; highlighter=0x48; rectangle=0x52; ellipse=0x4F; polygon=0x47; text=0x54; callout=0x51; counter=0x43; magnifier=0x4D; redaction=0x58 }
    $i=0
    foreach($tool in $toolKeys.Keys) {
        Case "editor-$tool" {
            Focus-Surface $editor
            $keys = if ($tool -eq 'magnifier') { [uint16[]]@(0x10,$toolKeys[$tool]) } else { [uint16[]]@($toolKeys[$tool]) }
            [WindowsInput]::Press($keys)
            Start-Sleep -Milliseconds 120
            $before=Capture ("editor-$tool-before") $editor
            Draw-Mark $editor ($i%10)
            if ($tool -eq 'polygon') {
                $r=[WindowsInput]::Bounds($editor,$true)
                $x=$r.X+[int]($r.Width*.5)
                $y=$r.Y+[int]($r.Height*.58)
                [WindowsInput]::Click($x,$y,$false)
                [WindowsInput]::Click(($x+45),($y+44),$false)
                [WindowsInput]::Press([uint16[]]@(0x0D))
            }
            if ($tool -in @('text','callout')) {
                [WindowsInput]::Type('WinShot test')
                [WindowsInput]::Press([uint16[]]@(0x0D))
            }
            $after=Capture ("editor-$tool-after") $editor
            Different $before $after "Editor $tool"
            @($before,$after)
        } 'quick-access-double-click'
        $i++
    }
    foreach ($shape in @('cloud','spotlight')) {
        Case "editor-$shape" {
            $document=Start-Native ('--edit "'+$sourceImage+'"')
            $window=Surface ($prefix+'Editor') 'WinShot X Editor' $document.Id
            try {
                Focus-Surface $window
                $bounds=[WindowsInput]::Bounds($window,$true)
                $scale=[WindowsInput]::GetDpiForWindow($window)/96
                $dipWidth=$bounds.Width/$scale
                if ($dipWidth -lt 850) { Block 'The primary display gives this editor a compact tool layout.' }
                $group=if ($shape -eq 'cloud') {-42} else {42}
                [WindowsInput]::Click(($bounds.X+[int](($dipWidth/2+$group)*$scale)),($bounds.Y+[int](27*$scale)),$false)
                Start-Sleep -Milliseconds 130
                $toolIndex=if ($shape -eq 'cloud') {3} else {7}
                $toolCenter=$dipWidth/2+119+31*$toolIndex+14
                if ($toolCenter+48 -gt $dipWidth-86) {
                    $more=$dipWidth/2+119
                    while ($more+62 -le $dipWidth-86) { $more+=31 }
                    [WindowsInput]::Click(($bounds.X+[int](($more+14)*$scale)),($bounds.Y+[int](27*$scale)),$false)
                    $popup=Menu $document.Id
                    $rows=[WindowsInput]::MenuRows($popup)
                    $wanted=if ($shape -eq 'cloud') { 'Revision Cloud' } else { 'Spotlight' }
                    $row=[Array]::IndexOf($rows,$wanted)
                    Check ($row -ge 0) "Tool menu has no $wanted row."
                    [WindowsInput]::ChooseMenuRow($popup,$row)
                } else {
                    [WindowsInput]::Click(($bounds.X+[int]($toolCenter*$scale)),($bounds.Y+[int](27*$scale)),$false)
                }
                Start-Sleep -Milliseconds 160
                $initial=Capture ("editor-$shape-tool") $window
                Draw-Mark $window 4
                $drawn=Capture ("editor-$shape-drawing") $window
                Different $initial $drawn "Editor $shape"
                @($initial,$drawn)
            } finally { Owned-Close $window }
        } 'isolated-app'
    }
    Case 'editor-distinct-redaction-modes' {
        $document=Start-Native ('--edit "'+$sourceImage+'"')
        $window=Surface ($prefix+'Editor') 'WinShot X Editor' $document.Id
        try {
            Focus-Surface $window
            $r=[WindowsInput]::Bounds($window,$true)
            $scale=[WindowsInput]::GetDpiForWindow($window)/96
            $evidence=@()
            foreach ($mode in @('Blackout','Soft Blur (visual effect)','Pixelate')) {
                [WindowsInput]::Press([uint16[]]@(0x58))
                [WindowsInput]::Click(($r.X+[int](70*$scale)),($r.Y+[int](67*$scale)),$false)
                $popup=Menu $document.Id
                $rows=[WindowsInput]::MenuRows($popup)
                $index=[Array]::IndexOf($rows,$mode)
                Check ($index -ge 0) "Redaction mode missing: $mode"
                [WindowsInput]::ChooseMenuRow($popup,$index)
                Start-Sleep -Milliseconds 150
                $label=$mode.Split(' ')[0].ToLowerInvariant()
                $before=Capture ("redaction-$label-ready") $window
                Draw-Mark $window 2
                $after=Capture ("redaction-$label-applied") $window
                Different $before $after $mode
                $evidence+=@($before,$after)
                [WindowsInput]::Press([uint16[]]@(0x11,0x5A))
                Start-Sleep -Milliseconds 110
            }
            $evidence
        } finally { Owned-Close $window }
    } 'isolated-app'
    Case 'editor-arrow-bend-handle' {
        $arrowProcess=Start-Native ('--edit "' + $sourceImage + '"')
        $arrowWindow=Surface ($prefix+'Editor') 'WinShot X Editor' $arrowProcess.Id
        try {
            Focus-Surface $arrowWindow
            [WindowsInput]::Press([uint16[]]@(0x41))
            $r=[WindowsInput]::Bounds($arrowWindow,$true)
            $x=$r.X+[int]($r.Width*.35); $y=$r.Y+[int]($r.Height*.45)
            [WindowsInput]::Drag($x,$y,($x+160),($y+70))
            [WindowsInput]::Press([uint16[]]@(0x56))
            [WindowsInput]::Click(($x+80),($y+35),$false)
            Start-Sleep -Milliseconds ([WindowsInput]::GetDoubleClickTime()+150)
            $bendZone=[Drawing.Rectangle]::new(($x+62),($y+17),36,36)
            $handle=[WindowsInput]::FindColor($bendZone,0xF5BC55)
            Check (!$handle.IsEmpty) 'Selecting the arrow did not show its bend handle.'
            $straight=Capture 'arrow-straight-live' $arrowWindow
            $handleX=$handle.X+[int]($handle.Width/2); $handleY=$handle.Y+[int]($handle.Height/2)
            [WindowsInput]::Drag($handleX,$handleY,$handleX,($handleY-60))
            Start-Sleep -Milliseconds 190
            $targetZone=[Drawing.Rectangle]::new(($handleX-16),($handleY-76),32,32)
            $moved=[WindowsInput]::FindColor($targetZone,0xF5BC55)
            $stillAtMidpoint=[WindowsInput]::FindColor($bendZone,0xF5BC55)
            $bent=Capture 'arrow-bent-live' $arrowWindow
            Check (!$moved.IsEmpty -and $stillAtMidpoint.IsEmpty -and $handle.Y-$moved.Y -gt 35) 'The bend handle did not move from the midpoint to the drag target.'
            Different $straight $bent 'Arrow midpoint drag'
            @{ before=$straight; after=$bent; bendHandleMovedPixels=$handle.Y-$moved.Y }
        } finally { Owned-Close $arrowWindow }
    } 'editor-arrow-and-properties'
    Case 'editor-undo-redo' {
        Focus-Surface $editor
        $before=Capture 'editor-before-undo' $editor
        [WindowsInput]::Press([uint16[]]@(0x11,0x5A))
        Start-Sleep -Milliseconds 180
        $undo=Capture 'editor-undo' $editor
        Different $before $undo 'Undo'
        [WindowsInput]::Press([uint16[]]@(0x11,0x59))
        Start-Sleep -Milliseconds 180
        $redo=Capture 'editor-redo' $editor
        Different $undo $redo 'Redo'
        @($before,$undo,$redo)
    } 'editor-redaction'
    Case 'editor-shortcut-sheet' {
        Focus-Surface $editor
        [WindowsInput]::Press([uint16[]]@(0x11,0xBF))
        $dialog=Surface '#32770' 'Editor shortcuts'
        try {
            Check (([WindowsInput]::Title($dialog)) -match 'Shortcut') 'Ctrl+/ opened a different dialog.'
            Capture 'editor-shortcuts' $dialog
        } finally { [WindowsInput]::Press([uint16[]]@(0x1B)) }
    } 'quick-access-double-click'
    Case 'background-composer' {
        Focus-Surface $editor
        [WindowsInput]::Press([uint16[]]@(0x42))
        $surface=Wait-Live { [WindowsInput]::Windows($hostProcess.Id,$null,$null) | Where-Object {
            [WindowsInput]::Class($_) -eq '#32768' -or [WindowsInput]::Title($_) -match 'Background'
        } | Select-Object -First 1 } 'Background Composer or background options'
        try {
            $path=Capture 'background-composer' $surface
            Write-Comparison 'background-composer' 'background-composer.png' $path
            Check ([WindowsInput]::Class($surface) -ne '#32768') "Background opens a popup menu instead of the shipped composer window. Evidence: $path"
            Click-Point $surface (84/1060) (158/650)
            $changed=Capture 'background-composer-gradient-changed' $surface
            Different $path $changed 'Gradient selection'
            @($path,$changed)
        } finally { [WindowsInput]::Press([uint16[]]@(0x1B)) }
    } 'quick-access-double-click'
    Case 'editor-project-roundtrip' {
        Focus-Surface $editor
        Click-Point $editor .43 .45 -Right
        $popup=Menu $hostProcess.Id
        $rows=[WindowsInput]::MenuRows($popup)
        $index=[Array]::IndexOf($rows,'Save editable project...')
        if ($index -lt 0) { [WindowsInput]::Press([uint16[]]@(0x1B)); Block 'This build has no editable project export.' }
        [WindowsInput]::ChooseMenuRow($popup,$index)
        $dialog=Surface '#32770'
        $project=Join-Path $exports ('Editable marks '+[char]0x00E9+'.winshot')
        [WindowsInput]::Press([uint16[]]@(0x11,0x41))
        [WindowsInput]::Type($project)
        [WindowsInput]::Press([uint16[]]@(0x0D))
        Wait-Live { Test-Path -LiteralPath $project } 'editable project output' | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive=[IO.Compression.ZipFile]::OpenRead($project)
        try {
            $schema=$archive.Entries | Where-Object { $_.Name -match '\.json$' } | Select-Object -First 1
            Check ($null -ne $schema) 'Project archive contains no JSON schema.'
            $reader=[IO.StreamReader]::new($schema.Open())
            try { $content=$reader.ReadToEnd() | ConvertFrom-Json }
            finally { $reader.Dispose() }
            Check ($content.version -eq 1 -and @($content.annotations).Count -gt 0) 'Expected a v1 project with editable annotations.'
        } finally { $archive.Dispose() }
        $reopen=Start-Native ('--edit "'+$project+'"')
        $opened=Surface ($prefix+'Editor') 'WinShot X Editor' $reopen.Id
        try { @{ project=$project; version=$content.version; editableMarks=@($content.annotations).Count; reopened=(Capture 'editor-project-reopened' $opened) } }
        finally { Owned-Close $opened }
    } 'editor-arrow-and-properties'
    Case 'editor-sanitized-pixels-and-exif' {
        $redact=Start-Native ('--edit "'+$sourceImage+'"')
        $window=Surface ($prefix+'Editor') 'WinShot X Editor' $redact.Id
        try {
            Focus-Surface $window
            [WindowsInput]::Press([uint16[]]@(0x58))
            $r=[WindowsInput]::Bounds($window,$true)
            Start-Sleep -Milliseconds 180
            $anchor=Wait-Live {
                $swatch=[WindowsInput]::FindColor($r,0x4682B4)
                if ($swatch.Width -gt 100 -and $swatch.Height -gt 35) { $swatch }
            } 'the source swatch in the editor canvas'
            $zoomX=$anchor.Width/260
            $zoomY=$anchor.Height/90
            $left=$anchor.X-30*$zoomX
            $top=$anchor.Y-220*$zoomY
            $expected=[Drawing.Rectangle]::FromLTRB(20,160,420,205)
            [WindowsInput]::Drag([int]($left+$zoomX*$expected.Left),[int]($top+$zoomY*$expected.Top),
                [int]($left+$zoomX*$expected.Right),[int]($top+$zoomY*$expected.Bottom))
            [WindowsInput]::Press([uint16[]]@(0x11,0x53))
            [void](Surface '#32770' '' $redact.Id)
            $png=Join-Path $exports 'sanitized.png'
            [WindowsInput]::Press([uint16[]]@(0x11,0x41))
            [WindowsInput]::Type($png)
            [WindowsInput]::Press([uint16[]]@(0x0D))
            Wait-Live { Test-Path -LiteralPath $png } 'sanitized PNG output' | Out-Null
            $chunks=[WindowsInput]::PngChunks($png)
            $original=[Drawing.Bitmap]::new($sourceImage)
            $actual=[Drawing.Bitmap]::new($png)
            $leaks=0; $opaque=0; $examined=0
            try {
                Check ($original.Size -eq $actual.Size) 'The sanitized export changed fixture dimensions.'
                for ($y=$expected.Top+4; $y -lt $expected.Bottom-4; $y++) {
                    for ($x=$expected.Left+4; $x -lt $expected.Right-4; $x++) {
                        $before=$original.GetPixel($x,$y)
                        $out=$actual.GetPixel($x,$y)
                        if ($out.ToArgb() -eq $before.ToArgb() -and ($before.R -ne 0 -or $before.G -ne 0 -or $before.B -ne 0)) { $leaks++ }
                        if ($out.R -eq 0 -and $out.G -eq 0 -and $out.B -eq 0 -and $out.A -eq 255) { $opaque++ }
                        $examined++
                    }
                }
            } finally { $original.Dispose(); $actual.Dispose() }
            Check ($leaks -eq 0 -and $opaque -eq $examined -and 'eXIf' -cnotin $chunks) "PNG verification found $leaks unchanged source pixels, $opaque/$examined opaque black pixels, chunks $($chunks -join ',')."
            @{ output=$png; inspectedInteriorPixels=$examined; leakedPixels=$leaks; exifChunks=0; chunks=$chunks }
        } finally { Owned-Close $window }
    } 'isolated-app'
    if ($editor) { Owned-Close $editor }
    Case 'quick-access-keyboard-edit' {
        if (![WindowsInput]::IsWindow($card)) { $script:card=New-Card }
        Card-Body $card
        [WindowsInput]::Press([uint16[]]@(0x11,0x45))
        $viaCtrl=Surface ($prefix+'Editor') 'WinShot X Editor'
        Owned-Close $viaCtrl
        Card-Body $card
        [WindowsInput]::Press([uint16[]]@(0x45))
        $viaE=Surface ($prefix+'Editor') 'WinShot X Editor'
        Owned-Close $viaE
        @{ CtrlE=$viaCtrl.ToInt64(); E=$viaE.ToInt64() }
    } 'quick-access-double-click'
    Case 'quick-access-keyboard-save' {
        if (![WindowsInput]::IsWindow($card)) { $script:card=New-Card }
        Card-Body $card
        $known=@(Get-ChildItem $exports -Filter '*.png' | Select-Object -ExpandProperty FullName)
        [WindowsInput]::Press([uint16[]]@(0x11,0x53))
        $path=Wait-Live { Get-ChildItem $exports -Filter '*.png' | Where-Object FullName -notin $known | Select-Object -First 1 } 'Ctrl+S PNG in isolated capture folder'
        @{ path=$path.FullName; bytes=$path.Length }
    } 'quick-access-fixture-card'
    Case 'quick-access-keyboard-pin' {
        if (![WindowsInput]::IsWindow($card)) { $script:card=New-Card }
        Card-Body $card
        [WindowsInput]::Press([uint16[]]@(0x50))
        $script:pin=Surface ($prefix+'Editor') 'Pinned capture'
        Check (![WindowsInput]::IsWindow($card)) 'The source card stayed open after pinning.'
        $pin.ToInt64()
    } 'quick-access-fixture-card'
    Case 'pin-hover-and-menu' {
        $r=[WindowsInput]::Bounds($pin,$true)
        [WindowsInput]::Move(($r.Right+8),($r.Y+45))
        Start-Sleep -Milliseconds 140
        $quiet=Capture 'pin-idle' $pin
        [WindowsInput]::Move(($r.X+$r.Width/2),($r.Y+12))
        Start-Sleep -Milliseconds 160
        $hover=Capture 'pin-hover' $pin
        Different $quiet $hover 'Pin hover'
        Click-Point $pin .55 .43 -Right
        $popup=Menu $hostProcess.Id
        try {
            $path=Capture 'pin-menu' $popup
            $labels=Menu-Equals $popup @('Edit','Copy',('Save'+[char]0x2026),'Lock (Ctrl+L)','---','Close')
            @{ screenshot=$path; items=$labels; hover=$hover }
        } finally { [WindowsInput]::Press([uint16[]]@(0x1B)) }
    } 'quick-access-keyboard-pin'
    Case 'pin-double-click' {
        $r=[WindowsInput]::Bounds($pin,$true)
        [WindowsInput]::DoubleClick(($r.X+$r.Width/2),($r.Y+$r.Height/2))
        $edit=Surface ($prefix+'Editor') 'WinShot X Editor'
        $path=Capture 'pin-double-click-editor' $edit
        Owned-Close $edit
        $path
    } 'quick-access-keyboard-pin'
    Case 'pin-zoom-opacity-lock-close' {
        Click-Point $pin .52 .46
        $r=[WindowsInput]::Bounds($pin,$true)
        [WindowsInput]::Press([uint16[]]@(0x11,0x43))
        $original=Wait-Live { Clipboard-Image } 'the pinned source pixels on the clipboard'
        $originalFile=Join-Path $evidenceDir 'pin-source-before.png'
        try { $original.Save($originalFile,[Drawing.Imaging.ImageFormat]::Png) }
        finally { $original.Dispose() }
        $area=[Windows.Forms.Screen]::FromHandle($pin).WorkingArea
        [WindowsInput]::Drag(($r.X+[int]($r.Width/2)),($r.Y+[int]($r.Height/2)),($area.Left+10),($area.Top+10))
        $moved=Wait-Live {
            $bounds=[WindowsInput]::Bounds($pin,$true)
            if ($bounds.X -eq $area.Left -and $bounds.Y -eq $area.Top) { $bounds }
        } 'the moved pin clamped inside the work area'
        [WindowsInput]::Drag(($moved.X+[int]($moved.Width/2)),($moved.Y+[int]($moved.Height/2)),
            ($r.X+[int]($r.Width/2)),($r.Y+[int]($r.Height/2)))
        $r=[WindowsInput]::Bounds($pin,$true)
        Click-Point $pin .52 .46
        [WindowsInput]::Wheel(120,$false)
        Start-Sleep -Milliseconds 170
        $zoom=[WindowsInput]::Bounds($pin,$true)
        Check ($zoom.Width -gt $r.Width) 'Wheel did not increase the pin size.'
        [WindowsInput]::Wheel(-120,$true)
        Start-Sleep -Milliseconds 160
        $alpha=[byte]0; $color=0; $flags=0
        Check (([WindowsInput]::GetLayeredWindowAttributes($pin,[ref]$color,[ref]$alpha,[ref]$flags)) -and $alpha -lt 255) 'Ctrl+wheel did not reduce opacity.'
        1..30 | ForEach-Object { [WindowsInput]::Wheel(120,$false) }
        Start-Sleep -Milliseconds 400
        $largest=[WindowsInput]::Bounds($pin,$true)
        Check ($area.Contains($largest) -and $largest.Width -gt $zoom.Width) "Maximum zoom left the work area: $largest in $area."
        1..30 | ForEach-Object { [WindowsInput]::Wheel(-120,$true) }
        Start-Sleep -Milliseconds 300
        $faintest=[byte]0
        Check (([WindowsInput]::GetLayeredWindowAttributes($pin,[ref]$color,[ref]$faintest,[ref]$flags)) -and $faintest -gt 0 -and $faintest -lt $alpha) 'Minimum opacity did not stay visible.'
        1..30 | ForEach-Object { [WindowsInput]::Wheel(120,$true) }
        1..30 | ForEach-Object { [WindowsInput]::Wheel(-120,$false) }
        1..5 | ForEach-Object { [WindowsInput]::Wheel(120,$false) }
        Start-Sleep -Milliseconds 400
        $zoom=[WindowsInput]::Bounds($pin,$true)
        [WindowsInput]::Press([uint16[]]@(0x11,0x4C))
        Start-Sleep -Milliseconds 180
        [WindowsInput]::Wheel(120,$false)
        Start-Sleep -Milliseconds 170
        Check ([WindowsInput]::Bounds($pin,$true).Width -eq $zoom.Width) 'The locked pin still zooms.'
        Focus-Surface $fixture.Handle
        $clicks=$fixtureClicks
        Click-Point $pin .5 .5
        Wait-Live { $fixtureClicks -gt $clicks } 'click through the locked pin to the fixture' | Out-Null
        $lockX=$zoom.X+[int]($zoom.Width/2+28*[WindowsInput]::GetDpiForWindow($pin)/96)
        [WindowsInput]::Move($lockX,($zoom.Y+16))
        Start-Sleep -Milliseconds 140
        [WindowsInput]::Click($lockX,($zoom.Y+16),$false)
        [WindowsInput]::Move(($zoom.X+[int]($zoom.Width/2)),($zoom.Y+[int]($zoom.Height/2)))
        [WindowsInput]::Wheel(120,$false)
        Start-Sleep -Milliseconds 170
        Check ([WindowsInput]::Bounds($pin,$true).Width -gt $zoom.Width) 'The unlocked pin did not zoom.'
        [Windows.Forms.Clipboard]::Clear()
        [WindowsInput]::Press([uint16[]]@(0x11,0x43))
        $ownedImage=Wait-Live { Clipboard-Image } 'the resized pin source on the clipboard'
        $afterFile=Join-Path $evidenceDir 'pin-source-after.png'
        try { $ownedImage.Save($afterFile,[Drawing.Imaging.ImageFormat]::Png) }
        finally { $ownedImage.Dispose() }
        Check ([WindowsInput]::SameImagePixels($originalFile,$afterFile)) 'Moving, zooming or changing opacity altered the source pixels.'
        [WindowsInput]::Press([uint16[]]@(0x1B))
        Wait-Live { ![WindowsInput]::IsWindow($pin) } 'pin to close on Escape' | Out-Null
        @{ widthBefore=$r.Width; widthAfter=$zoom.Width; opacityByte=$alpha; minimumOpacityByte=$faintest; largestBounds=$largest.ToString(); workArea=$area.ToString(); movedBounds=$moved.ToString(); unchangedSource=$afterFile; lockAndUnlock='verified by wheel, body click-through and the unlock chip' }
    } 'quick-access-keyboard-pin'
    Case 'pin-appearance-settings' {
        # A failed lock or zoom assertion must not leave a topmost pin over the
        # next fixture, its Settings window, or the subsequent History tests.
        foreach ($previousPin in [WindowsInput]::Windows($hostProcess.Id,$prefix+'Editor','Pinned capture')) {
            Owned-Close $previousPin
        }
        $toggles='PinnedRoundedCorners','PinnedShadow','PinnedBorder'
        $screens=@(foreach ($enabled in @($false,$true)) {
            if ($enabled) {
                Invoke-Action 'settings'
                $settings=Surface ($prefix+'Settings')
                foreach ($y in @(481,508,535)) { Click-Point $settings (695/760) ($y/740) }
                Click-Point $settings (690/760) (710/740)
                Wait-Live { ![WindowsInput]::IsWindow($settings) } 'the pin settings to save' | Out-Null
                $saved=Get-Content -LiteralPath $nativeIni -Raw
                foreach ($option in $toggles) { Check ($saved -match "(?m)^$option=1\r?$") "$option did not persist." }
                Invoke-Action 'settings'
                $reopened=Surface ($prefix+'Settings')
                try {
                    $bounds=[WindowsInput]::Bounds($reopened,$true)
                    foreach ($y in @(481,508,535)) {
                        $x=$bounds.X+[int]($bounds.Width*685/760)
                        $cy=$bounds.Y+[int]($bounds.Height*$y/740)
                        $sampleToggle=[Drawing.Rectangle]::new(($x-3),($cy-3),7,7)
                        Wait-Live { ![WindowsInput]::FindColor($sampleToggle,0x0A84FF).IsEmpty } "reopened pin option at row $y" | Out-Null
                    }
                } finally { Owned-Close $reopened }
            }
            $source=New-Card
            Card-Body $source
            [WindowsInput]::Press([uint16[]]@(0x50))
            $styledPin=Surface ($prefix+'Editor') 'Pinned capture'
            try {
                $client=[WindowsInput]::Bounds($styledPin,$true)
                [WindowsInput]::Move(($client.Right+30),($client.Y-30))
                $outside=$client
                $outside.Inflate(15,15)
                Start-Sleep -Milliseconds 200
                Capture ('pin-appearance-'+[int]$enabled) $styledPin -Rectangle $outside
                Click-Point $styledPin .5 .54
                [WindowsInput]::Wheel(120,$false)
                $zoom=Wait-Live {
                    $bounds=[WindowsInput]::Bounds($styledPin,$true)
                    if ($bounds.Width -gt $client.Width) { $bounds }
                } 'the second pin scale'
                [WindowsInput]::Move(($zoom.Right+30),($zoom.Y-30))
                $zoom.Inflate(15,15)
                Start-Sleep -Milliseconds 200
                Capture ('pin-appearance-zoom-'+[int]$enabled) $styledPin -Rectangle $zoom
            } finally { Owned-Close $styledPin }
        })
        for ($i=0;$i -lt 2;$i++) {
            $before=[Drawing.Bitmap]::new($screens[$i]); $after=[Drawing.Bitmap]::new($screens[$i+2])
            try {
                $center=[int]($after.Width/2)
                Check ($before.GetPixel(16,16) -ne $after.GetPixel(16,16)) 'The pin corner stays square when rounded corners are on.'
                Check ($before.GetPixel($center,12) -ne $after.GetPixel($center,12)) 'The area outside the pin shows no shadow change.'
                Check ($after.GetPixel($center,15).R -eq 190) 'The new pin border is absent.'
            } finally { $before.Dispose(); $after.Dispose() }
        }
        $screens
    } 'isolated-app'
    Case 'quick-access-keyboard-close' {
        $a=New-Card
        Card-Body $a
        [WindowsInput]::Press([uint16[]]@(0x11,0x57))
        Wait-Live { ![WindowsInput]::IsWindow($a) } 'Ctrl+W close' | Out-Null
        $b=New-Card
        Card-Body $b
        [WindowsInput]::Press([uint16[]]@(0x1B))
        Wait-Live { ![WindowsInput]::IsWindow($b) } 'Escape close' | Out-Null
        'Both captures closed on focused keyboard input.'
    } 'quick-access-keyboard-pin'
    Case 'quick-access-ocr-and-background-shortcuts' {
        $textCard=New-Card
        try {
            Card-Body $textCard
            [WindowsInput]::Press([uint16[]]@(0x4F))
            $text=Wait-Live {
                $observed=[Windows.Forms.Clipboard]::GetText()
                if ($observed -match 'WINSHOT\s+TEST\s+CAPTURE') { $observed }
            } 'fixture OCR in the clipboard'
            Card-Body $textCard
            [WindowsInput]::Press([uint16[]]@(0x42))
            $composer=Surface ($prefix+'Background') 'Background Composer'
            $path=Capture 'quick-access-background-shortcut' $composer
            [WindowsInput]::Press([uint16[]]@(0x1B))
            $temporaryEditor=Surface ($prefix+'Editor') 'WinShot X Editor'
            Owned-Close $temporaryEditor
            @{ recognizedText=$text; backgroundShortcut=$path }
        } finally { Owned-Close $textCard }
    } 'quick-access-fixture-card'
    Case 'quick-access-resize-and-save-as' {
        $temporary=New-Card
        try {
            $ellipsis=[char]0x2026
            Choose-CardAction $temporary "Resize$ellipsis"
            $resize=Surface '#32770' 'Resize image'
            $resizeEvidence=Capture 'quick-access-resize-dialog' $resize
            Owned-Close $resize
            $aux=Surface ($prefix+'Editor') 'WinShot X Editor'
            Owned-Close $aux
            Choose-CardAction $temporary "Save as$ellipsis"
            [void](Surface '#32770')
            $export=Join-Path $exports 'card-save-as.png'
            [WindowsInput]::Press([uint16[]]@(0x11,0x41))
            [WindowsInput]::Type($export)
            [WindowsInput]::Press([uint16[]]@(0x0D))
            Wait-Live { Test-Path -LiteralPath $export } 'Save as PNG' | Out-Null
            Check ('IDAT' -cin [WindowsInput]::PngChunks($export)) 'The Save as result contains no PNG image data.'
            @{ resize=$resizeEvidence; savedPng=$export }
        } finally { Owned-Close $temporary }
    } 'quick-access-fixture-card'
    Case 'quick-access-hide-and-close-stack' {
        $first=New-Card
        $second=New-Card
        Choose-CardAction $second 'Temporarily hide'
        Wait-Live { [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access').Count -eq 0 } 'the temporarily hidden stack' | Out-Null
        Check ([WindowsInput]::IsWindow($first) -and [WindowsInput]::IsWindow($second)) 'Temporarily hide destroyed a card.'
        $newest=New-Card
        $count=Wait-Live {
            $shown=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access')).Count
            if ($shown -ge 3) { $shown }
        } 'the reappearing Quick Access stack'
        $evidence=Capture 'quick-access-stack-restored' $newest
        Choose-CardAction $newest 'Close all'
        Wait-Live { ![WindowsInput]::IsWindow($first) -and ![WindowsInput]::IsWindow($second) -and ![WindowsInput]::IsWindow($newest) } 'Close all to remove each card' | Out-Null
        $label='Restore recently closed capture'
        $restore={
            $nativeHost=[WindowsInput]::NativeHost()
            Check ([WindowsInput]::PostTrayContextCallback($nativeHost)) 'Could not open the eval tray menu.'
            $popup=Menu $hostProcess.Id
            try {
                $index=[Array]::IndexOf([WindowsInput]::MenuRows($popup),$label)
                Check ($index -ge 0) 'The tray menu is missing Restore recently closed capture.'
                [WindowsInput]::ChooseMenuRow($popup,$index)
                Surface ($prefix+'CaptureCard') 'Quick Access'
            } finally {
                if ([WindowsInput]::IsPresented($popup)) { [WindowsInput]::Press([uint16[]]@(0x1B)) }
            }
        }
        $restored=& $restore
        Choose-CardAction $restored 'Rotate right'
        Card-Body $restored
        [WindowsInput]::Press([uint16[]]@(0x1B))
        Wait-Live { ![WindowsInput]::IsWindow($restored) } 'Escape to dismiss the single capture' | Out-Null
        $restored=& $restore
        try {
            $file=New-CardFile $restored
            $bitmap=[Drawing.Bitmap]::new($file.FullName)
            try {
                Check ($bitmap.Width -eq ($sample.Height+1) -and $bitmap.Height -eq ($sample.Width+1)) 'Restore lost the changes to the most recently closed card.'
            } finally { $bitmap.Dispose() }
            @{ unhiddenCount=$count; screenshot=$evidence; restoredEditedCapture=(Capture 'quick-access-recently-closed' $restored) }
        } finally { Owned-Close $restored }
    } 'quick-access-fixture-card'
    Case 'quick-access-menu-edit-and-discard' {
        if ($pin) { Owned-Close $pin }
        $edited=New-Card
        try {
            Choose-CardAction $edited "Open Annotate tool`tCtrl+E"
            $window=Surface ($prefix+'Editor') 'WinShot X Editor'
            $shot=Capture 'quick-access-menu-open-editor' $window
            Owned-Close $window
            Choose-CardAction $edited 'Move to Recycle Bin'
            Wait-Live { ![WindowsInput]::IsWindow($edited) } 'discard the unsaved capture' | Out-Null
            $initialEditors=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'Editor','WinShot X Editor'))
            $initialCards=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access'))
            $initialFiles=@(Get-ChildItem -LiteralPath $exports -File | Select-Object -ExpandProperty Name)
            Open-Selector 'winshot://capture-area?then=annotate'
            [WindowsInput]::Drag($sample.X,$sample.Y,($sample.Right-1),($sample.Bottom-1))
            $direct=Wait-Live {
                [WindowsInput]::Windows($hostProcess.Id,$prefix+'Editor','WinShot X Editor') |
                    Where-Object { $_ -notin $initialEditors } | Select-Object -First 1
            } 'Annotate directly from the captured region'
            try {
                Check (@([WindowsInput]::Windows($hostProcess.Id,$prefix+'Editor','WinShot X Editor') |
                    Where-Object { $_ -notin $initialEditors }).Count -eq 1) 'Direct capture opened multiple editors.'
                Check (@([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access') |
                    Where-Object { $_ -notin $initialCards }).Count -eq 0) 'Direct capture opened a Quick Access card.'
                Check (@(Get-ChildItem -LiteralPath $exports -File | Where-Object Name -notin $initialFiles).Count -eq 0) 'Direct capture wrote an intermediate export.'
                Focus-Surface $direct
                [WindowsInput]::Press([uint16[]]@(0x11,0x53))
                $saveDialog=Wait-Live {
                    [WindowsInput]::Windows($hostProcess.Id,'#32770',$null) |
                        Where-Object { [WindowsInput]::GetWindow($_,4) -eq $direct -and
                            [WindowsInput]::VisibleChild($_,'Edit') -ne [IntPtr]::Zero } | Select-Object -First 1
                } 'the direct Annotate export dialog'
                $directExport=Join-Path $work 'direct-capture-proof.png'
                try {
                    Focus-Surface $saveDialog
                    [WindowsInput]::Press([uint16[]]@(0x11,0x41))
                    [WindowsInput]::Type($directExport)
                    [WindowsInput]::Press([uint16[]]@(0x0D))
                    Wait-Live { Test-Path -LiteralPath $directExport } 'export from the sole Annotate window' | Out-Null
                    Check ([WindowsInput]::SameImagePixels($sourceImage,$directExport)) 'The direct Annotate export differs from the fixture.'
                } finally { Owned-Close $saveDialog }
            } finally { Owned-Close $direct }
            @{ editor=$shot; discard='Unsaved card closed'; directCapture=@{ editorCount=1; intermediateExports=0; exactPixels=$true; export=$directExport } }
        } finally { Owned-Close $edited }
    } 'quick-access-fixture-card'
    Case 'quick-access-save-all-folder-dialog' {
        $current=New-Card
        try {
            Choose-CardAction $current ('Save all'+[char]0x2026)
            $dialog=Surface '#32770'
            try { Capture 'quick-access-save-all-folder' $dialog }
            finally { Owned-Close $dialog }
        } finally { Owned-Close $current }
    } 'quick-access-fixture-card'
    Case 'color-picker' {
        Open-Selector 'color'
        [WindowsInput]::Click(($sample.X+42),($sample.Y+270),$false)
        $colorCard=Surface ($prefix+'CaptureCard') 'Screen color'
        $file=Capture 'color-picker' $colorCard
        Write-Comparison 'color-picker' 'color-picker-results.png' $file
        $values=@()
        $outer=[WindowsInput]::Bounds($colorCard,$true)
        $dpi=[WindowsInput]::GetDpiForWindow($colorCard)
        $scale=$dpi/96
        $margin=($outer.Width-440*$scale)/2
        try {
            foreach ($y in @(72,113,154,195)) {
                $sequence=[WindowsInput]::GetClipboardSequenceNumber()
                [WindowsInput]::Click(($outer.X+[int]($margin+250*$scale)),($outer.Y+[int]($margin+$y*$scale)),$false)
                $values += Wait-Live {
                    if ([WindowsInput]::GetClipboardSequenceNumber() -ne $sequence) { Clipboard-Text }
                } "the clipboard update for color row $y"
            }
        } finally { Owned-Close $colorCard }
        $expectedColors=@('#4682B4','rgb(70, 130, 180)','hsl(207, 44%, 49%)','cmyk(61%, 28%, 0%, 29%)')
        Check (($values -join '|') -ceq ($expectedColors -join '|')) ('Color formats: '+($values -join ' | '))
        @{ screenshot=$file; clipboardRows=$values }
    } 'isolated-app'
    Case 'color-live-grid-and-swatch' {
        $tile=[Windows.Forms.PictureBox]::new()
        $tile.SetBounds(($sample.X+35),($sample.Y+260),65,65)
        $bitmap=[Drawing.Bitmap]::new(65,65)
        $draw=[Drawing.Graphics]::FromImage($bitmap)
        try { $draw.Clear([Drawing.Color]::Navy) } finally { $draw.Dispose() }
        $colors=@(0x46A19A,0xF4A261,0x87CEFA,0xCC3366,0x5C9155)
        $offsets=@(@(0,0),@(-1,0),@(1,0),@(0,-1),@(0,1))
        for ($i=0;$i -lt $colors.Count;$i++) {
            $bitmap.SetPixel((32+$offsets[$i][0]),(32+$offsets[$i][1]),[Drawing.Color]::FromArgb(($colors[$i] -bor [int]0xff000000)))
        }
        $tile.Image=$bitmap
        $fixture.Controls.Add($tile)
        $fixture.Refresh()
        $x=$fixture.Left+$tile.Left+32; $y=$fixture.Top+$tile.Top+32
        $cardColor=$null
        try {
            Open-Selector 'color'
            [WindowsInput]::SetKey(0x11,$true)
            [WindowsInput]::Move($x,$y)
            Wait-Live {
                $pixel=[Drawing.Rectangle]::new(($x+84),($y+112),1,1)
                ![WindowsInput]::FindColor($pixel,$colors[0]).IsEmpty
            } 'the exact pixel at the loupe center' | Out-Null
            $crop=[Drawing.Rectangle]::new(($x-82),($y-32),244,239)
            for ($i=0;$i -lt $colors.Count;$i++) {
                $sampleX=$x+84+8*$offsets[$i][0]; $sampleY=$y+112+8*$offsets[$i][1]
                $pixel=[Drawing.Rectangle]::new($sampleX,$sampleY,1,1)
                Check (![WindowsInput]::FindColor($pixel,$colors[$i]).IsEmpty) "Loupe cell $i differs from the fixture pixel."
            }
            $swatch=[Drawing.Rectangle]::new(($x+37),($y+184),3,3)
            Check (![WindowsInput]::FindColor($swatch,$colors[0]).IsEmpty) 'The color swatch differs from the loupe center.'
            $loupe=Capture 'color-grid-crosshair-and-swatch' $fixture.Handle -Rectangle $crop
            [WindowsInput]::SetKey(0x11,$false)
            $bitmap.SetPixel(32,32,[Drawing.Color]::FromArgb(230,120,56))
            $tile.Refresh()
            [WindowsInput]::Click($x,$y,$false)
            $cardColor=Surface ($prefix+'CaptureCard') 'Screen color'
            Wait-Live { (Clipboard-Text) -eq '#E67838' } 'the current desktop pixel after it changes behind the picker' | Out-Null
            @{ screenshot=$loupe; gridColors=@($colors | ForEach-Object { '{0:X6}' -f $_ })
               liveSample='#E67838'; result=(Capture 'color-live-sample' $cardColor); displays=[Windows.Forms.Screen]::AllScreens.Count }
        } finally {
            [WindowsInput]::SetKey(0x11,$false)
            if ($cardColor) { Owned-Close $cardColor }
            if ([WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count) {
                [WindowsInput]::Press([uint16[]]@(0x1B))
            }
            $fixture.Controls.Remove($tile); $tile.Dispose(); $bitmap.Dispose()
        }
    } 'isolated-app'
    Case 'color-sample-each-connected-display' {
        $screens=[Windows.Forms.Screen]::AllScreens
        if ($screens.Count -lt 2) { Block "Windows reports $($screens.Count) connected display. Cross-monitor sampling needs two." }
        $checked=@(for ($i=0;$i -lt $screens.Count;$i++) {
            $display=$screens[$i]
            $bounds=$display.WorkingArea
            $tile=[Windows.Forms.Form]::new()
            $tile.FormBorderStyle='None'; $tile.StartPosition='Manual'; $tile.ShowInTaskbar=$false; $tile.TopMost=$true
            $tile.Bounds=[Drawing.Rectangle]::new(($bounds.X+90),($bounds.Y+90),160,120)
            $tile.BackColor=[Drawing.Color]::FromArgb(255,(40+$i%180),95,150)
            $expected='#{0:X6}' -f ($tile.BackColor.ToArgb() -band 0xffffff)
            $cardColor=$null
            try {
                $tile.Show()
                [Windows.Forms.Application]::DoEvents()
                Open-Selector 'color'
                [WindowsInput]::Click(($tile.Left+80),($tile.Top+60),$false)
                $cardColor=Surface ($prefix+'CaptureCard') 'Screen color'
                Wait-Live { (Clipboard-Text) -ceq $expected } 'the expected desktop color on the connected display' | Out-Null
                @{ display=$display.DeviceName; expected=$expected; screenshot=(Capture "color-display-$i" $cardColor) }
            } finally {
                if ($cardColor) { Owned-Close $cardColor }
                $tile.Dispose()
            }
        })
        $checked
    } 'isolated-app'
    Case 'ocr-region-controlled-text-and-empty' {
        $target=[Windows.Forms.PictureBox]::new()
        $target.SetBounds(110,120,620,200)
        $page=[Drawing.Bitmap]::new(620,200)
        $font=[Drawing.Font]::new('Segoe UI',46,[Drawing.FontStyle]::Regular,[Drawing.GraphicsUnit]::Pixel)
        $paint=[Drawing.Graphics]::FromImage($page)
        try {
            $paint.Clear([Drawing.Color]::White)
            $paint.DrawString('WINSHOT LOCAL TEXT',$font,[Drawing.Brushes]::Black,22,24)
        } finally { $paint.Dispose(); $font.Dispose() }
        $target.Image=$page
        $fixture.Controls.Add($target)
        try {
            $fixture.Refresh()
            $region=[Drawing.Rectangle]::new(($fixture.Left+$target.Left),($fixture.Top+$target.Top),620,108)
            $fixtureShot=Capture 'ocr-controlled-screen-target' $fixture.Handle -Rectangle $region
            Open-Selector 'ocr'
            $sequence=[WindowsInput]::GetClipboardSequenceNumber()
            [WindowsInput]::Drag($region.Left,$region.Top,($region.Right-1),($region.Bottom-1))
            $text=Wait-Live {
                if ([WindowsInput]::GetClipboardSequenceNumber() -ne $sequence) { Clipboard-Text }
            } 'the locally recognized region text'
            Check ($text -ceq 'WINSHOT LOCAL TEXT') "OCR returned unexpected text '$text'."
            $feedback=Wait-Notification 'Copied recognized text to the clipboard.' 'ocr-copied-feedback'
            $sequence=[WindowsInput]::GetClipboardSequenceNumber()
            Open-Selector 'ocr'
            [WindowsInput]::Drag(($region.X+10),($region.Y+123),($region.X+300),($region.Y+186))
            Wait-Live { [WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count -eq 0 } 'the blank selection to complete' | Out-Null
            Start-Sleep -Milliseconds 750
            Check ([WindowsInput]::GetClipboardSequenceNumber() -eq $sequence) 'The blank selection overwrote the clipboard.'
            $blankFeedback=Wait-Notification 'No text or QR code found in the selection.' 'ocr-blank-feedback'
            @{ blankFeedback=$blankFeedback; text=$text; feedback=$feedback; source=$fixtureShot; clipboardUnchangedAfterBlank=$true }
        } finally {
            $fixture.Controls.Remove($target); $target.Dispose(); $page.Dispose()
        }
    } 'isolated-app'
    Case 'ocr-qr-fast-deep-and-explicit-link' {
        $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
        $panel=[Windows.Forms.PictureBox]::new()
        $panel.SetBounds(($sample.X+22),($sample.Top+21),232,232)
        $fixture.Controls.Add($panel)
        $listener.Start()
        $prior=@([WindowsInput]::Windows(0,$null,$null) | Where-Object { [WindowsInput]::IsPresented($_) })
        $pageTitle='WinShot X Round 17 loopback proof'
        $url="http://127.0.0.1:$($listener.LocalEndpoint.Port)/winshot-round17"
        try {
            $resultsQr=@(foreach ($deep in @($false,$true)) {
                $name=if ($deep) {'qr-deep'} else {'qr-fast'}
                $shade=if ($deep) {'fc=0x909090:bc=0xf6f6f6'} else {'fc=black:bc=white'}
                $png=Join-Path $work ($name+'.png')
                Push-Location -LiteralPath $work
                try {
                    [IO.File]::WriteAllText((Join-Path $work 'qr-url.txt'),$url)
                    & ffmpeg -v error -nostdin -y -f lavfi -i "qrencodesrc=textfile=qr-url.txt:q=184:Q=232:$shade" -frames:v 1 -update 1 $png
                    Check ($LASTEXITCODE -eq 0) 'Could not generate a QR test fixture.'
                } finally { Pop-Location }
                $panel.Image=[Drawing.Bitmap]::new($png); $panel.Refresh()
                try {
                    Open-Selector 'ocr'
                    $before=[WindowsInput]::GetClipboardSequenceNumber()
                    [WindowsInput]::Drag(($fixture.Left+$panel.Left),($fixture.Top+$panel.Top),
                        ($fixture.Left+$panel.Right-1),($fixture.Top+$panel.Bottom-1))
                    $popup=Menu $hostProcess.Id
                    $clipboardValue=Wait-Live {
                        if ([WindowsInput]::GetClipboardSequenceNumber() -ne $before) { Clipboard-Text }
                    } 'the QR clipboard result'
                    Check ($clipboardValue -ceq $url) 'The QR payload was missing, duplicated or mixed with spurious text.'
                    Check (!$listener.Pending()) 'The app opened a link before explicit input.'
                    $shot=Capture "$name-link-menu" $popup
                    if (!$deep) {
                        [WindowsInput]::Press([uint16[]]@(0x1B))
                        Wait-Live { ![WindowsInput]::IsPresented($popup) } 'Escape to dismiss the link menu' | Out-Null
                        Check (!$listener.Pending()) 'Dismissing the QR result opened the link.'
                    } else {
                        Choose-MenuLabel $popup $url
                        Wait-Live { $listener.Pending() } 'an HTTP request after clicking Open' 20000 | Out-Null
                        $client=$listener.AcceptTcpClient()
                        try {
                            $client.ReceiveTimeout=4000
                            $socket=$client.GetStream()
                            $reader=[IO.StreamReader]::new($socket)
                            $request=$reader.ReadLine()
                            Check ($request -match '^GET /winshot-round17 HTTP/') 'The browser opened a different path.'
                            $body="<html><title>$pageTitle</title><p>$pageTitle</p></html>"
                            $response="HTTP/1.1 200 OK`r`nContent-Type: text/html`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n$body"
                            $bytes=[Text.Encoding]::ASCII.GetBytes($response)
                            $socket.Write($bytes,0,$bytes.Length)
                        } finally { $client.Dispose() }
                        $browser=Wait-Live {
                            $top=[WindowsInput]::GetForegroundWindow()
                            if ([WindowsInput]::Title($top) -like "*$pageTitle*") { return $top }
                        } 'the local proof page title' 8000
                        if ($browser -notin $prior) { Owned-Close $browser }
                        else { [WindowsInput]::Press([uint16[]]@(0x11,0x57)) }
                    }
                    @{ fixture=$png; screenshot=$shot; payload=$clipboardValue; adaptive=$deep; explicitOpen=$deep }
                } finally {
                    if ([WindowsInput]::Windows($hostProcess.Id,'#32768',$null).Count) { [WindowsInput]::Press([uint16[]]@(0x1B)) }
                    if ($panel.Image) { $panel.Image.Dispose(); $panel.Image=$null }
                }
            })
            $resultsQr
        } finally {
            $listener.Stop()
            $fixture.Controls.Remove($panel); $panel.Dispose()
        }
    } 'isolated-app'
    Case 'ocr-editor-select-word-span-and-all' {
        $source=Join-Path $work 'Text selection fixture.png'
        $img=[Drawing.Bitmap]::new(640,180)
        $draw=[Drawing.Graphics]::FromImage($img)
        $font=[Drawing.Font]::new('Consolas',31,[Drawing.FontStyle]::Regular,[Drawing.GraphicsUnit]::Pixel)
        try {
            $draw.Clear([Drawing.Color]::FromArgb(252,244,216))
            $draw.DrawString('ALPHA BETA GAMMA',$font,[Drawing.Brushes]::Black,40,40)
            $draw.DrawString('DELTA EPSILON',$font,[Drawing.Brushes]::Black,40,97)
            $img.Save($source,[Drawing.Imaging.ImageFormat]::Png)
        } finally { $font.Dispose(); $draw.Dispose(); $img.Dispose() }
        $p=Start-Native ('--edit "'+$source+'"')
        $editor=Surface ($prefix+'Editor') 'WinShot X Editor' $p.Id
        try {
            Focus-Surface $editor
            $box=Wait-Live {
                $r=[WindowsInput]::FindColor([WindowsInput]::Bounds($editor,$true),0xFCF4D8)
                if (!$r.IsEmpty) { $r }
            } 'the text image on the editor canvas'
            [WindowsInput]::Press([uint16[]]@(0x10,0x56))
            Start-Sleep -Milliseconds 450
            $x=$box.X+[int](74*$box.Width/640); $y=$box.Y+[int](55*$box.Height/180)
            [WindowsInput]::Click($x,$y,$false)
            [WindowsInput]::Press([uint16[]]@(0x11,0x43))
            Wait-Live { (Clipboard-Text) -ceq 'ALPHA' } 'the clicked OCR word' | Out-Null
            [WindowsInput]::Press([uint16[]]@(0x10,0x27))
            [WindowsInput]::Press([uint16[]]@(0x11,0x43))
            Wait-Live { (Clipboard-Text) -ceq 'ALPHA BETA' } 'the keyboard-extended OCR span' | Out-Null
            $span=Capture 'ocr-editor-selected-span' $editor -Client
            [WindowsInput]::Press([uint16[]]@(0x11,0x41))
            [WindowsInput]::Press([uint16[]]@(0x11,0x43))
            $all=Wait-Live {
                $value=Clipboard-Text
                if (($value -replace '\r','') -ceq "ALPHA BETA GAMMA`nDELTA EPSILON") { $value }
            } 'the full OCR selection in reading order'
            @{ word='ALPHA'; span='ALPHA BETA'; all=$all; screenshot=$span }
        } finally { Owned-Close $editor }
    } 'isolated-app'
    Case 'color-history-and-cancel' {
        $palette=@('1E3348','234768','2A6190','1E847F','238448','A09028','A56332','A54468','7747A3')
        $swatches=@(for ($i=0;$i -lt $palette.Count;$i++) {
            $panel=[Windows.Forms.Panel]::new()
            $panel.SetBounds(($sample.X+35*$i),($sample.Bottom+36),28,28)
            $panel.BackColor=[Drawing.ColorTranslator]::FromHtml('#'+$palette[$i])
            $fixture.Controls.Add($panel)
            $panel
        })
        $colorWindow=[IntPtr]::Zero
        try {
            foreach ($index in @(0,1,2,3,4,5,6,7,8,3)) {
                if ([WindowsInput]::IsWindow($colorWindow)) { Owned-Close $colorWindow }
                Open-Selector 'color'
                $tile=$swatches[$index]
                [WindowsInput]::Click(($fixture.Left+$tile.Left+10),($fixture.Top+$tile.Top+10),$false)
                $colorWindow=Surface ($prefix+'CaptureCard') 'Screen color'
                $expected='#'+$palette[$index]
                Wait-Live { (Clipboard-Text) -match [regex]::Escape($expected) } "picked color $expected" | Out-Null
            }
            $dpi=[WindowsInput]::GetDpiForWindow($colorWindow)
            $bounds=[WindowsInput]::Bounds($colorWindow,$true)
            $scale=$dpi/96
            $inset=($bounds.Width-440*$scale)/2
            Wait-Live {
                $pt=[Drawing.Rectangle]::new(($bounds.X+[int]($inset+104*$scale)),($bounds.Y+[int]($inset+18*$scale)),8,8)
                ![WindowsInput]::FindColor($pt,0x1E847F).IsEmpty
            } 'the first recent-color swatch to finish drawing' | Out-Null
            $history=@(foreach ($index in 0..7) {
                Start-Sleep -Milliseconds ([WindowsInput]::GetDoubleClickTime()+40)
                $sequence=[WindowsInput]::GetClipboardSequenceNumber()
                [WindowsInput]::Click(($bounds.X+[int]($inset+(107+29*$index)*$scale)),($bounds.Y+[int]($inset+21*$scale)),$false)
                Wait-Live {
                    if ([WindowsInput]::GetClipboardSequenceNumber() -ne $sequence) {
                        $value=Clipboard-Text
                        if ($value -match '#[0-9A-F]{6}') { $Matches[0].Substring(1).ToUpperInvariant() }
                    }
                } "the recent color in slot $($index+1)"
            })
            $expected=@(3,8,7,6,5,4,2,1) | ForEach-Object { $palette[$_] }
            Check (($history -join ',') -eq ($expected -join ',')) 'Recent colors did not move the duplicate to the front and retain exactly eight different samples in order.'
            $screenshot=Capture 'color-history' $colorWindow
            Owned-Close $colorWindow
            [Windows.Forms.Clipboard]::SetText('cancel keeps this clipboard text')
            Open-Selector 'color'
            [WindowsInput]::Press([uint16[]]@(0x1B))
            Wait-Live { ![WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count } 'the canceled color selector to close' | Out-Null
            Wait-Live { (Clipboard-Text) -eq 'cancel keeps this clipboard text' } 'the original clipboard text after canceling' | Out-Null
            Check (![WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Screen color').Count) 'Canceling the eyedropper opened a results card.'
            @{ recentColors=$history; clipboardPreservedOnCancel=$true; screenshot=$screenshot }
        } finally {
            if ([WindowsInput]::IsWindow($colorWindow)) { Owned-Close $colorWindow }
            foreach ($tile in $swatches) { $fixture.Controls.Remove($tile); $tile.Dispose() }
        }
    } 'isolated-app'
    Case 'recording-hud-ratios' {
        Open-Selector 'record'
        [WindowsInput]::Drag($sample.X,$sample.Y,$sample.Right,$sample.Bottom)
        Start-Sleep -Milliseconds 350
        [WindowsInput]::Press([uint16[]]@(0x0D))
        $script:hud=Surface ($prefix+'Recorder')
        $path=Capture 'recording-hud' $hud
        Write-Comparison 'recording-hud' 'recording-hud-100.png' $path
        $r=[WindowsInput]::Bounds($hud,$true)
        $dpi=[WindowsInput]::GetDpiForWindow($hud)
        $scale=$dpi/96
        $margin=($r.Width-456*$scale)/2
        [WindowsInput]::Click(($r.X+[int]($margin+162*$scale)),($r.Y+[int]($margin+27*$scale)),$false)
        $popup=Menu $hostProcess.Id
        $ratios=Menu-Equals $popup @('Freeform','1:1','5:4','4:3','7:5','3:2','16:10','16:9','1.85:1','2.35:1','4:5','3:4','2:3','9:16')
        [WindowsInput]::ChooseMenuRow($popup,7)
        Start-Sleep -Milliseconds 240
        $after=Capture 'recording-hud-16x9' $hud
        Different $path $after 'Recording aspect selection'
        @{ before=$path; after=$after; rows=$ratios }
    } 'isolated-app'
    Case 'recording-hud-input-toggles' {
        $r=[WindowsInput]::Bounds($hud,$true)
        $scale=[WindowsInput]::GetDpiForWindow($hud)/96
        $margin=($r.Width-456*$scale)/2
        $files=@()
        for ($i=0;$i -lt 5;$i++) {
            $before=Capture ("recording-toggle-$i-off") $hud
            $x=$r.X+[int]($margin+(233+48*$i)*$scale)
            $y=$r.Y+[int]($margin+28*$scale)
            [WindowsInput]::Click($x,$y,$false)
            Start-Sleep -Milliseconds 140
            $after=Capture ("recording-toggle-$i-on") $hud
            Different $before $after "Recording input toggle $i"
            [WindowsInput]::Click($x,$y,$false)
            Start-Sleep -Milliseconds 120
            $files+=@($before,$after)
        }
        $files
    } 'recording-hud-ratios'
    foreach ($pending in @([WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null)) + @([WindowsInput]::Windows($hostProcess.Id,$prefix+'Recorder',$null))) {
        [void][WindowsInput]::SetForegroundWindow($pending)
        [WindowsInput]::Press([uint16[]]@(0x1B))
        Start-Sleep -Milliseconds 175
    }
    Case 'history-search' {
        Invoke-Action 'history'
        $window=Surface ($prefix+'History')
        Focus-Surface $window
        Start-Sleep -Milliseconds 380
        $path=Capture 'history' $window
        Write-Comparison 'history' 'history.png' $path
        [WindowsInput]::Press([uint16[]]@(0x11,0x46))
        [WindowsInput]::Type('impossible-winshot-search-098765')
        Start-Sleep -Milliseconds 160
        $filtered=Capture 'history-search' $window
        Different $path $filtered 'History search'
        Owned-Close $window
        @($path,$filtered)
    } 'quick-access-keyboard-save'
    Case 'history-filters-and-bulk-actions' {
        Invoke-Action 'history'
        $window=Surface ($prefix+'History')
        try {
            $bounds=[WindowsInput]::Bounds($window,$true)
            $baseline=Capture 'history-filter-all' $window
            $x=[int]([Math]::Min(($bounds.Width-394)/2,$bounds.Width-676)+52+106+88+38)
            [WindowsInput]::Click(($bounds.X+$x),($bounds.Y+27),$false)
            Start-Sleep -Milliseconds 180
            $filtered=Capture 'history-filter-video' $window
            Different $baseline $filtered 'Video history filter'
            [WindowsInput]::Click(($bounds.X+[int]([Math]::Min(($bounds.Width-394)/2,$bounds.Width-676)+25)),($bounds.Y+27),$false)
            [WindowsInput]::Click(($bounds.X+64),($bounds.Y+79),$false)
            [WindowsInput]::Press([uint16[]]@(0x11,0x41))
            Start-Sleep -Milliseconds 180
            $bulk=Capture 'history-select-all' $window
            [WindowsInput]::Press([uint16[]]@(0x11,0x43))
            $paths=Wait-Live { [Windows.Forms.Clipboard]::GetFileDropList() | Where-Object { $_.StartsWith($exports,[StringComparison]::OrdinalIgnoreCase) } } 'selected captures as clipboard files'
            @{ filter=$filtered; bulk=$bulk; clipboardFiles=@($paths) }
        } finally { Owned-Close $window }
    } 'quick-access-keyboard-save'
    Case 'history-large-library-layout-preview-and-selection' {
        $folder=(New-Item -ItemType Directory -Force (Join-Path $work 'history-large')).FullName
        $paths=@(foreach ($i in 0..95) {
            $path=Join-Path $folder ('Library {0:D3}.png' -f $i)
            $bitmap=[Drawing.Bitmap]::new(180,90)
            try {
                $image=[Drawing.Graphics]::FromImage($bitmap)
                try {
                    $image.Clear($(if ($i%2) { [Drawing.Color]::Magenta } else { [Drawing.Color]::Lime }))
                    $image.FillRectangle([Drawing.Brushes]::Navy,0,0,27,41)
                } finally { $image.Dispose() }
                $bitmap.Save($path,[Drawing.Imaging.ImageFormat]::Png)
            } finally { $bitmap.Dispose() }
            $path
        })
        Set-HistoryFixture $paths
        $window=$null
        try {
            $clock=[Diagnostics.Stopwatch]::StartNew()
            Invoke-Action 'history'
            $window=Surface ($prefix+'History')
            Focus-Surface $window
            $bounds=[WindowsInput]::Bounds($window,$true)
            [WindowsInput]::Click(($bounds.Right-278),($bounds.Bottom-25),$false)
            [WindowsInput]::Click(($bounds.Right-185),($bounds.Bottom-25),$false)
            $controlMs=$clock.ElapsedMilliseconds
            Check ($controlMs -lt 3500) "The large library took ${controlMs}ms to open and respond to controls."
            $list=Capture 'history-library-list' $window
            [WindowsInput]::Click(($bounds.X+110),($bounds.Y+135),$false)
            $preview=[Drawing.Rectangle]::new(($bounds.Right-274),($bounds.Top+123),248,217)
            Wait-Live { ![WindowsInput]::FindColor($preview,0x00FF00).IsEmpty } 'the selected first image in the preview pane' | Out-Null
            $first=Capture 'history-preview-first' $window
            [WindowsInput]::Press([uint16[]]@(0x28))
            Wait-Live { ![WindowsInput]::FindColor($preview,0xFF00FF).IsEmpty } 'the keyboard-selected second image in the preview pane' | Out-Null
            $second=Capture 'history-preview-next' $window
            Different $first $second 'History keyboard focus and preview'
            Start-Sleep -Milliseconds ([WindowsInput]::GetDoubleClickTime())
            [WindowsInput]::Click(($bounds.X+110),($bounds.Y+135),$false)
            [WindowsInput]::HoldModifierAndPress(0xA0,0x28)
            Start-Sleep -Milliseconds 150
            $range=Capture 'history-range-selection' $window
            [WindowsInput]::ModifiedClick(($bounds.X+112),($bounds.Y+320),0x11)
            Start-Sleep -Milliseconds 150
            $selection=Capture 'history-range-and-additive' $window
            [WindowsInput]::Press([uint16[]]@(0x11,0x43))
            $copied=@(Wait-Live {
                $files=@([Windows.Forms.Clipboard]::GetFileDropList() | Where-Object {
                    $_.StartsWith($folder,[StringComparison]::OrdinalIgnoreCase)
                })
                if ($files.Count) { $files }
            } 'the selected History files on the clipboard')
            Check ((@($copied | Sort-Object) -join '|') -eq (@($paths[0,1,3]) -join '|')) "Range and additive selection chose the wrong records: $($copied -join ', '). Range: $range. Additive: $selection."
            [WindowsInput]::Press([uint16[]]@(0x2E))
            $confirm=Surface '#32770' 'Delete captures'
            Click-Point ([WindowsInput]::GetDlgItem($confirm,6)) .5 .5
            Wait-Live {
                $saved=@(Get-Content -LiteralPath (Join-Path $workLocal 'NativeHistory.txt'))
                $saved.Count -eq 93
            } 'the History index to contain the 93 unaffected captures' | Out-Null
            foreach ($path in $paths) {
                Check ((Test-Path -LiteralPath $path) -eq ($path -notin $copied)) "Unexpected delete result for $path"
            }
            [WindowsInput]::Press([uint16[]]@(0x11,0x46))
            [WindowsInput]::Type('Library 095')
            [WindowsInput]::Click(($bounds.X+111),($bounds.Y+135),$false)
            Wait-Live { ![WindowsInput]::FindColor($preview,0xFF00FF).IsEmpty } 'the record from beyond the old cap' | Out-Null
            $last=Capture 'history-last-of-96' $window
            [WindowsInput]::Press([uint16[]]@(0x11,0x46))
            [WindowsInput]::Press([uint16[]]@(0x11,0x41))
            [WindowsInput]::Type('no fixture fits this search')
            Wait-HistoryEmpty $window 286
            $empty=Capture 'history-no-search-results' $window
            Different $empty $last 'History no search results'
            [WindowsInput]::Press([uint16[]]@(0x24))
            [WindowsInput]::Press([uint16[]]@(0x10,0x23))
            [WindowsInput]::Press([uint16[]]@(0x2E))
            [WindowsInput]::Click(($bounds.Right-278),($bounds.Bottom-25),$false)
            [WindowsInput]::Click(($bounds.Right-185),($bounds.Bottom-25),$false)
            $third=[Drawing.Rectangle]::new(($bounds.Left+595),($bounds.Top+130),180,130)
            Wait-Live { ![WindowsInput]::FindColor($third,0xFF00FF).IsEmpty } 'the third thumbnail in the wide grid' | Out-Null
            $wide=Capture 'history-library-grid-wide' $window
            $outer=[WindowsInput]::Bounds($window,$false)
            Check ([WindowsInput]::Resize($window,780,$outer.Height)) 'Could not resize the live History window.'
            Wait-Live { [WindowsInput]::Bounds($window,$false).Width -eq 780 } 'resized History layout' | Out-Null
            Wait-Live { [WindowsInput]::FindColor($third,0xFF00FF).IsEmpty } 'the third thumbnail to move off the first row' | Out-Null
            $narrow=Capture 'history-library-grid-narrow' $window
            [void][WindowsInput]::Resize($window,$outer.Width,$outer.Height)
            @{ initialCount=96; remainingCount=93; controlsReadyMs=$controlMs; first=$first; second=$second
               selection=$selection; last=$last; noMatches=$empty; list=$list; wideGrid=$wide; narrowGrid=$narrow
               deleted=@($copied | Sort-Object) }
        } finally {
            if ($window) { Owned-Close $window }
            Restore-HistoryFixture
            $shell=New-Object -ComObject Shell.Application
            foreach ($item in $shell.NameSpace(10).Items()) {
                if ($item.ExtendedProperty('System.Recycle.DeletedFrom') -eq $folder) {
                    $item.InvokeVerb('undelete')
                }
            }
        }
    } 'isolated-app'
    Case 'history-item-actions-and-recent-tray' {
        $folder=(New-Item -ItemType Directory -Force (Join-Path $work 'history-actions')).FullName
        $source=Join-Path $folder 'Action capture.png'
        $collision=Join-Path $folder 'Renamed.png'
        $renamed=Join-Path $folder 'Renamed (2).png'
        $missing=Join-Path $folder 'Missing fixture.png'
        $img=[Drawing.Bitmap]::new(184,96)
        try {
            $g=[Drawing.Graphics]::FromImage($img)
            try { $g.Clear([Drawing.Color]::White); $g.FillRectangle([Drawing.Brushes]::Red,0,0,25,20) }
            finally { $g.Dispose() }
            $img.Save($source,[Drawing.Imaging.ImageFormat]::Png)
        } finally { $img.Dispose() }
        [IO.File]::Copy($source,$collision)
        Set-HistoryFixture @($source,$missing,$collision)
        $window=$null
        try {
            Invoke-Action 'history'
            $window=Surface ($prefix+'History')
            Focus-Surface $window
            Start-Sleep -Milliseconds 350
            Choose-HistoryAction $window 'Rotate right'
            Wait-Live {
                try {
                    $image=[Drawing.Bitmap]::new($source)
                    try { $image.Width -eq 96 -and $image.Height -eq 184 -and $image.GetPixel(95,0).R -eq 255 }
                    finally { $image.Dispose() }
                } catch { $false }
            } 'the selected PNG rotated on disk' | Out-Null
            Choose-HistoryAction $window ('Rename'+[char]0x2026)
            $dialog=Surface '#32770' 'Rename capture'
            $edit=[WindowsInput]::GetDlgItem($dialog,1017)
            Click-Point $edit .5 .5
            [WindowsInput]::Press([uint16[]]@(0x24))
            [WindowsInput]::Press([uint16[]]@(0x10,0x23))
            [WindowsInput]::Type('Renamed')
            Click-Point ([WindowsInput]::GetDlgItem($dialog,1)) .5 .5
            Wait-Live { (Test-Path -LiteralPath $renamed) -and !(Test-Path -LiteralPath $source) } 'the collision-safe rename' | Out-Null
            Check ([IO.File]::Exists($collision)) 'The rename overwrote the existing target.'
            Check ((Get-Content -LiteralPath (Join-Path $workLocal 'NativeHistory.txt') -TotalCount 1) -eq $renamed) 'History did not update the original index entry.'
            Choose-HistoryAction $window 'Copy'
            $pixels=Wait-Live {
                $clipboardImage=Clipboard-Image
                if (!$clipboardImage) { return }
                try { if ($clipboardImage.Width -eq 96 -and $clipboardImage.Height -eq 184) { '96x184' } }
                finally { $clipboardImage.Dispose() }
            } 'the renamed capture as clipboard pixels'
            $oldCards=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access'))
            Choose-HistoryAction $window 'Restore to Quick Access'
            $restored=Wait-Live {
                [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access') |
                    Where-Object { $_ -notin $oldCards } | Select-Object -First 1
            } 'the newly restored capture'
            $restoredPath=Capture 'history-restore-quick-access' $restored
            Owned-Close $restored
            Choose-HistoryAction $window 'Pin to screen'
            $pinned=Surface ($prefix+'Editor') 'Pinned capture'
            $pinScreenshot=Capture 'history-pin-selected-file' $pinned
            Owned-Close $pinned
            Choose-HistoryAction $window 'Edit'
            $editor=Surface ($prefix+'Editor') 'WinShot X Editor'
            $editScreenshot=Capture 'history-edit-selected-file' $editor
            Owned-Close $editor
            Choose-HistoryAction $window ('Open with'+[char]0x2026)
            $chooser=Surface '#32770' 'Open with'
            $chooserShot=Capture 'history-open-with' $chooser
            Click-Point ([WindowsInput]::GetDlgItem($chooser,2)) .5 .5
            Owned-Close $window
            $window=$null
            Check ([WindowsInput]::PostTrayContextCallback([WindowsInput]::NativeHost())) 'The eval host did not receive the tray callback.'
            $trayMenu=Menu $hostProcess.Id
            $recentIndex=[Array]::IndexOf([WindowsInput]::MenuRows($trayMenu),'Recent Captures')
            Check ($recentIndex -ge 0) 'The tray has no Recent Captures submenu.'
            [WindowsInput]::HoverMenuRow($trayMenu,$recentIndex)
            $recent=Wait-Live {
                [WindowsInput]::Windows($hostProcess.Id,'#32768',$null) | Where-Object {
                    $_ -ne $trayMenu -and [WindowsInput]::MenuRows($_) -contains 'Renamed (2).png'
                } | Select-Object -First 1
            } 'the recent library submenu'
            $labels=[WindowsInput]::MenuRows($recent)
            $missingIndex=[Array]::IndexOf($labels,'Missing fixture.png (missing)')
            Check ($missingIndex -ge 0 -and ![WindowsInput]::MenuRowEnabled($recent,$missingIndex)) 'The missing capture lacks a disabled menu label.'
            Start-Sleep -Milliseconds 220
            $recentShot=Capture 'history-recent-tray' $recent
            [WindowsInput]::HoverMenuRow($recent,[Array]::IndexOf($labels,'Renamed (2).png'))
            $actions=Wait-Live {
                [WindowsInput]::Windows($hostProcess.Id,'#32768',$null) | Where-Object {
                    $_ -notin @($trayMenu,$recent) -and [WindowsInput]::MenuRows($_) -contains 'Restore to Quick Access'
                } | Select-Object -First 1
            } 'the selected recent capture actions'
            Choose-MenuLabel $actions 'Restore to Quick Access'
            $recentCard=Wait-Live {
                [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access') |
                    Where-Object { $_ -notin $oldCards } | Select-Object -First 1
            } 'the recent capture restored to Quick Access'
            Owned-Close $recentCard
            @{ rotated=$pixels; renamed=$renamed; existingTargetPreserved=$true; restored=$restoredPath
               pinned=$pinScreenshot; edited=$editScreenshot; chooser=$chooserShot; recent=$recentShot; missing=$labels[1] }
        } finally {
            if ($window) { Owned-Close $window }
            [WindowsInput]::Press([uint16[]]@(0x1B))
            Restore-HistoryFixture
        }
    } 'isolated-app'
    Case 'history-media-preview-and-action-validity' {
        $gif=Join-Path $work 'History animation.gif'
        $still=Join-Path $work 'History still.png'
        $video=Join-Path $work 'History video.mp4'
        $fixtureVideo=if ($VideoFixture) { $VideoFixture } else {
            Join-Path (Split-Path $Executable) 'synthetic-4k60.mp4'
        }
        if (!(Test-Path -LiteralPath $fixtureVideo)) { Block 'Supply the synthetic 4K fixture for History video preview.' }
        [IO.File]::Copy((Resolve-Path -LiteralPath $fixtureVideo).Path,$video)
        $image=[Drawing.Bitmap]::new(216,108)
        try {
            $graphics=[Drawing.Graphics]::FromImage($image)
            try {
                $graphics.Clear([Drawing.Color]::Yellow)
                $image.Save($gif,[Drawing.Imaging.ImageFormat]::Gif)
                $graphics.Clear([Drawing.Color]::Cyan)
                $image.Save($still,[Drawing.Imaging.ImageFormat]::Png)
            } finally { $graphics.Dispose() }
        } finally { $image.Dispose() }
        Set-HistoryFixture @($gif,$still,$video)
        $window=$null
        try {
            Invoke-Action 'history'
            $window=Surface ($prefix+'History')
            Focus-Surface $window
            $bounds=[WindowsInput]::Bounds($window,$true)
            [WindowsInput]::Click(($bounds.Right-185),($bounds.Bottom-25),$false)
            [WindowsInput]::Click(($bounds.X+110),($bounds.Y+143),$false)
            $sample=[Drawing.Rectangle]::new(($bounds.Right-274),($bounds.Top+123),248,217)
            Wait-Live { ![WindowsInput]::FindColor($sample,0xFFFF00).IsEmpty } 'the GIF frame in History' | Out-Null
            $animation=Capture 'history-gif-preview' $window
            [WindowsInput]::Click(($bounds.X+110),($bounds.Y+143),$true)
            $menu=Menu $hostProcess.Id
            try {
                $rows=[WindowsInput]::MenuRows($menu)
                foreach ($label in @('Pin to screen','Rotate right',('Print'+[char]0x2026))) {
                    $index=[Array]::IndexOf($rows,$label)
                    Check ($index -ge 0 -and ![WindowsInput]::MenuRowEnabled($menu,$index)) "GIF action $label is enabled."
                }
            } finally { [WindowsInput]::Press([uint16[]]@(0x1B)) }
            [WindowsInput]::Press([uint16[]]@(0x27))
            Wait-Live { ![WindowsInput]::FindColor($sample,0x00FFFF).IsEmpty } 'the selected still after the GIF frame' | Out-Null
            $static=Capture 'history-still-preview-after-gif' $window
            [WindowsInput]::Press([uint16[]]@(0x27))
            $marker=[Drawing.Rectangle]::new(($bounds.Right-258),($bounds.Top+175),4,4)
            Wait-Live {
                $pixels=[WindowsInput]::Screenshot($marker)
                try {
                    $pixel=$pixels.GetPixel(1,1)
                    $pixel.R -gt 45 -and $pixel.R -lt 105 -and $pixel.G -gt 155 -and $pixel.B -gt 200
                } finally { $pixels.Dispose() }
            } 'the source marker in the video preview frame' 20000 | Out-Null
            $movie=Capture 'history-video-preview' $window
            @{ gif=$animation; still=$static; video=$movie; gifPinRotateAndPrintDisabled=$true }
        } finally {
            if ($window) { Owned-Close $window }
            Restore-HistoryFixture
        }
    } 'isolated-app'
    Case 'history-system-open-reveal-and-print' {
        $folder=(New-Item -ItemType Directory -Force (Join-Path $work 'history-shell')).FullName
        $path=Join-Path $folder 'History Round 16 Shell.png'
        [IO.File]::Copy($sourceImage,$path)
        $shell=New-Object -ComObject Shell.Application
        Set-HistoryFixture @($path)
        $window=$null
        try {
            Invoke-Action 'history'
            $window=Surface ($prefix+'History')
            Choose-HistoryAction $window ('Print'+[char]0x2026)
            $print=Card-Dialog $window 'Print' 20000
            try { $printShot=Capture 'history-system-print' $print }
            finally {
                Click-Point ([WindowsInput]::GetDlgItem($print,2)) .5 .5
                Wait-Live { ![WindowsInput]::IsWindow($print) } 'the History Print dialog to cancel' | Out-Null
            }

            $prior=@($shell.Windows() | ForEach-Object { $_.HWND })
            Choose-HistoryAction $window 'Show in folder'
            $explorer=Wait-Live {
                foreach ($candidate in $shell.Windows()) {
                    try {
                        if ($candidate.HWND -notin $prior -and
                            @($candidate.Document.SelectedItems() | ForEach-Object { $_.Path }) -contains $path) { return $candidate }
                    } catch [Runtime.InteropServices.COMException] {}
                }
            } 'Explorer selecting the exact History record'
            try { $reveal=Capture 'history-system-reveal' ([IntPtr][long]$explorer.HWND) }
            finally { $explorer.Quit() }

            $prior=@([WindowsInput]::Windows(0,$null,$null) | Where-Object { [WindowsInput]::IsPresented($_) })
            Choose-HistoryAction $window 'Open'
            $title=[IO.Path]::GetFileNameWithoutExtension($path)
            $viewer=Wait-Live {
                foreach ($candidate in [WindowsInput]::Windows(0,$null,$null)) {
                    if ($candidate -notin $prior -and [WindowsInput]::IsPresented($candidate) -and (
                        [WindowsInput]::Title($candidate).Contains($title) -or
                        (Has-AutomationName $candidate @($title,[IO.Path]::GetFileName($path))))) { return $candidate }
                }
            } 'the default viewer showing the exact History capture' 11000
            try { $open=Capture 'history-system-default-open' $viewer }
            finally { Owned-Close $viewer }
            @{ print=$printShot; reveal=$reveal; defaultOpen=$open }
        } finally {
            if ($window) { Owned-Close $window }
            Restore-HistoryFixture
        }
    } 'isolated-app'
    Case 'history-empty-state-and-placement' {
        $placement=Join-Path $workLocal 'NativeHistoryWindow.bin'
        $hadPlacement=[IO.File]::Exists($placement)
        if ($hadPlacement) { $oldPlacement=[IO.File]::ReadAllBytes($placement) }
        Set-HistoryFixture @()
        $window=$null
        try {
            $offscreen=[IO.MemoryStream]::new()
            $writer=[IO.BinaryWriter]::new($offscreen)
            try {
                foreach ($value in @(-9000,-4000,-7800,-3240,0)) { $writer.Write([int]$value) }
                [IO.File]::WriteAllBytes($placement,$offscreen.ToArray())
            } finally { $writer.Dispose(); $offscreen.Dispose() }
            Invoke-Action 'history'
            $window=Surface ($prefix+'History')
            $area=[Windows.Forms.Screen]::FromHandle($window).WorkingArea
            $bounds=[WindowsInput]::Bounds($window,$false)
            Check ($area.Contains($bounds)) 'History did not recover saved bounds from a disconnected display.'
            Wait-HistoryEmpty $window
            $empty=Capture 'history-no-captures' $window
            Owned-Close $window
            $window=$null
            Invoke-Action 'history'
            $window=Surface ($prefix+'History')
            $restored=[WindowsInput]::Bounds($window,$false)
            Check ($restored -eq $bounds) 'History did not reopen at the recovered placement.'
            @{ empty=$empty; disconnectedSave='-9000,-4000'; restoredBounds=$restored.ToString(); workArea=$area.ToString() }
        } finally {
            if ($window) { Owned-Close $window }
            if ($hadPlacement) { [IO.File]::WriteAllBytes($placement,$oldPlacement) }
            else { [IO.File]::Delete($placement) }
            Restore-HistoryFixture
        }
    } 'isolated-app'
    Case 'settings-eight-tabs' {
        Invoke-Action 'settings'
        $settings=Surface ($prefix+'Settings')
        $tabs=@('general','shortcuts','quick-access','recording','screenshots','annotate','advanced','about')
        $images=for ($j=0;$j -lt $tabs.Count;$j++) {
            Click-Point $settings ((67.1875+89.375*$j)/760) (34/740)
            Capture ('settings-'+$tabs[$j]) $settings -Client
        }
        $unique=@($images | ForEach-Object { (Get-FileHash -LiteralPath $_).Hash } | Select-Object -Unique)
        Check ($unique.Count -eq 8) 'Settings did not render eight distinct tab views.'
        Write-Comparison 'settings' 'settings-general.png' $images[0]
        Click-Point $settings (67/760) (34/740)
        Click-Point $settings (690/760) (252/740)
        Click-Point $settings (690/760) (710/740)
        Wait-Live { ![WindowsInput]::IsWindow($settings) } 'Settings Done to close' | Out-Null
        $settingsText=Get-Content -LiteralPath $nativeIni -Raw
        Check ($settingsText -match '(?m)^PlaySounds=1\r?$') 'Play capture sounds did not persist in the isolated settings file.'
        Invoke-Action 'settings'
        $reopened=Surface ($prefix+'Settings')
        $persisted=Capture 'settings-reopened' $reopened -Client
        Different $images[0] $persisted 'Reopened General setting'
        Owned-Close $reopened
        @($images)+@($persisted,$nativeIni)
    } 'isolated-app'
    Case 'quick-access-file-drag' {
        $setOption={
            Invoke-Action 'settings'
            $settings=Surface ($prefix+'Settings')
            Click-Point $settings (246/760) (34/740)
            Click-Point $settings (690/760) (636/740)
            Click-Point $settings (690/760) (710/740)
            Wait-Live { ![WindowsInput]::IsWindow($settings) } 'the drag option to save' | Out-Null
        }
        $items=@(foreach ($close in @($false,$true)) {
            if ($close) {
                & $setOption
                Check ((Get-Content -LiteralPath $nativeIni -Raw) -match '(?m)^OverlayCloseAfterDragging=1\r?$') 'The drag option did not persist.'
            }
            $dragCard=New-Card
            try {
                $file=New-CardFile $dragCard
                $arrived=Drop-CardFile $dragCard $file.FullName
                $received=[Drawing.Bitmap]::new($arrived)
                try { Check ($received.Width -gt 0 -and $received.Height -gt 0) 'The received PNG is unreadable.' }
                finally { $received.Dispose() }
                if ($close) { Wait-Live { ![WindowsInput]::IsWindow($dragCard) } 'the card to close after the drop' | Out-Null }
                else { Check ([WindowsInput]::IsWindow($dragCard)) 'The card closed with the dismiss option off.' }
                @{ path=$arrived; dismissed=$close }
            } finally {
                if ([WindowsInput]::IsWindow($dragCard)) { Owned-Close $dragCard }
                if ($close) { & $setOption }
            }
        })
        $items
    } 'isolated-app'
    Case 'video-editor' {
        if (!$VideoFixture) {
            $VideoFixture=@(
                (Join-Path (Split-Path $Executable) 'self-test.mp4'),
                (Join-Path $repo 'apps/windows-native/out/parity-final/MD-Size-Rust/self-test.mp4'),
                (Join-Path $repo 'apps/windows-native/out/parity-build/MT-Size-Rust/self-test.mp4')
            ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        }
        if (!$VideoFixture -or !(Test-Path -LiteralPath $VideoFixture)) { Block 'Supply a synthetic video with -VideoFixture, or generate the self-test MP4 next to the executable.' }
        $videoPath=Join-Path $work ('Video source '+[char]0x00E9+'.mp4')
        Copy-Item -LiteralPath $VideoFixture -Destination $videoPath
        $video=Start-Native ('--edit "'+$videoPath+'"')
        $window=Surface ($prefix+'MediaEditor') 'WinShot X Video Trimmer' $video.Id
        try {
            Focus-Surface $window
            Start-Sleep -Milliseconds 450
            $shot=Capture 'video-editor' $window
            Write-Comparison 'video-editor' 'video-trimmer.png' $shot
            Check ('Button' -in [WindowsInput]::ChildClasses($window)) 'The video editor did not expose its controls.'
            @{ screenshot=$shot; source=$videoPath }
        } finally { Owned-Close $window }
    } 'isolated-app'
    Case 'gif-editor' {
        $gif=Join-Path $work 'fixture.gif'
        $picture=[Drawing.Bitmap]::new($sourceImage)
        try { $picture.Save($gif,[Drawing.Imaging.ImageFormat]::Gif) }
        finally { $picture.Dispose() }
        $media=Start-Native ('--edit "'+$gif+'"')
        $window=Surface ($prefix+'MediaEditor') 'WinShot X GIF Editor' $media.Id
        try {
            Focus-Surface $window
            Start-Sleep -Milliseconds 450
            $shot=Capture 'gif-editor' $window
            Write-Comparison 'gif-editor' 'gif-editor.png' $shot
            Check ('Button' -in [WindowsInput]::ChildClasses($window)) 'The GIF editor did not expose its controls.'
            $shot
        } finally { Owned-Close $window }
    } 'isolated-app'
    Case 'video-timeline-timestamp-thumbnails' {
        $source=Round17-VideoFixture
        $process=Start-Native ('--edit "'+$source+'"')
        $window=Surface ($prefix+'MediaEditor') 'WinShot X Video Trimmer' $process.Id
        try {
            Focus-Surface $window
            $shots=@()
            foreach ($width in @(900,700)) {
                Check ([WindowsInput]::Resize($window,$width,520)) 'The live video editor could not be resized.'
                $client=[WindowsInput]::Bounds($window,$true)
                $expected=@('R','G','B','RG','RB')
                Wait-Live {
                    $image=[WindowsInput]::Screenshot($client)
                    try {
                        $actual=@(for ($i=0;$i -lt 5;$i++) {
                            $p=$image.GetPixel([int](24+($client.Width-48)*($i+.5)/5),($client.Height-140))
                            $(if ($p.R -gt 180) {'R'})+$(if ($p.G -gt 180) {'G'})+$(if ($p.B -gt 180) {'B'})
                        })
                        ($actual -join ',') -eq ($expected -join ',') -and
                            $image.GetPixel(24,($client.Height-13)).R -lt 80 -and
                            $image.GetPixel(396,($client.Height-80)).R -lt 80
                    } finally { $image.Dispose() }
                } "all five distinct timestamp thumbnails at window width $width" 15000 | Out-Null
                $shots+=Capture "video-timeline-$width" $window -Client
            }
            Click-Point $window .5 (1-145/$client.Height)
            $seek=Media-Status $window '^3\.9\d+ s|^4\.0\d+ s'
            @{ screenshots=$shots; source=$source; expectedSeconds=@(0.8,2.4,4,5.6,7.2); centerSeek=$seek }
        } finally { Owned-Close $window }
    } 'isolated-app'
    Case 'video-convert-audio-and-destination' {
        $source=Round17-VideoFixture
        $hash=(Get-FileHash -LiteralPath $source).Hash
        $process=Start-Native ('--edit "'+$source+'"')
        $window=Surface ($prefix+'MediaEditor') 'WinShot X Video Trimmer' $process.Id
        try {
            Focus-Surface $window
            $folder=(New-Item -ItemType Directory (Join-Path $work 'Round 17 chosen exports')).FullName
            Save-Media $window $process.Id
            Save-Media $window $process.Id $source
            $collision=Media-Status $window '^The destination exists'
            Set-MediaNumber $window 7 384
            Set-MediaNumber $window 8 216
            Set-MediaNumber $window 9 24
            Select-MediaOption $window 16 2
            Select-MediaOption $window 17 1
            Select-MediaOption $window 18 2
            $mono=Join-Path $folder 'Mono approved output.mp4'
            Save-Media $window $process.Id $mono
            $saved=Media-Status $window '^Export saved'
            $monoStreams=@(Read-MediaStreams $mono)
            $video=$monoStreams | Where-Object codec_name -eq 'h264'
            $audio=$monoStreams | Where-Object codec_name -eq 'aac'
            Check ($video.width -eq 384 -and $video.height -eq 216 -and $video.r_frame_rate -eq '24/1' -and
                [int]$video.nb_read_frames -ge 190) 'The selected H.264 size or frame rate differs from the decoded video.'
            Check ($audio.channels -eq 1 -and [int]$audio.nb_read_frames -gt 300 -and
                [int]$audio.bit_rate -ge 180000) 'The AAC stream did not decode as mono at the selected 192 kbps.'
            $selection=Capture 'video-convert-mono-settings' $window -Client
            $outputHash=(Get-FileHash -LiteralPath $mono).Hash
            Save-Media $window $process.Id $mono
            Media-Status $window '^The destination exists' | Out-Null
            Check ((Get-FileHash -LiteralPath $mono).Hash -eq $outputHash) 'Export overwrote the existing destination.'
            Select-MediaOption $window 16 1
            Select-MediaOption $window 17 2
            Select-MediaOption $window 18 0
            $stereo=Join-Path $folder 'Stereo approved output.mp4'
            Save-Media $window $process.Id $stereo
            Media-Status $window '^Export saved' | Out-Null
            $stereoStreams=@(Read-MediaStreams $stereo)
            $audio=$stereoStreams | Where-Object codec_name -eq 'aac'
            Check ($audio.channels -eq 2 -and [int]$audio.bit_rate -in (120000..136000)) 'The AAC stream did not decode as stereo at the selected 128 kbps.'
            $compactVideo=$stereoStreams | Where-Object codec_name -eq 'h264'
            Check ([int]$compactVideo.bit_rate -lt [int]$video.bit_rate) 'The compact H.264 setting did not lower the encoded bitrate.'
            Click-Point (Media-Control $window 5) .5 .5
            $silent=Join-Path $folder 'Silent approved output.mp4'
            Save-Media $window $process.Id $silent
            Media-Status $window '^Export saved' | Out-Null
            $silentStreams=@(Read-MediaStreams $silent)
            Check ($silentStreams.Count -eq 1 -and $silentStreams[0].codec_name -eq 'h264') 'Disabling audio left a non-video stream.'
            Set-MediaNumber $window 7 3840
            Set-MediaNumber $window 8 2160
            Set-MediaNumber $window 9 60
            $canceled=Join-Path $folder 'Canceled output.mp4'
            Save-Media $window $process.Id $canceled
            Click-Point (Media-Control $window 12) .5 .5
            $cancelStatus=Media-Status $window '^Export canceled'
            Check (!(Test-Path -LiteralPath $canceled)) 'Cancellation published a destination.'
            Check (@(Get-ChildItem -LiteralPath $folder -Filter '*partial*').Count -eq 0) 'Cancellation left an incomplete export on disk.'
            Check ((Get-FileHash -LiteralPath $source).Hash -eq $hash) 'Export or cancellation changed the source video.'
            @{ screenshot=$selection; mono=$monoStreams; stereo=$stereoStreams; silent=$silentStreams
               destination=$folder; collision=$collision; cancel=$cancelStatus; sourcePreserved=$true; existingOutputPreserved=$true }
        } finally { Owned-Close $window }
    } 'isolated-app'
    Case 'gif-trim-export-cancel-and-collision' {
        $video=Round17-VideoFixture
        $source=Join-Path $work 'Round 17 animated source.gif'
        & ffmpeg -v error -nostdin -y -i $video -vf 'fps=2,scale=160:90' $source
        Check ($LASTEXITCODE -eq 0) 'Could not create the animated GIF fixture.'
        $hash=(Get-FileHash -LiteralPath $source).Hash
        $process=Start-Native ('--edit "'+$source+'"')
        $window=Surface ($prefix+'MediaEditor') 'WinShot X GIF Editor' $process.Id
        try {
            Focus-Surface $window
            $client=[WindowsInput]::Bounds($window,$true)
            Click-Point $window .3 (1-140/$client.Height)
            [WindowsInput]::Press([uint16[]]@(0x49))
            Click-Point $window .65 (1-140/$client.Height)
            [WindowsInput]::Press([uint16[]]@(0x4F))
            $trim=Media-Status $window 'Trim [2-9]-[0-9]+'
            Save-Media $window $process.Id
            Save-Media $window $process.Id $source
            $collision=Media-Status $window '^The destination exists'
            $path=Join-Path $exports 'Trimmed animated result.gif'
            Save-Media $window $process.Id $path
            Media-Status $window '^Export saved' | Out-Null
            $animated=Read-MediaStreams $path
            $original=Read-MediaStreams $source
            Check ($animated.codec_name -eq 'gif' -and [int]$animated.nb_read_frames -gt 1 -and
                [int]$animated.nb_read_frames -lt [int]$original.nb_read_frames) 'The output did not decode as a trimmed animation.'
            Check ((Get-FileHash -LiteralPath $source).Hash -eq $hash) 'The source GIF changed.'
            Check (@(Get-ChildItem -LiteralPath $exports -Filter '*partial*').Count -eq 0) 'An incomplete GIF remains.'
            @{ screenshot=(Capture 'gif-trimmed-export' $window -Client); sourceFrames=$original.nb_read_frames
               outputFrames=$animated.nb_read_frames; trim=$trim; collision=$collision; output=$path }
        } finally { Owned-Close $window }
    } 'isolated-app'
    Case 'video-export-open-reveal-and-missing' {
        $source=Round17-VideoFixture
        $process=Start-Native ('--edit "'+$source+'"')
        $window=Surface ($prefix+'MediaEditor') 'WinShot X Video Trimmer' $process.Id
        $token=(Split-Path -Leaf $work).Substring(0,8)
        $exportName="Round 17 playback $token"
        $path=Join-Path $exports ($exportName+'.mp4')
        try {
            Focus-MediaWindow $window
            Save-Media $window $process.Id $path
            Media-Status $window '^Export saved' | Out-Null
            $shell=New-Object -ComObject Shell.Application
            $before=@($shell.Windows() | ForEach-Object { $_.HWND })
            Click-Point (Media-Control $window 20) .5 .5
            $explorer=Wait-Live {
                foreach ($candidate in $shell.Windows()) {
                    try {
                        if ($candidate.HWND -notin $before -and
                            @($candidate.Document.SelectedItems() | ForEach-Object { $_.Path }) -contains $path) { return $candidate }
                    } catch [Runtime.InteropServices.COMException] {}
                }
            } 'Explorer selecting the completed video export'
            try { $reveal=Capture 'video-reveal-completed-export' ([IntPtr][long]$explorer.HWND) }
            finally { $explorer.Quit() }
            [IO.File]::Delete($path)
            Focus-MediaWindow $window
            Click-Point (Media-Control $window 19) .5 .5
            $missing=Media-Status $window '^The exported file is missing'
            $missingShot=Capture 'video-missing-export' $window -Client
            Save-Media $window $process.Id $path
            Media-Status $window '^Export saved' | Out-Null
            Check ([IO.File]::Exists($path)) 'The editor could not recreate the missing export.'
            $proof=@{ reveal=$reveal; missing=$missing; missingScreenshot=$missingShot; recreated=$path }
            Focus-MediaWindow $window
            $old=@([WindowsInput]::Windows(0,$null,$null) | Where-Object { [WindowsInput]::IsPresented($_) })
            $old+=@(Get-Process -Name Microsoft.Media.Player,wmplayer,Video.UI,Microsoft.Photos -ErrorAction SilentlyContinue |
                ForEach-Object { $_.MainWindowHandle } | Where-Object { $_ -ne [IntPtr]::Zero })
            $playerWindows=[ordered]@{}
            Click-Point (Media-Control $window 19) .5 .5
            try {
                $viewer=Wait-Live {
                    $mediaProcesses=@(Get-Process -Name Microsoft.Media.Player,wmplayer,Video.UI,Microsoft.Photos -ErrorAction SilentlyContinue)
                    $handles=@(foreach ($mediaProcess in $mediaProcesses) {
                        $handle=$mediaProcess.MainWindowHandle
                        if ($handle -ne [IntPtr]::Zero) { $handle }
                    })
                    $handles+=@([WindowsInput]::Windows(0,$null,$null))
                    foreach ($candidate in @($handles | Select-Object -Unique)) {
                        $ownerProcess=Get-Process -Id ([WindowsInput]::ProcessId($candidate)) -ErrorAction SilentlyContinue
                        $title=[WindowsInput]::Title($candidate)
                        if ($ownerProcess.Name -notmatch '^(Microsoft\.Media\.Player|MediaPlayer|wmplayer|Video\.UI|Microsoft\.Photos)$' -and
                            $title -notmatch '^(Media Player|Windows Media Player|Movies & TV|Photos)$' -and
                            $title -notlike "*$exportName*") { continue }
                        $names=@(Automation-Names $candidate | Where-Object { $_ } | Select-Object -Unique -First 60)
                        $playerWindows[[string]$candidate]=@{ process=$ownerProcess.Name; title=$title
                            class=[WindowsInput]::Class($candidate); presented=[WindowsInput]::IsPresented($candidate); names=$names }
                        if ($title -like "*$exportName*" -or $names -like "*$exportName*") {
                            return $candidate
                        }
                    }
                } 'the default video viewer showing the completed export' 30000
                try {
                    $proof.viewer=$playerWindows[[string]$viewer]
                    if ($proof.viewer.presented) { Focus-Surface $viewer }
                    $element=[Windows.Automation.AutomationElement]::FromHandle($viewer)
                    $seekName=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'Seek')
                    $seek=$element.FindFirst([Windows.Automation.TreeScope]::Descendants,$seekName)
                    if ($seek) {
                        $readPosition={
                            $control=$element.FindFirst([Windows.Automation.TreeScope]::Descendants,$seekName)
                            $range=$null
                            if ($control -and $control.TryGetCurrentPattern([Windows.Automation.RangeValuePattern]::Pattern,[ref]$range)) {
                                $value=$range.Current.Value
                                if ($null -ne $value -and ![double]::IsNaN($value) -and ![double]::IsInfinity($value)) {
                                    [pscustomobject]@{ position=[double]$value }
                                }
                            }
                        }
                        $initial=(Wait-Live $readPosition 'the exported video seek control to initialize' 10000).position
                        $playName=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'Play')
                        $play=$element.FindFirst([Windows.Automation.TreeScope]::Descendants,$playName)
                        $invoke=$null
                        if ($play -and $play.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern,[ref]$invoke)) {
                            $invoke.Invoke()
                            $initial=(Wait-Live $readPosition 'the first seek position after pressing Play' 6000).position
                        }
                        $proof.playbackFrom=$initial
                        $proof.playbackTo=Wait-Live {
                            $samplePosition=& $readPosition
                            if ($samplePosition -and $samplePosition.position -gt $initial) { return $samplePosition.position }
                        } 'the verified export to advance in the player' 8000
                    } else {
                        $bounds=[WindowsInput]::Bounds($viewer,$false)
                        $region=[Drawing.Rectangle]::new(($bounds.Left+[int]($bounds.Width*.45)),
                            ($bounds.Top+[int]($bounds.Height*.44)),8,8)
                        $readFrame={
                            $bitmap=[WindowsInput]::Screenshot($region)
                            try {
                                $pixel=$bitmap.GetPixel(4,4)
                                if ($pixel.R -gt 180 -and $pixel.G -lt 70 -and $pixel.B -lt 70) { return 'red' }
                                if ($pixel.G -gt 180 -and $pixel.R -lt 70 -and $pixel.B -lt 70) { return 'green' }
                                if ($pixel.B -gt 180 -and $pixel.R -lt 70 -and $pixel.G -lt 70) { return 'blue' }
                            } finally { $bitmap.Dispose() }
                        }
                        $initial=Wait-Live $readFrame 'a visible color frame from the exported video' 4500
                        $proof.frameBefore=$initial
                        $proof.frameAfter=Wait-Live {
                            $frame=& $readFrame
                            if ($frame -and $frame -ne $initial) { return $frame }
                        } 'the playback pixels to change in the default viewer' 5500
                    }
                    $proof.viewer.presentedAfterPlayback=[WindowsInput]::IsPresented($viewer)
                    if ($proof.viewer.presentedAfterPlayback) {
                        $proof.open=Capture 'video-open-completed-export' $viewer
                    }
                }
                finally {
                    if ($viewer -notin $old -and [WindowsInput]::IsWindow($viewer)) {
                        [WindowsInput]::Close($viewer)
                    }
                }
            } catch {
                $proof.playerWindows=$playerWindows
                $_.Exception.Data['partialEvidence']=$proof
                throw
            }
            $proof
        } finally { Owned-Close $window }
    } 'isolated-app'
    Case 'quick-access-annotate-return-to-original-card' {
        foreach ($pending in [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access')) {
            Owned-Close $pending
        }
        $other=New-Card
        $otherBefore=New-CardFile $other
        $image=New-Card
        $media=$null; $history=$null
        $fixtureIndex=$false
        try {
            Choose-CardAction $image "Open Annotate tool`tCtrl+E"
            $editor=Surface ($prefix+'Editor') 'WinShot X Editor'
            try {
                Focus-Surface $editor
                $client=[WindowsInput]::Bounds($editor,$true)
                $dpi=[WindowsInput]::GetDpiForWindow($editor)/96
                [WindowsInput]::Press([uint16[]]@(0x50))
                [WindowsInput]::Drag(($client.X+[int]($client.Width*.4)),($client.Y+[int]($client.Height*.4)),
                    ($client.X+[int]($client.Width*.6)),($client.Y+[int]($client.Height*.6)))
                [WindowsInput]::Click(($client.X+[int](83*$dpi)),($client.Bottom-[int](21*$dpi)),$false)
                Wait-Live { ![WindowsInput]::IsWindow($editor) } 'Done to return the image to Quick Access' | Out-Null
            } finally { Owned-Close $editor }
            $applied=New-CardFile $image
            $untouched=New-CardFile $other
            Check ([WindowsInput]::SameImagePixels($untouched.FullName,$otherBefore.FullName)) 'The Annotate return changed the unrelated card.'
            Check (![WindowsInput]::SameImagePixels($applied.FullName,$otherBefore.FullName)) 'The annotation did not return to the edited card.'
            Owned-Close $image
            $video=Round17-VideoFixture
            $gif=Join-Path $work 'Quick Access animated fixture.gif'
            & ffmpeg -v error -nostdin -y -i $video -vf 'fps=2,scale=160:90' $gif
            Check ($LASTEXITCODE -eq 0) 'Could not create the animated card fixture.'
            $proof=@(foreach ($path in @($video,$gif)) {
                Set-HistoryFixture @($path); $fixtureIndex=$true
                Invoke-Action 'history'
                $history=Surface ($prefix+'History')
                Focus-Surface $history
                $known=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access'))
                Choose-HistoryAction $history 'Restore to Quick Access'
                $media=Wait-Live {
                    [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access') |
                        Where-Object { $_ -notin $known } | Select-Object -First 1
                } 'the restored media card'
                Owned-Close $history; $history=$null
                Card-Body $media
                [WindowsInput]::Press([uint16[]]@(0x11,0x45))
                $gifCard=[IO.Path]::GetExtension($path) -eq '.gif'
                $title=if ($gifCard) {'WinShot X GIF Editor'} else {'WinShot X Video Trimmer'}
                $editor=Surface ($prefix+'MediaEditor') $title
                try {
                    Focus-Surface $editor
                    $output=Join-Path $exports ('Returned to correct card'+[IO.Path]::GetExtension($path))
                    Save-Media $editor $hostProcess.Id $output
                    Media-Status $editor '^Export saved' | Out-Null
                    $shot=Capture ('quick-access-returned-'+[IO.Path]::GetExtension($path).TrimStart('.')) $editor -Client
                } finally { Owned-Close $editor }
                Check ([WindowsInput]::IsWindow($media) -and [WindowsInput]::IsWindow($other)) 'An editor closed a Quick Access card.'
                Card-Body $media
                [WindowsInput]::Press([uint16[]]@(0x11,0x43))
                Wait-Live { [Windows.Forms.Clipboard]::GetFileDropList() -contains $output } 'the completed export returned to its own card' | Out-Null
                $media=$null
                Restore-HistoryFixture; $fixtureIndex=$false
                @{ editor=$title; screenshot=$shot; returnedPath=$output }
            })
            @{ image=$applied.FullName; unaffectedImage=$untouched.FullName; media=$proof }
        } finally {
            if ($media) { Owned-Close $media }
            if ($history) { Owned-Close $history }
            if ($fixtureIndex) { Restore-HistoryFixture }
            Owned-Close $image
            Owned-Close $other
        }
    } 'isolated-app'
    Case 'tray-icon-right-click' {
        $fixture.Bounds=[Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        [Windows.Forms.Application]::DoEvents()
        $nativeHost=[WindowsInput]::NativeHost()
        $tray=[WindowsInput]::TrayBounds($nativeHost)
        if ($tray.IsEmpty) { Block 'Windows did not report notification icon bounds for the eval host.' }
        [WindowsInput]::Click(($tray.X+[int]($tray.Width/2)),($tray.Y+[int]($tray.Height/2)),$true)
        try {
            $popup=Wait-Live {
                [WindowsInput]::Windows($hostProcess.Id,'#32768',$null) | Select-Object -First 1
            } 'the visible tray icon menu' 1100
        } catch {
            # For a hidden icon, Shell_NotifyIconGetRect can give the overflow anchor
            # until the drawer is open. Win+B reaches the current taskbar's tray controls.
            [WindowsInput]::Press([uint16[]]@(0x1B))
            Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
            [WindowsInput]::Press([uint16[]]@(0x5B,0x42))
            try {
                Wait-Live {
                    $focused=[Windows.Automation.AutomationElement]::FocusedElement
                    if ($focused.Current.Name -match 'hidden icons|notification overflow') { $focused }
                } 'keyboard focus on the tray overflow button' 2500 | Out-Null
            } catch { Block 'Win+B did not focus the Show hidden icons button.' }
            [WindowsInput]::Press([uint16[]]@(0x0D))
            $explorerId=[WindowsInput]::ProcessId([WindowsInput]::ShellTaskbar())
            try {
                $tray=Wait-Live {
                    $icon=[WindowsInput]::TrayBounds($nativeHost)
                    foreach ($drawer in [WindowsInput]::Windows($explorerId,$null,$null)) {
                        if ([WindowsInput]::Class($drawer) -in @('TopLevelWindowForOverflowXamlIsland','NotifyIconOverflowWindow') -and
                            [WindowsInput]::IsPresented($drawer) -and !$icon.IsEmpty -and
                            ([WindowsInput]::Bounds($drawer,$false)).Contains($icon)) { return $icon }
                    }
                } 'WinShot X icon bounds inside the notification overflow' 3000
                [WindowsInput]::Click(($tray.X+[int]($tray.Width/2)),($tray.Y+[int]($tray.Height/2)),$true)
                $popup=Menu $hostProcess.Id
            } catch {
                [WindowsInput]::Press([uint16[]]@(0x1B))
                throw
            }
        }
        try {
            $labels=[WindowsInput]::MenuRows($popup)
            Check ($labels.Count -eq 26 -and $labels -contains 'Restore recently closed capture' -and $labels -contains 'Recent Captures') 'The live notification menu is missing the expected entries.'
            @{ screenshot=(Capture 'tray-context-menu' $popup); itemCount=$labels.Count; iconBounds=$tray.ToString() }
        } finally { [WindowsInput]::Press([uint16[]]@(0x1B)) }
    } 'isolated-app'
    Case 'tray-context-menu' {
        if ($results['tray-icon-right-click'].status -eq 'PASS') {
            $results['tray-icon-right-click'].evidence
        } else {
            $nativeHost=[WindowsInput]::NativeHost()
            Check ($nativeHost -and [WindowsInput]::PostTrayContextCallback($nativeHost)) 'Could not deliver the Win32 tray notification to the eval host.'
            $popup=Menu $hostProcess.Id
            try {
                $count=@([WindowsInput]::MenuRows($popup)).Count
                Check ($count -ge 17) 'The notification popup has fewer than 17 items.'
                @{ input='Win32 notification callback message'; itemCount=$count; screenshot=(Capture 'tray-context-menu-callback' $popup) }
            } finally { [WindowsInput]::Press([uint16[]]@(0x1B)) }
        }
    } 'isolated-app'
    Case 'pin-overlay-editor-last-and-file' {
        $files=Join-Path $work 'pin-file-fixture.png'
        $image=[Drawing.Bitmap]::new(193,87)
        try {
            $graphics=[Drawing.Graphics]::FromImage($image)
            try { $graphics.Clear([Drawing.Color]::Magenta) }
            finally { $graphics.Dispose() }
            $image.Save($files,[Drawing.Imaging.ImageFormat]::Png)
        } finally { $image.Dispose() }
        $proof=[ordered]@{}
        $checkPin={
            param($Name,$Width,$Height,$Color)
            $window=Surface ($prefix+'Editor') 'Pinned capture'
            try {
                Check ([WindowsInput]::IsTopmost($window)) "The $Name pin is not above ordinary windows."
                Focus-Surface $fixture.Handle
                $bounds=[WindowsInput]::Bounds($window,$true)
                Wait-Live { ![WindowsInput]::FindColor($bounds,$Color).IsEmpty } "the $Name pin pixels above the foreground fixture" | Out-Null
                $shot=Capture ('pin-'+$Name) $window
                Click-Point $window .55 .62
                [WindowsInput]::Press([uint16[]]@(0x11,0x43))
                Wait-Live {
                    $clipboardImage=Clipboard-Image
                    if (!$clipboardImage) { return }
                    try { $clipboardImage.Width -eq $Width -and $clipboardImage.Height -eq $Height }
                    finally { $clipboardImage.Dispose() }
                } "the $Name pin source dimensions" | Out-Null
                $proof[$Name]=$shot
            } finally { Owned-Close $window }
        }
        $priorPins=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'Editor','Pinned capture'))
        Check (!$priorPins.Count) 'The isolated app already has an open pin.'
        Open-Selector 'winshot://region?then=pin'
        [WindowsInput]::Drag($sample.Left,$sample.Top,($sample.Right-1),($sample.Bottom-1))
        & $checkPin 'overlay' $sample.Width $sample.Height 0xE4EAF1

        Check ([WindowsInput]::PostTrayContextCallback([WindowsInput]::NativeHost())) 'Could not open the tray menu for Pin last capture.'
        Choose-MenuLabel (Menu $hostProcess.Id) 'Pin last capture'
        & $checkPin 'last-capture' $sample.Width $sample.Height 0xE4EAF1

        Check ([WindowsInput]::PostTrayContextCallback([WindowsInput]::NativeHost())) 'Could not open the tray menu for Pin image file.'
        Choose-MenuLabel (Menu $hostProcess.Id) ('Pin image file'+[char]0x2026)
        $dialog=Surface '#32770'
        try {
            Focus-Surface $dialog
            [WindowsInput]::Press([uint16[]]@(0x12,0x4E))
            [WindowsInput]::Type($files)
            [WindowsInput]::Press([uint16[]]@(0x0D))
            Wait-Live { ![WindowsInput]::IsWindow($dialog) } 'opening the exact fixture file for pinning' | Out-Null
        } finally { Owned-Close $dialog }
        & $checkPin 'file' 193 87 0xFF00FF

        $sourceCard=New-Card
        try {
            Choose-CardAction $sourceCard "Open Annotate tool`tCtrl+E"
            $editor=Surface ($prefix+'Editor') 'WinShot X Editor'
            try {
                $bounds=[WindowsInput]::Bounds($editor,$true)
                $scale=[WindowsInput]::GetDpiForWindow($editor)/96
                [WindowsInput]::Click(($bounds.Right-[int](136*$scale)),($bounds.Bottom-[int](21*$scale)),$false)
                & $checkPin 'editor' ($sample.Width+1) ($sample.Height+1) 0xE4EAF1
            } finally { Owned-Close $editor }
        } finally { Owned-Close $sourceCard }
        $proof
    } 'isolated-app'
    Case 'quick-access-print-dialog' {
        $temporary=New-Card
        try {
            Choose-CardAction $temporary ('Print'+[char]0x2026)
            try { $dialog=Card-Dialog $temporary 'Print' 20000 }
            catch {
                $message=[WindowsInput]::Windows($hostProcess.Id,'#32770','WinShot X') |
                    Where-Object { [WindowsInput]::GetWindow($_,4) -eq $temporary } | Select-Object -First 1
                if ($message) {
                    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
                    $reason=(Automation-Names $message) -join ' '
                    Owned-Close $message
                    throw "Print failed: $reason"
                }
                throw
            }
            try {
                Check ([WindowsInput]::GetDlgItem($dialog,2) -ne [IntPtr]::Zero) 'The Print dialog has no Cancel control.'
                Focus-Surface $dialog
                $shot=Capture 'quick-access-print-dialog' $dialog
                [WindowsInput]::Press([uint16[]]@(0x1B))
                Wait-Live { ![WindowsInput]::IsWindow($dialog) } 'Print cancellation' | Out-Null
                Check ([WindowsInput]::IsWindow($temporary)) 'Canceling Print closed its capture.'
                @{ screenshot=$shot; canceled=$true; captureRetained=$true }
            } finally { Owned-Close $dialog }
        } finally { Owned-Close $temporary }
    } 'quick-access-fixture-card'
    Case 'quick-access-each-menu-command' {
        Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
        $shell=New-Object -ComObject Shell.Application
        $ellipsis=[char]0x2026
        $caseCards=New-Object 'System.Collections.Generic.List[IntPtr]'
        $caseFiles=New-Object 'System.Collections.Generic.List[string]'
        $errors=New-Object 'System.Collections.Generic.List[string]'
        $evidence=[ordered]@{}
        try {
            # Start with only the stack created by this case.
            foreach ($pending in [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access')) {
                Owned-Close $pending
            }
            $reveal=New-Card
            $caseCards.Add($reveal)
            $revealedFile=New-CardFile $reveal
            $caseFiles.Add($revealedFile.FullName)
            Check-MenuCommand $errors 'Show in folder' {
                $before=@($shell.Windows() | ForEach-Object { $_.HWND })
                Choose-CardAction $reveal 'Show in folder'
                $explorer=Wait-Live {
                    foreach ($candidate in $shell.Windows()) {
                        try {
                            if ($candidate.HWND -notin $before -and
                                @($candidate.Document.SelectedItems() | ForEach-Object { $_.Path }) -contains $revealedFile.FullName) {
                                return $candidate
                            }
                        } catch [Runtime.InteropServices.COMException] {}
                    }
                } 'Explorer selecting the exact capture'
                try {
                    $evidence.reveal=Capture 'quick-access-show-in-folder' ([IntPtr][long]$explorer.HWND)
                    Check (Test-Path -LiteralPath $revealedFile.FullName) 'Show in folder removed the capture.'
                } finally { $explorer.Quit() }
            }

            Check-MenuCommand $errors 'Move to Recycle Bin' {
                $bin=$shell.NameSpace(10)
                $inBin={
                    $bin.Items() | Where-Object {
                        ($_.Name -in @($revealedFile.Name,$revealedFile.BaseName) -or
                            $_.ExtendedProperty('System.FileName') -eq $revealedFile.Name) -and
                            $_.ExtendedProperty('System.Recycle.DeletedFrom') -eq $exports
                    } | Select-Object -First 1
                }
                Check (!(& $inBin)) 'The eval filename already exists at this Recycle Bin origin.'
                try {
                    Choose-CardAction $reveal 'Move to Recycle Bin'
                    $removed=Wait-Live { & $inBin } 'the exact Recycle Bin item and source folder'
                    Check (!(Test-Path -LiteralPath $revealedFile.FullName)) 'The recycled capture still exists in the capture directory.'
                } finally {
                    $removed=& $inBin
                    if ($removed) {
                        $removed.InvokeVerb('undelete')
                        Wait-Live { Test-Path -LiteralPath $revealedFile.FullName } 'restoration of the eval-owned Recycle Bin item' | Out-Null
                        Check (!(& $inBin)) 'The restored eval capture remains in the Recycle Bin.'
                    }
                }
                Owned-Close $reveal
                $evidence.recycle=@{ file=$revealedFile.FullName; removed=$true; foundInRecycleBin=$true; restoredForCleanup=$true }
            }

            Check-MenuCommand $errors 'Save all' {
                foreach ($pending in $caseCards) { Owned-Close $pending }
                $destination=(New-Item -ItemType Directory -Path (Join-Path $exports 'round14-stack')).FullName
                $first=New-Card
                $caseCards.Add($first)
                $second=New-Card
                $caseCards.Add($second)
                Choose-CardAction $second 'Rotate right'
                Choose-CardAction $second "Save all$ellipsis"
                $folderDialog=Card-Dialog $second 'Browse For Folder'
                try {
                    Focus-Surface $folderDialog
                    $edit=Wait-Live {
                        $field=[WindowsInput]::VisibleChild($folderDialog,'Edit')
                        if ($field -ne [IntPtr]::Zero) { $field }
                    } 'the folder chooser entry field'
                    Click-Point $edit .5 .5
                    [WindowsInput]::Press([uint16[]]@(0x11,0x41))
                    [WindowsInput]::Type($destination)
                    $ok=[WindowsInput]::GetDlgItem($folderDialog,1)
                    Check ($ok -ne [IntPtr]::Zero) 'The folder chooser has no OK button.'
                    Click-Point $ok .5 .5
                    Wait-Live { ![WindowsInput]::IsWindow($folderDialog) } 'Save all folder confirmation' | Out-Null
                    $saved=Wait-Live {
                        $files=@(Get-ChildItem -LiteralPath $destination -File -Filter '*.png')
                        if ($files.Count -ge 2) { $files }
                    } 'both stacked captures in the chosen folder'
                    Check ($saved.Count -eq 2) 'Save all wrote an unexpected number of files.'
                    $dimensions=@(foreach ($image in $saved) {
                        $bitmap=[Drawing.Bitmap]::new($image.FullName)
                        try { "$($bitmap.Width)x$($bitmap.Height)" }
                        finally { $bitmap.Dispose() }
                    })
                    $captureWidth=$sample.Width+1
                    $captureHeight=$sample.Height+1
                    Check ("${captureWidth}x${captureHeight}" -in $dimensions -and
                        "${captureHeight}x${captureWidth}" -in $dimensions) 'Save all did not preserve both orientations.'
                    $evidence.saveAll=@{ folder=$destination; files=@($saved.Name); dimensions=$dimensions }
                } finally {
                    Owned-Close $folderDialog
                    Owned-Close $second
                    Owned-Close $first
                }
            }
            Check-MenuCommand $errors 'Missing file feedback' {
                $missing=New-Card
                $caseCards.Add($missing)
                $file=New-CardFile $missing
                Remove-Item -LiteralPath $file.FullName
                Choose-CardAction $missing "Open with$ellipsis"
                $missingDialog=Card-Dialog $missing 'WinShot X'
                try {
                    Check ((Automation-Names $missingDialog) -contains 'The capture file could not be found or opened.') 'Open with did not explain that the capture file was missing.'
                    $evidence.missing=Capture 'quick-access-missing-file' $missingDialog
                } finally { Owned-Close $missingDialog }
                Owned-Close $missing
            }

            Check-MenuCommand $errors 'Open with' {
                $openWith=New-Card
                $caseCards.Add($openWith)
                try {
                    $file=New-CardFile $openWith
                    $caseFiles.Add($file.FullName)
                    Choose-CardAction $openWith "Open with$ellipsis"
                    $chooser=Card-Dialog $openWith 'Open with'
                    try {
                        $names=@(Automation-Names $chooser)
                        Check ($names -contains $file.Name -and $names -contains 'Just once') 'Open with did not show the selected file.'
                        Check ([WindowsInput]::ListBoxCount([WindowsInput]::GetDlgItem($chooser,1016)) -gt 0) 'Open with offered no registered applications.'
                        $chooserProof=Capture 'quick-access-open-with' $chooser
                    } finally { Owned-Close $chooser }
                    Check ([WindowsInput]::IsWindow($openWith)) 'Canceling Open with closed the capture.'
                    $evidence.openWith=@{ screenshot=$chooserProof; file=$file.Name; canceled=$true }
                    $before=@([WindowsInput]::Windows(0,$null,$null) | Where-Object { [WindowsInput]::IsPresented($_) })
                    Choose-CardAction $openWith "Open with$ellipsis"
                    $chooser=Card-Dialog $openWith 'Open with'
                    try {
                        $list=[WindowsInput]::GetDlgItem($chooser,1016)
                        $apps=[WindowsInput]::ListBoxItems($list)
                        $paint=[Array]::IndexOf($apps,'Paint')
                        Check ($paint -ge 0) 'Paint is missing from the registered apps for PNG files.'
                        Click-Point $list .25 .08
                        [WindowsInput]::Press([uint16[]]@(0x24))
                        for ($i=0;$i -lt $paint;$i++) { [WindowsInput]::Press([uint16[]]@(0x28)) }
                        Click-Point ([WindowsInput]::GetDlgItem($chooser,1)) .5 .5
                        Wait-Live { ![WindowsInput]::IsWindow($chooser) } 'Open with to accept Paint' | Out-Null
                        $opened=Wait-Live {
                            foreach ($window in [WindowsInput]::Windows(0,$null,$null) | Where-Object { $_ -notin $before }) {
                                if ([WindowsInput]::IsPresented($window) -and
                                    [WindowsInput]::Title($window).Contains($file.BaseName) -and
                                    (Get-Process -Id ([WindowsInput]::ProcessId($window)) -ErrorAction SilentlyContinue).ProcessName -eq 'mspaint') {
                                    return $window
                                }
                            }
                        } 'Paint to open the selected capture'
                        try { $evidence.openWith.selectedApp=Capture 'quick-access-open-with-paint' $opened }
                        finally { Owned-Close $opened }
                    } finally { Owned-Close $chooser }
                } finally { Owned-Close $openWith }
            }

            Check-MenuCommand $errors 'Windows Share' {
                $send=New-Card
                $caseCards.Add($send)
                $file=New-CardFile $send
                $caseFiles.Add($file.FullName)
                $before=@([WindowsInput]::Windows(0,$null,$null) | Where-Object { [WindowsInput]::IsPresented($_) })
                Choose-CardAction $send "Share$ellipsis"
                $names=@($file.Name,$file.BaseName)
                $share=Find-ShareSurface $before $names $send
                if ($share.fallback) {
                    $evidence.share=Test-BlipFallback $share.fallback $file
                    throw 'Windows Share did not request the file. The Blip handoff was verified separately.'
                }
                $shareError=$null
                try {
                    Wait-Live { Has-AutomationName $share.window $names } 'the selected capture in Windows Share' 12000 | Out-Null
                    $shareProof=Capture 'quick-access-windows-share' $share.window
                } catch { $shareError=$_.Exception.Message }
                try {
                    if ($share.hosted) {
                        [WindowsInput]::Press([uint16[]]@(0x1B))
                        Wait-Live {
                            [WindowsInput]::IsWindow($share.window) -and !(Has-AutomationName $share.window $names)
                        } 'hosted Windows Share to dismiss' | Out-Null
                    } else { Dismiss-ShellSurface $share.window -Share }
                }
                catch {
                    if ($shareError) { throw "$shareError $($_.Exception.Message)" }
                    throw
                }
                if ($shareError) { throw $shareError }
                $evidence.share=@{ screenshot=$shareProof; capture=$file.Name; closed=$true }
                Owned-Close $send
            }

            if ($errors.Count) {
                $failure=[InvalidOperationException]::new(($errors -join ' | '))
                $failure.Data['partialEvidence']=$evidence
                throw $failure
            }
            $evidence
        } finally {
            foreach ($window in $caseCards) {
                if ([WindowsInput]::IsWindow($window)) { [WindowsInput]::Close($window) }
            }
            foreach ($path in $caseFiles) {
                if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
            }
        }
    } 'quick-access-fixture-card'
    Case 'quick-access-media-menu' {
        $existing=@([WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access'))
        Open-Selector 'record'
        [WindowsInput]::Drag($sample.X,$sample.Y,$sample.Right,$sample.Bottom)
        Start-Sleep -Milliseconds 350
        [WindowsInput]::Press([uint16[]]@(0x0D))
        $settingsHud=Surface ($prefix+'Recorder')
        $setup=[WindowsInput]::Bounds($settingsHud,$true)
        $scale=[WindowsInput]::GetDpiForWindow($settingsHud)/96
        $margin=($setup.Width-456*$scale)/2
        [WindowsInput]::Click(($setup.X+[int]($margin+95*$scale)),($setup.Y+[int]($margin+125*$scale)),$false)
        $saveDialog=Wait-Live {
            [WindowsInput]::Windows($hostProcess.Id,'#32770',$null) |
                Where-Object { [WindowsInput]::GetWindow($_,4) -eq $settingsHud -and
                    [WindowsInput]::VisibleChild($_,'Edit') -ne [IntPtr]::Zero } | Select-Object -First 1
        } 'the recorder-owned Save dialog'
        $file=Join-Path $exports 'live-media-card.mp4'
        try {
            Focus-Surface $saveDialog
            [WindowsInput]::Press([uint16[]]@(0x11,0x41))
            [WindowsInput]::Type($file)
            [WindowsInput]::Press([uint16[]]@(0x0D))
            Wait-Live { ![WindowsInput]::IsWindow($saveDialog) } 'the recorder to accept the output path' | Out-Null
            $live=Wait-Live {
                if ([WindowsInput]::IsWindow($settingsHud)) {
                    $bounds=[WindowsInput]::Bounds($settingsHud,$true)
                    if ($bounds.Width -lt $setup.Width*.75) { $bounds }
                }
            } 'live recording controls' 12000
        } catch {
            $reason=$_.Exception.Message
            Owned-Close $saveDialog
            Owned-Close $settingsHud
            throw $reason
        }
        Start-Sleep -Milliseconds 1750
        $margin=($live.Width-238*$scale)/2
        [WindowsInput]::Click(($live.X+[int]($margin+176*$scale)),($live.Y+[int]($margin+20*$scale)),$false)
        $recorded=Wait-Live { Get-Item -LiteralPath $file -ErrorAction SilentlyContinue } 'the saved recording' 12000
        Check ($recorded.Length -gt 1024) 'The recording did not produce an MP4.'
        try {
            $mediaCard=Wait-Live {
                [WindowsInput]::Windows($hostProcess.Id,$prefix+'CaptureCard','Quick Access') |
                    Where-Object { $_ -notin $existing } | Select-Object -First 1
            } 'saved recording Quick Access card' 12000
        } catch {
            $probe=Start-Native ('--edit "'+$file+'"')
            try {
                $opened=Surface ($prefix+'MediaEditor') 'WinShot X Video Trimmer' $probe.Id
                $proof=Capture 'media-without-card-editor' $opened
                Owned-Close $opened
            } catch { throw "WinShot saved the MP4 ($($recorded.Length) bytes) but did not show a media card or open the saved recording in the Video Trimmer. File: $file" }
            throw "The saved MP4 opened in the Video Trimmer, but no recording Quick Access card appeared. File: $file. Evidence: $proof"
        }
        if ($results['quick-access-file-drag'].status -eq 'PASS') {
            Case 'quick-access-recording-file-drag' {
                @{ received=(Drop-CardFile $mediaCard $file); original=$file }
            }
        }
        Click-Point $mediaCard .42 .34 -Right
        $popup=Menu $hostProcess.Id
        try {
            $ellipsis=[char]0x2026
            $rows=Menu-Equals $popup @('Open',"Edit video`tCtrl+E",'---',"Save a copy$ellipsis`tCtrl+S",
                '---',"Open with$ellipsis",'Show in folder','Move to Recycle Bin','---',"Share$ellipsis",
                '---',"Save all$ellipsis",'Close all','Temporarily hide',"Close`tCtrl+W")
            $shot=Capture 'quick-access-media-menu' $popup
            [WindowsInput]::ChooseMenuRow($popup,1)
            $mediaWindow=Surface ($prefix+'MediaEditor') 'WinShot X Video Trimmer'
            Owned-Close $mediaWindow
            @{ capturedMedia=$file; rows=$rows; screenshot=$shot; editOpened=$mediaWindow.ToInt64() }
        } finally {
            if ([WindowsInput]::Windows($hostProcess.Id,'#32768',$null).Count) { [WindowsInput]::Press([uint16[]]@(0x1B)) }
        }
    } 'recording-hud-ratios'
    Case 'window-capture-overlapping-foreign' {
        Close-Cards
        $back=Plain-Form 'Eval back window' ([Drawing.Rectangle]::new(300,250,520,340)) ([Drawing.Color]::FromArgb(32,192,64))
        $front=Plain-Form 'Eval front window' ([Drawing.Rectangle]::new(580,390,460,320)) ([Drawing.Color]::FromArgb(200,40,40))
        try {
            $front.Activate(); [Windows.Forms.Application]::DoEvents()
            $backBounds=[WindowsInput]::Bounds($back.Handle,$false); $frontBounds=[WindowsInput]::Bounds($front.Handle,$false)
            Check ([WindowsInput]::AllowSetForegroundWindow($hostProcess.Id)) 'Could not grant the eval host foreground access.'
            Invoke-Action 'window'
            $selector=Surface ($prefix+'Selector'); Focus-Surface $selector
            $backEdge=[Drawing.Rectangle]::new(($backBounds.X-2),($backBounds.Y+40),6,6)
            $frontEdge=[Drawing.Rectangle]::new(($frontBounds.X-2),($frontBounds.Bottom-60),6,6)
            [WindowsInput]::Move(($backBounds.X+60),($backBounds.Y+60))
            Wait-Live { ![WindowsInput]::FindColor($backEdge,0x0A84FF).IsEmpty } 'the highlight on the back window' 3000 | Out-Null
            $hoverBack=Capture 'window-snap-back' $selector
            [WindowsInput]::Move(($frontBounds.Right-60),($frontBounds.Bottom-60))
            Wait-Live { ![WindowsInput]::FindColor($frontEdge,0x0A84FF).IsEmpty -and [WindowsInput]::FindColor($backEdge,0x0A84FF).IsEmpty } 'the highlight to follow the front window' 3000 | Out-Null
            $hoverFront=Capture 'window-snap-front' $selector
            [WindowsInput]::Move(($backBounds.X+60),($backBounds.Y+60))
            Start-Sleep -Milliseconds 400
            [WindowsInput]::Click(($backBounds.X+60),($backBounds.Y+60),$false)
            $card=Wait-Card @()
            $image=Card-Pixels $card
            try {
                Check ($image.Width -eq $backBounds.Width -and $image.Height -eq $backBounds.Height) "Window output is $($image.Width)x$($image.Height); window is $($backBounds.Width)x$($backBounds.Height)."
                $hidden=$image.GetPixel(($frontBounds.X-$backBounds.X+80),($frontBounds.Y-$backBounds.Y+80))
                Check (Near-Color $hidden 32 192 64) "The overlapping window is in the output: $hidden."
            } finally { $image.Dispose() }
            @{ snapBack=$hoverBack; snapFront=$hoverFront; card=(Capture 'window-capture-card' $card); backBounds=$backBounds.ToString(); occludedPixelsFromChosenWindow=$true }
        } finally {
            if ([WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count) { [WindowsInput]::Press([uint16[]]@(0x1B)) }
            $front.Close(); $front.Dispose(); $back.Close(); $back.Dispose(); Close-Cards
        }
    } 'isolated-app'
    Case 'fullscreen-self-timer' {
        Close-Cards
        Prepare-Selector
        $watch=[Diagnostics.Stopwatch]::StartNew()
        Invoke-Action 'self-timer'
        $countdown=Surface ($prefix+'Countdown')
        $badge=[WindowsInput]::Bounds($countdown,$false)
        $first=[WindowsInput]::Title($countdown)
        $shown=Capture 'self-timer-countdown' $countdown
        $clicks=$fixtureClicks
        [WindowsInput]::Click(($badge.X+[int]($badge.Width/2)),($badge.Y+[int]($badge.Height/2)),$false)
        Wait-Live { $fixtureClicks -gt $clicks } 'a click through the countdown' 1500 | Out-Null
        Check ([WindowsInput]::GetForegroundWindow() -eq $fixture.Handle) 'The countdown took focus.'
        # Painted after the countdown starts, under the badge: it must appear and the badge must not.
        $panel=Color-Panel $badge ([Drawing.Color]::Magenta)
        try {
            $card=Wait-Card @()
            $elapsed=$watch.ElapsedMilliseconds
            Check ($first -eq '3' -and $elapsed -ge 2900) "Countdown started at '$first' and captured after $elapsed ms."
            Check ([WindowsInput]::Windows($hostProcess.Id,$prefix+'Countdown',$null).Count -eq 0) 'The countdown stayed on screen.'
            $image=Card-Pixels $card
            try {
                foreach ($fx in .1,.5,.9) { foreach ($fy in .1,.5,.9) {
                    $pixel=$image.GetPixel(($badge.X+[int]($badge.Width*$fx)),($badge.Y+[int]($badge.Height*$fy)))
                    Check (Near-Color $pixel 255 0 255) "The countdown or a stale screen is in the output: $pixel."
                } }
            } finally { $image.Dispose() }
            @{ countdown=$shown; configuredSeconds=3; capturedAfterMs=$elapsed; clickPassedThrough=$true; absentFromOutput=$true }
        } finally { $fixture.Controls.Remove($panel); $panel.Dispose(); $fixture.Refresh(); Close-Cards }
    } 'isolated-app'
    Case 'region-self-timer' {
        Close-Cards
        Prepare-Selector
        $region=[Drawing.Rectangle]::new(330,330,320,220)
        $null=Start-Native '"winshot://capture-area?delay=4"'
        $selector=Surface ($prefix+'Selector'); Focus-Surface $selector
        [WindowsInput]::Drag($region.X,$region.Y,($region.Right-1),($region.Bottom-1))
        $countdown=Surface ($prefix+'Countdown')
        $watch=[Diagnostics.Stopwatch]::StartNew()
        $shown=Capture 'region-timer-countdown' $countdown
        Check ([WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count -eq 0) 'The selector was still open during the countdown.'
        $panel=Color-Panel $region ([Drawing.Color]::Magenta)
        try {
            $card=Wait-Card @() 10000
            $elapsed=$watch.ElapsedMilliseconds
            Check ($elapsed -ge 3400) "The region was captured after only $elapsed ms."
            $image=Card-Pixels $card
            try {
                Check ($image.Width -eq $region.Width -and $image.Height -eq $region.Height) "Region output is $($image.Width)x$($image.Height)."
                foreach ($fx in .05,.5,.95) { foreach ($fy in .05,.5,.95) {
                    $pixel=$image.GetPixel([int](($image.Width-1)*$fx),[int](($image.Height-1)*$fy))
                    Check (Near-Color $pixel 255 0 255) "A change made during the countdown is missing: $pixel."
                } }
            } finally { $image.Dispose() }
            @{ countdown=$shown; capturedAfterMs=$elapsed; region=$region.ToString(); changeDuringCountdownCaptured=$true }
        } finally { $fixture.Controls.Remove($panel); $panel.Dispose(); $fixture.Refresh(); Close-Cards }
    } 'isolated-app'
    Case 'selector-loupe-display-edge' {
        $screen=[Windows.Forms.Screen]::PrimaryScreen.Bounds
        $px=$screen.Right-3; $py=$screen.Top+[int]($screen.Height/2)
        $grid=[Drawing.Bitmap]::new(40,40)
        for ($x=0;$x -lt 40;$x++) { for ($y=0;$y -lt 40;$y++) { $grid.SetPixel($x,$y,[Drawing.Color]::FromArgb(($x*6),($y*6),(($x+$y)%2*200))) } }
        $box=[Windows.Forms.PictureBox]::new()
        $box.SetBounds(($screen.Right-40-$fixture.Left),($py-20-$fixture.Top),40,40)
        $box.Image=$grid
        $fixture.Controls.Add($box)
        try {
            $fixture.Refresh()
            Prepare-Selector
            Start-Sleep -Milliseconds 200
            $source=[WindowsInput]::Screenshot([Drawing.Rectangle]::new(($screen.Right-15),($py-7),15,15))
            Open-Selector 'region'
            $selector=Surface ($prefix+'Selector')
            [WindowsInput]::Move(($px-60),$py)
            [WindowsInput]::Move($px,$py)
            [WindowsInput]::Press([uint16[]]@(0x12))
            Start-Sleep -Milliseconds 500
            $s=[WindowsInput]::GetDpiForWindow($selector)/96.0
            $cell=[Math]::Max(1,[Math]::Round(8*$s)); $edge=15*$cell
            $left=$px-[Math]::Round(24*$s)-$edge
            $top=$py+[Math]::Round(52*$s)
            if ($top+$edge+[Math]::Round(58*$s) -gt $screen.Height) { $top=$py-[Math]::Round(56*$s)-$edge }
            $live=[WindowsInput]::Screenshot([Drawing.Rectangle]::new($left,$top,$edge,$edge))
            $shot=Capture 'selector-loupe-edge' $selector
            $compared=0; $bad=[Collections.Generic.List[string]]::new()
            try {
                for ($i=0;$i -lt 15;$i++) { for ($j=0;$j -lt 15;$j++) {
                    # The crosshair covers the cursor's row and column; the rounded corners clip the outer cells.
                    if ($i -eq 12 -or $j -eq 7 -or (($i -le 1 -or $i -ge 13) -and ($j -le 1 -or $j -ge 13))) { continue }
                    $want=$source.GetPixel($i,$j)
                    $got=$live.GetPixel([int]($i*$cell+$cell/2),[int]($j*$cell+$cell/2))
                    $compared++
                    if (!(Near-Color $got $want.R $want.G $want.B)) { $bad.Add("$i,$j want $($want.Name) got $($got.Name)") }
                } }
            } finally { $source.Dispose(); $live.Dispose() }
            Check ($compared -ge 150 -and $bad.Count -eq 0) "$($bad.Count) of $compared magnified cells differ: $(($bad | Select-Object -First 6) -join '; ')"
            @{ screenshot=$shot; comparedCells=$compared; lens="$left,$top,$edge"; cursor="$px,$py"; flippedLeftOfCursor=$true }
        } finally {
            if ([WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count) { [WindowsInput]::Press([uint16[]]@(0x1B)) }
            $fixture.Controls.Remove($box); $box.Dispose(); $grid.Dispose()
        }
    } 'isolated-app'
    Case 'selector-input-and-focus-restore' {
        Close-Cards
        $other=Plain-Form 'Eval focused app' ([Drawing.Rectangle]::new(360,300,420,200)) ([Drawing.Color]::White)
        $typeBox=[Windows.Forms.TextBox]::new(); $typeBox.SetBounds(20,20,300,30); $other.Controls.Add($typeBox)
        try {
            Check ([WindowsInput]::SetForegroundWindow($other.Handle)) 'The focused app could not take the foreground.'
            $typeBox.Focus() | Out-Null
            $rounds=foreach ($cancel in @($true,$false)) {
                [WindowsInput]::Press([uint16[]]@(0x11,0x12,0x10,0x77))
                $selector=Surface ($prefix+'Selector')
                Wait-Live { [WindowsInput]::GetForegroundWindow() -eq $selector } 'the overlay to accept input' 3000 | Out-Null
                if ($cancel) { [WindowsInput]::Press([uint16[]]@(0x1B)) }
                else { [WindowsInput]::Drag(380,380,620,470) }
                Wait-Live { [WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count -eq 0 } 'the overlay to close' 3000 | Out-Null
                Wait-Live { [WindowsInput]::GetForegroundWindow() -eq $other.Handle } 'foreground to return to the focused app' 3000 | Out-Null
                $before=$typeBox.Text
                [WindowsInput]::Press([uint16[]]@(0x41))
                Wait-Live { $typeBox.Text.Length -gt $before.Length } 'typing to reach the focused app' 2000 | Out-Null
                if ($cancel) { 'escape' } else { 'capture' }
            }
            @{ restoredAfter=@($rounds); typed=$typeBox.Text }
        } finally { $other.Close(); $other.Dispose(); Close-Cards }
    } 'isolated-app'
    Case 'ocr-denied-and-missing-language' {
        [Windows.Forms.Clipboard]::SetText('keep this')
        $sequence=[WindowsInput]::GetClipboardSequenceNumber()
        $desktops=[WindowsInput]::BlockDesktop()
        try {
            Invoke-Action 'ocr'
            Start-Sleep -Milliseconds 700
        } finally { [WindowsInput]::RestoreDesktop($desktops) }
        $denied=Wait-Notification 'Windows denied access to the selected screen contents.' 'ocr-denied-feedback' 4000
        Check ([WindowsInput]::GetClipboardSequenceNumber() -eq $sequence) 'The denied OCR changed the clipboard.'
        $original=Get-Content -LiteralPath $nativeIni -Raw
        Stop-Host
        try {
            Set-NativeKey 'OcrLanguage' 'mi-NZ'
            Start-Host
            Start-Sleep -Milliseconds 1500
            Open-Selector 'ocr'
            [WindowsInput]::Drag(100,100,700,260)
            $missing=Wait-Notification 'The selected OCR language is unavailable. Install its Windows language pack.' 'ocr-missing-language-feedback'
            Check ([WindowsInput]::GetClipboardSequenceNumber() -eq $sequence) 'The missing-language OCR changed the clipboard.'
            Stop-Host
        } finally {
            Set-Content -LiteralPath $nativeIni -Value $original -Encoding Unicode -NoNewline
            if ($hostProcess.HasExited) { Start-Host }
        }
        @{ denied=$denied; missingLanguage=$missing; clipboardPreserved=$true; deniedBy='temporary input desktop'; missingTag='mi-NZ' }
    } 'isolated-app'
    Case 'local-data-per-user' {
        $history=Join-Path $workLocal 'NativeHistory.txt'
        Check ((Test-Path -LiteralPath $nativeIni) -and (Test-Path -LiteralPath $history)) 'Settings or history is missing from its per-user root.'
        $entries=@(Get-Content -LiteralPath $history | Where-Object { $_ })
        Check ($entries.Count -gt 0) 'History has no entries after local captures.'
        $tcp=@(Get-NetTCPConnection -OwningProcess $hostProcess.Id -ErrorAction SilentlyContinue)
        $udp=@(Get-NetUDPEndpoint -OwningProcess $hostProcess.Id -ErrorAction SilentlyContinue)
        Check ($tcp.Count -eq 0 -and $udp.Count -eq 0) "The local app holds network endpoints: $($tcp.Count) TCP, $($udp.Count) UDP."
        @{ settings=$nativeIni; history=$history; historyEntries=$entries.Count; exports=$exports; networkEndpoints=0; accountRequired=$false }
    } 'isolated-app'
    Case 'hotkey-conflict-unbound-and-defaults' {
        $original=Get-Content -LiteralPath $nativeIni -Raw
        Stop-Host
        $held=$false
        try {
            $held=[WindowsInput]::RegisterHotKey([IntPtr]::Zero,77,7,0x78)
            Check $held 'The harness could not take ownership of Ctrl+Alt+Shift+F9.'
            Start-Host
            $conflict=Wait-Notification 'Some shortcuts are already in use. You can still use the tray menu.' 'hotkey-conflict-feedback'
            Start-Sleep -Milliseconds 1000
            Prepare-Selector
            [WindowsInput]::Press([uint16[]]@(0x11,0x12,0x10,0x77))
            $selector=Surface ($prefix+'Selector'); Focus-Surface $selector
            [WindowsInput]::Press([uint16[]]@(0x1B))
            Wait-Live { [WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count -eq 0 } 'the selector to close' | Out-Null
            Check ([WindowsInput]::PostTrayContextCallback([WindowsInput]::NativeHost())) 'Could not open the eval tray menu.'
            $popup=Menu $hostProcess.Id
            try {
                $ids=[WindowsInput]::MenuIds($popup)
                # Owner-drawn rows: check the command ids for the unbound previous-region, measure and pin-last commands.
                foreach ($id in 10,11,42) { Check ($ids -contains $id) "Unbound command $id is not in the tray menu." }
                $menu=Capture 'hotkey-unbound-menu' $popup
            } finally { [WindowsInput]::Press([uint16[]]@(0x1B)) }
            Invoke-Action 'settings'
            $settings=Surface ($prefix+'Settings'); Focus-Surface $settings
            Click-Point $settings (156.5625/760) (34/740)
            $page=Capture 'hotkey-settings-before-restore' $settings -Client
            Click-Point $settings (97/760) (710/740)
            Wait-Live { [WindowsInput]::Windows($hostProcess.Id,'#32770',$null) | Select-Object -First 1 } 'the restore confirmation' | Out-Null
            [WindowsInput]::Press([uint16[]]@(0x59))
            Wait-Live { [WindowsInput]::Windows($hostProcess.Id,'#32770',$null).Count -eq 0 } 'the confirmation to close' | Out-Null
            $restored=Capture 'hotkey-settings-defaults' $settings -Client
            Click-Point $settings (690/760) (710/740)
            Start-Sleep -Milliseconds 600
            foreach ($dialog in @([WindowsInput]::Windows($hostProcess.Id,'#32770',$null))) { [WindowsInput]::Press([uint16[]]@(0x0D)) }
            Wait-Live { ![WindowsInput]::IsWindow($settings) } 'Settings to save' 4000 | Out-Null
            $saved=Get-Content -LiteralPath $nativeIni -Raw
            Check ($saved -match '(?m)^Hotkey0=Ctrl\+Alt\+Shift\+1\r?$') 'Restore defaults did not restore the region shortcut.'
            @{ conflict=$conflict; boundRouteOpened=$true; unboundMenu=$menu; settingsBefore=$page; settingsDefaults=$restored }
        } finally {
            if ($held) { [void][WindowsInput]::UnregisterHotKey([IntPtr]::Zero,77) }
            if (!$hostProcess.HasExited) { $hostProcess.Kill(); [void]$hostProcess.WaitForExit(3000) }
            Set-Content -LiteralPath $nativeIni -Value $original -Encoding Unicode -NoNewline
            Start-Host
        }
    } 'isolated-app'
    . (Join-Path $PSScriptRoot 'round19-cases.ps1')
    . (Join-Path $PSScriptRoot 'round20-cases.ps1')
    . (Join-Path $PSScriptRoot 'round20b-cases.ps1')
    Case 'exit-releases-owned-resources' {
        Close-Cards
        Start-Sleep -Milliseconds 1500
        $card=New-Card
        $dropped=Drop-CardFile $card ''
        Check ($dropped.StartsWith($work,[StringComparison]::OrdinalIgnoreCase)) "The drag temporary is outside the isolated TEMP: $dropped"
        $preserved=@(Get-ChildItem -LiteralPath $exports -File).Count
        Check (![WindowsInput]::RegisterHotKey([IntPtr]::Zero,78,7,0x77)) 'The app did not own its region shortcut before exit.'
        Stop-Host
        Check ($hostProcess.ExitCode -eq 0) "The app exited with code $($hostProcess.ExitCode)."
        Check (!(Test-Path -LiteralPath $dropped)) 'The owned temporary file survived exit.'
        Check (@(Get-ChildItem -LiteralPath $exports -File).Count -eq $preserved) 'Exit removed completed captures.'
        Check ([WindowsInput]::RegisterHotKey([IntPtr]::Zero,78,7,0x77)) 'The shortcut was not released.'
        [void][WindowsInput]::UnregisterHotKey([IntPtr]::Zero,78)
        Check ([WindowsInput]::Windows($hostProcess.Id,$null,$null).Count -eq 0) 'Windows stayed open after exit.'
        @{ removedTemporary=$dropped; preservedCaptures=$preserved; hotkeyReleased=$true }
    } 'isolated-app'
} catch {
    Record 'suite-error' 'FAIL' $_.Exception.Message
    $failures['suite-error'] = $_.ScriptStackTrace
} finally {
    foreach ($process in $owned) {
        $process.Refresh()
        if (!$process.HasExited) {
            $process.Kill()
            [void]$process.WaitForExit(3000)
        }
        $process.Dispose()
    }
    if ($fixture) { $fixture.Close(); $fixture.Dispose() }
    if ($restoreClipboard) {
        try {
            if ($clipboard) { [Windows.Forms.Clipboard]::SetDataObject($clipboard,$true) }
            else { [Windows.Forms.Clipboard]::Clear() }
        } catch { Record 'clipboard-restore' 'FAIL' $_.Exception.Message }
    }
    if ($baselineForeground -and [WindowsInput]::IsWindow($baselineForeground)) {
        [void][WindowsInput]::SetForegroundWindow($baselineForeground)
    }
    $counts = [ordered]@{}
    foreach ($status in @('PASS','FAIL','BLOCKED')) { $counts[$status]=@($results.Values | Where-Object status -eq $status).Count }
    $summary=[ordered]@{
        generatedUtc=[DateTime]::UtcNow.ToString('o')
        processInput='Win32 SendInput on the interactive desktop'
        screenshots='CopyFromScreen of eval-owned windows'
        executable=$Executable
        exeBytes=$(if (Test-Path -LiteralPath $Executable) { (Get-Item -LiteralPath $Executable).Length })
        work=$work
        idle=$idle
        counts=$counts
        features=$results
        comparisonFiles=$comparisons
        referenceComparisonsRequested=(!$NoComparisons)
        visualReview=@(
            'Native Settings uses eight top tabs. Some controls and their save behavior still differ from the Settings v2 contract.'
            'The native Background Composer has a live preview, gradients, solid colors, wallpaper selection and layout controls. The shipped view also has a preset picker and blurred backgrounds.'
            'The editor comparison shows the centered Arrow controls. The palettes, control shapes and window chrome still differ.'
            'The native Color Picker adds CMYK and Display-P3 controls beyond the shown shipped results reference.'
            'Comparison panels show different fixture content at their original pixel sizes.'
        )
        failureLocations=$failures
    }
    $summary | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $report -Encoding UTF8
    Write-Host "PASS $($counts.PASS), FAIL $($counts.FAIL), BLOCKED $($counts.BLOCKED). $report"
}
if ($counts.FAIL -or $counts.BLOCKED) { exit 1 }
