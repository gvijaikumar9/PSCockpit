# PSCockpit - a reusable retro terminal cockpit (TUI) for PowerShell modules.
#
# Give Show-Cockpit a spec (Title / GetItems / Columns / Detail / Actions) and it
# renders a Turbo-Vision style, keyboard-driven console UI: a menu bar, a selectable
# table, an optional live detail pane, a status bar and modal dialogs - all generic.
#
# Terminal.Gui is an OPTIONAL dependency. It ships inside the
# Microsoft.PowerShell.ConsoleGuiTools module and is loaded lazily only when a cockpit
# actually runs, so importing PSCockpit pulls in nothing heavy.

Set-StrictMode -Version 3.0

# ----------------------------------------------------------------------------------
# Module-scope state for the one cockpit that is running (the UI is modal / full-screen,
# so a single set of state is enough and keeps the engine functions simple).
# ----------------------------------------------------------------------------------
$script:ckSpec       = $null   # the validated spec hashtable
$script:ckRows       = @()     # the current item objects (one per table row)
$script:ckTable      = $null   # the Terminal.Gui TableView
$script:ckDetailView = $null   # the Terminal.Gui TextView for the detail pane (or $null)
$script:ckWindow     = $null   # the top-level Window
$script:ckPendingExit = $null  # scriptblock to run AFTER Application::Shutdown (ExitWith)
$script:ckTgLoaded   = $false  # have we loaded Terminal.Gui this process?
$script:ckActive     = $false  # is a cockpit currently running? (re-entrancy guard)

# ----------------------------------------------------------------------------------
# Lazy loader for Terminal.Gui (the optional dependency).
# NOTE: PowerShell's "[PSTypeName]... -as [type]" check does NOT see assemblies loaded
# with Assembly::LoadFrom, so we probe with [Type]::GetType('..., Terminal.Gui'), which
# does. Terminal.Gui also depends on NStack, which must be loaded first.
# ----------------------------------------------------------------------------------
function ckTerminalGuiReady {
    # Scan the AppDomain (shared across session states) rather than [Type]::GetType with a
    # partial assembly name, which only resolves from the top-level session, not the module's.
    foreach ($a in [AppDomain]::CurrentDomain.GetAssemblies()) {
        try { if ($a.GetType('Terminal.Gui.Application', $false)) { return $true } } catch { continue }
    }
    $false
}

function ckEnsureTerminalGui {
    if (ckTerminalGuiReady) { $script:ckTgLoaded = $true; return }

    $base = $null
    $mod = Get-Module -Name 'Microsoft.PowerShell.ConsoleGuiTools' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($mod) {
        $base = $mod.ModuleBase
    } else {
        $avail = Get-Module -ListAvailable -Name 'Microsoft.PowerShell.ConsoleGuiTools' -ErrorAction SilentlyContinue |
            Sort-Object -Property Version -Descending | Select-Object -First 1
        if ($avail) { $base = $avail.ModuleBase }
    }
    if (-not $base) {
        throw "PSCockpit needs Terminal.Gui, which ships with the Microsoft.PowerShell.ConsoleGuiTools module. Install it with:  Install-Module Microsoft.PowerShell.ConsoleGuiTools -Scope CurrentUser"
    }

    $tg = Get-ChildItem -Path $base -Recurse -Filter 'Terminal.Gui.dll' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $tg) {
        throw "Could not locate Terminal.Gui.dll under '$base'. Reinstall Microsoft.PowerShell.ConsoleGuiTools."
    }
    # Load the dependency (NStack) before Terminal.Gui so the loader can resolve it.
    $ns = Get-ChildItem -Path (Split-Path $tg.FullName) -Filter 'NStack.dll' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($ns) { [void][System.Reflection.Assembly]::LoadFrom($ns.FullName) }
    [void][System.Reflection.Assembly]::LoadFrom($tg.FullName)

    if (-not (ckTerminalGuiReady)) {
        throw "Terminal.Gui failed to load from '$($tg.FullName)'."
    }
    $script:ckTgLoaded = $true
}

# ----------------------------------------------------------------------------------
# Key resolution.
# Terminal.Gui.Key defines BOTH 'A'..'Z' and 'a'..'z', so [Terminal.Gui.Key]::Q (and
# ::CtrlMask, ::F2, ...) throws a CLS "differs only in letter casing" error under
# PowerShell. We resolve every key by reflection instead, which is case-exact.
# ----------------------------------------------------------------------------------
function ckGuiKey {
    param([Parameter(Mandatory)][string]$Name)
    $f = [Terminal.Gui.Key].GetField($Name)
    if (-not $f) { throw "Terminal.Gui.Key has no field '$Name'." }
    [int]$f.GetRawConstantValue()
}

function ckCtrlKey {
    param([Parameter(Mandatory)][string]$Letter)
    $u = $Letter.ToUpperInvariant()
    (ckGuiKey $u) -bor (ckGuiKey 'CtrlMask')
}

