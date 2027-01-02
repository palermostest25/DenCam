# Drives the published Studio through UI Automation with simulated cameras and saves screenshots.
# The window, clicks, pairing, recording and copying are real; only the phones are simulated.
param([Parameter(Mandatory)][string]$App, [string]$Out = "ui-test", [string]$Python = "python", [int]$Rounds = 5)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms, System.Drawing
$A = [System.Windows.Automation.AutomationElement]
New-Item -ItemType Directory -Force $Out | Out-Null
$work = Join-Path ([IO.Path]::GetTempPath()) ("dencam-ui-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$ssd = Join-Path $work "ssd"
New-Item -ItemType Directory -Force "$ssd\DenCam", "$work\studio" | Out-Null
$marker = [guid]::NewGuid().ToString()
"{`"id`":`"$marker`"}" | Set-Content "$ssd\DenCam\.dencam-destination.json"
@{ path = $ssd; markerId = $marker } | ConvertTo-Json | Set-Content "$work\studio\destination.json"
$env:DENCAM_DATA = "$work\studio"
$studio = Start-Process $App -PassThru

function Find([string]$prop, [string]$value, [int]$seconds = 20) {
    $c = New-Object System.Windows.Automation.PropertyCondition($A::$prop, $value)
    $end = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $end) {
        if ($studio.HasExited) { throw "Studio exited with $($studio.ExitCode)" }
        $studio.Refresh()
        if ($studio.MainWindowHandle -ne 0) {
            $e = $A::FromHandle($studio.MainWindowHandle).FindFirst([System.Windows.Automation.TreeScope]::Descendants, $c)
            if ($e) { return $e }
        }
        Start-Sleep -Milliseconds 200
    }
    throw "Not found: $value"
}
function Press($e) {
    # Studio disables buttons while it works, for example until every phone has answered.
    $end = (Get-Date).AddSeconds(20)
    while (-not $e.Current.IsEnabled) { if ((Get-Date) -gt $end) { throw "Still disabled: $($e.Current.Name)" }; Start-Sleep -Milliseconds 200 }
    $p = $null
    if ($e.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke() }
    else { $e.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() }
}
function Shot([string]$name) {
    Start-Sleep -Milliseconds 900
    $r = $A::FromHandle($studio.MainWindowHandle).Current.BoundingRectangle
    $b = New-Object System.Drawing.Bitmap([int]$r.Width, [int]$r.Height)
    [System.Drawing.Graphics]::FromImage($b).CopyFromScreen([int]$r.X, [int]$r.Y, 0, 0, $b.Size)
    $b.Save((Join-Path (Resolve-Path $Out) "$name.png"))
}
function SelectFirst {
    $tile = $A::FromHandle($studio.MainWindowHandle).FindAll("Descendants", (New-Object System.Windows.Automation.PropertyCondition($A::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem))) | Where-Object { $_.Current.Name -like "*Sim 1*" -or $_.FindFirst("Descendants", (New-Object System.Windows.Automation.PropertyCondition($A::NameProperty, "Sim 1"))) } | Select-Object -First 1
    $tile.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
function WaitFor([scriptblock]$test, [string]$what, [int]$seconds = 40) {
    $end = (Get-Date).AddSeconds($seconds)
    while (-not (& $test)) { if ((Get-Date) -gt $end) { throw "Timed out: $what" }; Start-Sleep -Milliseconds 300 }
    Write-Host "ok: $what"
}

function Shows([string]$part, [int]$seconds = 30) {
    WaitFor { $A::FromHandle($studio.MainWindowHandle).FindAll("Descendants", (New-Object System.Windows.Automation.PropertyCondition($A::ControlTypeProperty, [System.Windows.Automation.ControlType]::Text))) | Where-Object { try { $_.Current.Name -like "*$part*" } catch { $false } } } "shown: $part" $seconds
}
function Choose([string]$id, [string]$item) {
    $box = Find "AutomationIdProperty" $id
    $box.GetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern).ScrollIntoView()
    $box.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Press (Find "NameProperty" $item)
}

