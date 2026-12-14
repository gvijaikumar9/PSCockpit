#requires -Modules Pester

BeforeAll {
    $modulePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'module\PSCockpit\PSCockpit.psd1'
    Import-Module $modulePath -Force
}

Describe 'PSCockpit exported surface' {
    It 'exports Show-Cockpit' {
        (Get-Command -Module PSCockpit -Name Show-Cockpit -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It 'exports the cockpit alias' {
        $a = Get-Alias -Name cockpit -ErrorAction SilentlyContinue
        $a.ResolvedCommand.Name | Should -Be 'Show-Cockpit'
    }
    It 'does not load Terminal.Gui on a bare import (optional dependency)' {
        # Run in a clean child process: a prior test in this process may already have
        # loaded Terminal.Gui (the self-test does), so this is the only honest check.
        $exe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }
        $psd1 = Join-Path (Split-Path $PSScriptRoot -Parent) 'module\PSCockpit\PSCockpit.psd1'
        $script = @"
Import-Module '$psd1' -Force
`$loaded = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { `$_.GetName().Name -eq 'Terminal.Gui' }
if (`$loaded) { 'LOADED' } else { 'NOT_LOADED' }
"@
        $out = & $exe -NoProfile -NonInteractive -Command $script
        ($out -join '').Trim() | Should -Be 'NOT_LOADED'
    }
}

Describe 'Spec validation' {
    It 'rejects a spec with no GetItems' {
        InModuleScope PSCockpit {
            { ckValidateSpec @{ Columns = [ordered]@{ A = { $_ } } } } | Should -Throw
        }
    }
    It 'rejects a spec with no Columns' {
        InModuleScope PSCockpit {
            { ckValidateSpec @{ GetItems = { @() } } } | Should -Throw
        }
    }
    It 'rejects a non-scriptblock column selector' {
        InModuleScope PSCockpit {
            { ckValidateSpec @{ GetItems = { @() }; Columns = [ordered]@{ A = 'nope' } } } | Should -Throw
        }
    }
    It 'rejects an action without Run' {
        InModuleScope PSCockpit {
            { ckValidateSpec @{ GetItems = { @() }; Columns = [ordered]@{ A = { $_ } }; Actions = @(@{ Name = 'x' }) } } | Should -Throw
        }
    }
    It 'accepts a minimal valid spec' {
        InModuleScope PSCockpit {
            { ckValidateSpec @{ GetItems = { @() }; Columns = [ordered]@{ A = { $_ } } } } | Should -Not -Throw
        }
    }
    It 'accepts the built-in demo spec' {
        InModuleScope PSCockpit {
            { ckValidateSpec (ckDemoSpec) } | Should -Not -Throw
        }
    }
}

Describe 'Table building' {
    It 'builds a DataTable with one row per item and one column per selector' {
        InModuleScope PSCockpit {
            $script:ckSpec = @{
                Columns = [ordered]@{ 'Name' = { $_.N }; 'Val' = { $_.V } }
            }
            $rows = @([pscustomobject]@{ N = 'a'; V = 1 }, [pscustomobject]@{ N = 'b'; V = 2 })
            $dt = ckBuildTable $rows
            $dt.Rows.Count    | Should -Be 2
            $dt.Columns.Count | Should -Be 2
            $dt.Rows[0]['Name'] | Should -Be 'a'
            $dt.Rows[1]['Val']  | Should -Be '2'
        }
    }
    It 'renders a null column value as empty string' {
        InModuleScope PSCockpit {
            (ckColumnValue $null { $_.X }) | Should -Be ''
            (ckColumnValue ([pscustomobject]@{ X = $null }) { $_.X }) | Should -Be ''
        }
    }
}

Describe 'Key resolution and clamps' {
    It 'clamps below, above and within range' {
        InModuleScope PSCockpit {
            (ckClamp -5 0 10) | Should -Be 0
            (ckClamp 99 0 10) | Should -Be 10
            (ckClamp 4  0 10) | Should -Be 4
        }
    }
    It 'parses an empty key spec to null' {
        InModuleScope PSCockpit {
            (ckParseKey '')    | Should -BeNullOrEmpty
            (ckParseKey $null) | Should -BeNullOrEmpty
        }
    }
    It 'labels an F-key spec' {
        InModuleScope PSCockpit {
            (ckKeyLabel 'f5') | Should -Be 'F5'
        }
    }
}

Describe 'Self-test (requires Terminal.Gui)' {
    It 'passes all self-checks when ConsoleGuiTools is available' {
        $haveTg = Get-Module -ListAvailable -Name Microsoft.PowerShell.ConsoleGuiTools -ErrorAction SilentlyContinue
        if (-not $haveTg) {
            Set-ItResult -Skipped -Because 'Microsoft.PowerShell.ConsoleGuiTools is not installed.'
            return
        }
        (Show-Cockpit -SelfTest) | Should -BeTrue
    }
}
