function Open-ScrollPanel {
    Open-Selector 'scroll'
    [WindowsInput]::Drag(180,180,539,479)
    [WindowsInput]::Press(13)
    Surface ($prefix+'Scroll')
}
function Scroll-Click($Panel,$Id) {
    Click-Point (Media-Control $Panel $Id) .5 .5
}
function Scroll-Status($Panel,$Pattern) {
    $label=Media-Control $Panel 10
    try {
        Wait-Live {
            $value=[WindowsInput]::ControlText($label)
            if ($value -match $Pattern) { $value }
        } "scrolling status $Pattern" 15000
    } catch { throw "$_ Last message was $([WindowsInput]::ControlText($label))" }
}
function With-ScrollFixture([scriptblock]$Body) {
    $parent=[ScrollFixture]::new()
    $pane=[ScrollFixture]::new()
    try {
        $parent.SetBounds((140-$fixture.Left),(140-$fixture.Top),460,380)
        $pane.SetBounds(40,40,360,300)
        $parent.Controls.Add($pane)
        $fixture.Controls.Add($parent)
        $parent.BringToFront()
        $parent.Refresh()
        [Windows.Forms.Application]::DoEvents()
        & $Body
        Check ($parent.Wheels -eq 0) 'A wheel message reached the parent instead of the selected pane.'
    } finally { $parent.Dispose(); $fixture.Refresh() }
}
Case 'scroll-calibration-and-routes' {
    foreach ($speed in 30,135) {
        $route=[int]($speed -eq 135)
        Use-Profile @{Screenshot0=$route;Screenshot1=$route;Screenshot2=1;Screenshot3=$route;QuickSaveImmediately=0} {
            With-ScrollFixture {
                $pane.Rate=$speed
                $panel=Open-ScrollPanel
                try {
                    Scroll-Click $panel 4
                    $progress=Scroll-Status $panel 'frames. Last movement'
                    $progressShot=Capture "scroll-progress-$speed" $panel
                    $end=Scroll-Status $panel 'End reached'
                    Check ($pane.Offset -eq $pane.Limit) "Stopped at $($pane.Offset)"
                    Check ($pane.MaxTicks -eq $(if ($speed -eq 30) {4} else {1})) "Wrong step $($pane.MaxTicks)"
                    $calls=$pane.Wheels
                    Start-Sleep -Milliseconds 550
                    [Windows.Forms.Application]::DoEvents()
                    Check ($calls -eq $pane.Wheels) 'Scrolling continued at the end.'
                    $seq=[WindowsInput]::GetClipboardSequenceNumber()
                    $image=Read-Capture { Scroll-Click $panel 2 }
                    try { [ScrollFixture]::Verify($image,840) } finally { $image.Dispose() }
                    $evidence=@{rate=$speed;maxTicks=$pane.MaxTicks;wheels=$calls;offset=$pane.Offset;parentWheels=$parent.Wheels;progress=$progress;panel=$progressShot;status=$end;verifiedRows=840}
                    if ($route) {
                        $editor=Surface ($prefix+'Editor') 'WinShot X Editor'
                        $card=Surface ($prefix+'CaptureCard') 'Quick Access'
                        $copied=Wait-Live { Clipboard-Image } 'the stitched image on the clipboard'
                        try { [ScrollFixture]::Verify($copied,840) } finally { if ($copied) { $copied.Dispose() } }
                        $evidence.clipboardRows=840
                        $evidence.editor=Capture 'scroll-editor' $editor
                        $evidence.card=Capture 'scroll-card' $card
                        Owned-Close $card
                        Owned-Close $editor
                    } else {
                        Check ($seq -eq [WindowsInput]::GetClipboardSequenceNumber()) 'File-only route changed the clipboard.'
                        foreach ($type in 'Editor','CaptureCard') {
                            Check (![WindowsInput]::Windows($hostProcess.Id,$prefix+$type,$null).Count) "File-only route opened $type."
                        }
                    }
                    $evidence
                } finally { Owned-Close $panel }
            }
        }
    }
} 'isolated-app'
Case 'scroll-recovery-and-cancel' {
    Use-Profile @{Screenshot0=0;Screenshot1=0;Screenshot2=1} {
        With-ScrollFixture {
            $before=@(Get-ChildItem $exports -File).Count
            $panel=Open-ScrollPanel
            Scroll-Click $panel 4
            $null=Scroll-Status $panel 'frames. Last movement'
            Scroll-Click $panel 3
            Wait-Live { ![WindowsInput]::IsWindow($panel) } 'scroll cancel' | Out-Null
            Check (@(Get-ChildItem $exports -File).Count -eq $before) 'Cancel wrote an image.'
            $pane.Offset=0; $pane.Refresh()
            $panel=Open-ScrollPanel
            try {
                $cover=Plain-Form 'Obstruction' ([Drawing.Rectangle]::new(200,230,40,50)) ([Drawing.Color]::Red)
                try {
                    $cover.TopMost=$true
                    Scroll-Click $panel 4
                    $covered=Scroll-Status $panel 'Pane covered'
                    Check (!$pane.Offset) 'Covered viewport still scrolled.'
                } finally { $cover.Dispose() }
                $pane.Rate=360
                Scroll-Click $panel 4
                $lost=Scroll-Status $panel 'Tracking lost'
                $shot=Capture 'scroll-paused' $panel
                $pane.Rate=60
                [WindowsInput]::Click(320,280,$false)
                [WindowsInput]::Wheel(480,$false)
                Wait-Live { $pane.Offset -eq 120 } 'manual return to overlapping rows' | Out-Null
                Scroll-Click $panel 1
                $resumed=Scroll-Status $panel '2 frames. Last movement: 120 px'
                [WindowsInput]::Move(320,280)
                [WindowsInput]::Click(320,280,$false)
                [WindowsInput]::Wheel(-840,$false)
                Wait-Live { $pane.Offset -eq 540 } 'manual scroll beyond overlap' | Out-Null
                Scroll-Click $panel 1
                $null=Scroll-Status $panel 'Tracking lost'
                Check ([WindowsInput]::ControlText((Media-Control $panel 2)) -eq 'Keep partial') 'Missing partial output option.'
                $image=Read-Capture { Scroll-Click $panel 2 }
                try { [ScrollFixture]::Verify($image,420) } finally { $image.Dispose() }
                @{canceled=$true;cover=$covered;lost=$lost;paused=$shot;recovered=$resumed;partialRows=420}
            } finally { Owned-Close $panel }
        }
    }
} 'isolated-app'
Case 'accessible-element-selection' {
    Use-Profile @{Screenshot0=0;Screenshot2=1} {
        $button=[Windows.Forms.Button]::new()
        $button.SetBounds(270,240,231,77)
        $button.Text='Accessible capture target'
        $fixture.Controls.Add($button)
        try {
            $fixture.Refresh()
            foreach ($child in $true,$false) {
                $image=Read-Capture {
                    Open-Selector 'window'
                    if ($child) { [WindowsInput]::Move(330,278) } else { [WindowsInput]::Move(640,390) }
                    Start-Sleep -Milliseconds 150
                    [WindowsInput]::Press(9)
                    Start-Sleep -Milliseconds 180
                    [WindowsInput]::Press(13)
                }
                try {
                    $expected=if ($child) { $button.Size } else { $fixture.Size }
                    Check ($image.Size -eq $expected) "Expected $expected got $($image.Size)"
                    @{child=$child;bounds=$image.Size.ToString()}
                } finally { $image.Dispose() }
            }
        } finally { $button.Dispose(); $fixture.Refresh() }
    }
} 'isolated-app'
Case 'desktop-icon-lifetime' {
    $icons=[WindowsInput]::DesktopIcons()
    if (!$icons) { Block 'Explorer desktop icon list is unavailable.' }
    $original=[WindowsInput]::IsWindowVisible($icons)
    try {
        Use-Profile @{HideDesktopIcons=0;Screenshot0=0;Screenshot2=1} {
            foreach ($hide in 1,0) {
                $settings=Open-CaptureSettings 0
                Click-Setting $settings 864 366
                $expected=@{HideDesktopIcons=$hide}
                Save-Settings $settings $expected
                $page=Reopen-Settings $expected "desktop-icons-$hide" 0
                foreach ($outcome in 'complete','cancel','failed-ocr','already-hidden') {
                    if ($outcome -eq 'already-hidden') { [void][WindowsInput]::ShowWindow($icons,0) }
                    $initial=[WindowsInput]::IsWindowVisible($icons)
                    Open-Selector $(if ($outcome -eq 'failed-ocr') { 'ocr' } else { 'region' })
                    $during=[WindowsInput]::IsWindowVisible($icons)
                    Check ($during -eq ($initial -and !$hide)) "Unexpected visibility during $outcome"
                    switch ($outcome) {
                        'failed-ocr' {
                            [WindowsInput]::Drag(135,325,300,380)
                            $null=Wait-Notification 'No text or QR code found in the selection.' "icons-ocr-$hide" 10000
                        }
                        'complete' {
                            $png=Read-Capture { [WindowsInput]::Drag(135,325,300,380) }
                            try { Check (Near-Color ($png.GetPixel(20,20)) 70 130 180) 'Wrong output during icon check.' }
                            finally { $png.Dispose() }
                        }
                        default { [WindowsInput]::Press(27) }
                    }
                    Wait-Live { ![WindowsInput]::Windows($hostProcess.Id,$prefix+'Selector',$null).Count -and
                        [WindowsInput]::IsWindowVisible($icons) -eq $initial } 'original icon visibility' | Out-Null
                    @{hide=$hide;action=$outcome;before=$initial;during=$during;after=[WindowsInput]::IsWindowVisible($icons);settings=$page}
                    if ($original -and !$initial) { [void][WindowsInput]::ShowWindow($icons,8) }
                }
            }
        }
    } finally {
        if ([WindowsInput]::IsWindow($icons) -and [WindowsInput]::IsWindowVisible($icons) -ne $original) {
            [void][WindowsInput]::ShowWindow($icons,$(if ($original) {8} else {0}))
        }
        Check ([WindowsInput]::IsWindowVisible($icons) -eq $original) 'Could not restore desktop icon visibility.'
    }
} 'isolated-app'
Case 'shutter-sample-routing' {
    Use-Profile @{PlaySounds=0;ShutterSound=0;Screenshot0=0;Screenshot2=1;Recording0=0;RecordSystemAudio=1} {
        foreach ($sound in 0,1,2,3,4) {
            $settings=Open-CaptureSettings 0
            if ($sound -in 0,4) { Click-Setting $settings 864 252 }
            $sampleIndex=$sound%4
            Click-Setting $settings (550+95*$sampleIndex) 290
            $expected=@{PlaySounds=[int]($sound -ne 4);ShutterSound=$sampleIndex}
            Save-Settings $settings $expected
            $page=Reopen-Settings $expected "shutter-$sound" 0
            $hostWindow=[WindowsInput]::NativeHost()
            $image=Read-Capture { Drag-Fixture }
            $image.Dispose()
            $played=[WindowsInput]::GetProp($hostWindow,'WinShotX.LastShutter').ToInt32()
            $resource=if ($sound -lt 3) { 201+$sound } else { 0 }
            Check ($played -eq $resource) "PlaySound reported resource $played for $sound"
            $row=@{settings=$page;selection=$sampleIndex;enabled=$expected.PlaySounds;playedResource=$played}
            if ($sound -eq 2) {
                Stop-Host
                Start-Host
                $hostWindow=[WindowsInput]::NativeHost()
                Drag-Fixture 'record'
                [WindowsInput]::Press(13)
                $recorder=Surface ($prefix+'Recorder')
                Focus-Surface $recorder
                [WindowsInput]::Press(13)
                $dialog=Surface '#32770'
                Focus-Surface $dialog
                $path=Join-Path $exports 'Shutter capture.mp4'
                [WindowsInput]::Press([uint16[]]@(17,65))
                [WindowsInput]::Type($path)
                [WindowsInput]::Press(13)
                Wait-Live { ![WindowsInput]::IsWindow($dialog) } 'recording path' | Out-Null
                Start-Sleep -Milliseconds 1900
                Check ([WindowsInput]::GetProp($hostWindow,'WinShotX.LastShutter') -eq [IntPtr]::Zero) 'Shutter played before recording stopped.'
                Focus-Surface $recorder
                [WindowsInput]::Press(27)
                Wait-Live { Test-Path $path } 'completed recording' 10000 | Out-Null
                $streams=Read-MediaStreams $path
                Check ($streams.codec_name -contains 'h264' -and $streams.codec_name -contains 'aac') 'Missing system audio recording.'
                $row.recording=$path
                $row.duringRecording=0
                $row.recordingSample=[WindowsInput]::GetProp($hostWindow,'WinShotX.LastShutter').ToInt32()
                Check ($row.recordingSample -eq 203) 'Missing recording sound.'
            }
            $row
        }
    }
} 'isolated-app'
Case 'tray-visibility-relaunch' {
    Use-Profile @{ShowIcon=1} {
        foreach ($show in 0,1) {
            $settings=Open-CaptureSettings 0
            Click-Setting $settings 864 328
            $expected=@{ShowIcon=$show}
            Save-Settings $settings $expected
            $page=Reopen-Settings $expected "tray-icon-$show" 0
            Start-Sleep -Milliseconds 700
            $bounds=[WindowsInput]::TrayBounds([WindowsInput]::NativeHost())
            Check ($bounds.IsEmpty -eq !$show) "ShowIcon=$show but Shell_NotifyIconGetRect returned $bounds"
            @{visible=$show;bounds=$bounds.ToString();settings=$page}
        }
    }
} 'isolated-app'
Case 'history-share-selected' {
    $path=Join-Path $work 'Selected history capture.png'
    [IO.File]::Copy($sourceImage,$path)
    Set-HistoryFixture @($path,$sourceImage)
    $window=$null
    try {
        Invoke-Action 'history'
        $window=Surface ($prefix+'History')
        $before=@([WindowsInput]::Windows(0,$null,$null) | Where-Object { [WindowsInput]::IsPresented($_) })
        Choose-HistoryAction $window ('Share'+[char]0x2026)
        $names=@('Selected history capture.png','Selected history capture')
        $share=Find-ShareSurface $before $names $window
        if ($share.fallback) { Test-BlipFallback $share.fallback (Get-Item $path); return }
        try {
            Wait-Live { Has-AutomationName $share.window $names } 'the selected history capture in Share' | Out-Null
            @{destination='Windows Share';file=$path;screenshot=(Capture 'history-share' $share.window)}
        } finally {
            if ($share.hosted) { [WindowsInput]::Press(27) }
            else { Dismiss-ShellSurface $share.window -Share }
        }
    } finally { Owned-Close $window; Restore-HistoryFixture }
} 'isolated-app'
