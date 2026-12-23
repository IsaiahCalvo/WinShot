function Use-Profile([hashtable]$Values,[scriptblock]$Body) {
    $saved=[IO.File]::ReadAllBytes($nativeIni)
    Stop-Host
    try {
        foreach ($key in $Values.Keys) { Set-NativeKey $key $Values[$key] }
        Start-Host
        & $Body
    } finally {
        if (!$hostProcess.HasExited) { $hostProcess.Kill(); [void]$hostProcess.WaitForExit(4000) }
        [IO.File]::WriteAllBytes($nativeIni,$saved)
        Start-Host
    }
}
function Open-CaptureSettings([int]$Tab=4,[switch]$Options) {
    Prepare-Selector
    Invoke-Action 'settings'
    $window=Surface ($prefix+'Settings')
    Focus-Surface $window
    Click-Point $window ((67+89.375*$Tab)/760) (34/740)
    if ($Options) { Click-Setting $window 750 90 }
    $window
}
function Click-Setting($Window,$X,$Y) {
    Click-Point $Window ((24+($X-232)*712/672)/760) ($Y/740)
}
function Save-Settings($Window,[hashtable]$Expected) {
    Click-Setting $Window 860 710
    Wait-Live { ![WindowsInput]::IsWindow($Window) } 'Settings to close' | Out-Null
    Wait-Live {
        $ini=Get-Content $nativeIni -Raw
        foreach ($key in $Expected.Keys) {
            if ($ini -notmatch ("(?m)^"+$key+'='+[regex]::Escape([string]$Expected[$key])+"\r?$")) { return $false }
        }
        $true
    } ("saved settings " + ($Expected | ConvertTo-Json -Compress)) | Out-Null
}
function Reopen-Settings([hashtable]$Expected,[string]$Name,[int]$Tab=4,[switch]$Options) {
    Stop-Host
    Start-Host
    $window=Open-CaptureSettings $Tab -Options:$Options
    Start-Sleep -Milliseconds 260
    $proof=Capture $Name $window -Client
    Save-Settings $window $Expected
    $proof
}
function Read-Capture([scriptblock]$Take) {
    $prior=@(Get-ChildItem -LiteralPath $exports -Filter '*.png' -File | ForEach-Object FullName)
    & $Take
    $file=Wait-Live { Get-ChildItem -LiteralPath $exports -Filter '*.png' -File |
        Where-Object FullName -notin $prior | Select-Object -First 1 } 'new screenshot PNG'
    [Drawing.Bitmap]::new($file.FullName)
}
function Drag-Fixture([string]$Mode='region') {
    Open-Selector $Mode
    [WindowsInput]::Drag($sample.X,$sample.Y,($sample.Right-1),($sample.Bottom-1))
}

Case 'screenshot-background-pixels' {
    Use-Profile @{Screenshot0=0;Screenshot2=1} {
        $rows=@()
        foreach ($mode in 'none','sky','coral','shadow') {
            $window=Open-CaptureSettings -Options
            switch ($mode) {
                'none' { Click-Setting $window 655 175 }
                'sky' { Click-Setting $window 810 175; Click-Setting $window 505 219 }
                'coral' { Click-Setting $window 620 219 }
                'shadow' { Click-Setting $window 864 266 }
            }
            $expected=@{ScreenshotBackground=[int]($mode -ne 'none');BackgroundColor=[int]($mode -in 'coral','shadow');BackgroundShadow=[int]($mode -eq 'shadow')}
            Save-Settings $window $expected
            $page=Reopen-Settings $expected "background-$mode" -Options
            $image=Read-Capture { Drag-Fixture }
            try {
                $pad=32*$expected.ScreenshotBackground
                Check ($image.Width -eq 640+2*$pad -and $image.Height -eq 360+2*$pad) "Wrong $mode size $($image.Size)"
                Check (Near-Color ($image.GetPixel(($pad+80),($pad+250))) 70 130 180) "Source content moved in $mode"
                $outer=$image.GetPixel(1,1)
                $margin=if ($pad) { $image.GetPixel(320,394) } else { $outer }
                if ($mode -eq 'sky') { Check (Near-Color $outer 134 206 250) "Sky is $outer" }
                elseif ($pad) { Check (Near-Color $outer 255 128 102) "Coral is $outer" }
                if ($mode -eq 'coral') { Check ($margin.R -eq $outer.R) 'Unexpected shadow' }
                if ($mode -eq 'shadow') { Check ($margin.R -lt $outer.R-40) 'Missing shadow' }
                $rows+=@{mode=$mode;size=$image.Size.ToString();border=$outer.Name;margin=$margin.Name;settings=$page}
            } finally { $image.Dispose() }
        }
        $rows
    }
} 'isolated-app'