# Parse a spec key string ('F2', 'Enter', 'Ctrl+Q', 'Delete', 'a') into a
# Terminal.Gui key int. Returns $null when the string is empty or unknown.
function ckParseKey {
    param([string]$Spec)
    if ([string]::IsNullOrWhiteSpace($Spec)) { return $null }
    $s = $Spec.Trim()
    try {
        $m = [regex]::Match($s, '^(?:Ctrl|Control|Ctl)\+(.+)$', 'IgnoreCase')
        if ($m.Success) {
            $k = $m.Groups[1].Value
            if ($k.Length -eq 1) { return ckCtrlKey $k }
            return (ckGuiKey $k) -bor (ckGuiKey 'CtrlMask')
        }
        if ($s -match '^[Ff]\d{1,2}$') { return ckGuiKey ($s.ToUpperInvariant()) }
        if ($s.Length -eq 1) { return ckGuiKey $s }
        return ckGuiKey $s
    } catch {
        return $null
    }
}

# Human label for a key spec, used in the status bar and the keys help.
function ckKeyLabel {
    param([string]$Spec)
    if ([string]::IsNullOrWhiteSpace($Spec)) { return '' }
    $s = $Spec.Trim()
    if ($s -match '^[Ff]\d{1,2}$') { return $s.ToUpperInvariant() }
    return $s
}

# ----------------------------------------------------------------------------------
# Small numeric clamps (guard against negative dimensions on tiny terminals).
# ----------------------------------------------------------------------------------
function ckClamp {
    param([int]$Value, [int]$Min, [int]$Max)
    if ($Value -lt $Min) { return $Min }
    if ($Value -gt $Max) { return $Max }
    $Value
}

# ----------------------------------------------------------------------------------
# Safety net: run a UI handler and turn any failure into an error dialog instead of
# tearing down the Application run loop.
# ----------------------------------------------------------------------------------
function ckSafe {
    param([Parameter(Mandatory)][scriptblock]$Action)
    try {
        & $Action
    } catch {
        ckShowError 'Error' ($_ | Out-String)
    }
}

# ----------------------------------------------------------------------------------
# Dialogs. MessageBox.Query crashes ("Index was outside the bounds of the array") on
# tall / multi-line text, so we show messages in a self-sized read-only TextView
# inside a Dialog, and only use MessageBox for the compact Yes/No confirm.
# ----------------------------------------------------------------------------------
function ckShowMessage {
    param([string]$Title, [string]$Text)

    $sw = [Terminal.Gui.Application]::Driver.Cols
    $sh = [Terminal.Gui.Application]::Driver.Rows
    $lines = ([string]$Text) -split "`r?`n"
    $widest = 0
    foreach ($l in $lines) { if ($l.Length -gt $widest) { $widest = $l.Length } }

    $w = ckClamp ($widest + 6) 24 (ckClamp ($sw - 4) 24 200)
    $h = ckClamp ($lines.Count + 6) 8 (ckClamp ($sh - 2) 8 60)

    $dlg = New-Object Terminal.Gui.Dialog
    $dlg.Title = [string]$Title
    $dlg.Width = $w
    $dlg.Height = $h

    $tv = New-Object Terminal.Gui.TextView
    $tv.X = 1
    $tv.Y = 0
    $tv.Width = [Terminal.Gui.Dim]::Fill(1)
    $tv.Height = [Terminal.Gui.Dim]::Fill(2)
    $tv.ReadOnly = $true
    $tv.WordWrap = $true
    $tv.Text = [string]$Text
    $dlg.Add($tv)

    $ok = New-Object Terminal.Gui.Button
    $ok.Text = 'OK'
    $ok.IsDefault = $true
    $ok.add_Clicked({ [Terminal.Gui.Application]::RequestStop() })
    $dlg.AddButton($ok)

    [Terminal.Gui.Application]::Run($dlg)
}

function ckShowError {
    param([string]$Title, [string]$Text)
    ckShowMessage ("Error - " + [string]$Title) $Text
}

function ckConfirm {
    param([string]$Title, [string]$Text)
    # MessageBox.Query is safe for short, single-line confirm prompts.
    $r = [Terminal.Gui.MessageBox]::Query([string]$Title, [string]$Text, [string[]]@('Yes', 'No'))
    return ($r -eq 0)
}

