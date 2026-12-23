# Drive the same selector, Save dialog and recording controls as a user.
function Set-TakeOptions($Name,$Expected,[scriptblock]$Change) {
    $window=Open-CaptureSettings 3
    & $Change $window
    Save-Settings $window $Expected
    Stop-Host
    Start-Host
    $window=Open-CaptureSettings 3
    $main=Capture "$Name-settings" $window -Client
    Click-Setting $window 790 90
    Start-Sleep -Milliseconds 260
    $advanced=Capture "$Name-controls" $window -Client
    Save-Settings $window $Expected
    @{values=$Expected;settings=$main;controls=$advanced}
}
function Start-Take($Name,$Region=$sample,[int]$Countdown=0,[switch]$Hidden,[switch]$Restored,[switch]$Cancel) {
    Open-Selector 'record'
    if (!$Restored) { [WindowsInput]::Drag($Region.X,$Region.Y,($Region.Right-1),($Region.Bottom-1)) }
    [WindowsInput]::Press(13)
    $bar=Surface ($prefix+'Recorder')
    Focus-Surface $bar
    $title=[WindowsInput]::Title($bar)
    Check ($title -like "Ready * $($Region.Width) ? $($Region.Height)") "Unexpected source area $title"
    $setup=Capture "$Name-setup" $bar
    if ($Name.EndsWith('.gif')) { [WindowsInput]::Press([uint16[]]@(18,13)) }
    else { [WindowsInput]::Press(13) }
    $dialog=Surface '#32770'
    Focus-Surface $dialog
    $path=Join-Path $exports $Name
    [WindowsInput]::Press([uint16[]]@(17,65))
    [WindowsInput]::Type($path)
    [WindowsInput]::Press(13)
    Wait-Live { ![WindowsInput]::IsWindow($dialog) } 'recording path' | Out-Null
    $proof=@{setup=$setup;area=$title;dpi=[WindowsInput]::GetDpiForWindow($bar);path=$path}
    if ($Countdown) {
        Wait-Live { [WindowsInput]::Title($bar) -like "Starting in $Countdown *" } 'visible countdown' | Out-Null
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $proof.countdown=[WindowsInput]::Title($bar)
        if ($Cancel) {
            Focus-Surface $bar
            [WindowsInput]::Press(27)
            Wait-Live { ![WindowsInput]::IsWindow($bar) } 'countdown cancellation' | Out-Null
            Check (!(Get-ChildItem $exports -Filter "$Name*")) 'Canceled take left output or a partial.'
            return $proof
        }
    }
    $proof.live=Wait-Live {
        $caption=[WindowsInput]::Title($bar)
        if ($caption -like 'Recording *' -and [WindowsInput]::IsWindowVisible($bar) -ne [bool]$Hidden) { $caption }
    } 'live controls or hidden recorder' 10000
    if ($Countdown) {
        $proof.elapsedMs=$clock.ElapsedMilliseconds
        Check ([Math]::Abs($clock.ElapsedMilliseconds-1000*$Countdown) -lt 300) "Countdown timing $($proof.elapsedMs)"
    }
    $proof.visible=[WindowsInput]::IsWindowVisible($bar)
    $proof.handle=$bar.ToInt64()
    Start-Sleep -Milliseconds 250
    $proof
}
function Stop-Take($Take,[switch]$Tray,[string]$Destination=$Take.path,[string[]]$KeepPartials=@()) {
    $bar=[IntPtr]$Take.handle
    if ($Tray) {
        Prepare-Selector
        [WindowsInput]::Move(800,500)
        Check ([WindowsInput]::PostTrayContextCallback([WindowsInput]::NativeHost())) 'Tray callback failed.'
        $popup=Menu $hostProcess.Id
        $Take.menu=Menu-Equals $popup @('Pause recording','Stop recording')
        [WindowsInput]::ChooseMenuRow($popup,1)
    } else {
        Focus-Surface $bar
        $r=[WindowsInput]::Bounds($bar,$true)
        $scale=$Take.dpi/96
        [WindowsInput]::Click(($r.X+$r.Width/2+57*$scale),($r.Y+$r.Height/2),$false)
    }
    Wait-Live { ![WindowsInput]::IsWindow($bar) -and (Test-Path -LiteralPath $Destination) } 'finalized recording' 20000 | Out-Null
    $stray=@(Get-ChildItem $exports -Filter "$([IO.Path]::GetFileName($Take.path)).{*}.partial.*" |
        Where-Object { $_.Name -notin $KeepPartials })
    Check (!$stray.Count) 'Owned partial survived.'
    Check (!$hostProcess.HasExited) 'Host exited with recorder.'
    $Take.final=$Destination
    $Take.bytes=(Get-Item $Destination).Length
}
function Inspect-Take($Take,[string]$Mode,[string[]]$Options=@()) {
    $decoded=& python (Join-Path $PSScriptRoot 'verify_recording.py') $Take.final $Mode @Options
    Check ($LASTEXITCODE -eq 0) "Recording verification failed for $Mode. $decoded"
    $Take.decoded=$decoded | ConvertFrom-Json
}
function New-TestTone($Frequency) {
    $wav=Join-Path $work "signal-$Frequency.wav"
    & ffmpeg -v error -y -f lavfi -i "sine=frequency=${Frequency}:sample_rate=48000:duration=2" $wav
    Check ($LASTEXITCODE -eq 0) 'Cannot create test tone.'
    $tone=[Media.SoundPlayer]::new($wav)
    $tone.Load()
    $tone
}
Case 'recording-countdown-pause-and-stop' {
    Use-Profile @{Recording0=0;RecordSystemAudio=0;RecordingCountdownSeconds=0;ShowRecordingControls=1} {
        $panel=Color-Panel $sample ([Drawing.Color]::SeaGreen)
        $marker=Color-Panel ([Drawing.Rectangle]::new(250,180,320,180)) ([Drawing.Color]::RoyalBlue)
        $tone=New-TestTone 660
        $muted=New-TestTone 1320
        try {
            $settings=Set-TakeOptions 'pause' @{RecordSystemAudio=1;RecordingCountdownSeconds=2} {
                param($win)
                Click-Setting $win 864 367
                Click-Setting $win 790 90
                Click-Setting $win 645 181
            }
            Start-Take 'cancel.mp4' -Countdown 2 -Cancel
            $take=Start-Take 'pause.mp4' -Countdown 2
            $take.settings=$settings
            $bar=[IntPtr]$take.handle
            Check ($take.dpi -gt 96) 'High DPI required.'
            Focus-Surface $bar
            # Desktop screenshots intentionally omit the live bar. The native
            # renderer test checks its focus pixels, here exercise the focused action.
            [WindowsInput]::Press(9)
            Start-Sleep -Milliseconds 150
            $tone.PlayLooping()
            Start-Sleep -Milliseconds 1100
            [WindowsInput]::Press(32)
            $take.pause=Wait-Live { $caption=[WindowsInput]::Title($bar); if ($caption -match '^Paused [1-9]\d*s') { $caption } } 'active timer to pause'
            $muted.PlayLooping()
            $marker.BackColor=[Drawing.Color]::Red; $marker.Refresh()
            Start-Sleep -Milliseconds 1650
            Check ([WindowsInput]::Title($bar) -eq $take.pause) 'Pause advanced the timer.'
            $take.afterPause=[WindowsInput]::Title($bar)
            $tone.PlayLooping()
            $marker.BackColor=[Drawing.Color]::Gold; $marker.Refresh()
            Start-Sleep -Milliseconds 150
            [WindowsInput]::Press(32)
            $take.resumed=Wait-Live { $caption=[WindowsInput]::Title($bar); if ($caption -match '^Recording [2-9]s') { $caption } } 'timer to resume'
            Start-Sleep -Milliseconds 480
            $tone.Stop()
            Stop-Take $take
            Inspect-Take $take pause
            $take
            $settings=Set-TakeOptions 'hidden' @{RecordSystemAudio=0;RecordingCountdownSeconds=1;ShowRecordingControls=0} {
                param($win)
                Click-Setting $win 864 367
                Click-Setting $win 790 90
                Click-Setting $win 575 181
                Click-Setting $win 864 230
            }
            $marker.BackColor=[Drawing.Color]::RoyalBlue; $marker.Refresh()
            $take=Start-Take 'hidden.mp4' -Countdown 1 -Hidden
            $take.settings=$settings
            $tone.PlayLooping()
            Start-Sleep -Milliseconds 450
            $marker.BackColor=[Drawing.Color]::Gold; $marker.Refresh()
            Start-Sleep -Milliseconds 700
            $tone.Stop()
            Stop-Take $take -Tray
            Inspect-Take $take silent
            $take
            $idle=Open-CaptureSettings 3
            Save-Settings $idle @{ShowRecordingControls=0}
        } finally {
            $tone.Stop(); $muted.Stop(); $tone.Dispose(); $muted.Dispose()
            $marker.Dispose(); $panel.Dispose()
        }
    }
} 'isolated-app'
Case 'recording-gif-palette-and-timing' {
    Use-Profile @{Recording0=0;GifRate=1;GifQuality=2;GifSize=1;OptimizeGif=1} {
        $panel=Color-Panel $sample ([Drawing.Color]::SeaGreen)
        $marker=Color-Panel ([Drawing.Rectangle]::new(250,180,320,180)) ([Drawing.Color]::RoyalBlue)
        try {
            $take=Start-Take 'animated.gif'
            Start-Sleep -Milliseconds 580
            $marker.BackColor=[Drawing.Color]::Gold; $marker.Refresh()
            Start-Sleep -Milliseconds 870
            Stop-Take $take
            Inspect-Take $take gif
            $take
        } finally { $marker.Dispose(); $panel.Dispose() }
    }
} 'isolated-app'
Case 'recording-size-area-and-collision' {
    Use-Profile @{Recording0=0;RecordSystemAudio=0;RecordingCountdownSeconds=0;ShowRecordingControls=1;RecordingRate=1;RecordingQuality=0;ScaleHiDpiVideo=0;RecordingMaxResolution=0;RememberLastSelection=0;RecordingCursor=0} {
        $oversize=[Drawing.Rectangle]::new(120,120,1440,810)
        Check ($fixture.Bounds.Width -ge 1600 -and $fixture.Bounds.Height -ge 1000) "Display too small for 720p cap check: $($fixture.Bounds)"
        $panel=Color-Panel $oversize ([Drawing.Color]::SeaGreen)
        try {
            $t1=Start-Take 'r20b-native-30.mp4'
            Check ($t1.dpi -gt 96) 'High DPI required for 1x scaling check.'
            Start-Sleep -Milliseconds 500
            Stop-Take $t1
            Inspect-Take $t1 size @('640','360','30')

            $s1=Set-TakeOptions 'scale-remember' @{RecordingRate=0;RecordingQuality=2;ScaleHiDpiVideo=1;RememberLastSelection=1} {
                param($win)
                Click-Setting $win 746 177
                Click-Setting $win 831 216
                Click-Setting $win 790 90
                Click-Setting $win 864 276
                Click-Setting $win 864 434
            }
            $scale=96.0/[Math]::Max(96,$t1.dpi)
            $w1x=[Math]::Max(2,[int][Math]::Round($sample.Width*$scale/2.0,[MidpointRounding]::AwayFromZero)*2)
            $h1x=[Math]::Max(2,[int][Math]::Round($sample.Height*$scale/2.0,[MidpointRounding]::AwayFromZero)*2)
            Check ($w1x -lt $sample.Width -and $h1x -lt $sample.Height) "Expected 1x size smaller than native ($w1x x $h1x)"
            $t2=Start-Take 'r20b-scaled-60.mp4'
            $t2.settings=$s1
            Start-Sleep -Milliseconds 500
            Stop-Take $t2
            Inspect-Take $t2 size @("$w1x","$h1x",'60')
            $iniAfter=Get-Content $nativeIni -Raw
            Check ($iniAfter -match "(?m)^LastRecordingRegion=$($sample.X),$($sample.Y),$($sample.Width),$($sample.Height)\r?$") 'LastRecordingRegion was not saved.'

            Stop-Host
            Start-Host
            $t3=Start-Take 'r20b-restored.mp4' -Region $sample -Restored
            Start-Sleep -Milliseconds 450
            Stop-Take $t3
            Inspect-Take $t3 size @("$w1x","$h1x",'60')

            Stop-Host
            Set-NativeKey 'LastRecordingRegion' '99999,99999,640,360'
            Start-Host
            Open-Selector 'record'
            [WindowsInput]::Press(13)
            Start-Sleep -Milliseconds 300
            Check (![WindowsInput]::Windows($hostProcess.Id,$prefix+'Recorder',$null).Count) 'Off-screen LastRecordingRegion opened recorder.'
            [WindowsInput]::Press(27)
            Wait-Live { ![WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count } 'selector cancel after off-screen check' | Out-Null

            $s2=Set-TakeOptions 'cap-720p' @{RecordingRate=1;RecordingQuality=1;RememberLastSelection=0;RecordingMaxResolution=3;ScaleHiDpiVideo=0} {
                param($win)
                Click-Setting $win 652 177
                Click-Setting $win 719 216
                Click-Setting $win 790 90
                Click-Setting $win 864 276
                Click-Setting $win 835 390
                Click-Setting $win 864 434
            }
            $iniCleared=Get-Content $nativeIni -Raw
            Check ($iniCleared -match '(?m)^LastRecordingRegion=0,0,0,0\r?$') 'Disabling RememberLastSelection did not clear saved area.'
            Open-Selector 'record'
            [WindowsInput]::Press(13)
            Start-Sleep -Milliseconds 300
            Check (![WindowsInput]::Windows($hostProcess.Id,$prefix+'Recorder',$null).Count) 'Disabled RememberLastSelection still restored an area.'
            [WindowsInput]::Press(27)
            Wait-Live { ![WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count } 'selector cancel after disable check' | Out-Null

            $existing=Join-Path $exports 'r20b-collision.mp4'
            $unrelatedName='r20b-collision.mp4.{00000000-0000-0000-0000-000000000001}.partial.mp4'
            $unrelated=Join-Path $exports $unrelatedName
            # Collide with a decoded H.264 take. Verify its contents again after
            # publishing the next take, independently of the new file's name.
            [IO.File]::Copy($t1.final,$existing)
            $originalHash=(Get-FileHash -LiteralPath $existing).Hash
            [IO.File]::WriteAllText($unrelated,'unrelated-partial-sentinel')
            $t4=Start-Take 'r20b-collision.mp4' -Region $oversize
            $t4.settings=$s2
            Start-Sleep -Milliseconds 500
            $renamed=Join-Path $exports 'r20b-collision (2).mp4'
            Stop-Take $t4 -Destination $renamed -KeepPartials @($unrelatedName)
            $t4.preservedHash=(Get-FileHash -LiteralPath $existing).Hash
            Check ($t4.preservedHash -eq $originalHash) 'Collision overwrote existing recording.'
            $preserved=@{final=$existing}
            Inspect-Take $preserved size @('640','360','30')
            $t4.preserved=$preserved
            Check ([IO.File]::ReadAllText($unrelated) -eq 'unrelated-partial-sentinel') 'Unrelated partial file was modified or deleted.'
            Inspect-Take $t4 size @('1280','720','30')

            $s3=Set-TakeOptions 'cap-orig' @{RecordingMaxResolution=0} {
                param($win)
                Click-Setting $win 790 90
                Click-Setting $win 538 390
            }
            $t5=Start-Take 'r20b-oversize-orig.mp4' -Region $oversize
            $t5.settings=$s3
            Start-Sleep -Milliseconds 500
            Stop-Take $t5
            Inspect-Take $t5 size @('1440','810','30')

            # The 1200-pixel panel can exceed the 1080p height limit. At 4K
            # the same source must be left at its native size, never upscaled.
            $tall=[Drawing.Rectangle]::new(80,40,1600,1100)
            if (!$fixture.Bounds.Contains($tall)) { Block 'Requires 1680 x 1140 to exercise the 1080p limit.' }
            $extra=foreach ($cap in 2,1) {
                $settings=Set-TakeOptions "limit-$cap" @{RecordingRate=2;RecordingMaxResolution=$cap} {
                    param($win)
                    Click-Setting $win 840 177
                    Click-Setting $win 790 90
                    Click-Setting $win (538+99*$cap) 390
                }
                $take=Start-Take "limit-$cap.mp4" -Region $tall
                $take.settings=$settings
                Start-Sleep -Milliseconds 800
                Stop-Take $take
                if ($cap -eq 2) { Inspect-Take $take size @('1570','1080','24') }
                else { Inspect-Take $take size @('1600','1100','24') }
                $take
            }
            @{native30=$t1;scaled60=$t2;restored=$t3;collision720p=$t4;oversizeOrig=$t5;limits24=$extra;offScreenRecovered=$true;disabledCleared=$true}
        } finally { $panel.Dispose() }
    }
} 'isolated-app'
Case 'recording-overlays-and-cursor' {
    Use-Profile @{Recording0=0;RecordSystemAudio=0;RecordingCountdownSeconds=0;ShowRecordingControls=1;RecordingRate=1;ScaleHiDpiVideo=0;RecordingMaxResolution=0;RecordingCursor=0;RecordClicks=0;RecordKeystrokes=0;HideCursorWhenTyping=0;KeystrokesCommandOnly=1;KeystrokePosition=4} {
        $panel=Color-Panel $sample ([Drawing.Color]::SeaGreen)
        $cx=180; $cy=180
        $sx=$sample.X+$cx; $sy=$sample.Y+$cy
        try {
            $s1=Set-TakeOptions 'overlay-cmd' @{RecordClicks=1;RecordKeystrokes=1;RecordingCursor=1;HideCursorWhenTyping=1;KeystrokesCommandOnly=1;KeystrokePosition=0} {
                param($win)
                Click-Setting $win 864 515
                Click-Setting $win 864 548
                Click-Setting $win 864 581
                Click-Setting $win 790 90
                Click-Setting $win 864 534
                Click-Setting $win 392 627
            }
            $t1=Start-Take 'overlay-cmd.mp4'
            $t1.settings=$s1
            [WindowsInput]::Move($sx,$sy)
            Start-Sleep -Milliseconds 500
            [WindowsInput]::Click($sx,$sy,$false)
            Start-Sleep -Milliseconds 550
            [WindowsInput]::Press(65)
            Start-Sleep -Milliseconds 150
            [WindowsInput]::Press(66)
            Start-Sleep -Milliseconds 1250
            [WindowsInput]::Press(113)
            Start-Sleep -Milliseconds 600
            Stop-Take $t1
            Inspect-Take $t1 overlay @('cmd',"$cx","$cy")

            $s2=Set-TakeOptions 'overlay-typing' @{RecordClicks=0;RecordKeystrokes=1;RecordingCursor=1;HideCursorWhenTyping=0;KeystrokesCommandOnly=0;KeystrokePosition=5} {
                param($win)
                Click-Setting $win 864 515
                Click-Setting $win 790 90
                Click-Setting $win 864 534
                Click-Setting $win 864 575
                Click-Setting $win 842 627
            }
            $t2=Start-Take 'overlay-typing.mp4'
            $t2.settings=$s2
            [WindowsInput]::Move($sx,$sy)
            Start-Sleep -Milliseconds 400
            [WindowsInput]::Click($sx,$sy,$false)
            Start-Sleep -Milliseconds 450
            [WindowsInput]::Press(65)
            Start-Sleep -Milliseconds 150
            [WindowsInput]::Press(66)
            Start-Sleep -Milliseconds 600
            Stop-Take $t2
            Inspect-Take $t2 overlay @('typing',"$cx","$cy")

            $positions=foreach ($position in 1..4) {
                $settings=Set-TakeOptions "anchor-$position" @{KeystrokePosition=$position} {
                    param($win)
                    Click-Setting $win 790 90
                    Click-Setting $win (392+90*$position) 627
                }
                $take=Start-Take "anchor-$position.mp4"
                $take.settings=$settings
                Focus-Surface $fixture.Handle
                [WindowsInput]::Press(113)
                Start-Sleep -Milliseconds 650
                Stop-Take $take
                Inspect-Take $take overlay @('anchor',"$cx","$cy","$position")
                $take
            }
            $s3=Set-TakeOptions 'overlay-off' @{RecordClicks=0;RecordKeystrokes=0;RecordingCursor=0} {
                param($win)
                Click-Setting $win 864 548
                Click-Setting $win 864 581
            }
            $t3=Start-Take 'overlay-off.mp4'
            $t3.settings=$s3
            [WindowsInput]::Move($sx,$sy)
            [WindowsInput]::Click($sx,$sy,$false)
            Start-Sleep -Milliseconds 350
            [WindowsInput]::Press(65)
            Start-Sleep -Milliseconds 150
            [WindowsInput]::Press(113)
            Start-Sleep -Milliseconds 500
            Stop-Take $t3
            Inspect-Take $t3 overlay @('off',"$cx","$cy")

            @{cmd=$t1;typing=$t2;otherPositions=$positions;off=$t3}
        } finally { $panel.Dispose() }
    }
} 'isolated-app'