Case 'window-wallpaper-padding-and-trim' {
    Use-Profile @{Screenshot0=0;Screenshot2=1} {
        $shape=[Drawing.Drawing2D.GraphicsPath]::new()
        $target=Plain-Form 'Rounded capture target' ([Drawing.Rectangle]::new(320,260,480,300)) ([Drawing.Color]::LimeGreen)
        try {
            $shape.AddArc(0,0,48,48,180,90); $shape.AddArc(432,0,48,48,270,90)
            $shape.AddArc(432,252,48,48,0,90); $shape.AddArc(0,252,48,48,90,90)
            $shape.CloseFigure()
            $target.Region=[Drawing.Region]::new($shape)
            foreach ($pad in -1,0,16,32,64) {
                $window=Open-CaptureSettings -Options
                if ($pad -eq 0) { Click-Setting $window 864 455 }
                if ($pad -eq 16) { Click-Setting $window 864 372 }
                $preset=@{16=0;32=1;64=2}[$pad]
                if ($pad -gt 0) { Click-Setting $window (620+106*$preset) 414 } else { $preset=1 }
                $expected=@{TrimWindowShadow=[int]($pad -ge 0);WindowBackground=[int]($pad -gt 0);WindowPadding=$preset}
                Save-Settings $window $expected
                $page=Reopen-Settings $expected "window-pad-$pad" -Options
                $image=Read-Capture {
                    $target.Activate(); $target.Refresh(); [Windows.Forms.Application]::DoEvents()
                    Check ([WindowsInput]::AllowSetForegroundWindow($hostProcess.Id)) 'Foreground grant failed.'
                    Invoke-Action 'window'
                    $selector=Surface ($prefix+'Selector'); Focus-Surface $selector
                    [WindowsInput]::Move(480,380); Start-Sleep -Milliseconds 300
                    [WindowsInput]::Click(480,380,$false)
                }
                try {
                    $p=[Math]::Max(0,$pad)
                    Check ($image.Width -eq 480+2*$p -and $image.Height -eq 300+2*$p) "Window $pad size $($image.Size)"
                    $corner=$image.GetPixel($p,$p)
                    $outside=$image.GetPixel(1,1)
                    foreach ($xy in @(@(25,2),@(240,150),@(477,260))) {
                        Check (Near-Color ($image.GetPixel(($p+$xy[0]),($p+$xy[1]))) 50 205 50) "Window content lost at $xy"
                    }
                    if ($pad -lt 0) { Check ($corner.A -eq 255) "Original corner $corner"; $original=$corner }
                    elseif (!$pad) { Check ($corner.A -eq 0 -and $image.GetPixel(479,299).A -eq 0) "Corner not transparent $corner" }
                    else { Check ($corner.A -eq 255 -and $outside.ToArgb() -ne $original.ToArgb()) "Wallpaper missing $outside" }
                    @{pad=$p;trim=($pad -ge 0);size=$image.Size.ToString();corner=$corner.Name;outer=$outside.Name;settings=$page}
                } finally { $image.Dispose() }
            }
        } finally { $target.Dispose(); $shape.Dispose() }
    }
} 'isolated-app'

Case 'selector-moving-marker' {
    Use-Profile @{Screenshot0=0;Screenshot2=1;AdjustSelection=1} {
        $panel=Color-Panel ([Drawing.Rectangle]::new(($sample.Left+120),($sample.Top+80),100,80)) ([Drawing.Color]::Magenta)
        try {
            foreach ($frozen in 1,0) {
                $window=Open-CaptureSettings
                if (!$frozen) { Click-Setting $window 864 479 }
                $expected=@{FreezeScreen=$frozen}
                Save-Settings $window $expected
                $page=Reopen-Settings $expected "freeze-$frozen"
                $panel.Left=210; $fixture.Refresh()
                $image=Read-Capture {
                    Drag-Fixture
                    Start-Sleep -Milliseconds 250
                    $panel.Left=410; $fixture.Refresh()
                    Start-Sleep -Milliseconds 300
                    $r=[WindowsInput]::FindColor($sample,0xFF00FF)
                    $x=if ($frozen) {210} else {410}
                    Check (!$r.IsEmpty -and [Math]::Abs($r.X-$x) -lt 4) "Marker at $r expected $x"
                    [WindowsInput]::Press(13)
                }
                try {
                    $x=if ($frozen) {120} else {320}
                    Check (Near-Color ($image.GetPixel(($x+15),100)) 255 0 255) "Marker missing in output at $x"
                    @{frozen=$frozen;markerOffset=$x;settings=$page}
                } finally { $image.Dispose() }
            }
        } finally { $panel.Dispose(); $fixture.Refresh() }
    }
} 'isolated-app'