# Input dialog. $Fields is an ordered hashtable of label -> default value.
# Returns an ordered hashtable of label -> entered value, or $null if cancelled.
function ckShowFields {
    param([string]$Title, $Fields)

    $keys = @($Fields.Keys)
    $sw = [Terminal.Gui.Application]::Driver.Cols
    $labelW = 4
    foreach ($k in $keys) { if ($k.Length -gt $labelW) { $labelW = $k.Length } }
    $labelW = ckClamp $labelW 4 30

    $w = ckClamp 64 30 (ckClamp ($sw - 4) 30 120)
    $h = ckClamp ($keys.Count * 2 + 5) 9 40

    $dlg = New-Object Terminal.Gui.Dialog
    $dlg.Title = [string]$Title
    $dlg.Width = $w
    $dlg.Height = $h

    $fieldViews = @{}
    $y = 0
    foreach ($k in $keys) {
        $lbl = New-Object Terminal.Gui.Label
        $lbl.X = 1
        $lbl.Y = $y
        $lbl.Text = ($k + ':')
        $dlg.Add($lbl)

        $tf = New-Object Terminal.Gui.TextField
        $tf.X = $labelW + 3
        $tf.Y = $y
        $tf.Width = [Terminal.Gui.Dim]::Fill(2)
        $tf.Text = [string]$Fields[$k]
        $dlg.Add($tf)
        $fieldViews[$k] = $tf
        $y += 2
    }

    $script:ckDialogResult = $null
    $okBtn = New-Object Terminal.Gui.Button
    $okBtn.Text = 'OK'
    $okBtn.IsDefault = $true
    $okBtn.add_Clicked({
        $out = [ordered]@{}
        foreach ($k in $keys) { $out[$k] = $fieldViews[$k].Text.ToString() }
        $script:ckDialogResult = $out
        [Terminal.Gui.Application]::RequestStop()
    }.GetNewClosure())
    $dlg.AddButton($okBtn)

    $cancelBtn = New-Object Terminal.Gui.Button
    $cancelBtn.Text = 'Cancel'
    $cancelBtn.add_Clicked({
        $script:ckDialogResult = $null
        [Terminal.Gui.Application]::RequestStop()
    })
    $dlg.AddButton($cancelBtn)

    [Terminal.Gui.Application]::Run($dlg)
    return $script:ckDialogResult
}

# ----------------------------------------------------------------------------------
# Data: items, table, detail.
# ----------------------------------------------------------------------------------
function ckGetItems {
    $items = & $script:ckSpec.GetItems
    , @($items)
}

function ckColumnValue {
    param($Row, $Selector)
    if ($null -eq $Row) { return '' }
    try {
        $v = $Row | ForEach-Object $Selector
    } catch {
        # Fault isolation: one row/selector that throws must not blank the whole table.
        return '<err>'
    }
    if ($null -eq $v) { return '' }
    [string]$v
}

function ckBuildTable {
    param($Rows)
    $dt = New-Object System.Data.DataTable
    foreach ($h in $script:ckSpec.Columns.Keys) {
        [void]$dt.Columns.Add([string]$h)
    }
    foreach ($row in $Rows) {
        $vals = foreach ($h in $script:ckSpec.Columns.Keys) {
            ckColumnValue $row $script:ckSpec.Columns[$h]
        }
        [void]$dt.Rows.Add([object[]]@($vals))
    }
    , $dt
}

function ckSelectedRow {
    if (-not $script:ckTable) { return $null }
    $i = $script:ckTable.SelectedRow
    $count = @($script:ckRows).Count
    if ($count -gt 0 -and $i -ge 0 -and $i -lt $count) {
        return $script:ckRows[$i]
    }
    $null
}

function ckUpdateDetail {
    if (-not $script:ckDetailView) { return }
    $row = ckSelectedRow
    if ($null -eq $row) {
        $script:ckDetailView.Text = ''
        return
    }
    $text = ''
    try {
        $text = [string]($row | ForEach-Object $script:ckSpec.Detail)
    } catch {
        $text = "(detail failed: $($_.Exception.Message))"
    }
    $script:ckDetailView.Text = $text
}

function ckRefresh {
    $rows = ckGetItems
    $script:ckRows = $rows
    $dt = ckBuildTable $rows
    $script:ckTable.Table = $dt

    $count = @($script:ckRows).Count
    if ($count -gt 0) {
        $sel = ckClamp $script:ckTable.SelectedRow 0 ($count - 1)
        $script:ckTable.SelectedRow = $sel
    }
    $script:ckTable.SetNeedsDisplay()
    ckUpdateDetail
}

# ----------------------------------------------------------------------------------
# The action context ($c) handed to each action's Run scriptblock. Its methods call
# the module-scope engine (dialogs, refresh) while the Run body itself runs in the
# caller's scope (where their own cmdlets live).
# ----------------------------------------------------------------------------------
function ckNewContext {
    $ctx = [pscustomobject]@{}
    $ctx | Add-Member -MemberType ScriptMethod -Name Fields  -Value { param($Title, $Fields) ckShowFields $Title $Fields }
    $ctx | Add-Member -MemberType ScriptMethod -Name Message -Value { param($Title, $Text) ckShowMessage $Title $Text }
    $ctx | Add-Member -MemberType ScriptMethod -Name Error   -Value { param($Title, $Text) ckShowError $Title $Text }
    $ctx | Add-Member -MemberType ScriptMethod -Name Confirm -Value { param($Title, $Text) ckConfirm $Title $Text }
    $ctx | Add-Member -MemberType ScriptMethod -Name Refresh -Value { ckRefresh }
    $ctx | Add-Member -MemberType ScriptMethod -Name ExitWith -Value {
        param($Block)
        $script:ckPendingExit = $Block
        [Terminal.Gui.Application]::RequestStop()
    }
    $ctx | Add-Member -MemberType ScriptProperty -Name Selected -Value { ckSelectedRow }
    $ctx
}

