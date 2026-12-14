<#
.SYNOPSIS
    A PSCockpit spec that browses a folder - a second, dependency-free example.

.DESCRIPTION
    Shows the same Show-Cockpit engine driving a completely different domain (the
    file system) with no external module required. Enter opens the selected item;
    for a directory that means re-rooting the cockpit at that folder via ExitWith.

.EXAMPLE
    .\File-Cockpit.ps1
    .\File-Cockpit.ps1 -Path C:\Windows
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Action parameters are consumed inside ExitWith / closure scriptblocks.')]
[CmdletBinding()]
param(
    [string]$Path = (Get-Location).Path
)

Import-Module PSCockpit -ErrorAction Stop

function Show-FileCockpit {
    param([string]$Root)

    $resolved = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).Path

    $spec = @{
        Title    = "Files - $resolved"

        GetItems = {
            $here = $resolved
            $parent = Split-Path -Path $here -Parent
            $items = New-Object System.Collections.ArrayList
            if ($parent) {
                [void]$items.Add([pscustomobject]@{ Name = '..'; IsDir = $true; FullName = $parent; Length = $null; LastWriteTime = $null })
            }
            Get-ChildItem -LiteralPath $here -Force -ErrorAction SilentlyContinue | Sort-Object -Property @{ e = { -not $_.PSIsContainer } }, Name | ForEach-Object {
                [void]$items.Add([pscustomobject]@{
                    Name          = $_.Name
                    IsDir         = $_.PSIsContainer
                    FullName      = $_.FullName
                    Length        = if ($_.PSIsContainer) { $null } else { $_.Length }
                    LastWriteTime = $_.LastWriteTime
                })
            }
            , $items.ToArray()
        }

        Columns  = [ordered]@{
            'Type'     = { if ($_.IsDir) { '<dir>' } else { 'file' } }
            'Name'     = { $_.Name }
            'Size'     = { if ($null -eq $_.Length) { '' } else { '{0,10:N0}' -f $_.Length } }
            'Modified' = { if ($_.LastWriteTime) { '{0:yyyy-MM-dd HH:mm}' -f $_.LastWriteTime } else { '' } }
        }

        Detail   = {
            if ($_.IsDir) {
                "Folder   $($_.Name)`n`n$($_.FullName)`n`nPress Enter to open."
            } else {
                @(
                    "File     $($_.Name)"
                    ""
                    "$($_.FullName)"
                    ""
                    "Size     $('{0:N0}' -f $_.Length) bytes"
                    "Modified $('{0:yyyy-MM-dd HH:mm:ss}' -f $_.LastWriteTime)"
                ) -join "`n"
            }
        }

        Actions  = @(
            @{
                Name = 'Open'; Key = 'Enter'; Selection = $true
                Run  = {
                    param($c, $item)
                    if ($item.IsDir) {
                        # Re-root the cockpit at the folder once this one closes.
                        $c.ExitWith({ Show-FileCockpit -Root $item.FullName }.GetNewClosure())
                    } else {
                        $c.ExitWith({ Invoke-Item -LiteralPath $item.FullName }.GetNewClosure())
                    }
                }
            },
            @{
                Name = 'Copy path'; Key = 'F6'; Selection = $true
                Run  = {
                    param($c, $item)
                    try {
                        Set-Clipboard -Value $item.FullName -ErrorAction Stop
                        $c.Message('Copied', "Copied to the clipboard:`n$($item.FullName)")
                    } catch {
                        $c.Error('Clipboard', 'Set-Clipboard is not available on this platform.')
                    }
                }
            }
        )
    }

    Show-Cockpit $spec
}

Show-FileCockpit -Root $Path