Case 'selector-multiple-regions' {
    Use-Profile @{Screenshot0=0;Screenshot2=1} {
        $image=Read-Capture {
            Open-Selector 'region'
            [WindowsInput]::SetKey(16,$true)
            try {
                [WindowsInput]::Drag(130,320,229,369)
                [WindowsInput]::Drag(430,330,549,379)
            } finally { [WindowsInput]::SetKey(16,$false) }
            [WindowsInput]::Press(13)
        }
        try {
            Check ($image.Width -eq 420 -and $image.Height -eq 60) "Union $($image.Size)"
            Check ((Near-Color ($image.GetPixel(40,20)) 70 130 180) -and (Near-Color ($image.GetPixel(360,20)) 46 139 87)) 'Lost region colors'
            Check ($image.GetPixel(200,20).A -eq 0 -and $image.GetPixel(350,5).A -eq 0) 'Nonselected pixels leaked'
            @{bounds=$image.Size.ToString();left=$image.GetPixel(40,20).Name;right=$image.GetPixel(360,20).Name;gapAlpha=$image.GetPixel(200,20).A}
        } finally { $image.Dispose() }
    }
} 'isolated-app'

Case 'all-in-one-restore-and-route' {
    Use-Profile @{Screenshot0=0;Screenshot2=1;RememberAllInOne=1} {
        $image=Read-Capture { Drag-Fixture 'all'; [WindowsInput]::Press(13) }
        try {
            Check ($image.Width -eq 640 -and $image.Height -eq 360 -and (Near-Color ($image.GetPixel(80,250)) 70 130 180)) "Screenshot route $($image.Size)"
        } finally { $image.Dispose() }
        Open-Selector 'all-in-one'
        $win=Surface ($prefix+'Selector')
        $before=Capture 'all-restored-selection' $win
        $seq=[WindowsInput]::GetClipboardSequenceNumber()
        [WindowsInput]::Press(84)
        $text=Wait-Live { if ([WindowsInput]::GetClipboardSequenceNumber() -ne $seq) { Clipboard-Text } } 'restored OCR text' 10000
        Check ($text -match 'WINSHOT TEST CAPTURE' -and ($text -replace '\s','') -match '074162') "Wrong OCR region $text"
        Open-Selector 'all'
        [WindowsInput]::Press(82)
        $recorder=Surface ($prefix+'Recorder')
        $hudShot=Capture 'all-record-area' $recorder
        Focus-Surface $recorder
        [WindowsInput]::Press(13)
        $dialog=Surface '#32770'
        Focus-Surface $dialog
        $path=Join-Path $exports 'Restored.mp4'
        [WindowsInput]::Press([uint16[]]@(17,65))
        [WindowsInput]::Type($path)
        [WindowsInput]::Press(13)
        Wait-Live { ![WindowsInput]::IsWindow($dialog) } 'recording save path' | Out-Null
        Start-Sleep -Milliseconds 1800
        Focus-Surface $recorder
        [WindowsInput]::Press(27)
        Wait-Live { Test-Path $path } 'restored area recording' 10000 | Out-Null
        $stream=Read-MediaStreams $path | Where-Object codec_name -eq 'h264'
        Check ($stream.width -eq 640 -and $stream.height -eq 360 -and $stream.nb_read_frames -gt 0) 'Recording missed the restored bounds'
        @{screenshot='640x360';restored=$before;ocr=$text;record=$hudShot;stream=$stream}
    }
} 'isolated-app'