function ckInvokeAction {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Action', Justification = 'Used inside the ckSafe closure.')]
    param($Action)
    ckSafe {
        $item = ckSelectedRow
        if ($Action.Selection -and $null -eq $item) {
            ckShowMessage 'No selection' 'Select a row first (use the up / down arrow keys).'
            return
        }
        $ctx = ckNewContext
        & $Action.Run $ctx $item
    }
}

# Return a closure that invokes THIS action (binds $Action per iteration so menu /
# status handlers built in a loop don't all point at the last action).
function ckActionInvoker {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Action', Justification = 'Captured by the returned closure.')]
    param($Action)
    { ckInvokeAction $Action }.GetNewClosure()
}

# ----------------------------------------------------------------------------------
# Built-in help.
# ----------------------------------------------------------------------------------
function ckShowKeys {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('Navigation')
    [void]$sb.AppendLine('  Up / Down        Move selection')
    [void]$sb.AppendLine('  PgUp / PgDn      Page through rows')
    [void]$sb.AppendLine('  Enter            Default action')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Actions')
    foreach ($a in @($script:ckSpec.Actions)) {
        $lbl = ckKeyLabel $a.Key
        if ($lbl) {
            [void]$sb.AppendLine(('  {0,-16} {1}' -f $lbl, $a.Name))
        } else {
            [void]$sb.AppendLine(('  {0,-16} {1}' -f '(menu)', $a.Name))
        }
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('General')
    [void]$sb.AppendLine('  F5               Refresh')
    [void]$sb.AppendLine('  F9               Open menu')
    [void]$sb.AppendLine('  Ctrl+Q           Quit')
    ckShowMessage 'Keyboard shortcuts' $sb.ToString()
}

function ckShowAbout {
    $v = (Get-Module -Name 'PSCockpit' | Select-Object -First 1).Version
    if (-not $v) { $v = '(dev)' }
    $text = @"
$($script:ckSpec.Title)

Rendered by PSCockpit $v - a reusable retro terminal cockpit for PowerShell modules.
Built on Terminal.Gui (Microsoft.PowerShell.ConsoleGuiTools).

Press Enter or Esc to close.
"@
    ckShowMessage 'About' $text
}

# ----------------------------------------------------------------------------------
# Menu / status helpers.
# ----------------------------------------------------------------------------------
function ckMenuItem {
    param([string]$Title, [scriptblock]$Action)
    # Resolve Key.Null by reflection - [Terminal.Gui.Key]::Null trips the same CLS
    # "differs only in casing" trap as ::Q because accessing any static member builds
    # the a/A member cache.
    $keyNull = [Terminal.Gui.Key]([int](ckGuiKey 'Null'))
    New-Object Terminal.Gui.MenuItem($Title, '', [System.Action]$Action, $null, $null, $keyNull)
}

function ckStatusItem {
    param([int]$Key, [string]$Title, [scriptblock]$Action)
    New-Object Terminal.Gui.StatusItem($Key, $Title, [System.Action]$Action)
}

# ----------------------------------------------------------------------------------
# Build all the Terminal.Gui views for $script:ckSpec and wire their events, WITHOUT
# adding them to Application.Top or running. Shared by Show-Cockpit and the self-test
# (the views construct without Application::Init, so the self-test catches construction
# bugs - e.g. New-Object array splatting - headlessly).
# Returns @{ Window; Table; Detail; Menu; Status }.
# ----------------------------------------------------------------------------------
function ckBuildViews {
    $norm = $script:ckSpec

    # --- Window ---
    $win = New-Object Terminal.Gui.Window
    $win.Title = $norm.Title
    $win.X = 0
    $win.Y = 1
    $win.Width = [Terminal.Gui.Dim]::Fill()
    $win.Height = [Terminal.Gui.Dim]::Fill(1)
    $script:ckWindow = $win

    $hasDetail = ($null -ne $norm.Detail)

    # --- Table ---
    $table = New-Object Terminal.Gui.TableView
    $table.X = 0
    $table.Y = 0
    $table.Width = [Terminal.Gui.Dim]::Fill()
    if ($hasDetail) {
        $table.Height = [Terminal.Gui.Dim]::Fill(9)
    } else {
        $table.Height = [Terminal.Gui.Dim]::Fill()
    }
    $table.FullRowSelect = $true
    $script:ckTable = $table
    $win.Add($table)

    # --- Detail pane ---
    $detail = $null
    if ($hasDetail) {
        $frame = New-Object Terminal.Gui.FrameView('Details')
        $frame.X = 0
        $frame.Y = [Terminal.Gui.Pos]::Bottom($table)
        $frame.Width = [Terminal.Gui.Dim]::Fill()
        $frame.Height = [Terminal.Gui.Dim]::Fill()
        $detail = New-Object Terminal.Gui.TextView
        $detail.X = 0
        $detail.Y = 0
        $detail.Width = [Terminal.Gui.Dim]::Fill()
        $detail.Height = [Terminal.Gui.Dim]::Fill()
        $detail.ReadOnly = $true
        $detail.WordWrap = $true
        $frame.Add($detail)
        $win.Add($frame)
        $table.add_SelectedCellChanged({ ckUpdateDetail })
    }
    $script:ckDetailView = $detail

    # --- Default (Enter) action ---
    # (Actions are normalised before reaching here, so Key / Menu are always present.)
    $enterAction = $null
    foreach ($a in $norm.Actions) {
        if (([string]$a.Key).Trim() -ieq 'Enter') { $enterAction = $a; break }
    }
    if ($enterAction) {
        $table.add_CellActivated((ckActionInvoker $enterAction))
    }

    # --- Menu bar ---
    # Group actions by their Menu (default 'Actions'), preserving first-seen order.
    $groups = [ordered]@{}
    foreach ($a in $norm.Actions) {
        $g = $a.Menu
        if (-not $groups.Contains($g)) { $groups[$g] = New-Object System.Collections.ArrayList }
        [void]$groups[$g].Add($a)
    }

    $menuBars = New-Object System.Collections.ArrayList
    foreach ($g in $groups.Keys) {
        $items = New-Object System.Collections.ArrayList
        foreach ($a in $groups[$g]) {
            $label = $a.Name
            $kl = ckKeyLabel $a.Key
            if ($kl) { $label = '{0}  ({1})' -f $a.Name, $kl }
            [void]$items.Add((ckMenuItem $label (ckActionInvoker $a)))
        }
        [void]$menuBars.Add((New-Object Terminal.Gui.MenuBarItem($g, [Terminal.Gui.MenuItem[]]$items.ToArray())))
    }

    # View menu (Refresh)
    $viewItems = @( (ckMenuItem 'Refresh  (F5)' { ckSafe { ckRefresh } }) )
    [void]$menuBars.Add((New-Object Terminal.Gui.MenuBarItem('View', [Terminal.Gui.MenuItem[]]$viewItems)))

    # Help menu
    $helpItems = @(
        (ckMenuItem 'Keyboard shortcuts' { ckSafe { ckShowKeys } }),
        (ckMenuItem 'About' { ckSafe { ckShowAbout } })
    )
    [void]$menuBars.Add((New-Object Terminal.Gui.MenuBarItem('Help', [Terminal.Gui.MenuItem[]]$helpItems)))

    # Unary comma wraps the array so New-Object passes it as ONE argument instead of
    # splatting its elements into separate constructor arguments.
    $menu = New-Object Terminal.Gui.MenuBar -ArgumentList (, [Terminal.Gui.MenuBarItem[]]$menuBars.ToArray())

    # --- Status bar ---
    $statusItems = New-Object System.Collections.ArrayList
    [void]$statusItems.Add((ckStatusItem (ckGuiKey 'F5') '~F5~ Refresh' { ckSafe { ckRefresh } }))
    foreach ($a in $norm.Actions) {
        $k = ckParseKey $a.Key
        if ($null -ne $k) {
            $lbl = '~{0}~ {1}' -f (ckKeyLabel $a.Key), $a.Name
            [void]$statusItems.Add((ckStatusItem $k $lbl (ckActionInvoker $a)))
        }
    }
    [void]$statusItems.Add((ckStatusItem (ckCtrlKey 'Q') '~Ctrl+Q~ Quit' { [Terminal.Gui.Application]::RequestStop() }))
    $status = New-Object Terminal.Gui.StatusBar -ArgumentList (, [Terminal.Gui.StatusItem[]]$statusItems.ToArray())

    @{ Window = $win; Table = $table; Detail = $detail; Menu = $menu; Status = $status }
}

# ----------------------------------------------------------------------------------
# Normalise one action hashtable so every optional field is present. Under
# Set-StrictMode -Version 3.0, reading a MISSING hashtable key throws, so downstream
# code must never touch an absent key - we fill them all here, once.
# ----------------------------------------------------------------------------------
function ckNormalizeAction {
    param($Action)
    @{
        Name      = [string]$Action.Name
        Run       = $Action.Run
        Key       = if ($Action.Contains('Key'))       { [string]$Action.Key }   else { '' }
        Selection = if ($Action.Contains('Selection')) { [bool]$Action.Selection } else { $false }
        Menu      = if ($Action.Contains('Menu') -and $Action.Menu) { [string]$Action.Menu } else { 'Actions' }
    }
}

# ----------------------------------------------------------------------------------
# Spec validation.
# ----------------------------------------------------------------------------------
function ckValidateSpec {
    param($Spec)
    if ($null -eq $Spec)              { throw 'Show-Cockpit: -Spec is required.' }
    if ($Spec -isnot [hashtable] -and $Spec -isnot [System.Collections.IDictionary]) {
        throw 'Show-Cockpit: -Spec must be a hashtable.'
    }
    if (-not $Spec.Contains('GetItems') -or $Spec.GetItems -isnot [scriptblock]) {
        throw "Show-Cockpit: spec needs a 'GetItems' scriptblock that returns the rows."
    }
    if (-not $Spec.Contains('Columns') -or $null -eq $Spec.Columns) {
        throw "Show-Cockpit: spec needs a 'Columns' ordered hashtable (header -> selector scriptblock)."
    }
    if (@($Spec.Columns.Keys).Count -lt 1) {
        throw "Show-Cockpit: spec 'Columns' must define at least one column."
    }
    foreach ($h in $Spec.Columns.Keys) {
        if ($Spec.Columns[$h] -isnot [scriptblock]) {
            throw "Show-Cockpit: column '$h' selector must be a scriptblock, e.g. { `$_.Name }."
        }
    }
    if ($Spec.Contains('Detail') -and $null -ne $Spec.Detail -and $Spec.Detail -isnot [scriptblock]) {
        throw "Show-Cockpit: spec 'Detail' must be a scriptblock, e.g. { `"Name: `$(`$_.Name)`" }."
    }
    if ($Spec.Contains('Actions') -and $null -ne $Spec.Actions) {
        foreach ($a in @($Spec.Actions)) {
            if ($a -isnot [hashtable] -and $a -isnot [System.Collections.IDictionary]) {
                throw "Show-Cockpit: each entry in 'Actions' must be a hashtable."
            }
            if (-not $a.Contains('Name') -or [string]::IsNullOrWhiteSpace([string]$a.Name)) {
                throw "Show-Cockpit: every action needs a 'Name'."
            }
            if (-not $a.Contains('Run') -or $a.Run -isnot [scriptblock]) {
                throw "Show-Cockpit: action '$($a.Name)' needs a 'Run' scriptblock."
            }
        }
    }
}

# ----------------------------------------------------------------------------------
# Public entry point.
# ----------------------------------------------------------------------------------
function Show-Cockpit {
    <#
    .SYNOPSIS
        Render a reusable retro terminal cockpit (TUI) for a PowerShell module from a spec.

    .DESCRIPTION
        Show-Cockpit takes a spec describing a list of items, the columns to show, an
        optional detail view and a set of actions, and renders a keyboard-driven,
        Turbo-Vision style console UI with a menu bar, a selectable table, an optional
        live detail pane, a status bar and modal dialogs.

        Terminal.Gui (from Microsoft.PowerShell.ConsoleGuiTools) is an OPTIONAL
        dependency, loaded only when a cockpit actually runs.

    .PARAMETER Spec
        A hashtable describing the cockpit:
          Title    [string]       window title.
          GetItems [scriptblock]  returns the current rows (re-run on Refresh).
          Columns  [ordered]      header -> selector scriptblock using $_, e.g.
                                   [ordered]@{ 'Name' = { $_.Name }; 'Size' = { $_.Length } }
          Detail   [scriptblock]  optional; returns detail text for $_ (shows a live pane).
          Actions  [array]        optional; each is a hashtable:
                                     Name      [string]       menu / status label (required)
                                     Run       [scriptblock]  param($c, $item) (required)
                                     Key       [string]       'F2' / 'Enter' / 'Ctrl+N' (optional)
                                     Selection [bool]         require a selected row (optional)
                                     Menu      [string]       menu group, default 'Actions' (optional)
        The $c handed to Run exposes: .Selected, .Refresh(),
        .Fields($title,$ordered), .Message($title,$text), .Error($title,$text),
        .Confirm($title,$text) and .ExitWith({ ... }) (run a command after the UI closes).

    .PARAMETER SelfTest
        Run non-interactive self-checks and return $true/$false instead of showing a UI.

    .PARAMETER Demo
        Show a built-in demo cockpit over Get-Process (no spec required).

    .EXAMPLE
        Show-Cockpit -Demo

    .EXAMPLE
        $spec = @{
            Title    = 'Files'
            GetItems = { Get-ChildItem -File }
            Columns  = [ordered]@{ 'Name' = { $_.Name }; 'KB' = { [int]($_.Length/1KB) } }
            Detail   = { "$($_.FullName)`n`n$([int]($_.Length/1KB)) KB" }
            Actions  = @(
                @{ Name = 'Open'; Key = 'Enter'; Selection = $true; Run = { param($c,$f) Invoke-Item $f.FullName } }
            )
        }
        Show-Cockpit $spec
    #>
    [CmdletBinding(DefaultParameterSetName = 'Run')]
    param(
        [Parameter(ParameterSetName = 'Run', Mandatory, Position = 0)]
        [hashtable]$Spec,

        [Parameter(ParameterSetName = 'SelfTest')]
        [switch]$SelfTest,

        [Parameter(ParameterSetName = 'Demo')]
        [switch]$Demo
    )

    if ($SelfTest) { return (ckRunSelfTest) }
    if ($Demo)     { $Spec = ckDemoSpec }

    if ($script:ckActive) {
        throw "Show-Cockpit is already running and cannot be nested. To open another cockpit from an action, use `$c.ExitWith({ Show-Cockpit ... }) so the current one closes first."
    }

    ckValidateSpec $Spec

    # Normalise the spec into the module-scope state. Every optional field is filled so
    # downstream code never reads a missing hashtable key (which throws under StrictMode).
    $actions = @()
    if ($Spec.Contains('Actions') -and $Spec.Actions) {
        $actions = @(@($Spec.Actions) | ForEach-Object { ckNormalizeAction $_ })
    }
    $norm = @{
        Title    = if ($Spec.Contains('Title') -and $Spec.Title) { [string]$Spec.Title } else { 'Cockpit' }
        GetItems = $Spec.GetItems
        Columns  = $Spec.Columns
        Detail   = if ($Spec.Contains('Detail')) { $Spec.Detail } else { $null }
        Actions  = $actions
    }
    $script:ckSpec        = $norm
    $script:ckPendingExit = $null
    $script:ckRows        = @()

    ckEnsureTerminalGui
    [Terminal.Gui.Application]::Init()
    $script:ckActive = $true
    try {
        $views = ckBuildViews
        $top = [Terminal.Gui.Application]::Top
        $top.Add($views.Menu)
        $top.Add($views.Window)
        $top.Add($views.Status)

        # Initial load.
        ckRefresh
        $views.Table.SetFocus()

        [Terminal.Gui.Application]::Run()
    } finally {
        [Terminal.Gui.Application]::Shutdown()
        $script:ckActive = $false
        $script:ckTable = $null
        $script:ckDetailView = $null
        $script:ckWindow = $null
    }

    # Run the command that an action asked to run after the UI closed (ExitWith).
    if ($script:ckPendingExit) {
        $block = $script:ckPendingExit
        $script:ckPendingExit = $null
        & $block
    }
}

