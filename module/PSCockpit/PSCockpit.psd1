@{
    RootModule        = 'PSCockpit.psm1'
    ModuleVersion     = '0.1.0'
    GUID              = 'df2c9d4c-011b-405e-81f5-2ed35907ced7'
    Author            = 'Vijay Kumar Gilakattula'
    CompanyName       = 'Vijay Kumar Gilakattula'
    Copyright         = '(c) Vijay Kumar Gilakattula. All rights reserved.'
    Description       = 'A reusable retro terminal cockpit (TUI) for PowerShell modules. Give Show-Cockpit a spec (Title / GetItems / Columns / Detail / Actions) and it renders a keyboard-driven, Turbo-Vision style console UI - menu bar, selectable table, live detail pane, status bar and dialogs - all generic. Terminal.Gui is an optional dependency, loaded only when a cockpit runs.'

    PowerShellVersion = '5.1'
    # Cross-platform: works on Windows PowerShell 5.1 and PowerShell 7+ (Windows/Linux/macOS).
    CompatiblePSEditions = @('Desktop', 'Core')

    # Terminal.Gui ships inside Microsoft.PowerShell.ConsoleGuiTools and is loaded lazily
    # only when Show-Cockpit runs. It is intentionally NOT in RequiredModules so that
    # importing PSCockpit stays dependency-free.

    FunctionsToExport = @('Show-Cockpit')
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @('cockpit')

    FileList          = @('PSCockpit.psm1', 'PSCockpit.psd1')

    PrivateData = @{
        PSData = @{
            Tags         = @('TUI', 'Terminal-Gui', 'Console', 'UI', 'Cockpit', 'ConsoleGuiTools', 'Framework', 'Windows', 'Linux', 'macOS')
            LicenseUri   = 'https://github.com/gvijaikumar9/PSCockpit/blob/main/LICENSE'
            ProjectUri   = 'https://github.com/gvijaikumar9/PSCockpit'
            ReleaseNotes = @'
0.1.0
- Initial release.
- Show-Cockpit renders a reusable retro terminal cockpit (TUI) from a spec:
  Title / GetItems / Columns / optional Detail / optional Actions.
- Action context ($c) exposes Selected, Refresh(), Fields(), Message(), Error(),
  Confirm() and ExitWith() (run a command after the UI closes).
- Built-in menu bar, selectable table, live detail pane, status bar and modal dialogs.
- Terminal.Gui is an optional dependency, loaded lazily from Microsoft.PowerShell.ConsoleGuiTools.
- Show-Cockpit -Demo shows a built-in Get-Process cockpit; -SelfTest runs non-interactive checks.
'@
        }
    }
}
