# PSCockpit

A reusable **retro terminal cockpit (TUI)** for PowerShell modules.

Give `Show-Cockpit` a small spec — what items to list, which columns to show, an
optional detail view and a set of actions — and it renders a keyboard-driven,
Turbo-Vision style console UI: a menu bar, a selectable table, a live detail pane, a
status bar and modal dialogs. All of the UI is generic; you only write the data and
the handlers.

```powershell
Install-Module PSCockpit
Show-Cockpit -Demo        # a built-in Get-Process cockpit, zero config
```

![PSCockpit demo](assets/demo.png)

## Why

Plenty of PowerShell modules are a great set of cmdlets with no interactive surface.
PSCockpit is the missing surface: a module author describes their data once and gets
a polished console UI for free, instead of hand-wiring Terminal.Gui every time.

`Terminal.Gui` is an **optional dependency** (it ships inside
`Microsoft.PowerShell.ConsoleGuiTools`). Importing PSCockpit loads nothing heavy — the
UI engine is loaded lazily only when a cockpit actually runs.

## Quick start

```powershell
Import-Module PSCockpit

$spec = @{
    Title    = 'Services'
    GetItems = { Get-Service | Sort-Object Status, Name }
    Columns  = [ordered]@{
        'Status' = { $_.Status }
        'Name'   = { $_.Name }
        'Display'= { $_.DisplayName }
    }
    Detail   = { "$($_.DisplayName)`n`nStatus: $($_.Status)`nStart:  $($_.StartType)" }
    Actions  = @(
        @{ Name = 'Copy name'; Key = 'F6'; Selection = $true
           Run  = { param($c, $s) Set-Clipboard $s.Name; $c.Message('Copied', $s.Name) } }
    )
}

Show-Cockpit $spec
```

## The spec

| Key | Type | Required | Meaning |
|-----|------|----------|---------|
| `Title` | string | no (default `Cockpit`) | Window title. |
| `GetItems` | scriptblock | **yes** | Returns the rows. Re-run on every Refresh. |
| `Columns` | `[ordered]` hashtable | **yes** | Header → selector scriptblock. The selector uses `$_` (the row), e.g. `{ $_.Name }`. |
| `Detail` | scriptblock | no | Returns detail text for `$_`. Present ⇒ a live detail pane appears under the table. |
| `Actions` | array of hashtables | no | Menu / status / key actions (below). |

### Actions

Each action is a hashtable:

| Key | Type | Required | Meaning |
|-----|------|----------|---------|
| `Name` | string | **yes** | Menu and status-bar label. |
| `Run` | scriptblock | **yes** | `param($c, $item)` — your handler. |
| `Key` | string | no | Shortcut: `'F2'`, `'Enter'`, `'Delete'`, `'Ctrl+N'`, a single letter. `'Enter'` becomes the default (row-activate) action. |
| `Selection` | bool | no | If true, the action needs a selected row (otherwise it shows a gentle "select a row first"). |
| `Menu` | string | no | Menu group heading (default `Actions`). |

### The context `$c`

Every `Run` receives a context object as its first argument:

| Member | Does |
|--------|------|
| `$c.Selected` | The currently selected item (same as the `$item` second arg). |
| `$c.Refresh()` | Re-run `GetItems` and redraw. |
| `$c.Fields($title, $ordered)` | Modal input dialog; returns an ordered hashtable of entered values, or `$null` if cancelled. |
| `$c.Message($title, $text)` | Info dialog. |
| `$c.Error($title, $text)` | Error dialog. |
| `$c.Confirm($title, $text)` | Yes/No dialog; returns `$true`/`$false`. |
| `$c.ExitWith({ ... })` | Close the UI, then run the scriptblock in the restored console. Use this to run a command that needs the real console (prompts, launching an app). |

Your `Run` body runs in **your** scope (your module's cmdlets are available); the `$c`
methods handle the UI. Keep the two separated and handlers stay tiny.

## Keys

| Key | Action |
|-----|--------|
| ↑ / ↓ | Move selection |
| PgUp / PgDn | Page |
| Enter | Default action (the action whose `Key` is `Enter`) |
| F5 | Refresh |
| F9 | Open the menu |
| Ctrl+Q | Quit |
| your `Key`s | Your actions |

`Help ▸ Keyboard shortcuts` lists every shortcut for the running cockpit.

## Examples

- [`examples/Bookmark-Cockpit.ps1`](examples/Bookmark-Cockpit.ps1) — a full bookmark
  manager for the [PowerShellBookmark](https://www.powershellgallery.com/packages/PowerShellBookmark)
  module.
- [`examples/File-Cockpit.ps1`](examples/File-Cockpit.ps1) — a dependency-free folder
  browser.

Both are driven by the same `Show-Cockpit` engine — the only thing that changes is the
spec.

## Requirements

- PowerShell 5.1+ or PowerShell 7+ (Windows, Linux, macOS).
- `Microsoft.PowerShell.ConsoleGuiTools` (for the Terminal.Gui runtime), loaded lazily:

  ```powershell
  Install-Module Microsoft.PowerShell.ConsoleGuiTools -Scope CurrentUser
  ```

## Development

```powershell
Import-Module .\module\PSCockpit\PSCockpit.psd1 -Force
Show-Cockpit -SelfTest          # non-interactive checks, returns $true/$false
Invoke-Pester .\Tests
Invoke-ScriptAnalyzer .\module\PSCockpit -Recurse -Severity Warning,Error
```

## License

[MIT](LICENSE)