# ----------------------------------------------------------------------------------
# Built-in demo spec: a read-only Get-Process cockpit, so the module gives useful
# output with zero configuration.
# ----------------------------------------------------------------------------------
function ckDemoSpec {
    @{
        Title    = 'Processes (PSCockpit demo)'
        GetItems = { @(Get-Process | Sort-Object -Property WS -Descending | Select-Object -First 60) }
        Columns  = [ordered]@{
            'PID'     = { $_.Id }
            'Name'    = { $_.ProcessName }
            'WS (MB)' = { [int]($_.WorkingSet64 / 1MB) }
            'Threads' = { $_.Threads.Count }
            'CPU (s)' = { if ($_.CPU) { '{0:N1}' -f $_.CPU } else { '' } }
        }
        Detail   = {
            $path = try { $_.Path } catch { '(access denied)' }
            $start = try { '{0:yyyy-MM-dd HH:mm:ss}' -f $_.StartTime } catch { '(n/a)' }
            @(
                "Process   $($_.ProcessName)  (PID $($_.Id))"
                ""
                "Working set   $([int]($_.WorkingSet64 / 1MB)) MB"
                "Threads       $($_.Threads.Count)"
                "Handles       $($_.HandleCount)"
                "Started       $start"
                "Path          $path"
            ) -join "`n"
        }
        Actions  = @(
            @{
                Name = 'Details'; Key = 'Enter'; Selection = $true
                Run  = {
                    param($c, $p)
                    $c.Message("Process $($p.ProcessName)", (
                        "PID        $($p.Id)`n" +
                        "Working set $([int]($p.WorkingSet64 / 1MB)) MB`n" +
                        "Threads     $($p.Threads.Count)`n" +
                        "Handles     $($p.HandleCount)"
                    ))
                }
            },
            @{
                Name = 'Copy name'; Key = 'F6'; Selection = $true
                Run  = {
                    param($c, $p)
                    try { Set-Clipboard -Value $p.ProcessName -ErrorAction Stop; $c.Message('Copied', "Copied '$($p.ProcessName)' to the clipboard.") }
                    catch { $c.Error('Clipboard', 'Set-Clipboard is not available on this platform.') }
                }
            }
        )
    }
}