Case 'pin-last-bind-conflict-and-unbind' {
    Use-Profile @{} {
        $window=Open-CaptureSettings 1
        Click-Setting $window 650 655
        [WindowsInput]::Type('Ctrl+Alt+Shift+F11')
        $expected=@{Hotkey15='Ctrl+Alt+Shift+F11'}
        Save-Settings $window $expected
        $bound=Reopen-Settings $expected 'pin-last-bound' 1
        $card=New-Card
        Owned-Close $card
        Prepare-Selector
        [WindowsInput]::Press([uint16[]]@(17,18,16,122))
        $pin=Surface ($prefix+'Editor') 'Pinned capture'
        $proof=Capture 'pin-last-invoked' $pin
        Owned-Close $pin
        Stop-Host
        Check ([WindowsInput]::RegisterHotKey([IntPtr]::Zero,79,7,122)) 'Could not hold F11 binding'
        try {
            Start-Host
            $conflict=Wait-Notification 'Some shortcuts are already in use. You can still use the tray menu.' 'pin-last-conflict'
        } finally { [void][WindowsInput]::UnregisterHotKey([IntPtr]::Zero,79) }
        $window=Open-CaptureSettings 1
        Click-Setting $window 650 655
        [WindowsInput]::Press(8)
        $expected=@{Hotkey15='Unassigned'}
        Save-Settings $window $expected
        $unbound=Reopen-Settings $expected 'pin-last-unbound' 1
        $card=New-Card
        Owned-Close $card
        Prepare-Selector
        [WindowsInput]::Press([uint16[]]@(17,18,16,122))
        Start-Sleep -Milliseconds 550
        Check (![WindowsInput]::Windows($hostProcess.Id,$prefix+'Editor','Pinned capture').Count) 'Unbound shortcut still pinned'
        Check ([WindowsInput]::RegisterHotKey([IntPtr]::Zero,79,7,122)) 'Unbound shortcut still held'
        [void][WindowsInput]::UnregisterHotKey([IntPtr]::Zero,79)
        @{bound=$bound;pin=$proof;conflict=$conflict;unbound=$unbound}
    }
} 'isolated-app'

Case 'capture-name-and-folder' {
    Use-Profile @{Screenshot0=0;Screenshot2=1;Name='Routine'} {
        $window=Open-CaptureSettings
        Click-Setting $window 864 435
        Save-Settings $window @{AskForName=1}
        $enabled=Reopen-Settings @{AskForName=1} 'ask-name-enabled'
        $before=@(Get-ChildItem -LiteralPath $exports -File).Count
        $custom=Join-Path $exports 'Custom.png'
        foreach ($accept in $false,$true) {
            Drag-Fixture
            $dialog=Surface '#32770' 'Save capture'
            Focus-Surface $dialog
            [WindowsInput]::Press([uint16[]]@(17,65))
            [WindowsInput]::Type($custom)
            if ($accept) { [WindowsInput]::Press(13) } else { [WindowsInput]::Press(27) }
            Wait-Live { ![WindowsInput]::IsWindow($dialog) } 'save dialog close' | Out-Null
            Start-Sleep -Milliseconds 400
            Check ((Test-Path $custom) -eq $accept) "Save outcome differs from confirmation $accept"
            Check (@(Get-ChildItem -LiteralPath $exports -File).Count -eq $before+[int]$accept) 'Unexpected extra save on prompt'
        }
        $window=Open-CaptureSettings
        Click-Setting $window 864 435
        Save-Settings $window @{AskForName=0}
        $disabled=Reopen-Settings @{AskForName=0} 'ask-name-disabled'
        Drag-Fixture
        Wait-Live { Test-Path (Join-Path $exports 'Routine.png') } 'templated output' | Out-Null
        Stop-Host
        Set-NativeKey Folder ''
        Start-Host
        Drag-Fixture
        $default=Join-Path $work 'local/Captures/Routine.png'
        Wait-Live { Test-Path $default } 'default folder' | Out-Null
        $fallback=@()
        $denied=(New-Item -ItemType Directory -Path (Join-Path $work 'no-create-files')).FullName
        $originalAcl=Get-Acl -LiteralPath $denied
        $restricted=Get-Acl -LiteralPath $denied
        $restricted.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.WindowsIdentity]::GetCurrent().User,'CreateFiles','Deny'))
        try {
            Set-Acl -LiteralPath $denied -AclObject $restricted
            foreach ($bad in @((Join-Path $work 'missing'),$denied)) {
                Stop-Host
                Set-NativeKey Folder $bad
                Start-Host
                Drag-Fixture
                $dialog=Surface '#32770' 'Save capture'
                Focus-Surface $dialog
                $path=Join-Path $exports ("recovered"+$fallback.Count+".png")
                [WindowsInput]::Press([uint16[]]@(17,65))
                [WindowsInput]::Type($path)
                [WindowsInput]::Press(13)
                Wait-Live { Test-Path $path } 'recovered capture' | Out-Null
                $fallback+=$path
            }
        } finally { Set-Acl -LiteralPath $denied -AclObject $originalAcl }
        @{enabled=$enabled;disabled=$disabled;cancelled=$true;custom=$custom;default=$default;recovered=$fallback}
    }
} 'isolated-app'