$sim = $null; $audacity = $null
try {
    Find "AutomationIdProperty" "AddCamera" 60 | Out-Null
    Shot "1-first-run"
    $info = New-Object Diagnostics.ProcessStartInfo($Python, "-u tools/dencam_ref/simulator.py --stdin --segment 4 --clip-bytes 20000000 --data `"$work\phones`"")
    $info.WorkingDirectory = $PWD.Path; $info.RedirectStandardInput = $true; $info.UseShellExecute = $false
    $sim = [Diagnostics.Process]::Start($info)
    foreach ($i in 1..4) {
        Press (Find "AutomationIdProperty" "AddCamera")
        $copy = Find "AutomationIdProperty" "CopyPairLink"
        if ($i -eq 1) { Shot "2-pairing" }
        Press $copy
        Start-Sleep -Milliseconds 500
        $link = [System.Windows.Forms.Clipboard]::GetText()
        if ($link -notlike "dencam://pair*") { throw "Clipboard holds: $link" }
        $sim.StandardInput.WriteLine("pair $link"); $sim.StandardInput.Flush()
        Press (Find "NameProperty" "Done" 30)
        Write-Host "ok: camera $i paired through the dialog"
        Start-Sleep 1
    }
    Start-Sleep 2
    Shot "3-ready"
    # Audacity, as tools/dencam_ref/fake_audacity.py plays it
    & $Python -c "import math,struct,sys,wave; w=wave.open(sys.argv[1],'wb'); w.setparams((2,2,44100,0,'NONE','')); w.writeframes(b''.join(struct.pack('<hh',v,v) for v in (int(9000*math.sin(i/16)) for i in range(44100*20)))*60)" "$work\room.wav"
    $audacity = Start-Process $Python -ArgumentList "-u tools/dencam_ref/fake_audacity.py --room `"$work\room.wav`"" -PassThru -WindowStyle Hidden
    Press (Find "AutomationIdProperty" "NavSettings")
    Choose "SoundSource" "Audacity 3, run by Studio"
    Press (Find "AutomationIdProperty" "TestAudacity")
    Find "NameProperty" "Audacity is ready" | Out-Null
    Shot "3c-audacity"
    Press (Find "AutomationIdProperty" "CloseButton")
    (Find "AutomationIdProperty" "NamePattern").GetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern).ScrollIntoView()
    Shot "3d-files"
    Press (Find "AutomationIdProperty" "NavCameras")
    # Lens, light and exposure, while nothing records
    SelectFirst
    Press (Find "AutomationIdProperty" ("Zoom0.5" + [char]0xD7))
    Find "NameProperty" ("Zoom 0.5" + [char]0xD7) | Out-Null
    (Find "AutomationIdProperty" "Torch").GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
    Start-Sleep 2
    Shot "3a-lens-and-light"
    $way = Find "AutomationIdProperty" "Exposure"
    $way.SetFocus()
    $way.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Press (Find "NameProperty" "Manual")
    Start-Sleep 2
    Shot "3b-manual-exposure"
    Press (Find "AutomationIdProperty" ("Zoom1" + [char]0xD7))
    Find "NameProperty" ("Zoom 1.0" + [char]0xD7) | Out-Null
    Press (Find "AutomationIdProperty" "RecordAll")
    WaitFor { Get-ChildItem "$work\studio\sessions\*.json" -ErrorAction SilentlyContinue } "session created"
    Start-Sleep 7
    Shot "4-recording"
    Press (Find "AutomationIdProperty" "SyncCue")
    Press (Find "AutomationIdProperty" "PrimaryButton")
    Start-Sleep 1
    Shot "4a-cue"
    Press (Find "AutomationIdProperty" "CloseButton" 15)
    WaitFor { (Get-Content "$work\studio\studio.log" -Raw) -match "Sync cue, Sim 4: flashed" } "sync cue on all phones"
    # The inspector and its larger window
    SelectFirst
    Find "AutomationIdProperty" "OpenFraming" | Out-Null
    (Find "AutomationIdProperty" "SendDirect").GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
    WaitFor { (Get-ChildItem "$work\phones" -Recurse -Filter "gone.json" | Get-Content -Raw) -match "[0-9a-f]{8}-" } "files leave the phone with little storage while it records"
    Start-Sleep 3
    Shot "4b-inspector"
    Press (Find "AutomationIdProperty" "OpenFraming")
    Start-Sleep 3
    $b = New-Object System.Drawing.Bitmap([System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width, [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Height)
    [System.Drawing.Graphics]::FromImage($b).CopyFromScreen(0, 0, 0, 0, $b.Size)
    $b.Save((Join-Path (Resolve-Path $Out) "4c-framing.png"))
    $framing = $A::RootElement.FindFirst("Children", (New-Object System.Windows.Automation.PropertyCondition($A::NameProperty, "Sim 1")))
    if (-not $framing) { throw "The framing window did not open" }
    $framing.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    # Opening, closing and leaving views while pictures arrive must never end Studio
    foreach ($i in 1..$Rounds) {
        Press (Find "AutomationIdProperty" "NavTransfers")
        Press (Find "AutomationIdProperty" "NavCameras")
        Find "AutomationIdProperty" "RecordAll" | Out-Null
        Start-Sleep -Milliseconds 500
        SelectFirst
        Press (Find "AutomationIdProperty" "OpenFraming")
        Start-Sleep 1
        $w = $A::RootElement.FindFirst("Children", (New-Object System.Windows.Automation.PropertyCondition($A::NameProperty, "Sim 1")))
        if (-not $w) { throw "The framing window did not open in round $i" }
        $w.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    }
    Find "AutomationIdProperty" "RecordAll" | Out-Null
    Write-Host "ok: views opened and closed $Rounds times while recording"
    Shows "Audacity records"
    Press (Find "AutomationIdProperty" "PauseAll")
    Shot "4d-confirm-pause"
    Press (Find "AutomationIdProperty" "PrimaryButton")
    Shows "Break after Set 1" 40
    Shows "Everything so far is safe" 120
    Shot "4e-break"
    (Find "AutomationIdProperty" "SetName").GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue("Encore")
    Press (Find "AutomationIdProperty" "RecordAll")
    Shows "Set 2 Encore"
    Shows "4 of 4 cameras recording"
    Start-Sleep 7
    Shot "4f-second-set"
    Press (Find "AutomationIdProperty" "RecordAll")
    Press (Find "AutomationIdProperty" "PrimaryButton") # the dialog, not the button of the same name behind it
    Press (Find "AutomationIdProperty" "NavTransfers")
    Shot "5-transfers"
    Shows "clips copied and verified" 120
    Shot "6-verified"
    WaitFor { $script:event = (Get-ChildItem "$ssd\DenCam" -Directory | Where-Object { Get-ChildItem $_.FullName -File -Filter "Set 1*" }).FullName; $script:event } "first finished file" 60
    $want = @(foreach ($s in "Set 1", "Set 2 Encore") { foreach ($i in 1..4) { "$s - Sim $i.mp4" }; "$s - Audio.wav" })
    WaitFor { -not ($want | Where-Object { -not (Test-Path (Join-Path $event $_)) }) } "ten finished files in one folder" 90
    if (Get-ChildItem $ssd -Recurse -Filter "*.part" -Force) { throw "Unfinished files are left" }
    WaitFor { Get-ChildItem $event -Recurse -Filter "*.fcpxml" } "editor files written without a click"
    Press (Find "AutomationIdProperty" "NavCameras")
    Shows "You can pack up" 40
    Find "AutomationIdProperty" "PackUp" | Out-Null
    Start-Sleep 1
    Shot "6a-pack-up"
    Press (Find "AutomationIdProperty" "NavSessions")
    Shows "Set 2 Encore - Audio.wav"
    Shot "7-sessions"
    Press (Find "AutomationIdProperty" "ExportForEditing")
    Find "AutomationIdProperty" "PrimaryButton" 20 | Out-Null
    Shot "7a-export"
    Press (Find "AutomationIdProperty" "CloseButton")
    Press (Find "AutomationIdProperty" "NavSettings"); Shot "8-settings"
    foreach ($n in "ArmAutomatically", "SoundSource", "FinishAutomatically", "ObsEnabled", "CheckNow") {
        $e = Find "AutomationIdProperty" $n
        $e.GetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern).ScrollIntoView()
        Shot "8-$n"
    }
    Press (Find "AutomationIdProperty" "NavDiagnostics"); Shot "9-diagnostics"
    Write-Host "PASS"
}
catch {
    $problem = $_
    try { Shot "failure" } catch {}
    Write-Host "Studio exited: $($studio.HasExited) $(if ($studio.HasExited) { '0x{0:X}' -f $studio.ExitCode })"
    Get-Content "$work\studio\studio.log" -Tail 60 -ErrorAction SilentlyContinue | Write-Host
    Get-WinEvent -FilterHashtable @{ LogName = "Application"; StartTime = (Get-Date).AddMinutes(-5) } -ErrorAction SilentlyContinue |
        Where-Object { $_.ProviderName -in ".NET Runtime", "Application Error", "Windows Error Reporting" } | ForEach-Object { Write-Host $_.Message }
    throw $problem
}
finally {
    if ($sim -and -not $sim.HasExited) { $sim.Kill() }
    if ($audacity -and -not $audacity.HasExited) { $audacity.Kill() }
    if (-not $studio.HasExited) { $studio.Kill() }
}