# ----------------------------------------------------------------------------------
# Non-interactive self-test. Verifies the optional dependency loads, keys resolve
# past the CLS casing trap, and a spec builds a table / detail without a UI.
# ----------------------------------------------------------------------------------
function ckRunSelfTest {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Colored pass/fail summary for an interactive diagnostic.')]
    param()
    function check($name, [scriptblock]$test) {
        try {
            $ok = & $test
            if ($ok) { Write-Verbose "PASS  $name" } else { $script:__ckFails += $name; Write-Warning "FAIL  $name" }
        } catch {
            $script:__ckFails += ("$name :: " + $_.Exception.Message)
            Write-Warning "FAIL  $name :: $($_.Exception.Message)"
        }
    }
    $script:__ckFails = @()

    check 'Terminal.Gui loads' { ckEnsureTerminalGui; ckTerminalGuiReady }
    check 'Key F5 resolves'    { (ckGuiKey 'F5') -gt 0 }
    check 'Ctrl+Q resolves (CLS casing trap)' { (ckCtrlKey 'Q') -gt 0 }
    check 'ParseKey F2'        { (ckParseKey 'F2') -eq (ckGuiKey 'F2') }
    check 'ParseKey Ctrl+N'    { (ckParseKey 'Ctrl+N') -eq (ckCtrlKey 'N') }
    check 'ParseKey Enter'     { (ckParseKey 'Enter') -eq (ckGuiKey 'Enter') }
    check 'ParseKey empty -> null' { $null -eq (ckParseKey '') }
    check 'Clamp low/high'     { (ckClamp -5 0 10) -eq 0 -and (ckClamp 99 0 10) -eq 10 -and (ckClamp 4 0 10) -eq 4 }

    # Build a table + detail from the demo spec, no UI.
    check 'Demo spec validates' { ckValidateSpec (ckDemoSpec); $true }
    check 'Table builds from spec' {
        $script:ckSpec = @{
            Title='t'; GetItems={ @([pscustomobject]@{N='a';V=1}, [pscustomobject]@{N='b';V=2}) }
            Columns=[ordered]@{ 'Name'={ $_.N }; 'Val'={ $_.V } }; Detail={ "N=$($_.N)" }; Actions=@()
        }
        $rows = ckGetItems
        $dt = ckBuildTable $rows
        ($dt.Rows.Count -eq 2) -and ($dt.Columns.Count -eq 2) -and ($dt.Rows[1]['Name'] -eq 'b')
    }
    check 'Full UI builds; keyless/selectionless action does not throw (StrictMode)' {
        $script:ckSpec = @{
            Title = 'selftest'
            GetItems = { @([pscustomobject]@{ N = 'a' }) }
            Columns = [ordered]@{ 'Name' = { $_.N } }
            Detail = { "N=$($_.N)" }
            Actions = @(
                # No Key, no Selection, no Menu on the first action on purpose - this is the
                # shape that threw before actions were normalised.
                @{ Name = 'Plain'; Run = { } },
                @{ Name = 'Run';  Key = 'Enter'; Selection = $true; Run = { } },
                @{ Name = 'Del';  Key = 'Delete'; Selection = $true; Run = { } }
            ) | ForEach-Object { ckNormalizeAction $_ }
        }
        $v = ckBuildViews
        ($null -ne $v.Menu) -and ($null -ne $v.Status) -and ($null -ne $v.Table) -and
            ($v.Menu.Menus.Count -ge 3) -and ($v.Status.Items.Count -ge 1) -and ($null -ne $v.Detail)
    }
    check 'Action normaliser fills Key/Selection/Menu defaults' {
        $n = ckNormalizeAction @{ Name = 'x'; Run = { } }
        ($n.Key -eq '') -and ($n.Selection -eq $false) -and ($n.Menu -eq 'Actions')
    }
    check 'Selection flag on a keyless action is readable (no StrictMode throw)' {
        $n = ckNormalizeAction @{ Name = 'x'; Run = { } }
        # Before normalisation this access threw "property 'Selection' cannot be found".
        ($n.Selection -eq $false)
    }
    check 'Column value of null row -> empty' { (ckColumnValue $null { $_.X }) -eq '' }
    check 'Throwing column selector is isolated' { (ckColumnValue ([pscustomobject]@{ X = 1 }) { throw 'boom' }) -eq '<err>' }
    check 'Invalid spec rejected' {
        $threw = $false
        try { ckValidateSpec @{ Title='x' } } catch { $threw = $true }
        $threw
    }

    $fails = $script:__ckFails
    if (@($fails).Count -eq 0) {
        Write-Host "PSCockpit self-test: ALL PASSED" -ForegroundColor Green
        return $true
    }
    Write-Host "PSCockpit self-test: $(@($fails).Count) FAILED" -ForegroundColor Red
    $fails | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    return $false
}

Set-Alias -Name cockpit -Value Show-Cockpit

Export-ModuleMember -Function 'Show-Cockpit' -Alias 'cockpit'