Case 'selector-size-and-edge-guide' {
    Use-Profile @{Screenshot0=0;Screenshot2=1;AdjustSelection=1;CrosshairMode=1;SelectorHintSessions=0} {
        foreach ($preset in 1,2,3,0) {
            $proof=Join-Path $evidenceDir "size-$preset.png"
            $image=Read-Capture {
                Open-Selector 'region'
                $screen=[Windows.Forms.Screen]::PrimaryScreen.Bounds
                $x=$screen.Right-2; $y=$screen.Bottom-2
                [WindowsInput]::Drag(($x-319),($y-169),$x,$y)
                Start-Sleep -Milliseconds 350
                if ($preset) { [WindowsInput]::Press([uint16](48+$preset)) }
                else {
                    foreach ($code in 87,50,56,48,9,49,53,48,13) { [WindowsInput]::Press([uint16]$code) }
                }
                Start-Sleep -Milliseconds 350
                $shot=[WindowsInput]::Screenshot([Drawing.Rectangle]::new(($screen.Right-900),($screen.Bottom-540),900,540))
                try {
                    $shot.Save($proof,[Drawing.Imaging.ImageFormat]::Png)
                    Check (Near-Color ($shot.GetPixel(690,460)) 228 234 241) 'Cutout is not clear'
                    Check ($shot.GetPixel(18,18).R -lt 160) 'Outside is not dimmed'
                    # The size badge must flip above and left of the pointer, with bright type on dark chrome.
                    $bright=0; $dark=0
                    for ($u=798;$u -lt 871;$u++) {
                        for ($v=485;$v -lt 512;$v++) {
                            $color=$shot.GetPixel($u,$v)
                            if ($color.R -gt 210) { $bright++ }
                            if ($color.R -lt 55) { $dark++ }
                        }
                    }
                    Check ($bright -gt 18 -and $dark -gt 650) "Readout contrast or placement changed ($bright/$dark)"
                } finally { $shot.Dispose() }
                [WindowsInput]::Press(13)
            }
            try {
                $expected=@('280x150','320x320','320x240','320x180')[$preset]
                Check ("$($image.Width)x$($image.Height)" -eq $expected) "Preset $preset expected $expected got $($image.Size)"
                @{preset=$preset;dimensions=$expected;readout=$proof}
            } finally { $image.Dispose() }
        }
    }
} 'isolated-app'

Case 'welcome-about-and-notices' {
    Use-Profile @{} {
        Stop-Host
        $original=$script:workRoaming
        try {
            $script:workRoaming=(New-Item -ItemType Directory -Force (Join-Path $work 'first-run/WinShot')).FullName
            Start-Host
            $welcome=Wait-Notification 'Welcome to WinShot X. Press Ctrl+Alt+Shift+1 to select an area or right-click the tray icon for more tools.' 'welcome'
            Stop-Host
            Start-Host
            Start-Sleep -Milliseconds 700
            Check (![WindowsInput]::Windows($hostProcess.Id,$prefix+'Toast',$null).Count) 'Welcome repeated on relaunch'
            $window=Open-CaptureSettings 7
            $about=Capture 'about-version' $window -Client
            Click-Setting $window 580 550
            $dialog=Surface '#32770' 'Third-party notices'
            $notices=[WindowsInput]::ControlText([WindowsInput]::GetDlgItem($dialog,1020))
            $proof=Capture 'third-party-notices' $dialog
            Check ($notices.Contains('Microsoft PowerToys') -and $notices.Contains('Permission is hereby granted')) "Bundled license missing ($($notices.Length) characters)"
            Owned-Close $dialog
            Owned-Close $window
            @{welcome=$welcome;repeated=$false;about=$about;notices=$proof;characters=$notices.Length}
        } finally { $script:workRoaming=$original }
    }
} 'isolated-app'

