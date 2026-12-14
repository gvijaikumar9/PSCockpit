<#
.SYNOPSIS
    A PSCockpit spec for the PowerShellBookmark module.

.DESCRIPTION
    Proves PSCockpit's reusability: the same Show-Cockpit engine that renders the
    built-in Get-Process demo renders a full bookmark manager here, driven entirely
    by this spec. ~90% of the UI is the framework; only this data/handler block is
    module-specific.

    Requires the PowerShellBookmark module (Install-Module PowerShellBookmark).

.EXAMPLE
    .\Bookmark-Cockpit.ps1
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Action parameters are consumed inside ExitWith / closure scriptblocks.')]
[CmdletBinding()]
param()

Import-Module PSCockpit -ErrorAction Stop
Import-Module PowerShellBookmark -ErrorAction Stop

$spec = @{
    Title    = 'PowerShellBookmark'

    GetItems = { @(Get-Bookmark | Sort-Object -Property Name) }

    Columns  = [ordered]@{
        'Name'    = { $_.name }
        'Command' = { $_.command }
        'Tags'    = { ($_.tags) -join ', ' }
        'Used'    = { $_.useCount }
    }

    Detail   = {
        @(
            "Name        $($_.name)"
            ""
            "Command     $($_.command)"
            "Tags        $(($_.tags) -join ', ')"
            "Description $($_.description)"
            "Used        $($_.useCount) time(s)"
            "Created     $($_.created)"
            "Last used   $($_.lastUsed)"
        ) -join "`n"
    }

    Actions  = @(
        @{
            Name = 'Run'; Key = 'Enter'; Selection = $true
            # Run the bookmark AFTER the UI closes, in the restored console, so any
            # placeholder prompts work and usage stats update.
            Run  = {
                param($c, $bm)
                $c.ExitWith({ Invoke-Bookmark -Name $bm.name }.GetNewClosure())
            }
        },
        @{
            Name = 'Add'; Key = 'F2'
            Run  = {
                param($c)
                $f = $c.Fields('Add bookmark', [ordered]@{ Name = ''; Command = ''; Tags = ''; Description = '' })
                if ($null -eq $f) { return }
                $tags = @($f.Tags -split '[,; ]+' | Where-Object { $_ })
                Save-Bookmark -Name $f.Name -Command $f.Command -Tag $tags -Description $f.Description -ErrorAction Stop
                $c.Refresh()
            }
        },
        @{
            Name = 'Edit'; Key = 'F4'; Selection = $true
            Run  = {
                param($c, $bm)
                $f = $c.Fields('Edit bookmark', [ordered]@{
                    Command = $bm.command; Tags = ($bm.tags -join ', '); Description = $bm.description
                })
                if ($null -eq $f) { return }
                $tags = @($f.Tags -split '[,; ]+' | Where-Object { $_ })
                Set-Bookmark -Name $bm.name -Command $f.Command -Tag $tags -Description $f.Description -ErrorAction Stop
                $c.Refresh()
            }
        },
        @{
            Name = 'Rename'; Key = 'F3'; Selection = $true
            Run  = {
                param($c, $bm)
                $f = $c.Fields('Rename bookmark', [ordered]@{ NewName = $bm.name })
                if ($null -eq $f -or [string]::IsNullOrWhiteSpace($f.NewName)) { return }
                Rename-Bookmark -Name $bm.name -NewName $f.NewName -ErrorAction Stop
                $c.Refresh()
            }
        },
        @{
            Name = 'Remove'; Key = 'Delete'; Selection = $true
            Run  = {
                param($c, $bm)
                if ($c.Confirm('Remove bookmark', "Remove '$($bm.name)'?")) {
                    Remove-Bookmark -Name $bm.name -ErrorAction Stop
                    $c.Refresh()
                }
            }
        },
        @{
            Name = 'Copy command'; Key = 'F6'; Selection = $true
            Run  = {
                param($c, $bm)
                try {
                    Set-Clipboard -Value $bm.command -ErrorAction Stop
                    $c.Message('Copied', "Copied the command for '$($bm.name)' to the clipboard.")
                } catch {
                    $c.Error('Clipboard', 'Set-Clipboard is not available on this platform.')
                }
            }
        }
    )
}

Show-Cockpit $spec