foreach ($eventName in 'Ocr','Copy','Save') {
    Case "notification-$eventName" {
        Use-Profile @{Screenshot0=0;Screenshot1=[int]($eventName -eq 'Copy');Screenshot2=[int]($eventName -eq 'Save')} {
            foreach ($style in 0,2,1) {
                $window=Open-CaptureSettings -Options
                $y=@{Ocr=551;Copy=593;Save=635}[$eventName]
                Click-Setting $window (620+106*$style) $y
                $expected=@{"Notify$eventName"=$style}
                Save-Settings $window $expected
                $page=Reopen-Settings $expected "notify-$eventName-$style" -Options
                $seq=[WindowsInput]::GetClipboardSequenceNumber()
                if ($eventName -eq 'Save') {
                    $image=Read-Capture { Drag-Fixture }
                    $image.Dispose()
                    $message='Screenshot saved.'
                } elseif ($eventName -eq 'Copy') {
                    Drag-Fixture
                    Wait-Live { [WindowsInput]::GetClipboardSequenceNumber() -ne $seq -and [Windows.Forms.Clipboard]::ContainsImage() } 'copied image' | Out-Null
                    $message='Image copied to the clipboard.'
                } else {
                    Drag-Fixture 'ocr'
                    Wait-Live { [WindowsInput]::GetClipboardSequenceNumber() -ne $seq -and (Clipboard-Text) -match 'WINSHOT TEST CAPTURE' } 'recognized fixture' | Out-Null
                    $message='Copied recognized text to the clipboard.'
                }
                $card=$null
                if (!$style) { $card=Wait-Notification $message "in-app-$eventName" }
                $shell={ [WindowsInput]::GetProp([WindowsInput]::NativeHost(),'WinShotX.BalloonVisible') -ne [IntPtr]::Zero }
                if ($style -eq 1) { Wait-Live $shell 'NIN_BALLOONSHOW from Windows' 8500 | Out-Null }
                else { Start-Sleep -Milliseconds 700 }
                $system=& $shell
                $app=[WindowsInput]::Windows($hostProcess.Id,$prefix+'Toast',$null).Count
                Check ($app -eq [int]($style -eq 0) -and $system -eq ($style -eq 1)) "Unexpected feedback for style $style"
                @{style=$style;appCards=$app;shellBalloonShow=$system;page=$page;card=$card}
            }
        }
    } 'isolated-app'
}

Case 'selector-crosshairs-current-display' {
    Use-Profile @{ShowCrosshair=1;ShowMagnifier=2;SelectorHintSessions=5} {
        foreach ($mode in 0,1,2) {
            $window=Open-CaptureSettings 6
            Click-Setting $window (607+111*$mode) 174
            $expected=@{CrosshairMode=$mode}
            Save-Settings $window $expected
            $page=Reopen-Settings $expected "crosshair-settings-$mode" 6
            Open-Selector 'region'
            $selector=Surface ($prefix+'Selector')
            [WindowsInput]::Move(820,570)
            Start-Sleep -Milliseconds 360
            try {
                $measurements=foreach ($held in $false,$true,$false) {
                    [WindowsInput]::SetKey(17,$held)
                    Start-Sleep -Milliseconds 160
                    $strip=[WindowsInput]::Screenshot([Drawing.Rectangle]::new(620,561,30,19))
                    try {
                        $min=255; $max=0
                        for ($j=0;$j -lt 19;$j++) {
                            $v=[int]$strip.GetPixel(10,$j).R
                            $min=[Math]::Min($min,$v); $max=[Math]::Max($max,$v)
                        }
                        Check ((($max-$min) -gt 50) -eq ($mode -eq 1 -or (!$mode -and $held))) "Crosshair mode $mode Ctrl=$held red range $min-$max"
                        @{ctrl=$held;contrast=($max-$min)}
                    } finally { $strip.Dispose() }
                }
                @{mode=$mode;dpi=[WindowsInput]::GetDpiForWindow($selector);settings=$page;measurements=$measurements}
            } finally { [WindowsInput]::SetKey(17,$false); [WindowsInput]::Press(27) }
        }
    }
} 'isolated-app'
