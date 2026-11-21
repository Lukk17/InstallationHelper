#Requires -Version 7.2
<#
.SYNOPSIS
    Pester tests for the native Windows installer.

.DESCRIPTION
    These assert the parts of the wizard that can be answered without installing anything: the
    reading of the toggle and mapping files, the plan that comes out of them, the machine-condition
    skips, the pinned values adapters and the cache reclaim.

    Two callers, and they run the same file rather than a copy of it. The windows_pester check in
    tier 1 runs it on a developer machine, and .github/actions/windows-pester runs it on a hosted
    Windows runner, called by the stage 1 job of .github/workflows/e2e-matrix.yml and by the
    windows-wizard job of .github/workflows/e2e-manual.yaml before its wizard. It lived under
    tier3/windows until 2026-08-26, driven by a Server Core container that was retired for being
    unable to install a single winget package.

    Installing anything for real is a different job, and it belongs to the hosted runner cells or
    to Windows Sandbox, see e2e/manual_test_matrix.md.
#>

BeforeAll {
    # The repository root is found by walking up from this file rather than assumed, so the suite
    # works from a checkout at any path and from a copy at any depth. E2E_REPO_ROOT stays as an
    # explicit override for a caller that has moved the file away from its tree, which is what the
    # retired container harness did when it copied this one file to C:\work. Nothing here hardcodes
    # a path, so a developer running it straight from a checkout gets a real answer.
    function Find-RepositoryRoot {
        [OutputType([string])]
        param([Parameter(Mandatory)] [string] $StartPath)

        $dir = Get-Item -LiteralPath $StartPath
        while ($dir) {
            if (Test-Path -LiteralPath (Join-Path $dir.FullName 'setup\windows\WindowsSoftware.ps1')) {
                return $dir.FullName
            }
            $dir = $dir.Parent
        }
        return $null
    }

    $script:RepoRoot = $env:E2E_REPO_ROOT
    if (-not $script:RepoRoot) {
        $script:RepoRoot = Find-RepositoryRoot -StartPath $PSScriptRoot
    }
    if (-not $script:RepoRoot) {
        throw "Could not find the repository root by walking up from $PSScriptRoot, and E2E_REPO_ROOT is not set."
    }

    $script:AnsibleDir        = Join-Path $script:RepoRoot 'setup\ansible'
    $script:PsFile            = Join-Path $script:RepoRoot 'setup\windows\WindowsSoftware.ps1'
    $script:CustomInstallFile = Join-Path $script:RepoRoot 'setup\windows\WindowsCustomInstalls.ps1'
    $script:PinnedValuesFile  = Join-Path $script:RepoRoot 'setup\pinned_values\PinnedValues.psm1'

    if (-not (Test-Path -LiteralPath $script:PsFile)) {
        throw "WindowsSoftware.ps1 not found at $script:PsFile. Was the repository copied in?"
    }
    if (-not (Test-Path -LiteralPath $script:CustomInstallFile)) {
        throw "WindowsCustomInstalls.ps1 not found at $script:CustomInstallFile. Was the repository copied in?"
    }
    if (-not (Test-Path -LiteralPath $script:PinnedValuesFile)) {
        throw "PinnedValues.psm1 not found at $script:PinnedValuesFile. Was the repository copied in?"
    }
    . $script:PsFile
    . $script:CustomInstallFile
    # The functions above write configuration through it, as they do in setup.ps1. Its backups go to a
    # temporary folder the AfterAll below removes, so no test writes one into a real profile.
    . (Join-Path $script:RepoRoot 'setup\windows\WindowsConfigBackup.ps1')
    $script:SuiteBackupRoot = Join-Path ([System.IO.Path]::GetTempPath()) "ih-pester-config-backup-$PID"
    $null = Start-WindowsConfigChangeRecord -BackupRoot $script:SuiteBackupRoot
    # Imported here as well as by WindowsCustomInstalls.ps1, so the adapter tests below state their
    # own dependency instead of relying on a dot-source side effect.
    Import-Module $script:PinnedValuesFile -Force
}

AfterAll {
    Remove-Item -LiteralPath $script:SuiteBackupRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-WindowsSoftwareToggle' {

    It 'reads toggles from both group_vars files' {
        $t = Get-WindowsSoftwareToggle `
            -AllVarsPath     (Join-Path $script:AnsibleDir 'group_vars\all.yaml') `
            -WindowsVarsPath (Join-Path $script:AnsibleDir 'group_vars\windows.yaml')
        $t.Count | Should -BeGreaterThan 80
    }

    It 'strips the install_ prefix so keys line up with the mapping keys' {
        $t = Get-WindowsSoftwareToggle `
            -AllVarsPath     (Join-Path $script:AnsibleDir 'group_vars\all.yaml') `
            -WindowsVarsPath (Join-Path $script:AnsibleDir 'group_vars\windows.yaml')
        $t.Keys | Where-Object { $_ -like 'install_*' } | Should -BeNullOrEmpty
        $t.ContainsKey('chrome') | Should -BeTrue
    }

    # The defect that shipped in the bash wizard for months: a trailing comment on a toggle
    # line desynced the key from its value. This parser must not repeat it.
    It 'reads a toggle correctly when the line carries a trailing comment' {
        $tmp = Join-Path $TestDrive 'commented.yaml'
        @(
            '---'
            'install_withcomment: true  # this comment must not change the value'
            'install_plain: false'
        ) | Set-Content -LiteralPath $tmp
        $t = Get-WindowsSoftwareToggle -AllVarsPath $tmp -WindowsVarsPath $tmp
        $t['withcomment'] | Should -BeTrue
        $t['plain']       | Should -BeFalse
    }

    It 'lets the Windows file override the cross-platform file' {
        $all = Join-Path $TestDrive 'all.yaml'
        $win = Join-Path $TestDrive 'win.yaml'
        @('---', 'install_overridden: true')  | Set-Content -LiteralPath $all
        @('---', 'install_overridden: false') | Set-Content -LiteralPath $win
        $t = Get-WindowsSoftwareToggle -AllVarsPath $all -WindowsVarsPath $win
        $t['overridden'] | Should -BeFalse
    }

    It 'throws rather than returning a partial set when a file is missing' {
        { Get-WindowsSoftwareToggle -AllVarsPath (Join-Path $TestDrive 'nope.yaml') -WindowsVarsPath (Join-Path $TestDrive 'nope.yaml') } |
            Should -Throw -ExpectedMessage '*not found*'
    }
}

Describe 'Get-WindowsSoftwareMapping' {

    It 'parses every mapping in the real vars file' {
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        $m.Count | Should -BeGreaterThan 80
    }

    It 'defaults the source to winget when the entry does not name one' {
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        $m['chrome'].Source | Should -Be 'winget'
    }

    It 'keeps an explicit source override' {
        $tmp = Join-Path $TestDrive 'map.yaml'
        @(
            '---'
            'software_mapping:'
            '  storeapp: { manager: "winget", package: "9NKSQGP7F2NH", source: "msstore" }'
        ) | Set-Content -LiteralPath $tmp
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath $tmp
        $m['storeapp'].Source  | Should -Be 'msstore'
        $m['storeapp'].Package | Should -Be '9NKSQGP7F2NH'
    }

    # The three optional keys that say a package cannot install on some machines. Each one is a
    # property of the machine rather than of the run, and the install phase and the verification both
    # read them, so a parser that dropped one would make the wizard attempt an install that refuses
    # and then fail its own verification for the absence.
    It 'reads client_only, user_context and requires_nvidia_gpu, and defaults all three to false' {
        $tmp = Join-Path $TestDrive 'flags.yaml'
        @(
            '---'
            'software_mapping:'
            '  plain: { manager: "winget", package: "Vendor.Plain" }'
            '  desktoponly: { manager: "winget", package: "Vendor.Desktop", client_only: true }'
            '  asuser: { manager: "winget", package: "Vendor.User", user_context: true }'
            '  graphics: { manager: "choco", package: "vendor-gpu", requires_nvidia_gpu: true }'
        ) | Set-Content -LiteralPath $tmp
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath $tmp

        $m['plain'].ClientOnly        | Should -BeFalse
        $m['plain'].UserContext       | Should -BeFalse
        $m['plain'].RequiresNvidiaGpu | Should -BeFalse

        $m['desktoponly'].ClientOnly  | Should -BeTrue
        $m['asuser'].UserContext      | Should -BeTrue
        $m['graphics'].RequiresNvidiaGpu | Should -BeTrue
    }

    It 'reads verify_path, and leaves it empty when the entry does not carry one' {
        $tmp = Join-Path $TestDrive 'verify.yaml'
        @(
            '---'
            'software_mapping:'
            '  plain: { manager: "winget", package: "Vendor.Plain" }'
            '  folderdrop: { manager: "winget", package: "Vendor.Drop", verify_path: "%USERPROFILE%/Desktop/Vendor Drop" }'
        ) | Set-Content -LiteralPath $tmp
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath $tmp

        $m['plain'].VerifyPath      | Should -BeNullOrEmpty
        $m['folderdrop'].VerifyPath | Should -Be '%USERPROFILE%/Desktop/Vendor Drop'
    }

    # Forward slashes, and the test says why: this file is read by Ansible, which unescapes a
    # double-quoted YAML scalar, and by the PowerShell reader, which takes the raw text. A backslash
    # arrives as one character in one and two in the other, so a path with backslashes silently fails
    # every Test-Path against it.
    It 'carries a verify_path with no backslash in it, so both parsers agree' {
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        $withPaths = @($m.Keys | Where-Object { $m[$_].VerifyPath })
        $withPaths.Count | Should -BeGreaterThan 0
        foreach ($key in $withPaths) {
            $m[$key].VerifyPath | Should -Not -Match ([regex]::Escape("\"))
        }
    }

    It 'reads installer_type after scope, and leaves it empty when the entry does not carry one' {
        $tmp = Join-Path $TestDrive 'installertype.yaml'
        @(
            '---'
            'software_mapping:'
            '  plain: { manager: "winget", package: "Vendor.Plain", scope: "user" }'
            '  packaged: { manager: "winget", package: "Vendor.Packaged", scope: "machine", installer_type: "msix" }'
        ) | Set-Content -LiteralPath $tmp
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath $tmp

        $m['plain'].InstallerType    | Should -BeNullOrEmpty
        $m['packaged'].Scope         | Should -Be 'machine'
        $m['packaged'].InstallerType | Should -Be 'msix'
    }

    It 'reads version on a choco mapping, and leaves it empty when the entry does not carry one' {
        $tmp = Join-Path $TestDrive 'version.yaml'
        @(
            '---'
            'software_mapping:'
            '  plain: { manager: "choco", package: "plain" }'
            '  older: { manager: "choco", package: "older", version: "9.0.8", verify_path: "%ProgramFiles%/Vendor/9.0" }'
        ) | Set-Content -LiteralPath $tmp
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath $tmp

        $m['plain'].Version    | Should -BeNullOrEmpty
        $m['older'].Version    | Should -Be '9.0.8'
        $m['older'].VerifyPath | Should -Be '%ProgramFiles%/Vendor/9.0'
    }

    It 'throws on a version given to a mapping of any other manager' {
        $tmp = Join-Path $TestDrive 'winget-version.yaml'
        @(
            '---'
            'software_mapping:'
            '  older: { manager: "winget", package: "Vendor.Older", scope: "machine", installer_type: "nullsoft", version: "9.0.8" }'
        ) | Set-Content -LiteralPath $tmp
        { Get-WindowsSoftwareMapping -WindowsMappingPath $tmp } |
            Should -Throw -ExpectedMessage '*gives version to a winget mapping*'
    }

    It 'reads KiCad 9 out of the real mapping file as Chocolatey kicad at one version, and KiCad 10 as winget at none' {
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')

        $m['kicad9'].Manager    | Should -Be 'choco'
        $m['kicad9'].Package    | Should -Be 'kicad'
        $m['kicad9'].Version    | Should -Match '^9\.'
        $m['kicad9'].VerifyPath | Should -Be '%ProgramFiles%/KiCad/9.0/bin/kicad.exe'
        $m['kicad10'].Manager   | Should -Be 'winget'
        $m['kicad10'].Package   | Should -Be 'KiCad.KiCad'
        $m['kicad10'].Version   | Should -BeNullOrEmpty
    }

    It 'carries requires_nvidia_gpu through on the real mapping file' {
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        $m['nvidia_app'].RequiresNvidiaGpu | Should -BeTrue
        $m['chrome'].RequiresNvidiaGpu     | Should -BeFalse
    }

    # A silently skipped mapping is a package the user asked for and did not get, which is the
    # failure this whole file exists to end, so it has to be loud.
    It 'throws on a mapping-shaped line it cannot parse, rather than skipping it' {
        $tmp = Join-Path $TestDrive 'broken.yaml'
        @(
            '---'
            'software_mapping:'
            '  goodone: { manager: "winget", package: "Vendor.Good" }'
            '  brokenone: { manager: winget, package: Vendor.Missing.Quotes }'
        ) | Set-Content -LiteralPath $tmp
        { Get-WindowsSoftwareMapping -WindowsMappingPath $tmp } |
            Should -Throw -ExpectedMessage '*does not parse*'
    }

    It 'ignores comment lines' {
        $tmp = Join-Path $TestDrive 'comments.yaml'
        @(
            '---'
            'software_mapping:'
            '  # commented: { manager: "winget", package: "Should.Be.Ignored" }'
            '  real: { manager: "choco", package: "realpkg" }'
        ) | Set-Content -LiteralPath $tmp
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath $tmp
        $m.Count | Should -Be 1
        $m.ContainsKey('real') | Should -BeTrue
    }
}

# One function decides whether a package can run on this machine, and the winget path, the Chocolatey
# path and the verification all ask it. They used to decide separately, and on run 32778401303 the
# Chocolatey path installed razer-synapse-4 while the verification called it not applicable in the
# same run, because client_only was honoured in one and not the other.
Describe 'Test-WindowsPackageSkip' {

    BeforeAll {
        $script:Client = [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @('NVIDIA GeForce RTX 2080') }
        $script:Server = [PSCustomObject]@{ InstallationType = 'Server'; IsElevated = $true;  NvidiaAdapters = @() }
    }

    It 'says nothing about a package carrying none of the three keys' {
        $item = [PSCustomObject]@{ Key = 'plain'; Manager = 'winget'; Package = 'Vendor.Plain' }
        Test-WindowsPackageSkip -Item $item -Fact $script:Server | Should -BeNullOrEmpty
    }

    It 'skips a client-only package on Server and installs it on Client' {
        $item = [PSCustomObject]@{ Key = 'd'; Manager = 'winget'; Package = 'V.D'; ClientOnly = $true }
        Test-WindowsPackageSkip -Item $item -Fact $script:Server | Should -Match 'client editions'
        Test-WindowsPackageSkip -Item $item -Fact $script:Client | Should -BeNullOrEmpty
    }

    It 'skips a user-context package when elevated and installs it when not' {
        $item = [PSCustomObject]@{ Key = 'u'; Manager = 'winget'; Package = 'V.U'; UserContext = $true }
        Test-WindowsPackageSkip -Item $item -Fact $script:Server | Should -Match 'administrator context'
        Test-WindowsPackageSkip -Item $item -Fact $script:Client | Should -BeNullOrEmpty
    }

    It 'skips NVIDIA software with no adapter and installs it with one' {
        $item = [PSCustomObject]@{ Key = 'g'; Manager = 'choco'; Package = 'v-gpu'; RequiresNvidiaGpu = $true }
        Test-WindowsPackageSkip -Item $item -Fact $script:Server | Should -Match 'NVIDIA display adapter'
        Test-WindowsPackageSkip -Item $item -Fact $script:Client | Should -BeNullOrEmpty
    }

    # The Pester suite is the caller that hands it mappings built by hand, so this is the shape that
    # crashes under Set-StrictMode -Version Latest if a property is read without a guard.
    It 'does not crash on a mapping that carries none of the optional properties' {
        $item = [PSCustomObject]@{ Key = 'bare'; Manager = 'winget'; Package = 'V.Bare' }
        { Test-WindowsPackageSkip -Item $item -Fact $script:Client } | Should -Not -Throw
    }

    It 'decides the real mapping file the way a Server runner with no NVIDIA adapter would' {
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        Test-WindowsPackageSkip -Item $m['partition_wizard'] -Fact $script:Server | Should -Not -BeNullOrEmpty
        Test-WindowsPackageSkip -Item $m['spotify']          -Fact $script:Server | Should -Not -BeNullOrEmpty
        Test-WindowsPackageSkip -Item $m['nvidia_app']       -Fact $script:Server | Should -Not -BeNullOrEmpty
        # Measured on run 32778481303: it installs on a Server runner and exits 0.
        Test-WindowsPackageSkip -Item $m['synapse']          -Fact $script:Server | Should -BeNullOrEmpty
        Test-WindowsPackageSkip -Item $m['chrome']           -Fact $script:Server | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-WindowsSoftwarePlan' {

    BeforeAll {
        $script:toggles = @{ wanted = $true; notwanted = $false; nomapping = $true }
        $script:mappings = @{
            wanted    = [PSCustomObject]@{ Manager = 'winget'; Package = 'Vendor.Wanted'; Source = 'winget' }
            notwanted = [PSCustomObject]@{ Manager = 'winget'; Package = 'Vendor.NotWanted'; Source = 'winget' }
        }
    }

    It 'plans only what is both enabled and mapped' {
        $p = Resolve-WindowsSoftwarePlan -Toggles $script:toggles -Mappings $script:mappings
        $p.Planned.Count | Should -Be 1
        $p.Planned[0].Key | Should -Be 'wanted'
    }

    # The important half of the result. An enabled toggle with nowhere to go means the user
    # asked for software, the run reports success, and the software is absent.
    It 'reports an enabled toggle that has no mapping instead of dropping it' {
        $p = Resolve-WindowsSoftwarePlan -Toggles $script:toggles -Mappings $script:mappings
        $p.Unmapped | Should -Contain 'nomapping'
    }

    It 'never plans a disabled toggle even when it is mapped' {
        $p = Resolve-WindowsSoftwarePlan -Toggles $script:toggles -Mappings $script:mappings
        $p.Planned.Key | Should -Not -Contain 'notwanted'
    }

    It 'narrows to OnlyKeys when the wizard checklist supplied a selection' {
        $p = Resolve-WindowsSoftwarePlan -Toggles $script:toggles -Mappings $script:mappings -OnlyKeys @('somethingelse')
        $p.Planned.Count | Should -Be 0
    }

    It 'carries the version and the verify_path of KiCad 9 from the real files into the plan' {
        $t = Get-WindowsSoftwareToggle `
            -AllVarsPath     (Join-Path $script:AnsibleDir 'group_vars\all.yaml') `
            -WindowsVarsPath (Join-Path $script:AnsibleDir 'group_vars\windows.yaml')
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        $item = @((Resolve-WindowsSoftwarePlan -Toggles $t -Mappings $m -OnlyKeys @('kicad9')).Planned)

        $item.Count         | Should -Be 1
        $item[0].Manager    | Should -Be 'choco'
        $item[0].Version    | Should -Be $m['kicad9'].Version
        $item[0].VerifyPath | Should -Be $m['kicad9'].VerifyPath
    }

    It 'produces a plan from the real files that matches the real managers' {
        $t = Get-WindowsSoftwareToggle `
            -AllVarsPath     (Join-Path $script:AnsibleDir 'group_vars\all.yaml') `
            -WindowsVarsPath (Join-Path $script:AnsibleDir 'group_vars\windows.yaml')
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        $p = Resolve-WindowsSoftwarePlan -Toggles $t -Mappings $m

        $p.Planned.Count | Should -BeGreaterThan 60
        # Only these two managers exist for Windows. A third means someone added a dispatch
        # path the installer does not implement.
        ($p.Planned.Manager | Sort-Object -Unique) | Should -Be @('choco', 'winget')
    }
}

Describe 'Get-WingetPath on a machine without winget' {

    # Server Core has no AppX subsystem, so winget genuinely cannot be here. Asserting the
    # failure is actionable matters more than pretending it can be tested: a null reference
    # would send the next person hunting the wrong thing.
    It 'throws a message that names what to install' {
        if (Get-Command winget -CommandType Application -ErrorAction SilentlyContinue) {
            Set-ItResult -Skipped -Because 'winget is present, so this is not a clean container'
            return
        }
        { Get-WingetPath } | Should -Throw -ExpectedMessage '*App Installer*'
    }
}

Describe 'Initialize-Winget installs winget once when this machine has none, owner decision 51.1' {

    # Until 2026-11-13 nothing installed winget, so on a Windows build without App Installer every
    # winget package failed with "winget was not found", docs/regression_ledger.md 10.338. Every step
    # it takes is mocked here, because each one reaches the network or Windows itself.
    BeforeAll {
        $script:FoundWinget = 'C:\Users\me\AppData\Local\Microsoft\WindowsApps\winget.exe'
        $script:NotFound = 'winget was not found. Install App Installer from the Microsoft Store, then rerun.'
        $script:Ok = [PSCustomObject]@{ Succeeded = $true; Detail = '' }
        $script:Answer = [PSCustomObject]@{ Answered = $true; Version = 'v1.12.350'; Reason = '' }
    }

    BeforeEach {
        Mock Get-WingetPath { throw $script:NotFound }
        Mock Register-WingetAppInstaller { [PSCustomObject]@{ Succeeded = $false; Detail = 'Deployment failed with HRESULT: 0x80073CF1, Package was not found.' } }
        Mock Find-InstalledWinget { $script:FoundWinget }
        Mock Install-WingetClientModule { $script:Ok }
        Mock Install-WingetFromClientModule { $script:Ok }
        Mock Get-WingetVersion { $script:Answer }
        Mock Write-Host { }
    }

    It 'returns the winget it finds and installs nothing when winget is there' {
        Mock Get-WingetPath { $script:FoundWinget }

        Initialize-Winget | Should -Be $script:FoundWinget
        Should -Invoke Register-WingetAppInstaller -Times 0 -Exactly
        Should -Invoke Install-WingetClientModule -Times 0 -Exactly
        Should -Invoke Install-WingetFromClientModule -Times 0 -Exactly
        Should -Invoke Write-Host -Times 0 -Exactly
    }

    It 'stops after registering App Installer when winget then answers, and downloads nothing' {
        Mock Register-WingetAppInstaller { $script:Ok }

        Initialize-Winget | Should -Be $script:FoundWinget
        Should -Invoke Register-WingetAppInstaller -Times 1 -Exactly
        Should -Invoke Get-WingetVersion -Times 1 -Exactly -ParameterFilter { $WingetPath -eq $script:FoundWinget }
        Should -Invoke Install-WingetClientModule -Times 0 -Exactly
        Should -Invoke Install-WingetFromClientModule -Times 0 -Exactly
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -like '*winget was not found on this machine, so it is being installed now*' }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -like '*winget v1.12.350 answers after App Installer was registered*' }
    }

    It 'installs with Repair-WinGetPackageManager when the register step fails, then asks winget --version' {
        Initialize-Winget | Should -Be $script:FoundWinget
        Should -Invoke Register-WingetAppInstaller -Times 1 -Exactly
        Should -Invoke Install-WingetClientModule -Times 1 -Exactly
        Should -Invoke Install-WingetFromClientModule -Times 1 -Exactly
        Should -Invoke Get-WingetVersion -Times 1 -Exactly -ParameterFilter { $WingetPath -eq $script:FoundWinget }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -like '*Registering App Installer did not bring winget back (Deployment failed with HRESULT: 0x80073CF1*), so it is installed now with Repair-WinGetPackageManager*' }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -like '*winget v1.12.350 is installed and answers*' }
    }

    It 'goes on to Repair-WinGetPackageManager when the register step succeeds and winget is still not found' {
        Mock Register-WingetAppInstaller { $script:Ok }
        $global:WingetInstalledByTest = $false
        Mock Find-InstalledWinget { if ($global:WingetInstalledByTest) { $script:FoundWinget } else { '' } }
        Mock Install-WingetFromClientModule { $global:WingetInstalledByTest = $true; $script:Ok }

        Initialize-Winget | Should -Be $script:FoundWinget
        Should -Invoke Install-WingetFromClientModule -Times 1 -Exactly
        Should -Invoke Find-InstalledWinget -Times 2 -Exactly
        Should -Invoke Get-WingetVersion -Times 1 -Exactly
    }

    It 'goes on to Repair-WinGetPackageManager when the registered winget does not answer' {
        Mock Register-WingetAppInstaller { $script:Ok }
        $global:WingetInstalledByTest = $false
        Mock Install-WingetFromClientModule { $global:WingetInstalledByTest = $true; $script:Ok }
        Mock Get-WingetVersion {
            if ($global:WingetInstalledByTest) { $script:Answer } else { [PSCustomObject]@{ Answered = $false; Version = ''; Reason = 'winget --version exited -1073741515' } }
        }

        Initialize-Winget | Should -Be $script:FoundWinget
        Should -Invoke Install-WingetFromClientModule -Times 1 -Exactly
        Should -Invoke Get-WingetVersion -Times 2 -Exactly
    }

    It 'stops with the administrator form and the troubleshooting page when Repair-WinGetPackageManager fails' {
        Mock Install-WingetFromClientModule { [PSCustomObject]@{ Succeeded = $false; Detail = 'Deployment failed with HRESULT: 0x80073CF3 (attempt 4 of 4)' } }

        { Initialize-Winget } | Should -Throw -ExpectedMessage '*Repair-WinGetPackageManager could not install it: Deployment failed with HRESULT: 0x80073CF3*Repair-WinGetPackageManager -AllUsers*elevated PowerShell*https://learn.microsoft.com/en-us/windows/package-manager/winget/troubleshooting*'
        Should -Invoke Get-WingetVersion -Times 0 -Exactly
    }

    It 'stops before the repair when the Microsoft.WinGet.Client module cannot be installed' {
        Mock Install-WingetClientModule { [PSCustomObject]@{ Succeeded = $false; Detail = 'Unable to resolve package source' } }

        { Initialize-Winget } | Should -Throw -ExpectedMessage '*Microsoft.WinGet.Client module did not install: Unable to resolve package source*https://learn.microsoft.com/en-us/windows/package-manager/winget/troubleshooting*'
        Should -Invoke Install-WingetFromClientModule -Times 0 -Exactly
    }

    It 'stops when winget is still not found after a repair that reported success' {
        Mock Find-InstalledWinget { '' }

        { Initialize-Winget } | Should -Throw -ExpectedMessage '*Repair-WinGetPackageManager finished, but winget is still not found*'
        Should -Invoke Get-WingetVersion -Times 0 -Exactly
    }

    It 'stops when the installed winget does not answer winget --version' {
        Mock Get-WingetVersion { [PSCustomObject]@{ Answered = $false; Version = ''; Reason = 'winget --version exited -1073741515' } }

        { Initialize-Winget } | Should -Throw -ExpectedMessage "*winget was installed at $($script:FoundWinget), but it does not answer: winget --version exited -1073741515*"
    }

    It 'installs nothing under -WhatIf' {
        Initialize-Winget -WhatIf | Should -BeNullOrEmpty
        Should -Invoke Register-WingetAppInstaller -Times 0 -Exactly
        Should -Invoke Install-WingetClientModule -Times 0 -Exactly
        Should -Invoke Install-WingetFromClientModule -Times 0 -Exactly
    }

    It 'is called by Invoke-Main in setup.ps1 before the upgrade, the first winget call of a run' {
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'setup\setup.ps1'), [ref]$null, [ref]$errors)
        $errors | Should -BeNullOrEmpty
        $main = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Main' }, $true)
        $calls = @($main.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))

        $initialize = @($calls | Where-Object { $_.GetCommandName() -eq 'Initialize-Winget' })
        $upgrade = @($calls | Where-Object { $_.GetCommandName() -eq 'Invoke-WindowsSystemUpgrade' })

        $initialize.Count | Should -Be 1
        $upgrade.Count | Should -Be 1
        $initialize[0].Extent.StartOffset | Should -BeLessThan $upgrade[0].Extent.StartOffset
    }

    AfterEach {
        Remove-Variable -Name WingetInstalledByTest -Scope Global -ErrorAction SilentlyContinue
    }
}

Describe 'Get-WingetVersion' {

    It 'answers the version winget --version prints, asked with a deadline' {
        Mock Invoke-BoundedWinget { [PSCustomObject]@{ Output = "v1.12.350`r`n"; ExitCode = 0; TimedOut = $false } }

        $answer = Get-WingetVersion -WingetPath 'C:\winget.exe'

        $answer.Answered | Should -BeTrue
        $answer.Version | Should -Be 'v1.12.350'
        Should -Invoke Invoke-BoundedWinget -Times 1 -Exactly -ParameterFilter { $WingetPath -eq 'C:\winget.exe' -and "$Arguments" -eq '--version' -and $TimeoutSeconds -eq 60 }
    }

    It 'does not count a non-zero exit as an answer, and says what winget printed' {
        Mock Invoke-BoundedWinget { [PSCustomObject]@{ Output = "The application was unable to start correctly.`r`n"; ExitCode = -1073741515; TimedOut = $false } }

        $answer = Get-WingetVersion -WingetPath 'C:\winget.exe'

        $answer.Answered | Should -BeFalse
        $answer.Reason | Should -Be 'winget --version exited -1073741515. The application was unable to start correctly.'
    }

    It 'does not count an exit 0 without a version as an answer' {
        Mock Invoke-BoundedWinget { [PSCustomObject]@{ Output = ''; ExitCode = 0; TimedOut = $false } }

        (Get-WingetVersion -WingetPath 'C:\winget.exe').Answered | Should -BeFalse
    }

    It 'does not count a winget that ran out of time as an answer' {
        Mock Invoke-BoundedWinget { [PSCustomObject]@{ Output = ''; ExitCode = -1; TimedOut = $true } }

        $answer = Get-WingetVersion -WingetPath 'C:\winget.exe'

        $answer.Answered | Should -BeFalse
        $answer.Reason | Should -Be 'winget --version did not answer within 60 seconds'
    }
}

Describe 'The steps Initialize-Winget takes to install winget' {

    # Functions shadow the cmdlets of the same name, so no test below can reach the PowerShell Gallery
    # or change App Installer, whether or not PowerShellGet, Appx or Microsoft.WinGet.Client is here.
    BeforeAll {
        function Install-PackageProvider {
            [CmdletBinding()]
            param([string[]] $Name, [string] $Scope, [switch] $Force)
        }
        function Install-Module {
            [CmdletBinding()]
            param([string[]] $Name, [string] $Repository, [string] $Scope, [switch] $Force, [switch] $AcceptLicense)
        }
        function Repair-WinGetPackageManager {
            [CmdletBinding()]
            param([switch] $AllUsers, [switch] $Latest, [switch] $Force)
        }
        function Add-AppxPackage {
            [CmdletBinding()]
            param([switch] $RegisterByFamilyName, [string[]] $MainPackage)
        }
    }

    Context 'Register-WingetAppInstaller' {

        It 'asks Windows to register App Installer by its family name, the command Microsoft documents for a new user account' {
            Mock Add-AppxPackage { }

            (Register-WingetAppInstaller).Succeeded | Should -BeTrue
            Should -Invoke Add-AppxPackage -Times 1 -Exactly -ParameterFilter {
                $RegisterByFamilyName -and "$MainPackage" -eq 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe'
            }
        }

        It 'reports a failed registration with what Windows said, instead of throwing' {
            Mock Add-AppxPackage { throw 'Deployment failed with HRESULT: 0x80073CF1, Package was not found.' }

            $result = Register-WingetAppInstaller

            $result.Succeeded | Should -BeFalse
            $result.Detail | Should -Be 'Deployment failed with HRESULT: 0x80073CF1, Package was not found.'
        }
    }

    Context 'Install-WingetClientModule' {

        It 'installs nothing when the Microsoft.WinGet.Client module is already there' {
            Mock Get-Module { [PSCustomObject]@{ Name = 'Microsoft.WinGet.Client' } }
            Mock Install-PackageProvider { }
            Mock Install-Module { }

            (Install-WingetClientModule).Succeeded | Should -BeTrue
            Should -Invoke Install-PackageProvider -Times 0 -Exactly
            Should -Invoke Install-Module -Times 0 -Exactly
        }

        It 'installs NuGet and the module for this user only, because the default scope needs an administrator' {
            Mock Get-Module { }
            Mock Install-PackageProvider { }
            Mock Install-Module { }

            (Install-WingetClientModule).Succeeded | Should -BeTrue
            Should -Invoke Install-PackageProvider -Times 1 -Exactly -ParameterFilter {
                "$Name" -eq 'NuGet' -and $Scope -eq 'CurrentUser' -and $Force
            }
            Should -Invoke Install-Module -Times 1 -Exactly -ParameterFilter {
                "$Name" -eq 'Microsoft.WinGet.Client' -and $Repository -eq 'PSGallery' -and $Scope -eq 'CurrentUser' -and $Force
            }
        }

        It 'reports a module install that failed every attempt, with what the gallery said' {
            Mock Get-Module { }
            Mock Install-PackageProvider { }
            Mock Install-Module { throw 'Unable to resolve package source' }
            Mock Write-Host { }
            Mock Start-Sleep { }

            $result = Install-WingetClientModule

            $result.Succeeded | Should -BeFalse
            $result.Detail | Should -BeLike 'Unable to resolve package source (attempt 4 of 4*'
            Should -Invoke Install-Module -Times 4 -Exactly
        }
    }

    Context 'Install-WingetFromClientModule' {

        It 'runs Repair-WinGetPackageManager -Force -Latest, the troubleshooting form, without -AllUsers, which needs an administrator' {
            Mock Import-Module { }
            Mock Repair-WinGetPackageManager { }

            (Install-WingetFromClientModule).Succeeded | Should -BeTrue
            Should -Invoke Import-Module -Times 1 -Exactly -ParameterFilter { "$Name" -eq 'Microsoft.WinGet.Client' }
            Should -Invoke Repair-WinGetPackageManager -Times 1 -Exactly -ParameterFilter { $Force -and $Latest -and -not $AllUsers }
        }

        It 'reports a repair that failed every attempt, with what it said' {
            Mock Import-Module { }
            Mock Repair-WinGetPackageManager { throw 'Deployment failed with HRESULT: 0x80073CF3' }
            Mock Write-Host { }
            Mock Start-Sleep { }

            $result = Install-WingetFromClientModule

            $result.Succeeded | Should -BeFalse
            $result.Detail | Should -BeLike 'Deployment failed with HRESULT: 0x80073CF3 (attempt 4 of 4*'
            Should -Invoke Repair-WinGetPackageManager -Times 4 -Exactly
        }
    }

    Context 'Add-WingetUserFolderToProcessPath and Find-InstalledWinget' {

        # Real folders under TestDrive stand in for %LOCALAPPDATA%, and both variables are put back
        # after every test, so nothing here can reach this process's real PATH for longer than one test.
        BeforeEach {
            $script:SavedPath = $env:PATH
            $script:SavedLocalAppData = $env:LOCALAPPDATA
            $script:LocalAppData = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $script:WindowsApps = Join-Path $script:LocalAppData 'Microsoft' 'WindowsApps'
            $null = New-Item -ItemType Directory -Path $script:WindowsApps -Force
            $env:LOCALAPPDATA = $script:LocalAppData
        }

        AfterEach {
            $env:PATH = $script:SavedPath
            $env:LOCALAPPDATA = $script:SavedLocalAppData
        }

        It 'puts the WindowsApps folder on this process PATH once and returns winget.exe in it' {
            $exe = Join-Path $script:WindowsApps 'winget.exe'
            $null = New-Item -ItemType File -Path $exe

            Add-WingetUserFolderToProcessPath | Should -Be $exe
            Add-WingetUserFolderToProcessPath | Should -Be $exe

            @($env:PATH -split [regex]::Escape([System.IO.Path]::PathSeparator) | Where-Object { $_ -eq $script:WindowsApps }).Count | Should -Be 1
        }

        It 'changes nothing and returns an empty string when winget.exe is not in that folder' {
            $before = $env:PATH

            Add-WingetUserFolderToProcessPath | Should -Be ''
            $env:PATH | Should -Be $before
        }

        It 'never writes the saved user PATH' {
            $null = New-Item -ItemType File -Path (Join-Path $script:WindowsApps 'winget.exe')
            Mock Add-WindowsUserPathEntry { }
            Mock Invoke-WindowsRegistryChange { }

            $null = Add-WingetUserFolderToProcessPath

            Should -Invoke Add-WindowsUserPathEntry -Times 0 -Exactly
            Should -Invoke Invoke-WindowsRegistryChange -Times 0 -Exactly
        }

        It 'returns the winget Get-WingetPath finds without touching PATH' {
            Mock Get-WingetPath { 'C:\found\winget.exe' }
            Mock Add-WingetUserFolderToProcessPath { }

            Find-InstalledWinget | Should -Be 'C:\found\winget.exe'
            Should -Invoke Add-WingetUserFolderToProcessPath -Times 0 -Exactly
        }

        It 'looks in the WindowsApps folder when Get-WingetPath finds nothing' {
            Mock Get-WingetPath { throw 'winget was not found. Install App Installer from the Microsoft Store, then rerun.' }
            Mock Add-WingetUserFolderToProcessPath { 'C:\Users\me\AppData\Local\Microsoft\WindowsApps\winget.exe' }

            Find-InstalledWinget | Should -Be 'C:\Users\me\AppData\Local\Microsoft\WindowsApps\winget.exe'
            Should -Invoke Add-WingetUserFolderToProcessPath -Times 1 -Exactly
        }
    }
}

Describe 'PinnedValues module' {

    # These do not test the resolver, they test the adapter over it. The resolver lives in
    # setup/pinned_values/pinned_values.py and is the only one in the repository, so what is worth
    # asserting here is that PowerShell gets what the resolver produced without a second parser
    # between them. The module needs a Python 3.11 or newer to reach, which the Windows image pins
    # in from the embeddable zip. If that step ever disappears these fail rather than skip, because
    # a skipped check proves nothing.

    # The two answers this adapter must keep apart. A pin nobody wrote and a pin written as nothing
    # are different faults with different fixes, and Invoke-WindowsCustomInstall reports each as its
    # own named result. An adapter that flattened both into an empty string would make a download
    # location that renders to nothing look like a pin somebody forgot.
    Context 'absence and emptiness are different answers' {

        BeforeAll {
            $script:Fixture = Join-Path $TestDrive 'pins.toml'
            @('[pins]', 'flutter_channel = ""', 'java21_id = "21.0.11-tem"', '[checksums]') |
                Set-Content -LiteralPath $script:Fixture
            # The reader's own override, which is why no test carries the real file's path.
            $env:INSTALLATION_HELPER_PINS_FILE = $script:Fixture
        }

        AfterAll {
            Remove-Item Env:INSTALLATION_HELPER_PINS_FILE -ErrorAction SilentlyContinue
        }

        It 'reads a pin whose value is empty as an empty string, not as absent' {
            $map = Get-PinnedValueMap
            $map.ContainsKey('flutter_channel') | Should -BeTrue
            $map['flutter_channel'] | Should -Be ''
            Get-PinnedValue -Key flutter_channel | Should -Be ''
        }

        It 'has no entry for a pin that is absent from the file' {
            (Get-PinnedValueMap).ContainsKey('java25_id') | Should -BeFalse
        }

        # Absence is the one case that must not come back as a value. It throws, and the message
        # names both the pin and the file it was looked for in, so nobody has to guess which file
        # was read.
        It 'throws on an absent pin, naming the pin and the file it was looked for in' {
            { Get-PinnedValue -Key java25_id } | Should -Throw -ExpectedMessage '*java25_id*pins.toml*'
        }
    }

    Context 'the real pinned values file' {

        It 'hands back a resolved set with no template left in any value' {
            $map = Get-PinnedValueMap
            $map.Count | Should -BeGreaterThan 0
            @($map.Values | Where-Object { $_ -match '\{\{' }) | Should -BeNullOrEmpty
        }

        # default_java is written as a reference to another pin, which is the shape that needed a
        # resolver in the first place. Compared against what it points at rather than against a
        # literal version, so bumping the pin does not need this test edited.
        It 'resolves default_java to the identifier java21_id pins' {
            $map = Get-PinnedValueMap
            $map['default_java'] | Should -Not -Match '\{\{'
            $map['default_java'] | Should -Be $map['java21_id']
        }

        It 'gives one value the same answer as the whole set' {
            Get-PinnedValue -Key default_java | Should -Be (Get-PinnedValueMap)['default_java']
        }
    }
}

Describe 'Install-WingetPackage retries under the shared rule, refreshing its source first' {

    # A stub winget rather than a Pester mock, because the code under test never calls winget through
    # PowerShell: Invoke-BoundedWinget starts a process and reads two redirected files, so a mock
    # would prove nothing about the path that actually runs. The stub answers the `list` probe as
    # "not installed" until an install has succeeded, leaves a marker file per install attempt, so the
    # file count is the attempt count, which is the only state that survives between two separate
    # processes, and appends one line per install or `source update` to calls.log, so the order of the
    # two can be read back. -InstallsNothing makes it say "Successfully installed" and exit 0 without
    # ever listing the package, which is what winget did for Prime Video and Slack.
    #
    # Defined as a global function in BeforeAll, and every It owns its own directory. Pester 5 runs
    # the Describe body at discovery and each It at run time, so a plain function in the body does not
    # exist when the test runs, and `$script:` variables set in one block are not reliably visible in
    # another. Both of those were hit while writing this.
    BeforeAll {
        function global:New-WingetStub {
            param(
                [Parameter(Mandatory)] [string] $Directory,
                [Parameter(Mandatory)] [int] $FailFirstN,
                [switch] $Hang,
                [switch] $InstallsNothing
            )

            $marker1 = Join-Path $Directory 'a1'
            $marker2 = Join-Path $Directory 'a2'
            $marker3 = Join-Path $Directory 'a3'
            $marker4 = Join-Path $Directory 'a4'
            $callLog = Join-Path $Directory 'calls.log'
            $installed = Join-Path $Directory 'installed'
            $markInstalled = if ($InstallsNothing) { '' } else { "echo x>`"$installed`"" }

            if ($IsWindows) {
                $stub = Join-Path $Directory 'winget.cmd'

                if ($Hang) {
                    $body = @"
@echo off
if "%1"=="list" exit /b 1
echo x>"$marker1"
ping -n 300 127.0.0.1 >nul
exit /b 0
"@
                } else {
                    $body = @"
@echo off
if "%1"=="list" (
  if exist "$installed" exit /b 0
  exit /b 1
)
if "%1"=="source" (
  echo refresh %2 %3 %4>>"$callLog"
  exit /b 0
)
echo install>>"$callLog"
if not exist "$marker1" (
  echo x>"$marker1"
  set ATTEMPT=1
) else if not exist "$marker2" (
  echo x>"$marker2"
  set ATTEMPT=2
) else if not exist "$marker3" (
  echo x>"$marker3"
  set ATTEMPT=3
) else (
  echo x>"$marker4"
  set ATTEMPT=4
)
if %ATTEMPT% LEQ $FailFirstN (
  echo Installer failed with exit code: 3221225477
  exit /b 1
)
$markInstalled
echo Successfully installed
exit /b 0
"@
                }

                Set-Content -LiteralPath $stub -Value $body -Encoding ascii
            } else {
                # Start-Process execs this file directly on a non-Windows host, which needs a shebang
                # and the execute bit rather than the .cmd extension Windows resolves through its own
                # association, so the stub is a POSIX translation of the same state machine rather
                # than the batch file made executable. 52 of the 58 tests in this suite never touch
                # an external process at all, so there is no existing stub pattern to reuse: this is
                # the one it sets.
                $stub = Join-Path $Directory 'winget'

                if ($Hang) {
                    $body = @"
#!/usr/bin/env bash
if [ "`$1" = "list" ]; then exit 1; fi
echo x > "$marker1"
sleep 300
exit 0
"@
                } else {
                    $body = @"
#!/usr/bin/env bash
if [ "`$1" = "list" ]; then [ -f "$installed" ]; exit `$?; fi
if [ "`$1" = "source" ]; then echo "refresh `$2 `$3 `$4" >> "$callLog"; exit 0; fi
echo install >> "$callLog"
if [ ! -f "$marker1" ]; then
  echo x > "$marker1"; attempt=1
elif [ ! -f "$marker2" ]; then
  echo x > "$marker2"; attempt=2
elif [ ! -f "$marker3" ]; then
  echo x > "$marker3"; attempt=3
else
  echo x > "$marker4"; attempt=4
fi
if [ "`$attempt" -le "$FailFirstN" ]; then
  echo "Installer failed with exit code: 3221225477"
  exit 1
fi
$markInstalled
echo "Successfully installed"
exit 0
"@
                }

                Set-Content -LiteralPath $stub -Value $body -Encoding ascii
                & chmod +x $stub
            }

            return [PSCustomObject]@{ Path = $stub }
        }

        function global:New-StubDirectory {
            $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('wingetstub-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            return $dir
        }

        # One marker file per attempt, counted here. @() around Get-ChildItem on purpose: a single
        # file comes back as one object rather than an array, and .Count on that is a terminating
        # error under Set-StrictMode -Version Latest, which is defect class 4 in docs/regression_ledger.md and was
        # hit by the first draft of these very tests.
        function global:Get-StubAttemptCount {
            param([Parameter(Mandatory)] [string] $Directory)
            return @(Get-ChildItem -LiteralPath $Directory -Filter 'a?' -File -ErrorAction SilentlyContinue).Count
        }

        # The install and refresh calls in the order the stub saw them, trimmed of the trailing
        # space a batch echo leaves.
        function global:Get-StubCall {
            param([Parameter(Mandatory)] [string] $Directory)
            $log = Join-Path $Directory 'calls.log'
            if (-not (Test-Path -LiteralPath $log)) { return @() }
            return @(Get-Content -LiteralPath $log | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }

        Mock Write-Host { }
    }

    It 'never refreshes the source when the first attempt installs' {
        $dir = New-StubDirectory
        try {
            $stub = New-WingetStub -Directory $dir -FailFirstN 0

            $r = Install-WingetPackage -WingetPath $stub.Path -PackageId 'Vendor.Thing' -RetryPauseSeconds 0

            $r.Status | Should -Be 'installed'
            $r.Detail | Should -BeNullOrEmpty
            @(Get-StubCall -Directory $dir) | Should -Be @('install') -Because 'a first attempt runs against the source winget already holds'
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'refreshes the package source before the retry, and names the first failure once the retry installs it' {
        $dir = New-StubDirectory
        try {
            $stub = New-WingetStub -Directory $dir -FailFirstN 1

            $r = Install-WingetPackage -WingetPath $stub.Path -PackageId 'Vendor.Thing' -Source 'winget' -RetryPauseSeconds 0

            $r.Status | Should -Be 'installed'
            $r.Detail | Should -BeLike 'installed on attempt 2 of 4, after attempt 1 said exit 1.*3221225477*'
            @(Get-StubCall -Directory $dir) | Should -Be @('install', 'refresh update --name winget', 'install')
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'stops after the first attempt and three retries, refreshing before each retry, and counts them' {
        $dir = New-StubDirectory
        try {
            $stub = New-WingetStub -Directory $dir -FailFirstN 9

            $r = Install-WingetPackage -WingetPath $stub.Path -PackageId 'Vendor.Thing' -RetryPauseSeconds 0

            $r.Package | Should -Be 'Vendor.Thing'
            $r.Status | Should -Be 'failed'
            $r.Detail | Should -BeLike '*3221225477 (attempt 4 of 4; attempts 1, 2 and 3 said exit 1.*3221225477)'
            Get-StubAttemptCount -Directory $dir | Should -Be 4
            @(Get-StubCall -Directory $dir) | Should -Be @(
                'install', 'refresh update --name winget', 'install', 'refresh update --name winget',
                'install', 'refresh update --name winget', 'install')
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'honours -Retries 0, one attempt and no refresh' {
        $dir = New-StubDirectory
        try {
            $stub = New-WingetStub -Directory $dir -FailFirstN 9

            $r = Install-WingetPackage -WingetPath $stub.Path -PackageId 'Vendor.Thing' -Retries 0 -RetryPauseSeconds 0

            $r.Status | Should -Be 'failed'
            $r.Detail | Should -Not -BeLike '*said*'
            @(Get-StubCall -Directory $dir) | Should -Be @('install')
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'fails an attempt that exits 0 when winget then lists nothing, and retries it under the rule' {
        $dir = New-StubDirectory
        try {
            $stub = New-WingetStub -Directory $dir -FailFirstN 0 -InstallsNothing

            $r = Install-WingetPackage -WingetPath $stub.Path -PackageId '9P6RC76MSMMJ' -Source 'msstore' -RetryPauseSeconds 0

            $r.Status | Should -Be 'failed'
            $r.Detail | Should -BeLike 'winget exited 0 and winget list --exact --id 9P6RC76MSMMJ finds nothing, so 9P6RC76MSMMJ is not installed. Successfully installed (attempt 4 of 4*'
            Get-StubAttemptCount -Directory $dir | Should -Be 4
            @(Get-StubCall -Directory $dir) | Should -Be @(
                'install', 'refresh update --name msstore', 'install', 'refresh update --name msstore',
                'install', 'refresh update --name msstore', 'install')
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'never retries a timeout, because the deadline exists to stop a hang' -Tag 'Slow' {
        $dir = New-StubDirectory
        try {
            $stub = New-WingetStub -Directory $dir -FailFirstN 0 -Hang

            # 30 is the smallest deadline the parameter accepts. A retry would cost that again,
            # which is exactly what a deadline is meant to prevent.
            $r = Install-WingetPackage -WingetPath $stub.Path -PackageId 'Vendor.Thing' -TimeoutSeconds 30 -RetryPauseSeconds 0

            $r.Status | Should -Be 'failed'
            $r.Detail | Should -BeLike '*gave up after 30 seconds*'
            Get-StubAttemptCount -Directory $dir | Should -Be 1
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}


Describe 'Invoke-BoundedWinget reads the output only once the program has finished writing it' {

    # The stub exits at once and leaves a child that still holds its output open and writes one line
    # half a second later, so a read that does not wait for the end of the output finds nothing every
    # time, rather than in about one call of 140 as the plain stub did, entry 10.183 of
    # docs/regression_ledger.md. Skipped on Windows, where Start-Process hands the files to the
    # program itself and that wait does not exist.
    It 'returns a line the program wrote after it exited, while its output was still open' -Skip:$IsWindows {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('boundedwinget-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        try {
            $stub = Join-Path $dir 'winget'
            Set-Content -LiteralPath $stub -Encoding ascii -Value @'
#!/usr/bin/env bash
( sleep 0.5; echo "Installer failed with exit code: 3221225477" ) &
exit 1
'@
            & chmod +x $stub

            $r = Invoke-BoundedWinget -WingetPath $stub -Arguments @('install') -TimeoutSeconds 30

            $r.TimedOut | Should -BeFalse
            $r.ExitCode | Should -Be 1
            $r.Output | Should -BeLike '*Installer failed with exit code: 3221225477*'
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}


Describe 'Every other bounded wait reads the output only once the program has finished writing it' {

    # The same late writer as the Invoke-BoundedWinget test above, one per function that starts a
    # program with redirected output and reads it after a deadline wait, entry 10.183 of
    # docs/regression_ledger.md. Each stub exits 1 at once, so the function reads the files to
    # explain the failure, and the line it must find arrives half a second after the exit. Skipped
    # on Windows, where Start-Process hands the files to the program itself and that wait does not
    # exist. WindowsSettings.ps1 is dot-sourced after WindowsSoftware.ps1, the order setup.ps1 uses.
    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsSettings.ps1')

        function global:New-LateWriterStub {
            param([Parameter(Mandatory)] [string] $Path)

            New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
            Set-Content -LiteralPath $Path -Encoding ascii -Value @'
#!/usr/bin/env bash
( sleep 0.5; echo "late line from a child that still holds the output" ) &
exit 1
'@
            & chmod +x $Path
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:New-LateWriterStub -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $script:StubDir = Join-Path ([System.IO.Path]::GetTempPath()) ('boundedwait-' + [guid]::NewGuid().ToString('N'))
    }

    AfterEach {
        Remove-Item -LiteralPath $script:StubDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'Invoke-ManagedTool reports a line the tool wrote after it exited' -Skip:$IsWindows {
        $stub = Join-Path $script:StubDir 'managedtool'
        New-LateWriterStub -Path $stub

        $r = Invoke-ManagedTool -Key 'k' -FilePath $stub -ArgumentList @('install') -TimeoutMinutes 1

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'exit 1.*late line from a child that still holds the output*'
    }

    It 'Invoke-AndroidSdkManager reports a line sdkmanager wrote after it exited' -Skip:$IsWindows {
        $saved = $script:AndroidSdkRoot
        try {
            $script:AndroidSdkRoot = $script:StubDir
            New-LateWriterStub -Path (Join-Path $script:AndroidSdkRoot 'cmdline-tools\latest\bin\sdkmanager.bat')

            $r = Invoke-AndroidSdkManager -Arguments @('platform-tools') -TimeoutMinutes 1
        } finally {
            $script:AndroidSdkRoot = $saved
        }

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'exit 1.*late line from a child that still holds the output*'
    }

    It 'Install-WslDistribution reports a line wsl wrote after it exited' -Skip:$IsWindows {
        $stub = Join-Path $script:StubDir 'wsl.exe'
        New-LateWriterStub -Path $stub
        Mock Get-Command { [PSCustomObject]@{ Source = 'wsl.exe' } } -ParameterFilter { $Name -contains 'wsl' }
        Mock Get-WslDistributionName { @() }
        Mock Start-Sleep { }
        Mock Write-Host { }
        $savedPath = $env:PATH
        try {
            $env:PATH = $script:StubDir + [System.IO.Path]::PathSeparator + $savedPath
            # Defect class 16: the stub must be the wsl.exe Start-Process finds, proven before it runs.
            (Microsoft.PowerShell.Core\Get-Command -Name 'wsl.exe' -CommandType Application -ErrorAction Stop)[0].Source | Should -Be $stub

            $r = @(Install-WslDistribution -TimeoutMinutes 1)
        } finally {
            $env:PATH = $savedPath
        }

        $r[0].Status | Should -Be 'failed'
        $r[0].Detail | Should -BeLike 'wsl --install exited 1. late line from a child that still holds the output*'
    }

    # Read from the syntax tree, so a new function that reads redirected output after its own
    # deadline wait fails here by name rather than now and then in the gate.
    It 'waits through Wait-BoundedProcess in every function that redirects a program''s output' {
        $files = @(
            (Join-Path $script:RepoRoot 'setup\setup.ps1')
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'setup\windows') -Filter '*.ps1' | ForEach-Object FullName)
        )
        $redirecting = foreach ($file in $files) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
            if ($errors) { throw "$file does not parse: $($errors[0].Message)" }
            foreach ($function in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                $redirects = $function.Body.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-Process' -and
                    @($n.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'RedirectStandardOutput' }).Count -gt 0 }, $true)
                if (@($redirects).Count -eq 0) { continue }
                $ownWaits = $function.Body.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Extent.Text -eq 'WaitForExit' }, $true)
                $sharedWaits = $function.Body.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Wait-BoundedProcess' }, $true)
                [PSCustomObject]@{ Name = $function.Name; OwnWaits = @($ownWaits).Count; SharedWaits = @($sharedWaits).Count }
            }
        }

        @($redirecting.Name) | Should -Contain 'Invoke-BoundedWinget'
        @($redirecting.Name) | Should -Contain 'Invoke-ManagedTool'
        @($redirecting.Name) | Should -Contain 'Invoke-AndroidSdkManager'
        @($redirecting.Name) | Should -Contain 'Install-WslDistribution'
        @($redirecting | Where-Object { $_.OwnWaits -gt 0 -or $_.SharedWaits -eq 0 } | ForEach-Object Name) | Should -BeNullOrEmpty
    }
}


Describe 'Every program handed a file as its input gets it through Get-StandardInputRedirection' {

    # On Linux and macOS, Start-Process -RedirectStandardInput writes the file into a pipe after the
    # program has started, so a program that has already exited makes it throw "Broken pipe" and the
    # caller never gets the process. It failed the Invoke-ManagedTool late-writer test above now and
    # then, entry 10.354 of docs/regression_ledger.md, and no stub can make that race happen on
    # demand, so these read the rule and the code instead of waiting for the race.
    It 'hands the file to Start-Process on Windows and nothing to it anywhere else' {
        $redirection = Get-StandardInputRedirection -Path 'input.txt'

        if ($IsWindows) {
            $redirection.Keys | Should -Be @('RedirectStandardInput')
            $redirection.RedirectStandardInput | Should -Be 'input.txt'
        } else {
            $redirection.Count | Should -Be 0
        }
    }

    # Read from the syntax tree, so a new Start-Process that redirects its input itself fails here by
    # name rather than now and then in the gate.
    It 'never passes -RedirectStandardInput to Start-Process itself' {
        $files = @(
            (Join-Path $script:RepoRoot 'setup\setup.ps1')
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'setup\windows') -Filter '*.ps1' | ForEach-Object FullName)
        )
        $calls = foreach ($file in $files) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
            if ($errors) { throw "$file does not parse: $($errors[0].Message)" }
            foreach ($function in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                $starts = $function.Body.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-Process' }, $true)
                foreach ($start in $starts) {
                    $parameters = @($start.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object ParameterName)
                    $splats = @($start.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted } | ForEach-Object { $_.VariablePath.UserPath })
                    [PSCustomObject]@{ Name = $function.Name; RedirectsInput = $parameters -contains 'RedirectStandardInput'; Splats = $splats }
                }
            }
        }

        @($calls).Count | Should -BeGreaterThan 0
        @($calls | Where-Object { 'stdinRedirection' -in $_.Splats } | ForEach-Object Name) | Should -Contain 'Invoke-ManagedTool'
        @($calls | Where-Object { 'stdinRedirection' -in $_.Splats } | ForEach-Object Name) | Should -Contain 'Invoke-AndroidSdkManager'
        @($calls | Where-Object RedirectsInput | ForEach-Object Name) | Should -BeNullOrEmpty
    }
}


Describe 'Get-CommandOutputTail' {

    # On Windows, Out-String and the file Start-Process redirects into end each line with a carriage
    # return and a line feed. On Linux both end it with a line feed only, so the winget and npm tests
    # cannot show a carriage return there, and run 39168859916 showed it only on the Windows runner.
    It 'drops the carriage return Windows ends every line with' {
        Get-CommandOutputTail -Text "npm error code E404`r`nnpm error 404 Not Found`r`n" |
            Should -BeExactly 'npm error code E404 npm error 404 Not Found'
    }

    It 'keeps the last two lines that carry text' {
        Get-CommandOutputTail -Text "first`nsecond`n   `nthird`n" | Should -BeExactly 'second third'
    }

    It 'returns an empty string when the program wrote nothing' {
        Get-CommandOutputTail -Text $null | Should -BeExactly ''
    }
}

Describe 'Invoke-PackageManagerRetry, the one retry rule every package manager follows' {

    BeforeEach {
        $global:RetryCalls = [System.Collections.Generic.List[string]]::new()
        $global:RetryFailuresLeft = 0
        Mock Start-Sleep { $global:RetryCalls.Add("wait $Seconds") }
        Mock Write-Host { }
        $script:FailingAttempt = {
            $global:RetryCalls.Add('install')
            if ($global:RetryFailuresLeft -gt 0) {
                $global:RetryFailuresLeft--
                return [PSCustomObject]@{ Succeeded = $false; Final = $false; Failure = 'mirror answered 404' }
            }
            return [PSCustomObject]@{ Succeeded = $true; Final = $false; Failure = '' }
        }
        $script:Refresh = { $global:RetryCalls.Add('refresh'); '' }
    }

    It 'uses the retries and the delay of the Ansible package helper' {
        $helper = Get-Content -LiteralPath (Join-Path $script:AnsibleDir 'tasks\install_role_packages.yaml') -Raw

        $helper | Should -Match "(?m)^\s+retries: $([regex]::Escape([string]$script:PackageRetryCount))\s*$" -Because 'one rule, so the Windows count must be one the Ansible helper uses'
        $helper | Should -Match ([regex]::Escape("role_packages_retry_delay | default($script:PackageRetryDelaySeconds)"))
    }

    It 'never refreshes when the first attempt succeeds' {
        $r = Invoke-PackageManagerRetry -Package 'pkg' -Attempt $script:FailingAttempt -Refresh $script:Refresh

        $r.Succeeded | Should -BeTrue
        $r.Attempts | Should -Be 1
        $r.Detail | Should -BeNullOrEmpty
        @($global:RetryCalls) | Should -Be @('install')
    }

    It 'waits the shared delay, then refreshes, then retries, in that order' {
        $global:RetryFailuresLeft = 1

        $r = Invoke-PackageManagerRetry -Package 'pkg' -Attempt $script:FailingAttempt -Refresh $script:Refresh

        $r.Succeeded | Should -BeTrue
        $r.Attempts | Should -Be 2
        $r.Detail | Should -Be 'installed on attempt 2 of 4, after attempt 1 said mirror answered 404'
        @($global:RetryCalls) | Should -Be @('install', 'wait 20', 'refresh', 'install')
    }

    It 'names and counts a package that fails every attempt, after the first attempt and three retries' {
        $global:RetryFailuresLeft = 99

        $r = Invoke-PackageManagerRetry -Package 'pkg' -Attempt $script:FailingAttempt -Refresh $script:Refresh

        $r.Package | Should -Be 'pkg'
        $r.Succeeded | Should -BeFalse
        $r.Attempts | Should -Be 4
        $r.MaxAttempts | Should -Be 4
        @($r.Failures).Count | Should -Be 4
        $r.Detail | Should -Be 'mirror answered 404 (attempt 4 of 4; attempts 1, 2 and 3 said mirror answered 404)'
        @($global:RetryCalls | Where-Object { $_ -eq 'refresh' }).Count | Should -Be 3
        $global:RetryCalls[-1] | Should -Be 'install' -Because 'there is no refresh after the last attempt'
    }

    It 'stops at a final failure without waiting or refreshing' {
        $final = { $global:RetryCalls.Add('install'); [PSCustomObject]@{ Succeeded = $false; Final = $true; Failure = 'killed after its deadline' } }

        $r = Invoke-PackageManagerRetry -Package 'pkg' -Attempt $final -Refresh $script:Refresh

        $r.Attempts | Should -Be 1
        $r.Detail | Should -Be 'killed after its deadline'
        @($global:RetryCalls) | Should -Be @('install')
    }

    It 'reports a refresh that failed and still runs the retry' {
        $global:RetryFailuresLeft = 1
        $broken = { $global:RetryCalls.Add('refresh'); 'source update exited 2' }

        $r = Invoke-PackageManagerRetry -Package 'pkg' -Attempt $script:FailingAttempt -Refresh $broken

        $r.Succeeded | Should -BeTrue
        @($r.RefreshFailures) | Should -Be @('source update exited 2')
        $r.Detail | Should -BeLike '*The refresh before a retry failed: source update exited 2'
    }

    It 'only waits for a manager with no refresh step' {
        $global:RetryFailuresLeft = 1

        $r = Invoke-PackageManagerRetry -Package 'pkg' -Attempt $script:FailingAttempt

        $r.Succeeded | Should -BeTrue
        @($global:RetryCalls) | Should -Be @('install', 'wait 20', 'install')
    }
}

Describe 'Install-ChocolateyPackage retries under the shared rule, emptying the HTTP cache first' {

    # A global choco function, for the reason the npm tests use one: `& choco` resolves a function
    # before an application, and the function can set LASTEXITCODE the way choco does.
    BeforeAll {
        function global:choco {
            $global:ChocoStubCalls.Add(($args -join ' '))
            if ($args[0] -eq 'cache') {
                $global:LASTEXITCODE = $global:ChocoStubCacheExit
                return 'removed 3 cached items'
            }
            if ($args[0] -eq 'list') {
                $global:LASTEXITCODE = 0
                if ($global:ChocoStubInstalled -contains $args[-1]) { return "$($args[-1])|1.0.0" }
                return
            }
            if ($global:ChocoStubFailuresLeft -gt 0) {
                $global:ChocoStubFailuresLeft--
                $global:LASTEXITCODE = 1
                return 'The remote file either does not exist, is unauthorized, or is forbidden for url'
            }
            $global:LASTEXITCODE = 0
            # What Chocolatey 2 prints, and the exit code it gives, when the feed answers 503.
            if ($global:ChocoStubSilentLeft -gt 0) {
                $global:ChocoStubSilentLeft--
                return @('Installing the following packages:', $args[1], 'Chocolatey installed 0/0 packages.')
            }
            $global:ChocoStubInstalled.Add($args[1])
            return 'The install of thing was successful.'
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:choco -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $global:ChocoStubCalls = [System.Collections.Generic.List[string]]::new()
        $global:ChocoStubInstalled = [System.Collections.Generic.List[string]]::new()
        $global:ChocoStubFailuresLeft = 0
        $global:ChocoStubSilentLeft = 0
        $global:ChocoStubCacheExit = 0
        Mock Start-Sleep { }
        Mock Write-Host { }
    }

    It 'never empties the cache when the first attempt installs' {
        $r = Install-ChocolateyPackage -PackageId 'thing'

        $r.Status | Should -Be 'installed'
        $r.Attempts | Should -Be 1
        @($global:ChocoStubCalls) | Should -Be @('install thing -y --no-progress --limit-output --execution-timeout=600'
                                                 'list --limit-output --exact thing')
    }

    It 'empties the HTTP cache before the retry' {
        $global:ChocoStubFailuresLeft = 1

        $r = Install-ChocolateyPackage -PackageId 'thing'

        $r.Status | Should -Be 'installed'
        $r.Detail | Should -BeLike 'installed on attempt 2 of 4, after attempt 1 said choco exited 1.*'
        @($global:ChocoStubCalls | ForEach-Object { ($_ -split ' ')[0] }) | Should -Be @('install', 'cache', 'install', 'list')
        $global:ChocoStubCalls[1] | Should -Be 'cache remove -y --limit-output'
    }

    It 'names and counts a package that fails every attempt, with its exit code' {
        $global:ChocoStubFailuresLeft = 99

        $r = Install-ChocolateyPackage -PackageId 'thing'

        $r.Package | Should -Be 'thing'
        $r.Status | Should -Be 'failed'
        $r.ExitCode | Should -Be 1
        $r.Attempts | Should -Be 4
        $r.Detail | Should -BeLike 'choco exited 1.*(attempt 4 of 4; attempts 1, 2 and 3 said choco exited 1.*)'
        @($global:ChocoStubCalls | Where-Object { $_ -like 'install *' }).Count | Should -Be 4
        @($global:ChocoStubCalls | Where-Object { $_ -like 'cache *' }).Count | Should -Be 3
        Should -Invoke Start-Sleep -Times 3 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'still retries when an older Chocolatey has no cache command, and says so' {
        $global:ChocoStubFailuresLeft = 1
        $global:ChocoStubCacheExit = 1

        $r = Install-ChocolateyPackage -PackageId 'thing'

        $r.Status | Should -Be 'installed'
        $r.Detail | Should -BeLike '*The refresh before a retry failed: choco cache remove exited 1*'
    }

    It 'retries, after emptying the cache, a package Chocolatey exits 0 for without installing it' {
        $global:ChocoStubSilentLeft = 1

        $r = Install-ChocolateyPackage -PackageId 'thing'

        $r.Status | Should -Be 'installed'
        $r.Attempts | Should -Be 2
        $r.Detail | Should -Be 'installed on attempt 2 of 4, after attempt 1 said choco exited 0 and does not list thing as installed. Chocolatey installed 0/0 packages.'
        @($global:ChocoStubCalls | ForEach-Object { ($_ -split ' ')[0] }) | Should -Be @('install', 'list', 'cache', 'install', 'list')
    }

    It 'names a package Chocolatey exits 0 for on every attempt without installing it as failed' {
        $global:ChocoStubSilentLeft = 99

        $r = Install-ChocolateyPackage -PackageId 'thing'

        $r.Status | Should -Be 'failed'
        $r.Attempts | Should -Be 4
        $r.ExitCode | Should -Be 0
        $r.Detail | Should -BeLike 'choco exited 0 and does not list thing as installed. Chocolatey installed 0/0 packages. (attempt 4 of 4; attempts 1, 2 and 3 said*'
        @($global:ChocoStubCalls | Where-Object { $_ -like 'install *' }).Count | Should -Be 4
        @($global:ChocoStubCalls | Where-Object { $_ -like 'cache *' }).Count | Should -Be 3
    }
}

Describe 'Install-ChocolateyPackage installs a mapping''s version with a Chocolatey pin' {

    # The choco function keeps what it installed and pinned, by id, so list and pin list answer from it.
    BeforeAll {
        function global:choco {
            $global:ChocoStubCalls.Add(($args -join ' '))
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'cache') { return }
            if ($args[0] -eq 'list') {
                if ($global:ChocoStubListed.ContainsKey($args[-1])) { return "$($args[-1])|$($global:ChocoStubListed[$args[-1]])" }
                return
            }
            if ($args[0] -eq 'pin' -and $args[1] -eq 'list') {
                return @('Chocolatey v2.4.3') + @($global:ChocoStubPins.Keys | ForEach-Object { "$_|$($global:ChocoStubPins[$_])" })
            }
            if ($args[0] -eq 'pin' -and $args[1] -eq 'add') {
                if ($global:ChocoStubPinAddExit) {
                    $global:LASTEXITCODE = $global:ChocoStubPinAddExit
                    return 'Unable to find package named kicad to pin.'
                }
                $name = ($args | Where-Object { $_ -like '--name=*' }) -replace '^--name=', ''
                $global:ChocoStubPins[$name] = ($args | Where-Object { $_ -like '--version=*' }) -replace '^--version=', ''
                return "Successfully added a pin for $name."
            }
            $at = [array]::IndexOf($args, '--version')
            $version = if ($at -ge 0) { $args[$at + 1] } else { '1.0.0' }
            if ($global:ChocoStubServedVersion) { $version = $global:ChocoStubServedVersion }
            $global:ChocoStubListed[$args[1]] = $version
            if ($args -contains '--pin') { $global:ChocoStubPins[$args[1]] = $version }
            return "The install of $($args[1]) was successful."
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:choco -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $global:ChocoStubCalls = [System.Collections.Generic.List[string]]::new()
        $global:ChocoStubListed = @{}
        $global:ChocoStubPins = @{}
        $global:ChocoStubPinAddExit = 0
        $global:ChocoStubServedVersion = ''
        $script:OnDisk = (New-Item -ItemType File -Path (Join-Path $TestDrive 'KiCad/9.0/bin/kicad.exe') -Force).FullName
        Mock Start-Sleep { }
        Mock Write-Host { }
    }

    It 'installs the version with --version and --pin, then asks for the version, the pin and the path' {
        $r = Install-ChocolateyPackage -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $r.Status | Should -Be 'installed'
        $r.Attempts | Should -Be 1
        @($global:ChocoStubCalls) | Should -Be @(
            'list --limit-output --exact kicad'
            'pin list --limit-output'
            'install kicad --version 9.0.8 --pin -y --no-progress --limit-output --execution-timeout=600'
            'list --limit-output --exact kicad'
            'list --limit-output --exact kicad'
            'pin list --limit-output')
    }

    It 'pins a copy already at the version that lacks the pin, and installs nothing' {
        $global:ChocoStubListed['kicad'] = '9.0.8'

        $r = Install-ChocolateyPackage -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $r.Status | Should -Be 'present'
        $r.Detail | Should -Be 'was already installed at 9.0.8, and choco pin add now holds it there'
        @($global:ChocoStubCalls) | Should -Contain 'pin add --name=kicad --version=9.0.8 --limit-output'
        @($global:ChocoStubCalls | Where-Object { $_ -like 'install *' }).Count | Should -Be 0
        $global:ChocoStubPins['kicad'] | Should -Be '9.0.8'
    }

    It 'changes nothing for a copy already at the version and pinned there' {
        $global:ChocoStubListed['kicad'] = '9.0.8'
        $global:ChocoStubPins['kicad'] = '9.0.8'

        $r = Install-ChocolateyPackage -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $r.Status | Should -Be 'present'
        $r.Detail | Should -BeNullOrEmpty
        @($global:ChocoStubCalls) | Should -Be @('list --limit-output --exact kicad', 'pin list --limit-output')
    }

    It 'leaves another installed version as it is, reports it failed, and names the commands that would move it' {
        $global:ChocoStubListed['kicad'] = '9.0.7'

        $r = Install-ChocolateyPackage -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $r.Status | Should -Be 'failed'
        $r.Attempts | Should -Be 0
        $r.Detail | Should -BeLike "Chocolatey lists kicad 9.0.7, not the 9.0.8 its mapping names, so the wizard left it as it is rather than replace it.*'choco pin remove --name=kicad'*'choco upgrade kicad --version 9.0.8 --allow-downgrade -y'*"
        @($global:ChocoStubCalls | Where-Object { $_ -like 'install *' -or $_ -like 'pin add *' }).Count | Should -Be 0
    }

    It 'fails an install that leaves the verify_path missing' {
        $missing = Join-Path $TestDrive 'nowhere/kicad.exe'

        $r = Install-ChocolateyPackage -PackageId 'kicad' -Version '9.0.8' -VerifyPath $missing

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -Be "choco installed kicad, but Chocolatey lists kicad, and $missing does not exist."
    }

    It 'fails a copy at the version and pinned there whose verify_path is missing, and names the forced reinstall' {
        $global:ChocoStubListed['kicad'] = '9.0.8'
        $global:ChocoStubPins['kicad'] = '9.0.8'
        $missing = Join-Path $TestDrive 'nowhere/kicad.exe'

        $r = Install-ChocolateyPackage -PackageId 'kicad' -Version '9.0.8' -VerifyPath $missing

        $r.Status | Should -Be 'failed'
        $r.Attempts | Should -Be 0
        $r.Detail | Should -Be "Chocolatey lists kicad, and $missing does not exist. To install it again, run 'choco install kicad --version 9.0.8 --force -y' in an elevated PowerShell, then run the wizard again."
        @($global:ChocoStubCalls | Where-Object { $_ -like 'install *' -or $_ -like 'pin add *' }).Count | Should -Be 0
    }

    It 'names the forced reinstall without a version for a listed mapping with only a verify_path that is missing' {
        $global:ChocoStubListed['vendor-tool'] = '2.1.0'
        $missing = Join-Path $TestDrive 'nowhere/vendor-tool.exe'

        $r = Install-ChocolateyPackage -PackageId 'vendor-tool' -VerifyPath $missing

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -Be "Chocolatey lists vendor-tool, and $missing does not exist. To install it again, run 'choco install vendor-tool --force -y' in an elevated PowerShell, then run the wizard again."
        @($global:ChocoStubCalls | Where-Object { $_ -like 'install *' }).Count | Should -Be 0
    }

    It 'fails a copy at the version that choco pin add cannot hold there, with what choco said' {
        $global:ChocoStubListed['kicad'] = '9.0.8'
        $global:ChocoStubPinAddExit = 1

        $r = Install-ChocolateyPackage -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -Be 'kicad 9.0.8 is installed, but choco pin list shows no pin on it, so choco upgrade all would replace it. choco pin add --name=kicad --version=9.0.8 exited 1. Unable to find package named kicad to pin.'
    }

    It 'counts an exit 0 that installed some other version as no install of the version asked for' {
        $global:ChocoStubServedVersion = '10.0.0'

        $r = Install-ChocolateyPackage -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'choco exited 0 and does not list kicad 9.0.8 as installed.*'
    }

    It 'installs a mapping with no version by id alone, with no pin, as before' {
        $r = Install-ChocolateyPackage -PackageId 'maven'

        $r.Status | Should -Be 'installed'
        @($global:ChocoStubCalls) | Should -Be @('install maven -y --no-progress --limit-output --execution-timeout=600'
                                                 'list --limit-output --exact maven')
    }
}

Describe 'Get-ChocolateyInstallVerdict, the one rule the Chocolatey install and the verification ask' {

    BeforeAll {
        function global:choco {
            $global:ChocoStubCalls.Add(($args -join ' '))
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'list') { return @('Chocolatey v2.4.3') + @($global:ChocoStubList) }
            if ($args[0] -eq 'pin') { return @($global:ChocoStubPinList) }
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:choco -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $global:ChocoStubCalls = [System.Collections.Generic.List[string]]::new()
        $global:ChocoStubList = @('kicad|9.0.8')
        $global:ChocoStubPinList = @('kicad|9.0.8')
        $script:OnDisk = (New-Item -ItemType File -Path (Join-Path $TestDrive 'KiCad/9.0/bin/kicad.exe') -Force).FullName
    }

    It 'counts a package installed at the version, pinned there, with its path on disk, as installed' {
        $v = Get-ChocolateyInstallVerdict -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $v.Installed | Should -BeTrue
        $v.Reason | Should -BeNullOrEmpty
        $v.InstalledVersion | Should -Be '9.0.8'
        $v.PinnedVersion | Should -Be '9.0.8'
    }

    It 'counts a package Chocolatey does not list as not installed' {
        $global:ChocoStubList = @()

        $v = Get-ChocolateyInstallVerdict -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $v.Installed | Should -BeFalse
        $v.Reason | Should -Be 'Chocolatey does not list kicad among its locally installed packages'
    }

    It 'counts another version as not installed' {
        $global:ChocoStubList = @('kicad|10.0.6')

        $v = Get-ChocolateyInstallVerdict -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $v.Installed | Should -BeFalse
        $v.InstalledVersion | Should -Be '10.0.6'
        $v.Reason | Should -Be 'Chocolatey lists kicad 10.0.6, not the 9.0.8 its mapping names'
    }

    It 'counts the version with no pin, or a pin on another package only, as not installed' {
        $global:ChocoStubPinList = @('kicad-library|9.0.8', 'notkicad|9.0.8')

        $v = Get-ChocolateyInstallVerdict -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk

        $v.Installed | Should -BeFalse
        $v.PinnedVersion | Should -BeNullOrEmpty
        $v.Reason | Should -Be 'kicad 9.0.8 is installed, but choco pin list shows no pin on it, so choco upgrade all would replace it'
    }

    It 'counts a pin at another version as no pin on this one' {
        $global:ChocoStubPinList = @('kicad|9.0.7')

        (Get-ChocolateyInstallVerdict -PackageId 'kicad' -Version '9.0.8' -VerifyPath $script:OnDisk).Installed | Should -BeFalse
    }

    It 'counts the version and its pin with the path missing as not installed' {
        $missing = Join-Path $TestDrive 'nowhere/kicad.exe'

        $v = Get-ChocolateyInstallVerdict -PackageId 'kicad' -Version '9.0.8' -VerifyPath $missing

        $v.Installed | Should -BeFalse
        $v.Reason | Should -Be "Chocolatey lists kicad, and $missing does not exist"
    }

    It 'asks choco pin list only when the mapping names a version' {
        (Get-ChocolateyInstallVerdict -PackageId 'kicad' -VerifyPath $script:OnDisk).Installed | Should -BeTrue

        @($global:ChocoStubCalls) | Should -Be @('list --limit-output --exact kicad')
    }
}

Describe 'Invoke-WindowsVerification asks Get-ChocolateyInstallVerdict about a versioned Chocolatey mapping' {

    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsNpmTools.ps1')
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsVerify.ps1')

        function global:choco {
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'list') { return @($global:ChocoStubList) }
            if ($args[0] -eq 'pin') { return @($global:ChocoStubPinList) }
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:choco -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $script:SavedProgramFiles = $env:ProgramFiles
        $env:ProgramFiles = Join-Path $TestDrive 'Program Files'
        New-Item -ItemType File -Path (Join-Path $env:ProgramFiles 'KiCad/9.0/bin/kicad.exe') -Force | Out-Null
        $global:ChocoStubList = @('kicad|9.0.8')
        $global:ChocoStubPinList = @('kicad|9.0.8')
        Mock Get-Command { [PSCustomObject]@{ Source = 'choco.exe' } } -ParameterFilter { $Name -contains 'choco' }
        Mock Get-ChocolateyInstalledPackage { @('kicad') }
        Mock Get-WindowsMachineFact { [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @() } }
        Mock Get-WindowsCustomInstallProof { [ordered]@{} }
    }

    AfterEach {
        $env:ProgramFiles = $script:SavedProgramFiles
    }

    It 'reports KiCad 9 installed when it is at the mapping''s version, pinned there, and on disk' {
        $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('kicad9') `
            -ToggleOverride @{ install_kicad9 = $true } -LogPath (Join-Path $TestDrive 'verify.log')

        $row = @($r.Results | Where-Object { $_.Key -eq 'kicad9' })
        $row.Count | Should -Be 1
        $row[0].Verdict | Should -Be 'installed'
        @($r.Failed).Count | Should -Be 0
    }

    It 'reports KiCad 9 MISSING with the reason when <Case>, although Chocolatey lists the id' -ForEach @(
        @{ Case = 'the pin is missing'; List = @('kicad|9.0.8'); Pins = @(); OnDisk = $true; Reason = 'kicad 9.0.8 is installed, but choco pin list shows no pin on it*' }
        @{ Case = 'the version differs'; List = @('kicad|9.0.7'); Pins = @('kicad|9.0.7'); OnDisk = $true; Reason = 'Chocolatey lists kicad 9.0.7, not the 9.0.8 its mapping names' }
        @{ Case = 'the verify_path is missing'; List = @('kicad|9.0.8'); Pins = @('kicad|9.0.8'); OnDisk = $false; Reason = 'Chocolatey lists kicad, and *KiCad/9.0/bin/kicad.exe does not exist' }
    ) {
        $global:ChocoStubList = $List
        $global:ChocoStubPinList = $Pins
        if (-not $OnDisk) { Remove-Item -LiteralPath (Join-Path $env:ProgramFiles 'KiCad') -Recurse -Force }

        $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('kicad9') `
            -ToggleOverride @{ install_kicad9 = $true } -LogPath (Join-Path $TestDrive 'verify.log')

        $row = @($r.Results | Where-Object { $_.Key -eq 'kicad9' })
        $row[0].Verdict | Should -Be 'MISSING'
        $row[0].Detail | Should -BeLike $Reason
        @($r.Failed | Where-Object { $_.Key -eq 'kicad9' }).Count | Should -Be 1
    }

    It 'leaves the verification no Chocolatey version question of its own besides Get-ChocolateyInstallVerdict' {
        $verifyFile = Join-Path $script:RepoRoot 'setup\windows\WindowsVerify.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($verifyFile, [ref]$null, [ref]$null)
        $called = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })

        $called | Should -Contain 'Get-ChocolateyInstallVerdict'
        $called | Should -Not -Contain 'choco'
    }
}

Describe 'Invoke-WindowsVerification decides a winget mapping that carries a verify_path by that path' {

    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsNpmTools.ps1')
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsVerify.ps1')
    }

    BeforeEach {
        $script:SavedProgramFiles = $env:ProgramFiles
        $env:ProgramFiles = Join-Path $TestDrive 'Program Files'
        New-Item -ItemType File -Path (Join-Path $env:ProgramFiles 'KiCad/9.0/bin/kicad.exe') -Force | Out-Null
        $global:WingetLists = $true
        Mock Get-WingetPath { 'winget' }
        Mock Test-WingetPackageInstalled { $global:WingetLists }
        Mock Get-WindowsMachineFact { [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @() } }
        Mock Get-WindowsCustomInstallProof { [ordered]@{} }
    }

    AfterEach {
        $env:ProgramFiles = $script:SavedProgramFiles
    }

    It 'reports KiCad 10 MISSING when winget lists KiCad.KiCad and only the KiCad 9 folder exists' {
        $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('kicad10') `
            -ToggleOverride @{ install_kicad10 = $true } -LogPath (Join-Path $TestDrive 'verify.log')

        $row = @($r.Results | Where-Object { $_.Key -eq 'kicad10' })
        $row.Count | Should -Be 1
        $row[0].Verdict | Should -Be 'MISSING'
        $row[0].Detail | Should -BeLike 'winget list --exact --id KiCad.KiCad lists it, but *KiCad/10.0/bin/kicad.exe does not exist, so KiCad.KiCad is not installed'
        @($r.Failed | Where-Object { $_.Key -eq 'kicad10' }).Count | Should -Be 1
    }

    It 'reports KiCad 10 installed when <Case> and its verify_path exists' -ForEach @(
        @{ Case = 'winget lists KiCad.KiCad'; Lists = $true }
        @{ Case = 'winget lists nothing'; Lists = $false }
    ) {
        $global:WingetLists = $Lists
        New-Item -ItemType File -Path (Join-Path $env:ProgramFiles 'KiCad/10.0/bin/kicad.exe') -Force | Out-Null

        $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('kicad10') `
            -ToggleOverride @{ install_kicad10 = $true } -LogPath (Join-Path $TestDrive 'verify.log')

        $row = @($r.Results | Where-Object { $_.Key -eq 'kicad10' })
        $row[0].Verdict | Should -Be 'installed'
        @($r.Failed).Count | Should -Be 0
    }
}

Describe 'Install-ChocolateyPackageBatch runs the shared rule in its elevated child' {

    # The child script is run for real, in a separate pwsh, with a choco function and a no-op
    # Start-Sleep defined ahead of it, so what is tested is the text the wizard hands to the elevated
    # process, including its dot-source of this file and the result file it writes back.
    BeforeEach {
        $global:ChildCallLog = Join-Path $TestDrive 'choco-calls.log'
        Remove-Item -LiteralPath $global:ChildCallLog -Force -ErrorAction SilentlyContinue
        Mock Invoke-ElevatedPowerShell {
            $logLiteral = "'" + ($global:ChildCallLog -replace "'", "''") + "'"
            $prelude = @"
function Start-Sleep { }
function choco {
    Add-Content -LiteralPath $logLiteral -Value (`$args -join ' ')
    if (`$args[0] -eq 'cache') { `$global:LASTEXITCODE = 0; return }
    `$pinnedKicad = Select-String -LiteralPath $logLiteral -SimpleMatch -Pattern 'install kicad --version 9.0.8 --pin ' -Quiet
    if (`$args[0] -eq 'pin') { `$global:LASTEXITCODE = 0; if (`$pinnedKicad) { return 'kicad|9.0.8' }; return }
    if (`$args[0] -eq 'list') { `$global:LASTEXITCODE = 0; if (`$args[-1] -eq 'good-pkg') { return 'good-pkg|1.0.0' }; if (`$args[-1] -eq 'kicad' -and `$pinnedKicad) { return 'kicad|9.0.8' }; return }
    if (`$args[1] -eq 'broken-pkg') { `$global:LASTEXITCODE = 42; return 'ERROR: Running installer failed' }
    `$global:LASTEXITCODE = 0
    if (`$args[1] -eq 'silent-pkg') { return 'Chocolatey installed 0/0 packages.' }
}
"@
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($prelude + "`n" + $Script))
            & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -EncodedCommand $encoded *> $null
            [PSCustomObject]@{ ExitCode = $LASTEXITCODE; TimedOut = $false; StartError = ''; Refused = $false }
        }
    }

    It 'installs each package through Install-ChocolateyPackage and hands back each one''s result' {
        $batch = Install-ChocolateyPackageBatch -PackageId @('good-pkg', 'broken-pkg')

        $batch.Status | Should -Be 'failed'
        $batch.Detail | Should -BeLike 'choco exited 42*' -Because 'the child exits with the code of its last failed package'
        $batch.Packages['good-pkg'].Status | Should -Be 'installed'
        $batch.Packages['good-pkg'].Attempts | Should -Be 1
        $batch.Packages['broken-pkg'].Status | Should -Be 'failed'
        $batch.Packages['broken-pkg'].Attempts | Should -Be 4
        $batch.Packages['broken-pkg'].Detail | Should -BeLike 'choco exited 42. ERROR: Running installer failed (attempt 4 of 4; attempts 1, 2 and 3 said*'
        $calls = @(Get-Content -LiteralPath $global:ChildCallLog)
        @($calls | Where-Object { $_ -like 'install broken-pkg *' }).Count | Should -Be 4
        @($calls | Where-Object { $_ -like 'install good-pkg *' }).Count | Should -Be 1
        @($calls | Where-Object { $_ -like 'cache remove*' }).Count | Should -Be 3
    }

    It 'fails the session when Chocolatey exits 0 for a package it never installs' {
        $batch = Install-ChocolateyPackageBatch -PackageId @('good-pkg', 'silent-pkg')

        $batch.Status | Should -Be 'failed' -Because 'a package that is not installed must not leave the child exiting 0'
        $batch.Packages['good-pkg'].Status | Should -Be 'installed'
        $batch.Packages['silent-pkg'].Status | Should -Be 'failed'
        $batch.Packages['silent-pkg'].Attempts | Should -Be 4
        $batch.Packages['silent-pkg'].Detail | Should -BeLike 'choco exited 0 and does not list silent-pkg as installed. Chocolatey installed 0/0 packages. (attempt 4 of 4;*'
        $calls = @(Get-Content -LiteralPath $global:ChildCallLog)
        @($calls | Where-Object { $_ -like 'install silent-pkg *' }).Count | Should -Be 4
    }

    It 'hands a package''s version and verify_path to the child, which installs that version with its pin' {
        $onDisk = (New-Item -ItemType File -Path (Join-Path $TestDrive 'KiCad/9.0/bin/kicad.exe') -Force).FullName

        $batch = Install-ChocolateyPackageBatch -PackageId @('good-pkg', 'kicad') `
            -PackageOption @{ kicad = @{ Version = '9.0.8'; VerifyPath = $onDisk } }

        $batch.Status | Should -Be 'installed'
        $batch.Packages['kicad'].Status | Should -Be 'installed'
        $batch.Packages['good-pkg'].Status | Should -Be 'installed'
        $calls = @(Get-Content -LiteralPath $global:ChildCallLog)
        $calls | Should -Contain 'install kicad --version 9.0.8 --pin -y --no-progress --limit-output --execution-timeout=600'
        $calls | Should -Contain 'install good-pkg -y --no-progress --limit-output --execution-timeout=600'
        @($calls | Where-Object { $_ -like 'pin add *' }).Count | Should -Be 0
    }

    It 'fails a versioned package in the child when its verify_path is missing after the install' {
        $batch = Install-ChocolateyPackageBatch -PackageId @('kicad') `
            -PackageOption @{ kicad = @{ Version = '9.0.8'; VerifyPath = (Join-Path $TestDrive 'nowhere/kicad.exe') } }

        $batch.Status | Should -Be 'failed'
        $batch.Packages['kicad'].Status | Should -Be 'failed'
        $batch.Packages['kicad'].Detail | Should -BeLike 'choco installed kicad, but Chocolatey lists kicad, and *nowhere*kicad.exe does not exist.*'
    }

    It 'takes the child''s own verdict for a mapping with a version, not Chocolatey listing its id' {
        Mock Get-WindowsMachineFact { [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @() } }
        Mock Get-ChocolateyInstalledPackage { @('kicad') }
        Mock Install-ChocolateyPackageBatch {
            [PSCustomObject]@{
                Status   = 'failed'
                Detail   = 'choco exited 1'
                Packages = @{
                    'kicad' = [PSCustomObject]@{ Package = 'kicad'; Status = 'failed'; ExitCode = 0; Attempts = 0; Detail = 'Chocolatey lists kicad 9.0.7, not the 9.0.8 its mapping names, so the wizard left it as it is rather than replace it.' }
                }
            }
        }

        $summary = Invoke-WindowsSoftwareInstall -AnsibleDir $script:AnsibleDir -OnlyKeys @('kicad9') `
            -ToggleOverride @{ install_kicad9 = $true }

        @($summary.Installed).Count | Should -Be 0
        @($summary.Failed).Count | Should -Be 1
        $summary.Failed[0].Package | Should -Be 'kicad'
        $summary.Failed[0].Detail | Should -BeLike 'Chocolatey lists kicad 9.0.7, not the 9.0.8 its mapping names*'
        Should -Invoke Install-ChocolateyPackageBatch -Times 1 -Exactly -ParameterFilter {
            $PackageOption['kicad'].Version -eq '9.0.8' -and $PackageOption['kicad'].VerifyPath -eq '%ProgramFiles%/KiCad/9.0/bin/kicad.exe'
        }
    }

    It 'reports a versioned package the child never reported on as failed' {
        Mock Get-WindowsMachineFact { [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @() } }
        Mock Get-ChocolateyInstalledPackage { @('kicad') }
        Mock Install-ChocolateyPackageBatch { [PSCustomObject]@{ Status = 'failed'; Detail = 'could not run choco: refused'; Packages = @{} } }

        $summary = Invoke-WindowsSoftwareInstall -AnsibleDir $script:AnsibleDir -OnlyKeys @('kicad9') `
            -ToggleOverride @{ install_kicad9 = $true }

        $summary.Failed[0].Detail | Should -BeLike 'the install of kicad never reported back. The elevated Chocolatey session shared by all 1 Chocolatey package(s) of this run ended with: could not run choco: refused.*'
    }

    It 'names the failing package with its own attempts in the software phase result' {
        Mock Get-WindowsMachineFact { [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @() } }
        $global:ChocoListed = @()
        Mock Get-ChocolateyInstalledPackage { $global:ChocoListed }
        Mock Install-ChocolateyPackageBatch {
            $global:ChocoListed = @('maven')
            [PSCustomObject]@{
                Status   = 'failed'
                Detail   = 'choco exited 1'
                Packages = @{
                    'maven'  = [PSCustomObject]@{ Package = 'maven'; Status = 'installed'; ExitCode = 0; Attempts = 1; Detail = '' }
                    'gradle' = [PSCustomObject]@{ Package = 'gradle'; Status = 'failed'; ExitCode = 1; Attempts = 4; Detail = 'choco exited 1. 404 (attempt 4 of 4; attempts 1, 2 and 3 said choco exited 1. 404)' }
                }
            }
        }

        $summary = Invoke-WindowsSoftwareInstall -AnsibleDir $script:AnsibleDir -OnlyKeys @('maven', 'gradle') `
            -ToggleOverride @{ install_maven = $true; install_gradle = $true }

        @($summary.Installed).Package | Should -Be @('maven')
        @($summary.Failed).Count | Should -Be 1
        $summary.Failed[0].Package | Should -Be 'gradle'
        $summary.Failed[0].Detail | Should -Be 'Chocolatey does not list gradle as installed after its install, which failed on 4 attempt(s): choco exited 1. 404 (attempt 4 of 4; attempts 1, 2 and 3 said choco exited 1. 404)'
    }
}


# The owner's rule of 2026-10-11 moved Slack, Claude Desktop and Syncthing to machine scope, and
# GitHub sweep 38130934506 sent Slack and Claude Desktop back to user scope after Windows Server
# refused their machine-wide msix. Syncthing stays machine-wide, and winget refuses a machine-scope msix or portable unless winget itself is elevated, while the wizard
# refuses to run elevated. These are the decision and the route around it.
Describe 'Test-WingetElevationRequired' {

    It 'elevates a machine-scope install of every type winget refuses unelevated' {
        Mock Test-IsAdministrator { $false }
        foreach ($type in @('msix', 'portable', 'msstore', 'font')) {
            Test-WingetElevationRequired -Scope 'machine' -InstallerType $type | Should -BeTrue -Because "$type is in DoesInstallerTypeRequireAdminForMachineScopeInstall"
        }
    }

    It 'leaves every installer that elevates itself in this process' {
        Mock Test-IsAdministrator { $false }
        foreach ($type in @('exe', 'inno', 'nullsoft', 'wix', 'burn', 'msi')) {
            Test-WingetElevationRequired -Scope 'machine' -InstallerType $type | Should -BeFalse -Because "$type asks for elevation itself"
        }
    }

    It 'never elevates a user-scope or unscoped install' {
        Mock Test-IsAdministrator { $false }
        Test-WingetElevationRequired -Scope 'user' -InstallerType 'msix' | Should -BeFalse
        Test-WingetElevationRequired -Scope '' -InstallerType 'msix' | Should -BeFalse
    }

    It 'never elevates when the wizard already is, which is the GitHub runner' {
        Mock Test-IsAdministrator { $true }
        Test-WingetElevationRequired -Scope 'machine' -InstallerType 'msix' | Should -BeFalse
    }

    It 'elevates exactly Syncthing out of the real mapping file' {
        Mock Test-IsAdministrator { $false }
        $m = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        $elevated = @($m.Keys | Where-Object {
                $m[$_].Manager -eq 'winget' -and (Test-WingetElevationRequired -Scope $m[$_].Scope -InstallerType $m[$_].InstallerType)
            } | Sort-Object)
        $elevated | Should -Be @('syncthing')
    }
}

Describe 'Install-WingetPackage asks about a machine-wide copy by scope and elevates winget when it must' {

    BeforeAll {
        # The winget calls are recorded rather than run, one entry per call with its route, so each
        # test can say which question went where. A global list because Pester 5 runs the mocks in
        # their own scope.
        function global:Get-WingetVerb { param([string[]] $Arguments) $Arguments[0] }
        function global:Get-WingetScope {
            param([string[]] $Arguments)
            $at = [array]::IndexOf($Arguments, '--scope')
            if ($at -ge 0) { return $Arguments[$at + 1] }
            return ''
        }
    }

    BeforeEach {
        $global:WingetCalls = [System.Collections.Generic.List[string]]::new()
        $global:WingetInstallArguments = [System.Collections.Generic.List[string]]::new()
        $global:MachineCopy = $false
        $global:UserCopy = $false
        $global:InstallFailuresLeft = 0
        $global:InstallsNothing = $false
        $global:UnscopedCopy = $false
        $global:InstallListsUnscopedOnly = $false
        $global:InstallCreates = ''
        $global:InstallAnswersAlreadyInstalled = $false
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Test-IsAdministrator { $false }

        function global:Invoke-WingetAnswer {
            param([string] $Route, [string[]] $Arguments)
            $verb = Get-WingetVerb -Arguments $Arguments
            $scope = Get-WingetScope -Arguments $Arguments
            $global:WingetCalls.Add("$Route $verb $scope".Trim())
            if ($verb -eq 'list') {
                $found = switch ($scope) {
                    'machine' { $global:MachineCopy }
                    'user'    { $global:UserCopy }
                    default   { $global:MachineCopy -or $global:UserCopy -or $global:UnscopedCopy }
                }
                return [PSCustomObject]@{ Output = ''; ExitCode = $(if ($found) { 0 } else { -1978335212 }); TimedOut = $false }
            }
            $global:WingetInstallArguments.Add($Arguments -join ' ')
            if ($global:InstallFailuresLeft -gt 0) {
                $global:InstallFailuresLeft--
                return [PSCustomObject]@{ Output = 'Installer failed with exit code: 3221225477'; ExitCode = 1; TimedOut = $false }
            }
            if ($global:InstallAnswersAlreadyInstalled) {
                return [PSCustomObject]@{ Output = 'Found an existing package already installed.'; ExitCode = -1978335189; TimedOut = $false }
            }
            if ($global:InstallListsUnscopedOnly) {
                $global:UnscopedCopy = $true
            } elseif (-not $global:InstallsNothing) {
                if ($scope -eq 'machine') { $global:MachineCopy = $true } else { $global:UserCopy = $true }
            }
            if ($global:InstallCreates) { New-Item -ItemType Directory -Path $global:InstallCreates -Force | Out-Null }
            return [PSCustomObject]@{ Output = 'Successfully installed'; ExitCode = 0; TimedOut = $false }
        }
        Mock Invoke-BoundedWinget { Invoke-WingetAnswer -Route 'bounded' -Arguments $Arguments }
        Mock Invoke-ElevatedWinget { Invoke-WingetAnswer -Route 'elevated' -Arguments $Arguments }
    }

    It 'runs the machine probe and the install of a machine-scope msix in the elevated child' {
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'SlackTechnologies.Slack' -Scope 'machine' -InstallerType 'msix' -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetCalls) | Should -Be @('elevated list machine', 'bounded list user', 'elevated install machine', 'bounded list')
    }

    It 'elevates only the install of a machine-scope portable, whose machine copy any user can list' {
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Syncthing.Syncthing' -Scope 'machine' -InstallerType 'portable' -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetCalls) | Should -Be @('bounded list machine', 'bounded list user', 'elevated install machine', 'bounded list')
    }

    It 'tells winget which installer type to install when the mapping names one, so Bitwarden''s user-scope appx is never picked over its machine nullsoft' {
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Bitwarden.Bitwarden' -Scope 'machine' -InstallerType 'nullsoft' -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetInstallArguments) | Should -Be @('install --exact --id Bitwarden.Bitwarden --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity --scope machine --installer-type nullsoft')
    }

    It 'hands the installer type to the elevated child too, for the machine-wide portable' {
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Syncthing.Syncthing' -Scope 'machine' -InstallerType 'portable' -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetInstallArguments) | Should -Be @('install --exact --id Syncthing.Syncthing --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity --scope machine --installer-type portable')
        Should -Invoke Invoke-ElevatedWinget -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'install' -and $Arguments[-2] -eq '--installer-type' -and $Arguments[-1] -eq 'portable' }
    }

    It 'leaves the installer type to winget when the mapping names none' {
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Google.Chrome' -RetryPauseSeconds 0
        $global:UserCopy = $false
        $userScoped = Install-WingetPackage -WingetPath 'winget' -PackageId 'Postman.Postman' -Scope 'user' -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        $userScoped.Status | Should -Be 'installed'
        @($global:WingetInstallArguments) | Should -Be @(
            'install --exact --id Google.Chrome --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity'
            'install --exact --id Postman.Postman --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity --scope user')
    }

    It 'accepts exactly the installer type names winget-cli v1.29.380 ConvertToInstallerTypeEnum accepts, and refuses any other before winget runs' {
        $accepted = @((Get-Command Install-WingetPackage).Parameters['InstallerType'].Attributes |
                Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } |
                ForEach-Object ValidValues | Where-Object { $_ } | Sort-Object)
        $accepted | Should -Be @('appx', 'burn', 'exe', 'font', 'inno', 'msi', 'msix', 'msstore', 'nullsoft', 'portable', 'wix', 'zip')

        { Install-WingetPackage -WingetPath 'winget' -PackageId 'Bitwarden.Bitwarden' -Scope 'machine' -InstallerType 'nsis' -RetryPauseSeconds 0 } |
            Should -Throw -ExpectedMessage '*InstallerType*'
        $global:WingetCalls.Count | Should -Be 0
    }

    It 'keeps a machine-scope installer that elevates itself in this process' {
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Git.Git' -Scope 'machine' -InstallerType 'inno' -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        Should -Invoke Invoke-ElevatedWinget -Times 0 -Exactly
        @($global:WingetCalls) | Should -Be @('bounded list machine', 'bounded list user', 'bounded install machine', 'bounded list')
    }

    It 'runs everything in this process when the wizard is already elevated' {
        Mock Test-IsAdministrator { $true }
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Syncthing.Syncthing' -Scope 'machine' -InstallerType 'portable' -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        Should -Invoke Invoke-ElevatedWinget -Times 0 -Exactly
    }

    It 'retries an elevated install the way it retries any other, and names the first failure' {
        $global:InstallFailuresLeft = 1
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Anthropic.Claude' -Scope 'machine' -InstallerType 'msix' -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        $r.Detail | Should -BeLike '*attempt 2*3221225477*'
        @($global:WingetCalls | Where-Object { $_ -eq 'elevated install machine' }).Count | Should -Be 2
    }

    It 'fails a machine-wide install that exits 0 and leaves nothing winget lists, asking the question the verification asks' {
        $global:InstallsNothing = $true
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Git.Git' -Scope 'machine' -InstallerType 'inno' -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'winget exited 0 and winget list --exact --id Git.Git finds nothing, so Git.Git is not installed. Successfully installed (attempt 4 of 4*'
        @($global:WingetCalls | Where-Object { $_ -eq 'bounded install machine' }).Count | Should -Be 4
        @($global:WingetCalls | Select-Object -Skip 2 -First 2) | Should -Be @('bounded install machine', 'bounded list')
    }

    It 'asks winget the verification question after an elevated msix install exits 0, and fails it when that finds nothing' {
        $global:InstallsNothing = $true
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'SlackTechnologies.Slack' -Scope 'machine' -InstallerType 'msix' -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'winget exited 0 and winget list --exact --id SlackTechnologies.Slack finds nothing, so*'
        @($global:WingetCalls) | Should -Be @('elevated list machine', 'bounded list user', 'elevated install machine', 'bounded list')
    }

    It 'fails a per-user install that exits 0 and leaves nothing, asking the question the verification asks' {
        $global:InstallsNothing = $true
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'SlackTechnologies.Slack' -Scope 'user' -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'winget exited 0 and winget list --exact --id SlackTechnologies.Slack finds nothing*'
        @($global:WingetCalls) | Should -Be @('bounded list', 'bounded install user', 'bounded list')
    }

    It 'counts a per-user install winget cannot list as installed once its verify_path exists, as Tor Browser in sweep 40004770702' {
        $global:InstallsNothing = $true
        $global:InstallCreates = Join-Path $TestDrive 'Tor Browser'
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'TorProject.TorBrowser' -Scope 'user' -VerifyPath $global:InstallCreates -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetCalls) | Should -Be @('bounded list', 'bounded install user')
    }

    It 'counts a machine-wide install winget lists only without a scope as installed, as Python in runs 40038350703 and 40038353129' {
        $global:InstallListsUnscopedOnly = $true
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Python.Python.3.11' -Scope 'machine' -InstallerType 'burn' -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetCalls) | Should -Be @('bounded list machine', 'bounded list user', 'bounded install machine', 'bounded list')
    }

    It 'still fails an install that exits 0 when winget lists nothing and the verify_path does not exist, naming the path' {
        $global:InstallsNothing = $true
        $missing = Join-Path $TestDrive 'Never Created'
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'TorProject.TorBrowser' -Scope 'user' -VerifyPath $missing -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike "winget exited 0 and winget list --exact --id TorProject.TorBrowser finds nothing and $missing does not exist, so TorProject.TorBrowser is not installed.*"
    }

    It 'decides an install after winget exits 0 through Get-WingetInstallVerdict, the function the verification asks' {
        Mock Get-WingetInstallVerdict { [PSCustomObject]@{ Installed = $true; Reason = '' } }
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Git.Git' -Scope 'machine' -InstallerType 'inno' -VerifyPath 'C:/Example' -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        Should -Invoke Get-WingetInstallVerdict -Times 1 -Exactly -ParameterFilter { $PackageId -eq 'Git.Git' -and $VerifyPath -eq 'C:/Example' }
    }

    It 'leaves the verification no winget presence question of its own besides Get-WingetInstallVerdict' {
        $verifyFile = Join-Path $script:RepoRoot 'setup\windows\WindowsVerify.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($verifyFile, [ref]$null, [ref]$null)
        $called = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })

        $called | Should -Contain 'Get-WingetInstallVerdict'
        $called | Should -Not -Contain 'Test-WingetPackageInstalled'
        $called | Should -Not -Contain 'Test-MappingVerifyPath'
    }

    It 'reports a machine-wide copy winget lists only per user as present when its verify_path exists, rather than as a per-user copy' {
        $global:UserCopy = $true
        $onDisk = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'MachineWidePresent') -Force
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Example.MachineWide' -Scope 'machine' -InstallerType 'burn' -VerifyPath $onDisk.FullName

        $r.Status | Should -Be 'present'
        @($global:WingetCalls) | Should -Be @('bounded list machine')
    }

    It 'installs a machine-pinned package winget already lists when its verify_path is missing, as KiCad 10 beside the Chocolatey KiCad 9' {
        $global:MachineCopy = $true
        $global:InstallCreates = Join-Path $TestDrive 'KiCad/10.0/bin'
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'KiCad.KiCad' -Scope 'machine' -InstallerType 'nullsoft' -VerifyPath $global:InstallCreates -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetCalls) | Should -Be @('bounded list machine', 'bounded list user', 'bounded install machine')
    }

    It 'fails a machine-pinned package winget lists when the install leaves its verify_path missing, saying winget lists it' {
        $global:MachineCopy = $true
        $missing = Join-Path $TestDrive 'KiCad/10.0/bin/kicad.exe'
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'KiCad.KiCad' -Scope 'machine' -InstallerType 'nullsoft' -VerifyPath $missing -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike "winget exited 0 and winget list --exact --id KiCad.KiCad lists it, but $missing does not exist, so KiCad.KiCad is not installed.*"
    }

    It 'installs a package not pinned to machine that winget already lists when its verify_path is missing' {
        $global:UserCopy = $true
        $global:InstallCreates = Join-Path $TestDrive 'Tor Browser Listed'
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'TorProject.TorBrowser' -Scope 'user' -VerifyPath $global:InstallCreates -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetCalls) | Should -Be @('bounded list', 'bounded install user')
    }

    It 'fails a package whose verify_path is missing when winget answers that it is already installed' {
        $global:MachineCopy = $true
        $global:InstallAnswersAlreadyInstalled = $true
        $missing = Join-Path $TestDrive 'KiCad/10.0/bin/kicad.exe'
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'KiCad.KiCad' -Scope 'machine' -InstallerType 'nullsoft' -VerifyPath $missing -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike "winget answered that KiCad.KiCad is already installed, and winget list --exact --id KiCad.KiCad lists it, but $missing does not exist, so KiCad.KiCad is not installed.*"
    }

    It 'still counts winget answering already installed as success for a mapping with no verify_path' {
        $global:InstallAnswersAlreadyInstalled = $true
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Git.Git' -Scope 'machine' -InstallerType 'inno' -Retries 0 -RetryPauseSeconds 0

        $r.Status | Should -Be 'installed'
        @($global:WingetCalls) | Should -Be @('bounded list machine', 'bounded list user', 'bounded install machine')
    }

    It 'reports a machine-wide copy as present and installs nothing' {
        $global:MachineCopy = $true
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Git.Git' -Scope 'machine' -InstallerType 'inno'

        $r.Status | Should -Be 'present'
        @($global:WingetCalls) | Should -Be @('bounded list machine')
    }

    It 'reports a per-user copy of a machine-pinned package by name, with the uninstall command, and installs and removes nothing' {
        $global:UserCopy = $true
        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Microsoft.VisualStudioCode' -Scope 'machine' -InstallerType 'inno'

        $r.Status | Should -Be 'skipped'
        $r.Detail | Should -BeLike 'installed for this user only, the machine-wide install was skipped*'
        $r.Detail | Should -BeLike "*winget uninstall --exact --id Microsoft.VisualStudioCode --scope user*"
        @($global:WingetCalls) | Should -Be @('bounded list machine', 'bounded list user')
    }

    It 'still counts any copy as present for a package pinned to user or not pinned at all' {
        $global:UserCopy = $true
        (Install-WingetPackage -WingetPath 'winget' -PackageId 'Discord.Discord' -Scope 'user').Status | Should -Be 'present'
        (Install-WingetPackage -WingetPath 'winget' -PackageId 'Google.Chrome').Status | Should -Be 'present'
        @($global:WingetCalls) | Should -Be @('bounded list', 'bounded list')
    }
}

# GitHub runs 44888888366 and 44888890545 lost Bitwarden to exit -1978334957 once its manifest gained a
# user-scope appx, because the mapping's installer_type never reached winget, docs/regression_ledger.md
# 10.391. The software phase runs here over every winget mapping in the real vars/Windows.yaml that
# names an installer_type, and each install it hands winget must carry that type.
Describe 'Every winget mapping that names an installer_type installs with --installer-type' {

    BeforeAll {
        $mappings = Get-WindowsSoftwareMapping -WindowsMappingPath (Join-Path $script:AnsibleDir 'vars\Windows.yaml')
        $script:Typed = @{}
        foreach ($key in $mappings.Keys) {
            if ($mappings[$key].Manager -eq 'winget' -and $mappings[$key].InstallerType) {
                $script:Typed[$key] = $mappings[$key]
            }
        }
    }

    BeforeEach {
        $global:TypedInstalls = [System.Collections.Generic.List[string]]::new()
        $global:TypedListed = [System.Collections.Generic.HashSet[string]]::new()
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Test-IsAdministrator { $false }
        Mock Get-WingetPath { 'winget' }
        Mock Get-WindowsMachineFact { [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @() } }
        Mock Invoke-SyncthingUserSetup { @() }

        function global:Invoke-TypedWingetAnswer {
            param([string[]] $Arguments)
            if ($Arguments[0] -notin @('list', 'install')) {
                return [PSCustomObject]@{ Output = ''; ExitCode = 0; TimedOut = $false }
            }
            $id = $Arguments[[array]::IndexOf($Arguments, '--id') + 1]
            if ($Arguments[0] -eq 'list') {
                return [PSCustomObject]@{ Output = ''; ExitCode = $(if ($global:TypedListed.Contains($id)) { 0 } else { -1978335212 }); TimedOut = $false }
            }
            $global:TypedInstalls.Add($Arguments -join ' ')
            [void]$global:TypedListed.Add($id)
            return [PSCustomObject]@{ Output = 'Successfully installed'; ExitCode = 0; TimedOut = $false }
        }
        Mock Invoke-BoundedWinget { Invoke-TypedWingetAnswer -Arguments $Arguments }
        Mock Invoke-ElevatedWinget { Invoke-TypedWingetAnswer -Arguments $Arguments }
    }

    AfterAll {
        Remove-Variable -Name TypedInstalls, TypedListed -Scope Global -ErrorAction SilentlyContinue
    }

    It 'finds winget mappings that name an installer_type in the real mapping file, so the check below examines something' {
        $script:Typed.Count | Should -BeGreaterThan 0
    }

    It 'hands winget install the installer_type of every such mapping, right after its scope' {
        $override = @{}
        foreach ($key in $script:Typed.Keys) { $override["install_$key"] = $true }

        $null = Invoke-WindowsSoftwareInstall -AnsibleDir $script:AnsibleDir -OnlyKeys @($script:Typed.Keys) -ToggleOverride $override

        $wrong = foreach ($key in ($script:Typed.Keys | Sort-Object)) {
            $mapping = $script:Typed[$key]
            $installs = @($global:TypedInstalls | Where-Object { $_.Contains(" --id $($mapping.Package) ") })
            if ($installs.Count -eq 0) {
                "$key ($($mapping.Package)) was never installed"
                continue
            }
            foreach ($command in $installs) {
                if (-not $command.EndsWith(" --scope $($mapping.Scope) --installer-type $($mapping.InstallerType)")) {
                    "$key ($($mapping.Package)) installs with '$command', not --installer-type $($mapping.InstallerType)"
                }
            }
        }

        @($wrong) | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-ElevatedWinget and Invoke-ElevatedPowerShell' {

    BeforeEach {
        $global:StubDir = Join-Path ([System.IO.Path]::GetTempPath()) ('elevstub-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $global:StubDir -Force | Out-Null
    }

    AfterEach {
        Remove-Item -LiteralPath $global:StubDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # The child's script is real and runs for real, in this process rather than behind a consent
    # prompt: it dot-sources WindowsSoftware.ps1, runs Invoke-BoundedWinget against a stub winget and
    # writes JSON back. Only the elevation is replaced.
    It 'runs the bounded winget in the child and hands back its output, exit code and arguments' -Skip:(-not $IsWindows) {
        $stub = Join-Path $global:StubDir 'winget.cmd'
        $argsFile = Join-Path $global:StubDir 'args.txt'
        Set-Content -LiteralPath $stub -Encoding ascii -Value @"
@echo off
echo %*>"$argsFile"
echo Successfully installed
exit /b 7
"@
        Mock Invoke-ElevatedPowerShell {
            & ([scriptblock]::Create($Script))
            [PSCustomObject]@{ ExitCode = 0; TimedOut = $false; StartError = '' }
        }

        $r = Invoke-ElevatedWinget -WingetPath $stub -TimeoutSeconds 60 -Arguments @('install', '--exact', '--id', "Vendor.It's", '--scope', 'machine')

        $r.ExitCode | Should -Be 7
        $r.TimedOut | Should -BeFalse
        $r.Output   | Should -BeLike '*Successfully installed*'
        (Get-Content -LiteralPath $argsFile -Raw) | Should -BeLike "*--id Vendor.It's --scope machine*"
        Should -Invoke Invoke-ElevatedPowerShell -Times 1 -Exactly -ParameterFilter { $TimeoutSeconds -eq 360 }
    }

    It 'turns a refused consent prompt into a failed run that says why' {
        Mock Invoke-ElevatedPowerShell { [PSCustomObject]@{ ExitCode = -1; TimedOut = $false; StartError = 'The operation was canceled by the user.' } }
        $r = Invoke-ElevatedWinget -WingetPath 'winget' -Arguments @('install', '--id', 'X')
        $r.ExitCode | Should -Be -1
        $r.TimedOut | Should -BeFalse
        $r.Output   | Should -BeLike '*could not start winget elevated*canceled by the user*'
    }

    It 'turns an unanswered prompt into a timeout, which Install-WingetPackage never retries' {
        Mock Invoke-ElevatedPowerShell { [PSCustomObject]@{ ExitCode = -1; TimedOut = $true; StartError = '' } }
        (Invoke-ElevatedWinget -WingetPath 'winget' -Arguments @('install', '--id', 'X')).TimedOut | Should -BeTrue
    }

    It 'says so when the child wrote nothing back' {
        Mock Invoke-ElevatedPowerShell { [PSCustomObject]@{ ExitCode = 3; TimedOut = $false; StartError = '' } }
        $r = Invoke-ElevatedWinget -WingetPath 'winget' -Arguments @('install', '--id', 'X')
        $r.ExitCode | Should -Be -1
        $r.Output   | Should -BeLike '*exited 3 without writing a result*'
    }

    It 'asks for elevation through RunAs when the wizard is not elevated' {
        Mock Test-IsAdministrator { $false }
        Mock Start-Process {
            $p = [PSCustomObject]@{ ExitCode = 0; Id = 1 }
            $p | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($ms) $true }
            $p
        }
        $r = Invoke-ElevatedPowerShell -Script 'exit 0' -TimeoutSeconds 30
        $r.StartError | Should -BeNullOrEmpty
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $Verb -eq 'RunAs' -and -not $NoNewWindow }
    }

    It 'runs in this console when the wizard is already elevated, because RunAs needs a desktop' {
        Mock Test-IsAdministrator { $true }
        Mock Start-Process {
            $p = [PSCustomObject]@{ ExitCode = 0; Id = 1 }
            $p | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($ms) $true }
            $p
        }
        $null = Invoke-ElevatedPowerShell -Script 'exit 0' -TimeoutSeconds 30
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $NoNewWindow -and -not $Verb }
    }

    It 'reports a refused prompt as a refused start rather than throwing' {
        Mock Test-IsAdministrator { $false }
        Mock Start-Process { throw 'The operation was canceled by the user.' }
        $r = Invoke-ElevatedPowerShell -Script 'exit 0' -TimeoutSeconds 30
        $r.StartError | Should -BeLike 'the administrator consent prompt was refused*canceled by the user*'
        $r.Refused    | Should -BeTrue
    }

    It 'reports any other failure to start as a start error that is not a refusal' {
        Mock Test-IsAdministrator { $false }
        Mock Start-Process { throw [System.ComponentModel.Win32Exception]::new(2) }
        $r = Invoke-ElevatedPowerShell -Script 'exit 0' -TimeoutSeconds 30
        $r.StartError | Should -Not -BeNullOrEmpty
        $r.Refused    | Should -BeFalse
    }

    It 'tells a refused consent prompt from any other failure to start' {
        Test-ConsentRefusal -Exception ([System.ComponentModel.Win32Exception]::new(1223)) | Should -BeTrue
        Test-ConsentRefusal -Exception ([System.InvalidOperationException]::new('outer', [System.ComponentModel.Win32Exception]::new(1223))) | Should -BeTrue
        Test-ConsentRefusal -Exception ([System.ComponentModel.Win32Exception]::new(2)) | Should -BeFalse
    }
}

# A machine-scope msix already provisioned for every user is also registered for this one, so
# winget list --scope user finds it. When the elevated machine check never ran, falling through to
# that user check reported Slack as "installed for this user only", which is the wrong verdict about
# a machine-wide install.
Describe 'Install-WingetPackage reports an unanswered machine-wide check as unknown' {

    BeforeEach {
        $global:BoundedCalls = [System.Collections.Generic.List[string]]::new()
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Test-IsAdministrator { $false }
        Mock Invoke-BoundedWinget {
            $global:BoundedCalls.Add(($Arguments -join ' '))
            # The provisioned copy is registered for this user, so every unelevated list finds it.
            [PSCustomObject]@{ Output = ''; ExitCode = 0; TimedOut = $false }
        }
    }

    It 'says the machine-wide check of an already provisioned msix was refused, never that it is installed for this user only' {
        Mock Invoke-ElevatedPowerShell {
            [PSCustomObject]@{ ExitCode = -1; TimedOut = $false; StartError = 'the administrator consent prompt was refused (The operation was canceled by the user.)'; Refused = $true }
        }

        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'SlackTechnologies.Slack' -Scope 'machine' -InstallerType 'msix' -RetryPauseSeconds 0

        $r.Detail | Should -Not -BeLike '*installed for this user only*'
        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'the machine-wide check was refused, so whether SlackTechnologies.Slack is installed for all users is unknown*'
        Should -Invoke Invoke-ElevatedPowerShell -Times 1 -Exactly -Because 'nothing is installed and nothing is asked again after a refusal'
        $global:BoundedCalls.Count | Should -Be 0 -Because 'the per-user answer cannot tell a provisioned copy from a per-user one'
    }

    It 'says the machine-wide check could not run, and why, when the elevated child failed for another reason' {
        Mock Invoke-ElevatedPowerShell { [PSCustomObject]@{ ExitCode = 3; TimedOut = $false; StartError = ''; Refused = $false } }

        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Anthropic.Claude' -Scope 'machine' -InstallerType 'msix' -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'the machine-wide check could not run, so whether Anthropic.Claude is installed for all users is unknown*exited 3 without writing a result*'
        $global:BoundedCalls.Count | Should -Be 0
    }

    It 'does not retry an elevated install that never ran, because a retry would only ask again after a refusal' {
        Mock Invoke-BoundedWinget { [PSCustomObject]@{ Output = ''; ExitCode = -1978335212; TimedOut = $false } }
        Mock Invoke-ElevatedPowerShell {
            [PSCustomObject]@{ ExitCode = -1; TimedOut = $false; StartError = 'the administrator consent prompt was refused (The operation was canceled by the user.)'; Refused = $true }
        }

        $r = Install-WingetPackage -WingetPath 'winget' -PackageId 'Syncthing.Syncthing' -Scope 'machine' -InstallerType 'portable' -RetryPauseSeconds 0

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'could not start winget elevated*consent prompt was refused*'
        Should -Invoke Invoke-ElevatedPowerShell -Times 1 -Exactly
    }
}

Describe 'Syncthing after its machine-wide install' {

    BeforeAll {
        # Windows has these cmdlets and a Linux pwsh does not, and Pester can only mock a command
        # that exists, so the gaps are filled with empty functions for the mocks to replace.
        if (-not (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
            function global:Get-NetFirewallRule { [CmdletBinding()] param([string] $Name) }
        }
    }

    BeforeEach {
        $script:Link = Join-Path $TestDrive 'Links\syncthing.exe'
        $script:Startup = Join-Path $TestDrive 'Startup'
        New-Item -ItemType Directory -Path (Split-Path $script:Link) -Force | Out-Null
        Set-Content -LiteralPath $script:Link -Value 'stub'
        Remove-Item -LiteralPath $script:Startup -Recurse -Force -ErrorAction SilentlyContinue

        $global:Saved = [System.Collections.Generic.List[object]]::new()
        $global:Existing = $null
        Mock New-ShellShortcut {
            if ($global:Existing -and (Test-Path -LiteralPath $Path)) { return $global:Existing }
            $lnk = [PSCustomObject]@{ Path = $Path; TargetPath = ''; Arguments = ''; Description = ''; WindowStyle = 1 }
            $lnk | Add-Member -MemberType ScriptMethod -Name Save -Value { $global:Saved.Add($this); Set-Content -LiteralPath $this.Path -Value 'lnk' }
            return $lnk
        }
    }

    It 'puts a shortcut to the WinGet link in the Startup folder with the documented flags and --no-upgrade' {
        $r = Set-SyncthingStartupShortcut -LinkPath $script:Link -StartupDirectory $script:Startup

        $r.Status | Should -Be 'installed'
        $global:Saved.Count | Should -Be 1
        $global:Saved[0].Path        | Should -Be (Join-Path $script:Startup 'Syncthing.lnk')
        $global:Saved[0].TargetPath  | Should -Be $script:Link
        $global:Saved[0].Arguments   | Should -Be '--no-console --no-browser --no-upgrade'
    }

    It 'leaves a shortcut that already says the same thing alone' {
        New-Item -ItemType Directory -Path $script:Startup -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:Startup 'Syncthing.lnk') -Value 'lnk'
        $global:Existing = [PSCustomObject]@{ TargetPath = $script:Link; Arguments = '--no-console --no-browser --no-upgrade' }

        (Set-SyncthingStartupShortcut -LinkPath $script:Link -StartupDirectory $script:Startup).Status | Should -Be 'present'
        $global:Saved.Count | Should -Be 0
    }

    It 'fails by name and writes nothing when winget left no link to start' {
        Remove-Item -LiteralPath $script:Link -Force
        $r = Set-SyncthingStartupShortcut -LinkPath $script:Link -StartupDirectory $script:Startup

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike "*$($script:Link)*"
        Should -Invoke New-ShellShortcut -Times 0 -Exactly
    }

    It 'asks for no elevation when all three firewall rules are already there' {
        Mock Get-NetFirewallRule { [PSCustomObject]@{ Name = $Name } }
        Mock Invoke-ElevatedPowerShell { throw 'must not be called' }

        (Set-SyncthingFirewallRule).Status | Should -Be 'present'
        Should -Invoke Invoke-ElevatedPowerShell -Times 0 -Exactly
    }

    It 'creates only the missing port rules, on Private and Domain, and believes the read-back rather than the child' {
        $global:Created = $false
        Mock Get-NetFirewallRule {
            if ($Name -eq 'InstallationHelper-Syncthing-TCP-22000' -or $global:Created) { return [PSCustomObject]@{ Name = $Name } }
        }
        Mock Invoke-ElevatedPowerShell { $global:Created = $true; [PSCustomObject]@{ ExitCode = 0; TimedOut = $false; StartError = '' } }

        $r = Set-SyncthingFirewallRule

        $r.Status | Should -Be 'installed'
        Should -Invoke Invoke-ElevatedPowerShell -Times 1 -Exactly -ParameterFilter {
            $Script -notmatch 'TCP-22000' -and
            $Script -match "InstallationHelper-Syncthing-UDP-22000'.*-Protocol UDP -LocalPort 22000 -Profile Private, Domain" -and
            $Script -match "InstallationHelper-Syncthing-UDP-21027'.*-Protocol UDP -LocalPort 21027 -Profile Private, Domain"
        }
    }

    It 'fails with the reason when the rules are still missing afterwards' {
        Mock Get-NetFirewallRule { }
        Mock Invoke-ElevatedPowerShell { [PSCustomObject]@{ ExitCode = -1; TimedOut = $false; StartError = 'The operation was canceled by the user.' } }

        $r = Set-SyncthingFirewallRule
        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike '*TCP 22000, UDP 22000, UDP 21027*canceled by the user*'
    }

    It 'reports a leftover BillStewart install with its uninstall command and removes nothing' {
        Mock Test-WingetPackageInstalled { $PackageId -eq 'BillStewart.SyncthingWindowsSetup' }
        $r = Get-SyncthingLegacyInstall -WingetPath 'winget'
        $r.Status | Should -Be 'skipped'
        $r.Detail | Should -BeLike "*winget uninstall --exact --id BillStewart.SyncthingWindowsSetup*"
    }

    It 'says nothing about BillStewart when it is not installed' {
        Mock Test-WingetPackageInstalled { $false }
        Get-SyncthingLegacyInstall -WingetPath 'winget' | Should -BeNullOrEmpty
    }
}

Describe 'Get-ChocolateyCachePath' {

    BeforeAll {
        $script:CacheProbe = Join-Path ([System.IO.Path]::GetTempPath()) ('chococfg-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:CacheProbe -Force | Out-Null
    }

    AfterAll {
        if (Test-Path -LiteralPath $script:CacheProbe) {
            Remove-Item -LiteralPath $script:CacheProbe -Recurse -Force
        }
    }

    It 'falls back to the temporary directory when there is no configuration file' {
        $missing = Join-Path $script:CacheProbe 'no-such.config'
        Get-ChocolateyCachePath -ConfigPath $missing |
            Should -Be (Join-Path ([System.IO.Path]::GetTempPath()) 'chocolatey')
    }

    It 'falls back to the temporary directory when cacheLocation is empty, which is the shipped default' {
        $path = Join-Path $script:CacheProbe 'empty.config'
        @'
<?xml version="1.0" encoding="utf-8"?>
<chocolateyConfig>
  <config>
    <add key="cacheLocation" value="" description="Cache location if not TEMP folder." />
  </config>
</chocolateyConfig>
'@ | Set-Content -LiteralPath $path -Encoding utf8

        Get-ChocolateyCachePath -ConfigPath $path |
            Should -Be (Join-Path ([System.IO.Path]::GetTempPath()) 'chocolatey')
    }

    It 'reads a configured cacheLocation and still joins chocolatey onto it' {
        # The key replaces $env:TEMP for the choco process rather than replacing the whole path, so
        # the payload still lands in a chocolatey folder underneath whatever is configured.
        #
        # A Windows drive letter on purpose: Chocolatey only ever runs on Windows, so this is the
        # only shape of absolute path the real config file holds. Join-Path resolves "D:" through a
        # PSDrive, which every real Windows machine has for its own drive letters and no Linux host
        # ever does, so this one assertion is skipped off Windows rather than rewritten around a
        # path shape production code never sees.
        if (-not $IsWindows) {
            Set-ItResult -Skipped -Because 'a Windows drive letter has no PSDrive on this platform, and Chocolatey never configures one here'
            return
        }
        $path = Join-Path $script:CacheProbe 'set.config'
        @'
<?xml version="1.0" encoding="utf-8"?>
<chocolateyConfig>
  <config>
    <add key="cacheLocation" value="D:\choco-cache" />
    <add key="commandExecutionTimeoutSeconds" value="2700" />
  </config>
</chocolateyConfig>
'@ | Set-Content -LiteralPath $path -Encoding utf8

        Get-ChocolateyCachePath -ConfigPath $path | Should -Be 'D:\choco-cache\chocolatey'
    }

    It 'falls back rather than throwing on a configuration file it cannot parse' {
        $path = Join-Path $script:CacheProbe 'broken.config'
        'this is not xml at all <<<' | Set-Content -LiteralPath $path -Encoding utf8

        Get-ChocolateyCachePath -ConfigPath $path |
            Should -Be (Join-Path ([System.IO.Path]::GetTempPath()) 'chocolatey')
    }
}

Describe 'Clear-WindowsPackageCache' {

    BeforeEach {
        $script:CacheRoot   = Join-Path ([System.IO.Path]::GetTempPath()) ('cacheclear-' + [guid]::NewGuid().ToString('N'))
        $script:ChocoCache  = Join-Path $script:CacheRoot 'chocolatey'
        $script:WingetCache = Join-Path $script:CacheRoot 'WinGet'

        New-Item -ItemType Directory -Path (Join-Path $script:ChocoCache 'virtualbox\7.2.14') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:WingetCache 'Foo.Bar.1.0') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:WingetCache 'cache\V2_M') -Force | Out-Null

        # Sized rather than empty, because the point of the step is the bytes.
        [System.IO.File]::WriteAllBytes((Join-Path $script:ChocoCache 'virtualbox\7.2.14\vb.exe'), (New-Object byte[] 3145728))
        [System.IO.File]::WriteAllBytes((Join-Path $script:WingetCache 'Foo.Bar.1.0\foo.exe'), (New-Object byte[] 1048576))
        [System.IO.File]::WriteAllBytes((Join-Path $script:WingetCache 'cache\V2_M\index.msix'), (New-Object byte[] 4096))
    }

    AfterEach {
        if (Test-Path -LiteralPath $script:CacheRoot) {
            Remove-Item -LiteralPath $script:CacheRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'removes the payload from both caches and reports the bytes per cache' {
        $r = Clear-WindowsPackageCache -ChocolateyCachePath $script:ChocoCache -WingetCachePath $script:WingetCache

        $r.Items | Should -Be 2
        $r.Bytes | Should -Be 4194304
        ($r.Locations | Where-Object { $_.Name -eq 'Chocolatey' }).Bytes | Should -Be 3145728
        ($r.Locations | Where-Object { $_.Name -eq 'winget' }).Bytes     | Should -Be 1048576
        Test-Path -LiteralPath (Join-Path $script:ChocoCache 'virtualbox')  | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:WingetCache 'Foo.Bar.1.0') | Should -BeFalse
    }

    It 'keeps the winget source index, because the verification phase queries winget after this runs' {
        Clear-WindowsPackageCache -ChocolateyCachePath $script:ChocoCache -WingetCachePath $script:WingetCache | Out-Null

        Test-Path -LiteralPath (Join-Path $script:WingetCache 'cache\V2_M\index.msix') | Should -BeTrue
    }

    It 'leaves both caches alone under -WhatIf and reports nothing removed' {
        $r = Clear-WindowsPackageCache -ChocolateyCachePath $script:ChocoCache -WingetCachePath $script:WingetCache -WhatIf

        $r.Items | Should -Be 0
        $r.Bytes | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:ChocoCache 'virtualbox\7.2.14\vb.exe') | Should -BeTrue
    }

    It 'says a cache holds nothing rather than failing when the directory does not exist' {
        $r = Clear-WindowsPackageCache `
            -ChocolateyCachePath (Join-Path $script:CacheRoot 'absent-choco') `
            -WingetCachePath     (Join-Path $script:CacheRoot 'absent-winget')

        $r.Items  | Should -Be 0
        $r.Failed | Should -HaveCount 0
        @($r.Locations | Where-Object { $_.Detail -eq 'nothing cached here' }) | Should -HaveCount 2
    }

    It 'names a file it could not remove and still returns, because the run must not die over a cache' {
        # A real cause rather than a mocked one: an installer another process still holds open cannot
        # be deleted, and the wizard has to carry on with the disk it already had. FileShare.None is
        # a mandatory lock on Windows, which is the platform this function ever runs on, and only an
        # advisory one on Linux, where the same open handle does not stop the delete this test means
        # to provoke, so it is skipped rather than asserting a rename of what it actually covers.
        if (-not $IsWindows) {
            Set-ItResult -Skipped -Because 'FileShare.None does not block a delete on this platform, so there is nothing here to fail'
            return
        }
        $held = Join-Path $script:ChocoCache 'locked\held.exe'
        New-Item -ItemType Directory -Path (Split-Path $held -Parent) -Force | Out-Null
        [System.IO.File]::WriteAllBytes($held, (New-Object byte[] 1024))
        $stream = [System.IO.File]::Open($held, 'Open', 'Read', 'None')
        try {
            $r = Clear-WindowsPackageCache -ChocolateyCachePath $script:ChocoCache -WingetCachePath $script:WingetCache

            $r.Failed | Should -HaveCount 1
            $r.Failed[0].Path   | Should -BeLike '*locked*'
            $r.Failed[0].Detail | Should -Not -BeNullOrEmpty
            # The rest of the cache still went, which is the whole point of not stopping.
            Test-Path -LiteralPath (Join-Path $script:ChocoCache 'virtualbox') | Should -BeFalse
        } finally {
            $stream.Dispose()
        }
    }

    It 'reports free space on the measured volume as a real number' {
        $r = Clear-WindowsPackageCache `
            -ChocolateyCachePath $script:ChocoCache -WingetCachePath $script:WingetCache `
            -MeasuredPath ([System.IO.Path]::GetTempPath())

        $r.FreeBefore | Should -BeGreaterThan 0
        $r.FreeAfter  | Should -BeGreaterThan 0
    }
}

Describe 'Get-FreeDiskByte' {

    It 'answers a positive number for the temporary directory' {
        Get-FreeDiskByte -Path ([System.IO.Path]::GetTempPath()) | Should -BeGreaterThan 0
    }

    It 'answers -1 rather than throwing when the path is not a volume at all' {
        # -1 is the "could not measure" answer, and a caller has to be able to tell it apart from a
        # full disk. A UNC path is never a volume root, so DriveInfo refuses it on every machine.
        Get-FreeDiskByte -Path '\\no-such-host\no-such-share' | Should -Be -1
    }

    It 'answers -1 for a drive letter that is not mounted, which reports nothing instead of throwing' {
        # The letter is found at run time rather than written down, because any letter can be in use
        # on somebody's machine and a test that assumes otherwise fails for the wrong reason. An
        # unmounted drive is the case that made the null check necessary: DriveInfo constructs
        # happily, and AvailableFreeSpace then hands back nothing at all.
        $unmounted = 90..67 | ForEach-Object { [char]$_ } | Where-Object { -not (Test-Path -LiteralPath ($_ + ':\')) } | Select-Object -First 1
        $unmounted | Should -Not -BeNullOrEmpty -Because 'a machine with all 24 drive letters mounted cannot prove this'

        Get-FreeDiskByte -Path ($unmounted + ':\nowhere') | Should -Be -1
    }
}

Describe 'Get-TemurinMajor' {

    It 'extracts the major version out of an SDKMAN identifier' {
        Get-TemurinMajor -SdkmanId '21.0.11-tem' | Should -Be '21'
    }

    It 'extracts a two-digit major version' {
        Get-TemurinMajor -SdkmanId '25.0.3-tem' | Should -Be '25'
    }

    # The reader refuses to hand out a value it could not resolve, so this shape can no longer
    # arrive from the pinned values. It is still asserted, because this function is also the thing
    # that decides what a malformed pin does, and answering "major 21" to anything unrecognisable
    # would install the wrong JDK silently.
    It 'throws on a pin that is still an unresolved {{ ref }}' {
        { Get-TemurinMajor -SdkmanId '{{ default_java }}' } |
            Should -Throw -ExpectedMessage "*'{{ default_java }}'*"
    }

    # The error must name the value that failed, so whoever reads it can go straight to the
    # offending pin instead of guessing which of the four broke.
    It 'names the malformed value in the thrown error' {
        { Get-TemurinMajor -SdkmanId 'tem-21.0.11' } |
            Should -Throw -ExpectedMessage "*'tem-21.0.11'*"
    }

    It 'throws on an identifier with no major version at all' {
        { Get-TemurinMajor -SdkmanId 'not-a-version' } |
            Should -Throw -ExpectedMessage "*'not-a-version'*"
    }

    # ValidateNotNullOrEmpty rejects this before the function body runs, which is the
    # "missing pin" shape: a name present in the pins table with an empty value.
    It 'throws on an empty identifier' {
        { Get-TemurinMajor -SdkmanId '' } | Should -Throw
    }
}

Describe 'Install-NpmToolPackage removes the package a tool replaces' {

    # A global npm function rather than a Pester mock of the executable, because a function wins over
    # an application of the same name for `& npm`, which is exactly how the code under test calls it,
    # and because the function can set LASTEXITCODE the way the real npm does. The call log is the
    # observable: it says which npm verbs ran and in what order.
    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsNpmTools.ps1')

        $script:SavedUserProfile = $env:USERPROFILE
        $env:USERPROFILE = $TestDrive

        function global:npm {
            $global:NpmStubCalls.Add(($args -join ' '))
            $verb = $args[0]
            if ($verb -eq 'list') {
                $global:LASTEXITCODE = 1
                return ''
            }
            if ($verb -eq 'uninstall') {
                $global:LASTEXITCODE = $global:NpmStubUninstallExit
                return $global:NpmStubUninstallOutput
            }
            if ($global:NpmStubInstallExits.ContainsKey($args[2])) {
                $global:LASTEXITCODE = $global:NpmStubInstallExits[$args[2]]
                if ($global:LASTEXITCODE -ne 0) { return 'npm error code E404' }
                return 'added 3 packages in 6s'
            }
            $global:LASTEXITCODE = 0
            return 'added 3 packages in 6s'
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:npm -ErrorAction SilentlyContinue
        $env:USERPROFILE = $script:SavedUserProfile
    }

    BeforeEach {
        $global:NpmStubCalls = [System.Collections.Generic.List[string]]::new()
        $global:NpmStubUninstallExit = 0
        $global:NpmStubUninstallOutput = 'removed 3 packages in 1s'
        $global:NpmStubInstallExits = @{}
        Mock Start-Sleep { }
        Mock Write-Host { }
    }

    It 'uninstalls the replaced package before installing, and says so' {
        $result = Install-NpmToolPackage -PackageName '@opencode/cli' -DisplayName 'OpenCode' -ReplacesPackage 'opencode-ai'

        $result.Status | Should -Be 'installed'
        $result.Detail | Should -Be 'removed opencode-ai, which it replaces'
        $global:NpmStubCalls[1] | Should -Be 'uninstall -g opencode-ai'
        $global:NpmStubCalls[2] | Should -Be 'install -g @opencode/cli'
    }

    It 'reports nothing replaced when the old package was not there' {
        $global:NpmStubUninstallOutput = 'up to date in 932ms'

        $result = Install-NpmToolPackage -PackageName '@opencode/cli' -DisplayName 'OpenCode' -ReplacesPackage 'opencode-ai'

        $result.Status | Should -Be 'installed'
        $result.Detail | Should -BeNullOrEmpty
    }

    It 'fails without attempting the install when the uninstall fails' {
        $global:NpmStubUninstallExit = 1
        $global:NpmStubUninstallOutput = 'npm error code EPERM'

        $result = Install-NpmToolPackage -PackageName '@opencode/cli' -DisplayName 'OpenCode' -ReplacesPackage 'opencode-ai'

        $result.Status | Should -Be 'failed'
        $result.Detail | Should -Match 'npm uninstall -g opencode-ai exited 1'
        @($global:NpmStubCalls | Where-Object { $_ -like 'install *' }).Count | Should -Be 0
    }

    It 'runs no uninstall for a tool that replaces nothing' {
        $result = Install-NpmToolPackage -PackageName '@fission-ai/openspec' -DisplayName 'OpenSpec'

        $result.Status | Should -Be 'installed'
        @($global:NpmStubCalls | Where-Object { $_ -like 'uninstall *' }).Count | Should -Be 0
    }

    # Until 2026-10-10 the replaced package was removed and nothing put it back, so a failed
    # @opencode/cli install left no OpenCode CLI at all on a machine that had a working one.
    It 'installs the replaced package again when the new one fails, and says the old one is still there' {
        $global:NpmStubInstallExits = @{ '@opencode/cli' = 1 }

        $result = Install-NpmToolPackage -PackageName '@opencode/cli' -DisplayName 'OpenCode' -ReplacesPackage 'opencode-ai'

        $result.Status | Should -Be 'failed'
        $result.Detail | Should -Match 'opencode-ai had been removed to make room and was installed again'
        $result.Detail | Should -Match 'the earlier OpenCode is still on this machine'
        $global:NpmStubCalls[-1] | Should -Be 'install -g opencode-ai'
        @($global:NpmStubCalls | Where-Object { $_ -eq 'install -g @opencode/cli' }).Count | Should -Be 4 -Because 'the first attempt and the three retries of the shared rule'
    }

    It 'retries a failing install under the shared rule with no refresh step, and names and counts the failure' {
        $global:NpmStubInstallExits = @{ '@fission-ai/openspec' = 1 }

        $result = Install-NpmToolPackage -PackageName '@fission-ai/openspec' -DisplayName 'OpenSpec'

        $result.Status | Should -Be 'failed'
        $result.Package | Should -Be '@fission-ai/openspec'
        $result.Detail | Should -Be 'npm exited 1. npm error code E404 (attempt 4 of 4; attempts 1, 2 and 3 said npm exited 1. npm error code E404)'
        @($global:NpmStubCalls | Where-Object { $_ -eq 'install -g @fission-ai/openspec' }).Count | Should -Be 4
        @($global:NpmStubCalls | Where-Object { $_ -like 'cache*' }).Count | Should -Be 0 -Because 'npm keeps no package list to refresh'
        Should -Invoke Start-Sleep -Times 3 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'says there is no CLI left when the replaced package cannot be installed again either' {
        $global:NpmStubInstallExits = @{ '@opencode/cli' = 1; 'opencode-ai' = 1 }

        $result = Install-NpmToolPackage -PackageName '@opencode/cli' -DisplayName 'OpenCode' -ReplacesPackage 'opencode-ai'

        $result.Status | Should -Be 'failed'
        $result.Detail | Should -Match 'could not be installed again either'
        $result.Detail | Should -Match 'there is no OpenCode on this machine now'
    }

    It 'installs nothing back when the replaced package was not there to begin with' {
        $global:NpmStubUninstallOutput = 'up to date in 932ms'
        $global:NpmStubInstallExits = @{ '@opencode/cli' = 1 }

        $result = Install-NpmToolPackage -PackageName '@opencode/cli' -DisplayName 'OpenCode' -ReplacesPackage 'opencode-ai'

        $result.Status | Should -Be 'failed'
        $result.Detail | Should -Not -Match 'installed again'
        $global:NpmStubCalls | Should -Not -Contain 'install -g opencode-ai'
    }

    It 'passes the replaced package from the table through Invoke-WindowsNpmToolInstall' {
        Mock Test-NpmAvailable { $true }

        $summary = Invoke-WindowsNpmToolInstall -Toggles @{ opencode = $true } -OnlyKeys @('opencode')

        @($summary.Installed).Count | Should -Be 1
        $global:NpmStubCalls | Should -Contain 'uninstall -g opencode-ai'
        $global:NpmStubCalls | Should -Contain 'install -g @opencode/cli'
    }
}

Describe 'Install-AnsibleInWsl in setup.ps1 retries each step under the shared rule' {

    # Lifted out of setup.ps1's syntax tree for the reason the Install-ConsoleGuiTools tests give.
    # wsl is a global function, which `wsl ...` resolves before the application, recording each call
    # and failing the steps a test names.
    BeforeAll {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }
        $wanted = @('Install-AnsibleInWsl', 'New-WslResult', 'Write-Status', 'Write-Hint')
        $definitions = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in setup.ps1 and found $($definitions.Count)."
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }

        function global:Get-WslDistributionName { 'Ubuntu' }
        function global:wsl {
            # PowerShell consumes the `--` of a function call, so the command starts after the four
            # arguments that name the distribution and the user.
            $command = (@($args | Select-Object -Skip 4) | ForEach-Object { "$_" }) -join ' '
            $global:WslCalls.Add($command)
            if ($command -eq 'cat /etc/os-release') { $global:LASTEXITCODE = 0; return 'ID=ubuntu' }
            if ($command -eq 'which ansible-playbook') {
                $global:LASTEXITCODE = $(if ($global:WslAnsibleThere) { 0 } else { 1 })
                return
            }
            if ($global:WslFailuresLeft.ContainsKey($command) -and $global:WslFailuresLeft[$command] -gt 0) {
                $global:WslFailuresLeft[$command]--
                $global:LASTEXITCODE = 100
                return 'E: Failed to fetch'
            }
            if ($command -eq 'apt-get install -y ansible') { $global:WslAnsibleThere = $true }
            $global:LASTEXITCODE = 0
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:wsl, Function:\global:Get-WslDistributionName -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $global:WslCalls = [System.Collections.Generic.List[string]]::new()
        $global:WslFailuresLeft = @{}
        $global:WslAnsibleThere = $false
        Mock Get-Command { [PSCustomObject]@{ Source = 'wsl.exe' } } -ParameterFilter { $Name -eq 'wsl' }
        Mock Start-Sleep { }
        Mock Write-Host { }
    }

    It 'runs every step once and refreshes nothing extra when each first attempt works' {
        $r = Install-AnsibleInWsl

        @($r.Installed).Count | Should -Be 1
        @($global:WslCalls | Where-Object { $_ -eq 'apt-get update -q' }).Count | Should -Be 1 -Because 'only the first step itself updates the package list'
    }

    It 'refreshes the package list before retrying a failed install step' {
        $global:WslFailuresLeft = @{ 'apt-get install -y ansible' = 1 }

        $r = Install-AnsibleInWsl

        @($r.Installed).Count | Should -Be 1
        $at = $global:WslCalls.IndexOf('apt-get install -y ansible')
        @($global:WslCalls)[$at..($at + 2)] | Should -Be @('apt-get install -y ansible', 'apt-get update -q', 'apt-get install -y ansible')
    }

    It 'names the step that failed every attempt, with its attempts, and installs nothing after it' {
        $global:WslFailuresLeft = @{ 'apt-get install -y software-properties-common' = 99 }

        $r = Install-AnsibleInWsl

        @($r.Failed).Count | Should -Be 1
        $r.Failed[0].Detail | Should -BeLike "'apt-get install -y software-properties-common' exited 100 (attempt 4 of 4; attempts 1, 2 and 3 said*), inside 'Ubuntu', so Ansible is not installed in there*"
        @($global:WslCalls | Where-Object { $_ -eq 'apt-get install -y software-properties-common' }).Count | Should -Be 4
        $global:WslCalls | Should -Not -Contain 'apt-get install -y ansible'
    }
}

Describe 'Install-ConsoleGuiTools in setup.ps1' {

    # Until 2026-10-10 a failed install of the picker module threw, and setup.ps1 runs with
    # $ErrorActionPreference = 'Stop', so the wizard ended before it had installed anything although
    # only the customise screen needs the module. It now returns whether the module is available, and
    # Invoke-Main falls back to the default software list when it is not.
    #
    # setup.ps1 runs Invoke-Main when it is loaded, so it cannot be dot-sourced the way the module
    # files are. The functions under test are lifted out of its syntax tree instead, which still tests
    # the code that ships rather than a copy of it.
    BeforeAll {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $script:SetupAst = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }

        $wanted = @('Install-ConsoleGuiTools', 'Write-Status', 'Write-Hint')
        $definitions = @($script:SetupAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in setup.ps1 and found $($definitions.Count)."
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }

        # A function shadows the cmdlet of the same name, so every test below mocks this one and none
        # of them can reach the PowerShell Gallery, whether or not PowerShellGet is installed here.
        function Install-Module {
            param([string] $Name, [string] $Scope, [switch] $Force, [switch] $AcceptLicense)
        }
    }

    It 'returns true without installing anything when the module is already there' {
        Mock Get-Module { [PSCustomObject]@{ Name = 'Microsoft.PowerShell.ConsoleGuiTools' } }
        Mock Install-Module { }

        Install-ConsoleGuiTools | Should -BeTrue
        Should -Invoke Install-Module -Times 0 -Exactly
    }

    It 'returns true after installing a module that was missing, without waiting' {
        Mock Get-Module { }
        Mock Install-Module { }
        Mock Write-Host { }
        Mock Start-Sleep { }

        Install-ConsoleGuiTools | Should -BeTrue
        Should -Invoke Install-Module -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'waits and tries the gallery again after a failed install' {
        Mock Get-Module { }
        $global:GalleryFailuresLeft = 1
        Mock Install-Module { if ($global:GalleryFailuresLeft-- -gt 0) { throw 'Unable to resolve package source' } }
        Mock Write-Host { }
        Mock Start-Sleep { }

        Install-ConsoleGuiTools | Should -BeTrue
        Should -Invoke Install-Module -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'returns false instead of throwing when every attempt fails, and says what the run does instead' {
        Mock Get-Module { }
        Mock Install-Module { throw 'No match was found for the specified search criteria and module name' }
        Mock Write-Host { }
        Mock Start-Sleep { }

        { Install-ConsoleGuiTools } | Should -Not -Throw
        Should -Invoke Install-Module -Times 4 -Exactly
        Install-ConsoleGuiTools | Should -BeFalse
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*Could not install Microsoft.PowerShell.ConsoleGuiTools*No match was found*attempt 4 of 4*' }
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*default software list*-NonInteractive*' }
    }

    It 'makes Invoke-Main ask for a software selection only when the picker module is available' {
        $main = $script:SetupAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Main'
        }, $true)
        $main | Should -Not -BeNullOrEmpty

        $selectionCalls = @($main.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Get-SoftwareSelection'
        }, $true))
        $selectionCalls.Count | Should -Be 1

        $guard = $selectionCalls[0].Parent
        while ($guard -and -not ($guard -is [System.Management.Automation.Language.IfStatementAst])) {
            $guard = $guard.Parent
        }
        $guard | Should -Not -BeNullOrEmpty -Because 'the selection must sit inside an if that asks whether the picker module is available'
        $guard.Clauses[0].Item1.Extent.Text | Should -Match 'Install-ConsoleGuiTools'
    }
}

Describe 'Assert-NotAdmin in setup.ps1' {

    # The Windows wizard refuses an elevated run unless -AllowAdministrator is passed, and until
    # 2026-10-11 nothing had ever executed that refusal. The elevation question is asked through
    # Test-IsAdministrator, which WindowsSoftware.ps1 defines and the top-level BeforeAll has already
    # loaded, so it can be mocked here. The setup.ps1 functions are lifted out of the syntax tree for
    # the same reason as the Describe above: setup.ps1 runs Invoke-Main when it is loaded.
    BeforeAll {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $script:GuardAst = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }

        $wanted = @('Assert-NotAdmin', 'Write-Err', 'Write-Hint')
        $definitions = @($script:GuardAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in setup.ps1 and found $($definitions.Count)."
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }

        $script:RefusalText = 'Do not run this script as Administrator. Open a normal PowerShell 7 window and run it there. It asks for administrator rights itself, one Windows prompt per step that needs them. Pass -AllowAdministrator only on a throwaway machine such as a CI runner.'
    }

    It 'refuses an elevated run with the message that says what to do instead' {
        Mock Test-IsAdministrator { $true }
        Mock Write-Host { }
        $AllowAdministrator = $false

        { Assert-NotAdmin } | Should -Throw -ExpectedMessage $script:RefusalText
        Should -Invoke Write-Host -ParameterFilter { "$Object" -eq "  [!] $($script:RefusalText)" }
    }

    It 'lets an elevated run through when -AllowAdministrator is passed, and says what that costs' {
        Mock Test-IsAdministrator { $true }
        Mock Write-Host { }
        $AllowAdministrator = $true

        { Assert-NotAdmin } | Should -Not -Throw
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*-AllowAdministrator was passed*' }
    }

    It 'says nothing and lets a normal run through' {
        Mock Test-IsAdministrator { $false }
        Mock Write-Host { }
        $AllowAdministrator = $false

        { Assert-NotAdmin } | Should -Not -Throw
        Should -Invoke Write-Host -Times 0 -Exactly
    }

    It 'is the first thing Invoke-Main does, before anything can change the machine' {
        $main = $script:GuardAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Main'
        }, $true)
        $main | Should -Not -BeNullOrEmpty

        $firstStatement = $main.Body.EndBlock.Statements[0]
        $firstStatement.Extent.Text | Should -Be 'Assert-NotAdmin'
    }
}

Describe 'Test-IsAdministrator is the only elevation check' {

    # setup.ps1, WindowsSettings.ps1 and WindowsSoftware.ps1 each asked the WindowsPrincipal question
    # on their own until 2026-10-11, which is defect class 2 in docs/regression_ledger.md waiting to happen. Every
    # IsInRole call and every WindowsBuiltInRole Administrator reference under setup/ must sit inside
    # the one Test-IsAdministrator in WindowsSoftware.ps1.
    It 'finds no elevation check under setup/ outside Test-IsAdministrator' {
        $owner = Join-Path $script:RepoRoot 'setup\windows\WindowsSoftware.ps1'
        $ownerAst = [System.Management.Automation.Language.Parser]::ParseFile($owner, [ref]$null, [ref]$null)
        $definitions = @($ownerAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-IsAdministrator'
        }, $true))
        $definitions.Count | Should -Be 1 -Because 'WindowsSoftware.ps1 must define Test-IsAdministrator exactly once'
        $extent = $definitions[0].Extent

        $files = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'setup') -Recurse -File -Include '*.ps1', '*.psm1')
        $files.Count | Should -BeGreaterThan 0 -Because 'a scan of no files proves nothing'

        $stray = [System.Collections.Generic.List[string]]::new()
        foreach ($file in $files) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            foreach ($match in [regex]::Matches($text, 'IsInRole\s*\(|WindowsBuiltInRole\]::Administrator')) {
                $inside = $file.FullName -eq $owner -and
                    $match.Index -ge $extent.StartOffset -and $match.Index -lt $extent.EndOffset
                if (-not $inside) {
                    $line = $text.Substring(0, $match.Index).Split("`n").Count
                    $stray.Add("$($file.FullName):$line $($match.Value)")
                }
            }
        }
        $stray | Should -BeNullOrEmpty -Because 'a second elevation check can disagree with Test-IsAdministrator, so call it instead'
    }
}

Describe 'Invoke-ElevatedPowerShell is the only route to elevation' {

    # The Chocolatey batch and the optional features step each carried their own copy of the RunAs
    # start until 2026-10-11, which is defect class 2 in docs/regression_ledger.md: three implementations of one
    # elevation, and three places a refusal or a deadline could be handled differently. Every RunAs
    # under setup/ must sit inside the one Invoke-ElevatedPowerShell in WindowsSoftware.ps1. Comments
    # are not code and are not counted.
    It 'finds no RunAs under setup/ outside Invoke-ElevatedPowerShell' {
        $owner = Join-Path $script:RepoRoot 'setup\windows\WindowsSoftware.ps1'
        $ownerAst = [System.Management.Automation.Language.Parser]::ParseFile($owner, [ref]$null, [ref]$null)
        $definitions = @($ownerAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-ElevatedPowerShell'
        }, $true))
        $definitions.Count | Should -Be 1 -Because 'WindowsSoftware.ps1 must define Invoke-ElevatedPowerShell exactly once'
        $extent = $definitions[0].Extent

        $files = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'setup') -Recurse -File -Include '*.ps1', '*.psm1')
        $files.Count | Should -BeGreaterThan 0 -Because 'a scan of no files proves nothing'

        $inOwner = 0
        $stray = [System.Collections.Generic.List[string]]::new()
        foreach ($file in $files) {
            $tokens = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$null)
            foreach ($token in $tokens) {
                if ($token.Kind -eq [System.Management.Automation.Language.TokenKind]::Comment) { continue }
                if ($token.Text -notmatch 'RunAs') { continue }
                $inside = $file.FullName -eq $owner -and
                    $token.Extent.StartOffset -ge $extent.StartOffset -and $token.Extent.EndOffset -le $extent.EndOffset
                if ($inside) { $inOwner++ } else { $stray.Add("$($file.FullName):$($token.Extent.StartLineNumber) $($token.Text)") }
            }
        }
        $inOwner | Should -BeGreaterThan 0 -Because 'a check that cannot find the one RunAs it allows would pass on anything'
        $stray | Should -BeNullOrEmpty -Because 'a second RunAs is a second way to handle a refusal or a deadline, so call Invoke-ElevatedPowerShell instead'
    }
}

Describe 'Get-WindowsInstallationType is the only edition check' {

    # WindowsSoftware.ps1 and WindowsSettings.ps1 each read the InstallationType registry value in a
    # function of their own until 2026-10-11, so whether a client-only package and a client-only
    # optional feature are skipped was decided twice. Every read of that value under setup/, and
    # every other way of asking client versus server, must sit inside the one
    # Get-WindowsInstallationType in WindowsSoftware.ps1.
    It 'finds no edition check under setup/ outside Get-WindowsInstallationType' {
        $owner = Join-Path $script:RepoRoot 'setup\windows\WindowsSoftware.ps1'
        $ownerAst = [System.Management.Automation.Language.Parser]::ParseFile($owner, [ref]$null, [ref]$null)
        $definitions = @($ownerAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-WindowsInstallationType'
        }, $true))
        $definitions.Count | Should -Be 1 -Because 'WindowsSoftware.ps1 must define Get-WindowsInstallationType exactly once'
        $extent = $definitions[0].Extent

        $files = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'setup') -Recurse -File -Include '*.ps1', '*.psm1')
        $files.Count | Should -BeGreaterThan 0 -Because 'a scan of no files proves nothing'

        $stray = [System.Collections.Generic.List[string]]::new()
        foreach ($file in $files) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            foreach ($match in [regex]::Matches($text, "['""]InstallationType['""]|-Name\s+InstallationType\b|(?<!Get-)WindowsInstallationType|ProductType|OperatingSystemSKU|Win32_OperatingSystem|function\s+Get-WindowsInstallationType")) {
                $inside = $file.FullName -eq $owner -and
                    $match.Index -ge $extent.StartOffset -and $match.Index -lt $extent.EndOffset
                if (-not $inside) {
                    $line = $text.Substring(0, $match.Index).Split("`n").Count
                    $stray.Add("$($file.FullName):$line $($match.Value)")
                }
            }
        }
        $stray | Should -BeNullOrEmpty -Because 'a second edition check can disagree with Get-WindowsInstallationType, so call it instead'
    }
}

Describe 'Chocolatey bootstrap' -Tag 'Slow', 'Network' {

    # The one install path a Windows container can genuinely exercise, because Chocolatey is
    # only PowerShell and NuGet. Tagged so a quick run can skip it.
    It 'is absent to begin with, which is what makes the bootstrap worth testing' {
        Get-Command choco -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It 'installs a small package end to end' {
        $result = Install-ChocolateyPackageBatch -PackageId @('7zip.install')
        $result.Status | Should -Be 'installed'
        Get-Command choco -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }
}

Describe 'Install-PipxWithPip' {

    # Mocks rather than a real pip: the code under test decides what to run and what to believe, and a
    # real pip would make this a network test of PyPI instead.
    BeforeEach {
        $script:PipxProof = Join-Path $TestDrive 'Python\Python3*\Scripts\pipx.exe'
        $script:PipxExe   = Join-Path $TestDrive 'Python\Python311\Scripts\pipx.exe'
        Remove-Item -LiteralPath (Join-Path $TestDrive 'Python') -Recurse -Force -ErrorAction SilentlyContinue
        Mock Update-ProcessPath { }
        Mock Get-Command { [PSCustomObject]@{ Source = 'py' } } -ParameterFilter { $Name -contains 'py' }
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Get-WindowsUserEnvironmentValue { [PSCustomObject]@{ Value = $null; Kind = $null } }
        $global:PipCalls = [System.Collections.Generic.List[string]]::new()
        $global:PipFailuresLeft = 0
    }

    It 'is one of the custom installs' {
        Get-WindowsCustomInstallKey | Should -Contain 'pipx'
    }

    # Windows only, because the proof table joins paths under C:\, which no other platform has a drive for.
    It 'has a proof entry the verification reads' -Skip:(-not $IsWindows) {
        (Get-WindowsCustomInstallProof -Versions @{ unused = '' }).Contains('pipx') | Should -BeTrue
    }

    It 'reports present and runs nothing when pipx is already there' {
        New-Item -ItemType File -Path $script:PipxExe -Force | Out-Null
        Mock Invoke-ManagedTool { throw 'nothing should run' }

        $r = Install-PipxWithPip -ProofPath $script:PipxProof

        $r.Status | Should -Be 'present'
        Should -Invoke Invoke-ManagedTool -Times 0
    }

    It 'fails, naming install_python, when the Python launcher is missing' {
        Mock Get-Command { $null } -ParameterFilter { $Name -contains 'py' }
        Mock Invoke-ManagedTool { throw 'nothing should run' }

        $r = Install-PipxWithPip -ProofPath $script:PipxProof

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike '*install_python*'
        Should -Invoke Invoke-ManagedTool -Times 0
    }

    It 'installs with pip into the user site, then runs ensurepath, then proves the file exists' {
        Mock Invoke-ManagedTool {
            if ($ArgumentList -contains 'ensurepath') { New-Item -ItemType File -Path $script:PipxExe -Force | Out-Null }
            [PSCustomObject]@{ Key = 'pipx'; Package = "py $($ArgumentList -join ' ')"; Status = 'installed'; Detail = '' }
        }

        $r = Install-PipxWithPip -ProofPath $script:PipxProof

        $r.Status | Should -Be 'installed'
        Should -Invoke Invoke-ManagedTool -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'py' -and ($ArgumentList -join ' ') -eq '-m pip install --user pipx' }
        Should -Invoke Invoke-ManagedTool -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'py' -and ($ArgumentList -join ' ') -eq '-m pipx ensurepath' }
    }

    It 'names a pip install that fails every one of its four attempts, and does not run ensurepath' {
        Mock Invoke-ManagedTool { [PSCustomObject]@{ Key = 'pipx'; Package = 'py -m pip install --user pipx'; Status = 'failed'; Detail = 'exit 1.' } }

        $r = Install-PipxWithPip -ProofPath $script:PipxProof

        $r.Status | Should -Be 'failed'
        $r.Package | Should -Be 'py -m pip install --user pipx'
        $r.Detail | Should -Be 'exit 1. (attempt 4 of 4; attempts 1, 2 and 3 said exit 1.)'
        Should -Invoke Invoke-ManagedTool -Times 4 -Exactly -ParameterFilter { $ArgumentList -contains 'install' }
        Should -Invoke Invoke-ManagedTool -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains 'ensurepath' }
        Should -Invoke Start-Sleep -Times 3 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    # pip 26.2 caches the index answers by their Cache-Control header and refreshes one package's with
    # --refresh-package. The bundled pip of Python 3.11.9 is 24.0, which revalidates every index
    # request and ignores a PIP_ variable for an option it does not have, so the variable is the one
    # refresh both of them accept.
    It 'asks pip to refresh the pipx index answer only on a retry, and waits first' {
        Mock Invoke-ManagedTool {
            if ($ArgumentList -contains 'ensurepath') {
                New-Item -ItemType File -Path $script:PipxExe -Force | Out-Null
                return [PSCustomObject]@{ Key = 'pipx'; Package = 'py -m pipx ensurepath'; Status = 'installed'; Detail = '' }
            }
            $global:PipCalls.Add($(if ($Environment.ContainsKey('PIP_REFRESH_PACKAGE')) { "install refresh=$($Environment['PIP_REFRESH_PACKAGE'])" } else { 'install' }))
            if ($global:PipFailuresLeft -gt 0) {
                $global:PipFailuresLeft--
                return [PSCustomObject]@{ Key = 'pipx'; Package = 'py -m pip install --user pipx'; Status = 'failed'; Detail = 'exit 1. Connection reset by peer' }
            }
            [PSCustomObject]@{ Key = 'pipx'; Package = 'py -m pip install --user pipx'; Status = 'installed'; Detail = '' }
        }
        $global:PipFailuresLeft = 1

        $r = Install-PipxWithPip -ProofPath $script:PipxProof

        $r.Status | Should -Be 'installed'
        @($global:PipCalls) | Should -Be @('install', 'install refresh=pipx')
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'neither waits nor refreshes when the first pip install works' {
        Mock Invoke-ManagedTool {
            if ($ArgumentList -contains 'ensurepath') { New-Item -ItemType File -Path $script:PipxExe -Force | Out-Null }
            else { $global:PipCalls.Add($(if ($Environment.ContainsKey('PIP_REFRESH_PACKAGE')) { 'install refresh' } else { 'install' })) }
            [PSCustomObject]@{ Key = 'pipx'; Package = 'py'; Status = 'installed'; Detail = '' }
        }

        $r = Install-PipxWithPip -ProofPath $script:PipxProof

        $r.Status | Should -Be 'installed'
        @($global:PipCalls) | Should -Be @('install')
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'fails when pip and ensurepath both succeed and nothing is left behind' {
        Mock Invoke-ManagedTool { [PSCustomObject]@{ Key = 'pipx'; Package = 'py'; Status = 'installed'; Detail = '' } }

        $r = Install-PipxWithPip -ProofPath $script:PipxProof

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike '*nothing usable*'
    }
}

Describe 'Install-OpenCodeDesktop' {

    # Mocks rather than a real installer: the code under test decides whether to install and with which
    # switches, and a real run would make this a network test of opencode.ai.
    BeforeEach {
        $script:OpenCodeExe = Join-Path $TestDrive 'Programs/OpenCode/OpenCode.exe'
        $script:OpenCodePins = @{ opencode_desktop_win_installer_url = 'https://example.invalid/opencode-desktop-win-x64.exe' }
        Mock Install-DirectInstaller { [PSCustomObject]@{ Key = $Key; Package = $Url; Status = 'installed'; Detail = $ProofPath } }
    }

    It 'is one of the custom installs' {
        Get-WindowsCustomInstallKey | Should -Contain 'opencode_desktop'
    }

    # Windows only, because the proof table joins paths under LOCALAPPDATA, which no other platform sets.
    It 'has a proof entry the verification reads' -Skip:(-not $IsWindows) {
        (Get-WindowsCustomInstallProof -Versions @{ unused = '' }).Contains('opencode_desktop') | Should -BeTrue
    }

    It 'reports present and runs nothing when version 2 or later is already installed' {
        Mock Get-FileProductMajorVersion { 2 }

        $r = Install-OpenCodeDesktop -Versions $script:OpenCodePins -ProofPath $script:OpenCodeExe

        $r.Status | Should -Be 'present'
        Should -Invoke Install-DirectInstaller -Times 0 -Exactly
    }

    It 'runs the installer over an older major version' {
        $script:OpenCodeMajors = [System.Collections.Generic.Queue[int]]::new([int[]]@(1, 2))
        Mock Get-FileProductMajorVersion { $script:OpenCodeMajors.Dequeue() }

        $r = Install-OpenCodeDesktop -Versions $script:OpenCodePins -ProofPath $script:OpenCodeExe

        $r.Status | Should -Be 'installed'
        Should -Invoke Install-DirectInstaller -Times 1 -Exactly
    }

    It 'fails when the installer reports success and an older major version is still at the path' {
        Mock Get-FileProductMajorVersion { 1 }

        $r = Install-OpenCodeDesktop -Versions $script:OpenCodePins -ProofPath $script:OpenCodeExe

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike '*is not OpenCode v2'
    }

    It 'installs silently into the directory the proof names, with the signature check left on' {
        Mock Get-FileProductMajorVersion { 0 }
        $expectedDir = Split-Path -Parent $script:OpenCodeExe

        Install-OpenCodeDesktop -Versions $script:OpenCodePins -ProofPath $script:OpenCodeExe | Out-Null

        Should -Invoke Install-DirectInstaller -Times 1 -Exactly -ParameterFilter {
            $Key -eq 'opencode_desktop' -and
            $Url -eq 'https://example.invalid/opencode-desktop-win-x64.exe' -and
            ($SilentArgument -join ' ') -eq "/S /D=$expectedDir" -and
            $ProofPath -eq $script:OpenCodeExe -and
            -not $AllowUnsigned
        }
    }

    It 'names the missing pin instead of downloading anything' {
        Mock Get-FileProductMajorVersion { 0 }

        $r = Install-OpenCodeDesktop -Versions @{ unrelated = 'x' } -ProofPath $script:OpenCodeExe

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -Be 'nothing pins opencode_desktop_win_installer_url, so there is no installer to download'
        Should -Invoke Install-DirectInstaller -Times 0 -Exactly
    }
}

Describe 'The OpenCode command line tool replaces the older package that claims its command' {

    # The same global npm stub as the Install-NpmToolPackage tests above, so the call log says which verbs ran.
    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsNpmTools.ps1')

        $script:SavedUserProfile = $env:USERPROFILE
        $env:USERPROFILE = $TestDrive

        function global:npm {
            $global:NpmStubCalls.Add(($args -join ' '))
            if ($args[0] -eq 'list') {
                $global:LASTEXITCODE = 1
                return ''
            }
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'uninstall') {
                return 'removed 2 packages in 1s'
            }
            return 'added 3 packages in 6s'
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:npm -ErrorAction SilentlyContinue
        $env:USERPROFILE = $script:SavedUserProfile
    }

    BeforeEach {
        $global:NpmStubCalls = [System.Collections.Generic.List[string]]::new()
        Mock Test-NpmAvailable { $true }
        Mock Write-Host { }
    }

    It 'names @opencode/cli and the older package it replaces' {
        $table = Get-NpmToolPackage

        $table['opencode'].Package  | Should -Be '@opencode/cli'
        $table['opencode'].Replaces | Should -Be 'opencode-ai'
    }

    It 'removes the older package and installs @opencode/cli, and says so' {
        $summary = Invoke-WindowsNpmToolInstall -Toggles @{ opencode = $true }

        ($global:NpmStubCalls -join ' | ') | Should -Be 'list -g @opencode/cli --depth=0 | uninstall -g opencode-ai | install -g @opencode/cli'
        @($summary.Installed)[0].Detail | Should -Be 'removed opencode-ai, which it replaces'
    }
}

Describe 'Resolve-PickedSelection in setup.ps1' {

    # Lifted out of the syntax tree for the reason the Install-ConsoleGuiTools tests give: setup.ps1 runs
    # Invoke-Main when it is loaded. Until 2026-10-15 the ticked keys only narrowed the group_vars set, so a
    # toggle that ships off could not be turned on from the checklist.
    BeforeAll {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }
        $wanted = @('Resolve-PickedSelection', 'Resolve-ToggleOverride', 'Split-KeyList')
        $definitions = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in setup.ps1 and found $($definitions.Count)."
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        $script:Offered = @(
            [PSCustomObject]@{ Key = 'install_chrome'; Enabled = $true }
            [PSCustomObject]@{ Key = 'install_opencode'; Enabled = $true }
            [PSCustomObject]@{ Key = 'install_stable_diffusion'; Enabled = $false }
            [PSCustomObject]@{ Key = 'setup_wsl'; Enabled = $true }
        )
    }

    It 'turns a ticked toggle that ships off on, and an unticked one that ships on off' {
        $picked = Resolve-PickedSelection -PickedKeys @('install_opencode', 'install_stable_diffusion') -Selectable $script:Offered

        $picked.ToggleOverride['install_stable_diffusion'] | Should -BeTrue
        $picked.ToggleOverride['install_opencode'] | Should -BeTrue
        $picked.ToggleOverride['install_chrome'] | Should -BeFalse
        $picked.ToggleOverride['setup_wsl'] | Should -BeFalse
        ($picked.OnlyKeys -join ' ') | Should -Be 'opencode stable_diffusion'
    }

    It 'turns every offered key on under -Software all' {
        $override = Resolve-ToggleOverride -Selectable $script:Offered -Baseline 'all'

        $override['install_stable_diffusion'] | Should -BeTrue
        $override['install_opencode'] | Should -BeTrue
        $override['install_chrome'] | Should -BeTrue
        $override['setup_wsl'] | Should -BeTrue
    }

    It 'turns every offered key on when every offered key is ticked, which is how select-all answers' {
        $picked = Resolve-PickedSelection -PickedKeys @($script:Offered.Key) -Selectable $script:Offered

        $picked.ToggleOverride['install_stable_diffusion'] | Should -BeTrue
        $picked.ToggleOverride['install_opencode'] | Should -BeTrue
        $picked.ToggleOverride['install_chrome'] | Should -BeTrue
        $picked.ToggleOverride['setup_wsl'] | Should -BeTrue
    }
}

Describe 'Show-SoftwarePicker in setup.ps1 with every row selected' {

    # The grid is replaced by a stand-in that hands back every row it was given, which is what its select-all
    # does. Lifted out of the syntax tree for the reason above.
    BeforeAll {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }
        $wanted = @('Show-SoftwarePicker', 'Resolve-PickedSelection', 'Resolve-ToggleOverride', 'Split-KeyList')
        $definitions = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in setup.ps1 and found $($definitions.Count)."
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        function Import-Module { }
        function Out-ConsoleGridView {
            param([Parameter(ValueFromPipeline)] $InputObject, [string] $Title, [string] $OutputMode)
            process { $InputObject }
        }
        $script:Items = @(
            [PSCustomObject]@{ Key = 'install_chrome'; Label = 'Chrome'; Enabled = $true }
            [PSCustomObject]@{ Key = 'install_opencode'; Label = 'Opencode'; Enabled = $true }
        )
    }

    It 'turns select-all into every key on' {
        $keys = Show-SoftwarePicker -Items $script:Items
        $picked = Resolve-PickedSelection -PickedKeys $keys -Selectable $script:Items

        $picked.ToggleOverride['install_chrome'] | Should -BeTrue
        $picked.ToggleOverride['install_opencode'] | Should -BeTrue
    }
}

Describe 'Get-FileProductMajorVersion' {

    It 'answers 0 for a file that is not there' {
        Get-FileProductMajorVersion -Path (Join-Path $TestDrive 'absent.exe') | Should -Be 0
    }

    It 'answers 0 for a file that carries no product version' {
        $plain = Join-Path $TestDrive 'plain.exe'
        Set-Content -LiteralPath $plain -Value 'MZ'

        Get-FileProductMajorVersion -Path $plain | Should -Be 0
    }
}

Describe 'Invoke-InstallStepWithRetry, the shared retry rule for an install step that returns a result row' {

    BeforeEach {
        $global:StepCalls = [System.Collections.Generic.List[string]]::new()
        $global:StepFailuresLeft = 0
        Mock Start-Sleep { $global:StepCalls.Add("wait $Seconds") }
        Mock Write-Host { }
        $script:Step = {
            $global:StepCalls.Add('step')
            if ($global:StepFailuresLeft -gt 0) {
                $global:StepFailuresLeft--
                return [PSCustomObject]@{ Key = 'k'; Package = 'tool install'; Status = 'failed'; Detail = 'exit 1.' }
            }
            [PSCustomObject]@{ Key = 'k'; Package = 'tool install'; Status = 'installed'; Detail = '' }
        }
        $script:StepRefresh = { $global:StepCalls.Add('refresh'); '' }
    }

    It 'returns the first result untouched, with no wait and no refresh, when the first attempt works' {
        $r = Invoke-InstallStepWithRetry -Package 'tool install' -Step $script:Step -Refresh $script:StepRefresh

        $r.Status | Should -Be 'installed'
        $r.Detail | Should -BeNullOrEmpty
        @($global:StepCalls) | Should -Be @('step')
    }

    It 'waits, refreshes, then retries a transient failure, and says so in the result' {
        $global:StepFailuresLeft = 1

        $r = Invoke-InstallStepWithRetry -Package 'tool install' -Step $script:Step -Refresh $script:StepRefresh

        $r.Status | Should -Be 'installed'
        $r.Detail | Should -Be 'installed on attempt 2 of 4, after attempt 1 said exit 1.'
        @($global:StepCalls) | Should -Be @('step', 'wait 20', 'refresh', 'step')
    }

    It 'names a step that fails every one of its four attempts' {
        $global:StepFailuresLeft = 99

        $r = Invoke-InstallStepWithRetry -Package 'tool install' -Step $script:Step

        $r.Status | Should -Be 'failed'
        $r.Package | Should -Be 'tool install'
        $r.Detail | Should -Be 'exit 1. (attempt 4 of 4; attempts 1, 2 and 3 said exit 1.)'
        @($global:StepCalls | Where-Object { $_ -eq 'step' }).Count | Should -Be 4
        @($global:StepCalls | Where-Object { $_ -eq 'wait 20' }).Count | Should -Be 3
    }

    It 'does not retry a failure the step marks Final, such as a deadline' {
        $final = { $global:StepCalls.Add('step'); [PSCustomObject]@{ Key = 'k'; Package = 'p'; Status = 'failed'; Detail = 'killed after 15 minutes'; Final = $true } }

        $r = Invoke-InstallStepWithRetry -Package 'p' -Step $final -Refresh $script:StepRefresh

        $r.Detail | Should -Be 'killed after 15 minutes'
        @($global:StepCalls) | Should -Be @('step')
    }

    It 'does not retry a step that was skipped' {
        $skipped = { $global:StepCalls.Add('step'); [PSCustomObject]@{ Key = 'k'; Package = 'p'; Status = 'skipped'; Detail = 'WhatIf' } }

        $r = Invoke-InstallStepWithRetry -Package 'p' -Step $skipped

        $r.Status | Should -Be 'skipped'
        $r.Detail | Should -Be 'WhatIf'
        @($global:StepCalls) | Should -Be @('step')
    }
}

Describe 'The steps that end a retry early say so' {

    It 'marks a command that is not on PATH as Final' {
        $r = Invoke-ManagedTool -Key 'k' -FilePath 'no-such-tool-installationhelper' -ArgumentList @('install')

        $r.Status | Should -Be 'failed'
        $r.Final | Should -BeTrue
    }

    It 'marks a missing sdkmanager as Final' {
        $saved = $script:AndroidSdkRoot
        try {
            $script:AndroidSdkRoot = Join-Path $TestDrive 'android'
            $r = Invoke-AndroidSdkManager -Arguments @('platform-tools')
        } finally {
            $script:AndroidSdkRoot = $saved
        }

        $r.Status | Should -Be 'failed'
        $r.Final | Should -BeTrue
    }
}

Describe 'Install-FvmFromPub retries the pub.dev activation' {

    # pub resolves against pub.dev on every activation and reads its on-disk version listing only for
    # advisories and --offline, so there is nothing to refresh, and the retry only waits.
    BeforeEach {
        $script:SavedLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path $TestDrive 'local'
        $script:FvmBat = Join-Path $env:LOCALAPPDATA 'Pub\Cache\bin\fvm.bat'
        Remove-Item -LiteralPath $env:LOCALAPPDATA -Recurse -Force -ErrorAction SilentlyContinue
        $global:PubFailuresLeft = 0
        Mock Get-Command { [PSCustomObject]@{ Source = 'dart' } } -ParameterFilter { $Name -contains 'dart' }
        Mock Add-ToUserPath { }
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Invoke-ManagedTool {
            if ($global:PubFailuresLeft -gt 0) {
                $global:PubFailuresLeft--
                return [PSCustomObject]@{ Key = 'flutter'; Package = 'dart pub global activate fvm'; Status = 'failed'; Detail = 'exit 69. Got socket error trying to find package fvm' }
            }
            New-Item -ItemType File -Path $script:FvmBat -Force | Out-Null
            [PSCustomObject]@{ Key = 'flutter'; Package = 'dart pub global activate fvm'; Status = 'installed'; Detail = '' }
        }
    }

    AfterEach {
        $env:LOCALAPPDATA = $script:SavedLocalAppData
    }

    It 'activates once and never waits when the first attempt works' {
        (Install-FvmFromPub).Status | Should -Be 'installed'
        Should -Invoke Invoke-ManagedTool -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'waits and activates again after a transient failure' {
        $global:PubFailuresLeft = 1

        (Install-FvmFromPub).Status | Should -Be 'installed'
        Should -Invoke Invoke-ManagedTool -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'names an activation that fails every one of its four attempts' {
        $global:PubFailuresLeft = 99

        $r = Install-FvmFromPub

        $r.Status | Should -Be 'failed'
        $r.Detail | Should -BeLike 'exit 69. Got socket error trying to find package fvm (attempt 4 of 4; attempts 1, 2 and 3 said*'
        Should -Invoke Invoke-ManagedTool -Times 4 -Exactly
    }
}

Describe 'Install-NodeViaNvm and Install-FlutterViaFvm retry the download, not the local step after it' {

    BeforeEach {
        $global:ToolCalls = [System.Collections.Generic.List[string]]::new()
        $global:ToolFailuresLeft = 0
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Invoke-ManagedTool {
            $command = "$FilePath $($ArgumentList -join ' ')"
            $global:ToolCalls.Add($command)
            if ($ArgumentList[0] -eq 'install' -and $global:ToolFailuresLeft -gt 0) {
                $global:ToolFailuresLeft--
                return [PSCustomObject]@{ Key = $Key; Package = $command; Status = 'failed'; Detail = 'exit 1. download failed' }
            }
            [PSCustomObject]@{ Key = $Key; Package = $command; Status = 'installed'; Detail = '' }
        }
        Mock Get-WingetPath { 'winget' }
        Mock Install-WingetPackage { [PSCustomObject]@{ Package = 'CoreyButler.NVMforWindows'; Status = 'present'; Detail = '' } }
        Mock Update-ProcessEnvironment { }
        Mock Update-ProcessPath { }
        Mock Resolve-NvmExecutable { 'nvm' }
        Mock Install-FvmFromPub { [PSCustomObject]@{ Status = 'present'; Detail = 'fvm.bat' } }
        Mock Get-WindowsCustomInstallProof { @{ flutter = [PSCustomObject]@{ Path = @(Join-Path $TestDrive 'no-flutter-here') } } }
    }

    It 'runs nvm install lts once and never waits when it works' {
        $r = @(Install-NodeViaNvm)

        @($r | Where-Object Status -eq 'failed').Count | Should -Be 0
        @($global:ToolCalls) | Should -Be @('nvm install lts', 'nvm use lts')
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'waits and runs nvm install lts again after a transient failure, then nvm use lts once' {
        $global:ToolFailuresLeft = 1

        $r = @(Install-NodeViaNvm)

        @($r | Where-Object Status -eq 'failed').Count | Should -Be 0
        @($global:ToolCalls) | Should -Be @('nvm install lts', 'nvm install lts', 'nvm use lts')
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'names nvm install lts when it fails every one of its four attempts' {
        $global:ToolFailuresLeft = 99

        $r = @(Install-NodeViaNvm)

        $failed = @($r | Where-Object Status -eq 'failed')
        $failed.Count | Should -Be 1
        $failed[0].Package | Should -Be 'nvm install lts'
        $failed[0].Detail | Should -Be 'exit 1. download failed (attempt 4 of 4; attempts 1, 2 and 3 said exit 1. download failed)'
        @($global:ToolCalls | Where-Object { $_ -eq 'nvm install lts' }).Count | Should -Be 4
    }

    It 'runs fvm install once and never waits when it works' {
        $r = @(Install-FlutterViaFvm -Versions @{ flutter_channel = 'stable' })

        @($r | Where-Object Status -eq 'failed').Count | Should -Be 0
        @($global:ToolCalls) | Should -Be @('fvm install stable', 'fvm global stable')
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'waits and runs fvm install again after a transient failure, then fvm global once' {
        $global:ToolFailuresLeft = 1

        $r = @(Install-FlutterViaFvm -Versions @{ flutter_channel = 'stable' })

        @($r | Where-Object Status -eq 'failed').Count | Should -Be 0
        @($global:ToolCalls) | Should -Be @('fvm install stable', 'fvm install stable', 'fvm global stable')
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'names fvm install when it fails every one of its four attempts' {
        $global:ToolFailuresLeft = 99

        $r = @(Install-FlutterViaFvm -Versions @{ flutter_channel = 'stable' })

        $failed = @($r | Where-Object { $_.Status -eq 'failed' -and $_.Package -eq 'fvm install stable' })
        $failed.Count | Should -Be 1
        $failed[0].Detail | Should -BeLike '*(attempt 4 of 4; attempts 1, 2 and 3 said*'
        @($global:ToolCalls | Where-Object { $_ -eq 'fvm install stable' }).Count | Should -Be 4
    }
}

Describe 'Install-DirectInstaller retries the download, which has no index to refresh' {

    # Get-AuthenticodeSignature exists only on Windows, so a function stands in for it everywhere and
    # every test mocks it. Answering NotSigned without -AllowUnsigned stops each run right after the
    # download, which is the part under test, before anything is executed.
    BeforeAll {
        function Get-AuthenticodeSignature { param([string] $LiteralPath) }
    }

    BeforeEach {
        $global:DownloadFailuresLeft = 0
        Mock Get-AuthenticodeSignature { [PSCustomObject]@{ Status = 'NotSigned'; SignerCertificate = $null } }
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Invoke-WebRequest {
            if ($global:DownloadFailuresLeft -gt 0) {
                $global:DownloadFailuresLeft--
                throw 'The SSL connection could not be established'
            }
            Set-Content -LiteralPath $OutFile -Value 'MZ'
        }
        $script:Direct = @{ Key = 'gridcoin'; Url = 'https://example.invalid/setup.exe'; SilentArgument = @('/S'); ProofPath = (Join-Path $TestDrive 'nothing') }
    }

    It 'downloads once and never waits when the first download works' {
        $r = Install-DirectInstaller @script:Direct

        $r.Detail | Should -BeLike 'refusing to run it*' -Because 'the download succeeded, so the run reached the signature check'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'waits and downloads again after a transient failure' {
        $global:DownloadFailuresLeft = 1

        $r = Install-DirectInstaller @script:Direct

        $r.Detail | Should -BeLike 'refusing to run it*'
        Should -Invoke Invoke-WebRequest -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'names a download that fails every one of its four attempts' {
        $global:DownloadFailuresLeft = 99

        $r = Install-DirectInstaller @script:Direct

        $r.Status | Should -Be 'failed'
        $r.Package | Should -Be 'https://example.invalid/setup.exe'
        $r.Detail | Should -Be 'download failed: The SSL connection could not be established (attempt 4 of 4; attempts 1, 2 and 3 said download failed: The SSL connection could not be established)'
        Should -Invoke Invoke-WebRequest -Times 4 -Exactly
        Should -Invoke Get-AuthenticodeSignature -Times 0 -Exactly
    }
}

Describe 'Install-AndroidSdk retries the command line tools download' {

    BeforeEach {
        $script:SavedSdkRoot = $script:AndroidSdkRoot
        $script:AndroidSdkRoot = Join-Path $TestDrive 'android'
        Remove-Item -LiteralPath $script:AndroidSdkRoot -Recurse -Force -ErrorAction SilentlyContinue
        $global:ZipFailuresLeft = 0
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Invoke-WebRequest {
            if ($global:ZipFailuresLeft -gt 0) {
                $global:ZipFailuresLeft--
                throw 'Response status code does not indicate success: 503 (Service Unavailable).'
            }
            Set-Content -LiteralPath $OutFile -Value 'zip'
        }
        Mock Expand-Archive { New-Item -ItemType Directory -Path (Join-Path $DestinationPath 'cmdline-tools\bin') -Force | Out-Null }
        $script:AndroidPins = @{ android_cmdline_tools_build = '1'; android_api_level = '36'; android_build_tools_version = '36.0.0' }
    }

    AfterEach {
        $script:AndroidSdkRoot = $script:SavedSdkRoot
    }

    It 'downloads once and never waits when the first download works' {
        $r = @(Install-AndroidSdk -Versions $script:AndroidPins)

        $r[0].Status | Should -Be 'installed'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'waits and downloads again after a transient failure' {
        $global:ZipFailuresLeft = 1

        $r = @(Install-AndroidSdk -Versions $script:AndroidPins)

        $r[0].Status | Should -Be 'installed'
        Should -Invoke Invoke-WebRequest -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'names a download that fails every one of its four attempts' {
        $global:ZipFailuresLeft = 99

        $r = @(Install-AndroidSdk -Versions $script:AndroidPins)

        $r.Count | Should -Be 1
        $r[0].Status | Should -Be 'failed'
        $r[0].Package | Should -Be 'command line tools'
        $r[0].Detail | Should -BeLike 'download failed: Response status code does not indicate success: 503 (Service Unavailable). (attempt 4 of 4; attempts 1, 2 and 3 said*'
        Should -Invoke Invoke-WebRequest -Times 4 -Exactly
    }
}

Describe 'Install-AndroidSdkPackageSet runs sdkmanager once per package' {

    # One sdkmanager call for three packages lost all three to one bad Platform-Tools download on
    # Pop!_OS in sweep run 39260381281, and could not say which package broke.
    BeforeEach {
        $global:SdkCalls = [System.Collections.Generic.List[string]]::new()
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Invoke-AndroidSdkManager {
            $global:SdkCalls.Add($Arguments -join ' ')
            if ($Arguments -contains 'platform-tools') {
                return [PSCustomObject]@{ Key = 'android_sdk'; Package = "sdkmanager $($Arguments -join ' ')"; Status = 'failed'
                                          Detail = 'exit 1. Warning: An error occurred while preparing SDK package Android SDK Platform-Tools: Error reading Zip content from a SeekableByteChannel.' }
            }
            [PSCustomObject]@{ Key = 'android_sdk'; Package = "sdkmanager $($Arguments -join ' ')"; Status = 'installed'; Detail = '' }
        }
        $script:SdkPackages = @('platforms;android-36', 'build-tools;36.0.0', 'platform-tools')
    }

    It 'hands sdkmanager one package per call' {
        $null = @(Install-AndroidSdkPackageSet -Packages $script:SdkPackages)

        @($global:SdkCalls | Where-Object { $_.Contains(' ') }) | Should -BeNullOrEmpty
        @($global:SdkCalls | Select-Object -Unique) | Should -Be $script:SdkPackages
    }

    It 'installs the packages that work when another one never does, and names the one that failed' {
        $r = @(Install-AndroidSdkPackageSet -Packages $script:SdkPackages)

        $r.Count | Should -Be 3
        @($r | ForEach-Object Package) | Should -Be @('sdkmanager platforms;android-36', 'sdkmanager build-tools;36.0.0', 'sdkmanager platform-tools')
        @($r | ForEach-Object Status) | Should -Be @('installed', 'installed', 'failed')
        $r[2].Detail | Should -BeLike '*(attempt 4 of 4; attempts 1, 2 and 3 said*'
    }

    It 'retries only the package that failed, four attempts twenty seconds apart' {
        $null = @(Install-AndroidSdkPackageSet -Packages $script:SdkPackages)

        @($global:SdkCalls | Where-Object { $_ -eq 'platforms;android-36' }).Count | Should -Be 1
        @($global:SdkCalls | Where-Object { $_ -eq 'build-tools;36.0.0' }).Count | Should -Be 1
        @($global:SdkCalls | Where-Object { $_ -eq 'platform-tools' }).Count | Should -Be 4
        Should -Invoke Start-Sleep -Times 3 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }
}

Describe 'Install-WslDistribution retries wsl --install' {

    # WindowsSettings.ps1 reads its toggles through WindowsSoftware.ps1, which the top-level BeforeAll
    # has already loaded, so it is dot-sourced here in the order setup.ps1 uses.
    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsSettings.ps1')
    }

    BeforeEach {
        $global:WslExitCodes = [System.Collections.Generic.Queue[int]]::new()
        $global:WslHangs = $false
        Mock Get-Command { [PSCustomObject]@{ Source = 'wsl.exe' } } -ParameterFilter { $Name -contains 'wsl' }
        Mock Get-WslDistributionName { @() }
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Start-Process {
            $code = if ($global:WslExitCodes.Count -gt 0) { $global:WslExitCodes.Dequeue() } else { 0 }
            $process = [PSCustomObject]@{ ExitCode = $code; Id = 1 }
            $process | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($milliseconds) -not $global:WslHangs }
            $process | Add-Member -MemberType ScriptMethod -Name Kill -Value { param($tree) }
            $process
        }
    }

    It 'runs wsl --install once and never waits when it works' {
        $r = @(Install-WslDistribution)

        $r[0].Status | Should -Be 'installed'
        Should -Invoke Start-Process -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'waits and runs wsl --install again after a transient failure' {
        $global:WslExitCodes.Enqueue(1)

        $r = @(Install-WslDistribution)

        $r[0].Status | Should -Be 'installed'
        $r[0].RebootRequired | Should -BeTrue
        Should -Invoke Start-Process -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'names wsl --install when it fails every one of its four attempts' {
        foreach ($attempt in 1..4) { $global:WslExitCodes.Enqueue(1) }

        $r = @(Install-WslDistribution)

        $r[0].Status | Should -Be 'failed'
        $r[0].Package | Should -Be 'Ubuntu'
        $r[0].Detail | Should -BeLike 'wsl --install exited 1.*(attempt 4 of 4; attempts 1, 2 and 3 said*'
        Should -Invoke Start-Process -Times 4 -Exactly
    }

    It 'does not retry a wsl --install that ran out of time' {
        $global:WslHangs = $true

        $r = @(Install-WslDistribution)

        $r[0].Status | Should -Be 'failed'
        $r[0].Detail | Should -BeLike '*still running after 20 minutes*'
        Should -Invoke Start-Process -Times 1 -Exactly
    }
}

Describe 'The Chocolatey bootstrap in the elevated child' {

    It 'runs the install script under the shared retry rule, after the file that defines it is loaded' {
        $body = (Get-Command Install-ChocolateyPackageBatch).Definition

        $dotSource = $body.IndexOf('. $(ConvertTo-PowerShellLiteral -Value $script:WindowsSoftwarePath)')
        $bootstrap = $body.IndexOf("DownloadString('https://community.chocolatey.org/install.ps1')")
        $dotSource | Should -BeGreaterThan -1
        $bootstrap | Should -BeGreaterThan $dotSource -Because 'Invoke-PackageManagerRetry is defined by the file the child dot-sources'
        $body | Should -Match "Invoke-PackageManagerRetry -Package 'Chocolatey'"
    }
}

Describe 'Every network install in the Windows wizard sits inside the shared retry rule' {

    # Read from the syntax tree, so a new download or a new install step that forgets the retry fails
    # here by name. A call that reaches the network must sit, inline, inside a script block handed to
    # Invoke-InstallStepWithRetry or Invoke-PackageManagerRetry. A version manager or sdkmanager call
    # outside one must be a local step, which is named here, so a new network step cannot pass as one.
    BeforeAll {
        $script:LocalSteps = @("@('use', 'lts')", "@('global', `$channel)", "@('-m', 'pipx', 'ensurepath')", "@('--licenses')")
        $script:WizardFiles = @(
            (Join-Path $script:RepoRoot 'setup\setup.ps1')
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'setup\windows') -Filter '*.ps1' | ForEach-Object FullName)
        )

        function global:Test-InsideRetry {
            param([Parameter(Mandatory)] $Node)

            $retryCommands = @('Invoke-InstallStepWithRetry', 'Invoke-PackageManagerRetry')
            $at = $Node.Parent
            while ($at) {
                if ($at -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and
                    $at.Parent -is [System.Management.Automation.Language.CommandAst] -and
                    $retryCommands -contains $at.Parent.GetCommandName()) {
                    return $true
                }
                $at = $at.Parent
            }
            return $false
        }

        $script:Calls = foreach ($file in $script:WizardFiles) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
            if ($errors) { throw "$file does not parse: $($errors[0].Message)" }
            foreach ($call in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                [PSCustomObject]@{ File = Split-Path -Leaf $file; Line = $call.Extent.StartLineNumber; Name = $call.GetCommandName(); Node = $call; Text = $call.Extent.Text }
            }
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:Test-InsideRetry -ErrorAction SilentlyContinue
    }

    It 'finds the downloads and the gallery install it is meant to guard' {
        @($script:Calls | Where-Object { $_.Name -in @('Invoke-WebRequest', 'Install-Module') }).Count | Should -BeGreaterOrEqual 3
    }

    It 'retries every download and every gallery install' {
        $bare = @($script:Calls | Where-Object { $_.Name -in @('Invoke-WebRequest', 'Install-Module') -and -not (Test-InsideRetry -Node $_.Node) } |
            ForEach-Object { "$($_.File):$($_.Line) $($_.Name)" })

        $bare | Should -BeNullOrEmpty
    }

    It 'retries every version manager and sdkmanager step except the named local ones' {
        $bare = foreach ($call in $script:Calls) {
            if ($call.Name -notin @('Invoke-ManagedTool', 'Invoke-AndroidSdkManager')) { continue }
            if (Test-InsideRetry -Node $call.Node) { continue }
            if (@($script:LocalSteps | Where-Object { $call.Text.Contains($_) }).Count -gt 0) { continue }
            "$($call.File):$($call.Line) $($call.Text)"
        }

        @($bare) | Should -BeNullOrEmpty
    }
}

Describe 'docs/manual/windows/install.ps1 follows the same retry rule' {

    # The manual script cannot import the wizard's files, so it carries its own copy of the rule. Its
    # functions are lifted out of its syntax tree, because loading the script would run it.
    BeforeAll {
        $script:ManualScript = Join-Path $script:RepoRoot 'docs\manual\windows\install.ps1'
        $parseErrors = $null
        $script:ManualAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ManualScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "install.ps1 does not parse: $($parseErrors[0].Message)" }
        $wanted = @('Invoke-InstallWithRetry', 'Format-Literal', 'Get-WingetArgument', 'Get-InstallExpression', 'New-ElevatedScript')
        $definitions = @($script:ManualAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in install.ps1 and found $($definitions.Count): $(@($definitions | ForEach-Object Name) -join ', ')"
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }

        # Stand-ins for both managers, defined as text so the same definitions can travel into the
        # child process the elevated step starts. Each records its call and fails the first
        # ManualFailures installs.
        $script:ManagerStubs = @'
$global:ManualCalls = [System.Collections.Generic.List[string]]::new()
function winget { $global:ManualCalls.Add("winget $($args -join ' ')"); if ($args[0] -eq 'source') { $global:LASTEXITCODE = 0; return }; if ($args[0] -eq 'list') { $global:LASTEXITCODE = $(if ($global:ManualInstalled -contains $args[3]) { 0 } else { -1978335212 }); return }; if ($global:ManualFailures -gt 0) { $global:ManualFailures--; $global:LASTEXITCODE = 1; return 'Installer failed' }; $global:LASTEXITCODE = 0; if ($global:ManualSilent -gt 0) { $global:ManualSilent--; return 'Successfully installed' }; $global:ManualInstalled += @($args[3]) }
function choco { $global:ManualCalls.Add("choco $($args -join ' ')"); if ($args[0] -eq 'cache') { $global:LASTEXITCODE = 0; return }; if ($args[0] -eq 'list') { $global:LASTEXITCODE = 0; if ($global:ManualInstalled -contains $args[-1]) { return "$($args[-1])|1.0.0" }; return }; if ($global:ManualFailures -gt 0) { $global:ManualFailures--; $global:LASTEXITCODE = 1; return 'The remote file either does not exist' }; $global:LASTEXITCODE = 0; if ($global:ManualSilent -gt 0) { $global:ManualSilent--; return 'Chocolatey installed 0/0 packages.' }; $global:ManualInstalled += @($args[1]) }
'@
    }

    BeforeEach {
        . ([scriptblock]::Create($script:ManagerStubs))
        $global:ManualFailures = 0
        $global:ManualSilent = 0
        $global:ManualInstalled = @()
        Mock Start-Sleep { $global:ManualCalls.Add("wait $Seconds") }
        Mock Write-Host { }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:winget, Function:\global:choco -ErrorAction SilentlyContinue
    }

    It 'uses the attempt count and the pause of the wizard' {
        $defaults = @{}
        foreach ($p in (Get-Command Invoke-InstallWithRetry).ScriptBlock.Ast.Body.ParamBlock.Parameters) {
            if ($p.DefaultValue) { $defaults[$p.Name.VariablePath.UserPath] = $p.DefaultValue.Extent.Text }
        }
        $defaults['Retries'] | Should -Be ([string]$script:PackageRetryCount)
        $defaults['DelaySeconds'] | Should -Be ([string]$script:PackageRetryDelaySeconds)
    }

    It 'installs a winget package once, with no wait and no refresh, when it works' {
        $code = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'Git.Git'; Scope = 'machine' })))

        $code | Should -Be 0
        @($global:ManualCalls) | Should -Be @("winget install --exact --id Git.Git --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity --scope machine", 'winget list --exact --id Git.Git --accept-source-agreements')
    }

    It 'tells winget the installer type a package names, as the wizard does, and none for a package that names none' {
        $code = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'Bitwarden.Bitwarden'; Scope = 'machine'; InstallerType = 'nullsoft' })))

        $code | Should -Be 0
        $global:ManualCalls[0] | Should -Be 'winget install --exact --id Bitwarden.Bitwarden --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity --scope machine --installer-type nullsoft'
        @(Get-WingetArgument @{ Manager = 'winget'; Id = 'Postman.Postman'; Scope = 'user' }) | Should -Not -Contain '--installer-type'
    }

    It 'waits, updates the package source, then installs a winget package again after a failure' {
        $global:ManualFailures = 1

        $code = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = '9WZDNCRFJ3TJ'; Source = 'msstore' })))

        $code | Should -Be 0
        @($global:ManualCalls | ForEach-Object { ($_ -split ' ')[0..1] -join ' ' }) | Should -Be @('winget install', 'wait 20', 'winget source', 'winget install', 'winget list')
        $global:ManualCalls[2] | Should -Be 'winget source update --name msstore --disable-interactivity'
    }

    It 'empties the Chocolatey HTTP cache before a Chocolatey retry' {
        $global:ManualFailures = 1

        $code = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'choco'; Id = 'maven' })))

        $code | Should -Be 0
        @($global:ManualCalls) | Should -Be @('choco install maven -y --no-progress', 'wait 20', 'choco cache remove -y', 'choco install maven -y --no-progress', 'choco list --limit-output --exact maven')
    }

    It 'retries a Chocolatey package that exits 0 without being installed, and fails it when that never changes' {
        $global:ManualSilent = 1

        $retried = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'choco'; Id = 'hwinfo.install' })))

        $retried | Should -Be 0
        @($global:ManualCalls) | Should -Be @('choco install hwinfo.install -y --no-progress', 'choco list --limit-output --exact hwinfo.install', 'wait 20', 'choco cache remove -y', 'choco install hwinfo.install -y --no-progress', 'choco list --limit-output --exact hwinfo.install')

        $global:ManualSilent = 99
        $never = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'choco'; Id = 'dart-sdk' })))

        $never | Should -Be 1
        @($global:ManualCalls | Where-Object { $_ -eq 'choco install dart-sdk -y --no-progress' }).Count | Should -Be 4
    }

    It 'counts a winget package winget cannot list as installed when its VerifyPath exists, and fails it when the path is missing' {
        $global:ManualSilent = 99
        $onDisk = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'Tor Browser') -Force

        $found = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'TorProject.TorBrowser'; Scope = 'user'; VerifyPath = $onDisk.FullName })))

        $found | Should -Be 0
        @($global:ManualCalls | Where-Object { $_ -like 'winget install *' }).Count | Should -Be 1

        $missing = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'Example.MachineWide'; Scope = 'machine'; VerifyPath = (Join-Path $TestDrive 'Never Created') })))

        $missing | Should -Be 1
        @($global:ManualCalls | Where-Object { $_ -like 'winget install *Example.MachineWide*' }).Count | Should -Be 4
    }

    It 'fails a winget package with a VerifyPath that winget lists while the path never appears, as KiCad 10 beside the Chocolatey KiCad 9' {
        $global:ManualSilent = 99
        $global:ManualInstalled = @('KiCad.KiCad')
        $verifyPath = Join-Path $TestDrive 'KiCad/10.0/bin/kicad.exe'
        $absent = "*$([WildcardPattern]::Escape($verifyPath)) does not exist, so KiCad.KiCad is not installed*"

        $code = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'KiCad.KiCad'; Scope = 'machine'; InstallerType = 'nullsoft'; VerifyPath = $verifyPath })))

        $code | Should -Be 1
        @($global:ManualCalls | Where-Object { $_ -like 'winget install *KiCad.KiCad*' }).Count | Should -Be 4
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like $absent }
    }

    It 'fails a winget package with a VerifyPath when winget answers already installed and the path does not exist' {
        function winget { $global:ManualCalls.Add("winget $($args -join ' ')"); $global:LASTEXITCODE = -1978335189 }

        $code = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'KiCad.KiCad'; Scope = 'machine'; InstallerType = 'nullsoft'; VerifyPath = (Join-Path $TestDrive 'KiCad/10.0/bin/kicad.exe') })))

        $code | Should -Be 1
        @($global:ManualCalls | Where-Object { $_ -like 'winget install *' }).Count | Should -Be 4
    }

    It 'retries a winget package that exits 0 without being installed, and fails it when that never changes' {
        $global:ManualSilent = 1

        $retried = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'SlackTechnologies.Slack'; Scope = 'user' })))

        $retried | Should -Be 0
        @($global:ManualCalls | Where-Object { $_ -like 'winget list *' }) | Should -Be @('winget list --exact --id SlackTechnologies.Slack --accept-source-agreements', 'winget list --exact --id SlackTechnologies.Slack --accept-source-agreements')
        @($global:ManualCalls | Where-Object { $_ -like 'winget install *' }).Count | Should -Be 2

        $global:ManualSilent = 99
        $never = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = '9P6RC76MSMMJ'; Source = 'msstore' })))

        $never | Should -Be 1
        @($global:ManualCalls | Where-Object { $_ -like 'winget install --exact --id 9P6RC76MSMMJ *' }).Count | Should -Be 4
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*winget exited 0 and does not list the package as installed*' }
    }

    It 'names a package that fails every one of its four attempts and returns its exit code' {
        $global:ManualFailures = 99

        $code = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'Git.Git' })))

        $code | Should -Be 1
        @($global:ManualCalls | Where-Object { $_ -like 'winget install *' }).Count | Should -Be 4
        @($global:ManualCalls | Where-Object { $_ -like 'winget source *' }).Count | Should -Be 3
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*Git.Git failed all 4 attempts*' }
    }

    It 'treats winget answering already installed as success, without a retry' {
        function winget { $global:ManualCalls.Add("winget $($args -join ' ')"); $global:LASTEXITCODE = -1978335189 }

        $code = & ([scriptblock]::Create((Get-InstallExpression @{ Manager = 'winget'; Id = 'Git.Git' })))

        $code | Should -Be 0
        $global:ManualCalls.Count | Should -Be 1
    }

    It 'carries the retry into the elevated window, which counts a package that failed every attempt' {
        $pwsh = (Get-Process -Id $PID).Path
        $lines = @(
            $script:ManagerStubs
            'function Start-Sleep { param($Seconds) }'
            '$global:ManualFailures = 1'
            "if (($(Get-InstallExpression @{ Manager = 'choco'; Id = 'maven' })) -ne 0) { `$failed++ }"
            '$global:ManualFailures = 99'
            "if (($(Get-InstallExpression @{ Manager = 'choco'; Id = 'gradle' })) -ne 0) { `$failed++ }"
        )
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((New-ElevatedScript -Lines $lines)))

        $out = & $pwsh -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1

        $LASTEXITCODE | Should -Be 1 -Because "maven succeeds on its retry and gradle fails all four attempts: $($out -join ' ')"
        "$out" | Should -BeLike '*gradle failed all 4 attempts*'
    }

    Context 'a Chocolatey package with a Version, KiCad 9' {

        # Chocolatey's answers for kicad alone: the version it holds, and the version its pin holds.
        BeforeEach {
            function choco {
                $global:ManualCalls.Add("choco $($args -join ' ')")
                $global:LASTEXITCODE = 0
                if ($args[0] -eq 'list') { if ($global:ManualHeld) { return "kicad|$($global:ManualHeld)" }; return }
                if ($args[0] -eq 'pin' -and $args[1] -eq 'list') { if ($global:ManualPin) { return @('Chocolatey v2.4.3', "kicad|$($global:ManualPin)") }; return }
                if ($args[0] -eq 'pin') { $global:ManualPin = $args[3] -replace '^--version=', ''; return }
                if ($args[0] -eq 'cache') { return }
                $global:ManualHeld = $args[3]
                if ($args -contains '--pin') { $global:ManualPin = $args[3] }
            }
            $global:ManualHeld = ''
            $global:ManualPin = ''
            $script:KiCad9 = @{ Manager = 'choco'; Id = 'kicad'; Version = '9.0.8'; VerifyPath = (New-Item -ItemType File -Path (Join-Path $TestDrive 'KiCad/9.0/bin/kicad.exe') -Force).FullName }
        }

        It 'installs the version with --version and --pin, then finds the pin and the path' {
            $code = & ([scriptblock]::Create((Get-InstallExpression $script:KiCad9)))

            $code | Should -Be 0
            @($global:ManualCalls) | Should -Be @('choco list --limit-output --exact kicad'
                                                  'choco install kicad --version 9.0.8 --pin -y --no-progress'
                                                  'choco list --limit-output --exact kicad'
                                                  'choco pin list --limit-output'
                                                  'choco pin list --limit-output')
        }

        It 'pins a copy already at the version that lacks the pin, and installs nothing' {
            $global:ManualHeld = '9.0.8'

            $code = & ([scriptblock]::Create((Get-InstallExpression $script:KiCad9)))

            $code | Should -Be 0
            @($global:ManualCalls) | Should -Contain 'choco pin add --name=kicad --version=9.0.8'
            @($global:ManualCalls | Where-Object { $_ -like 'choco install *' }).Count | Should -Be 0
        }

        It 'leaves another version as it is, installs and pins nothing, and fails' {
            $global:ManualHeld = '9.0.7'

            $code = & ([scriptblock]::Create((Get-InstallExpression $script:KiCad9)))

            $code | Should -Be 1
            @($global:ManualCalls) | Should -Be @('choco list --limit-output --exact kicad')
            Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*Chocolatey holds another version of kicad, left as it is*choco pin remove --name=kicad*' }
        }

        It 'fails when the VerifyPath is missing after the install' {
            $script:KiCad9.VerifyPath = Join-Path $TestDrive 'nowhere/kicad.exe'

            $code = & ([scriptblock]::Create((Get-InstallExpression $script:KiCad9)))

            $code | Should -Be 1
            Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*kicad is installed, and *nowhere*kicad.exe does not exist. To install it again: choco install kicad --version 9.0.8 --force -y, then run this script again' }
        }
    }

    It 'sends every install in the script through the retry' {
        $text = Get-Content -LiteralPath $script:ManualScript -Raw
        $text | Should -Not -Match '(?m)^\s*& winget @arguments' -Because 'the plain winget loop must go through Get-InstallExpression'
        $text | Should -Not -Match 'choco install \$\(' -Because 'the Chocolatey lines must go through Get-InstallExpression'
        $text | Should -Match "Invoke-InstallWithRetry -Package 'Chocolatey'" -Because 'the Chocolatey bootstrap is a download as well'
    }
}

Describe 'Resolve-WindowsRunScope in setup.ps1, which decides what a run is for' {

    # Lifted out of the syntax tree for the reason the Install-ConsoleGuiTools tests give: setup.ps1 runs
    # Invoke-Main when it is loaded. The Windows half of ih_picked_apps_run, docs/regression_ledger.md 10.310.
    BeforeAll {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }
        $wanted = @('Resolve-WindowsRunScope')
        $definitions = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in setup.ps1 and found $($definitions.Count)."
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        $script:Dependent = @('install_android_sdk', 'install_java')
    }

    It 'calls -Software none with a key left on a picked-apps run of that key, without the environment variables' {
        $scope = Resolve-WindowsRunScope -Baseline 'none' -ToggleOverride @{ install_kicad9 = $true; install_chrome = $false; setup_wsl = $false } `
            -EnvironmentDependentKey $script:Dependent

        $scope.PickedAppsRun | Should -BeTrue
        @($scope.PickedKeys) | Should -Be @('install_kicad9')
        $scope.DevEnvironmentRun | Should -BeFalse
    }

    It 'keeps the environment variables in a picked-apps run that picks an app which needs them' {
        $scope = Resolve-WindowsRunScope -Baseline 'none' -ToggleOverride @{ install_kicad9 = $true; install_android_sdk = $true } `
            -EnvironmentDependentKey $script:Dependent

        $scope.PickedAppsRun | Should -BeTrue
        @($scope.PickedKeys) | Should -Be @('install_android_sdk', 'install_kicad9')
        $scope.DevEnvironmentRun | Should -BeTrue
    }

    It 'calls -Software none with every key off, a key enabled and disabled at once included, a full run' {
        $scope = Resolve-WindowsRunScope -Baseline 'none' -ToggleOverride @{ install_kicad9 = $false; install_chrome = $false } `
            -EnvironmentDependentKey $script:Dependent

        $scope.PickedAppsRun | Should -BeFalse
        @($scope.PickedKeys).Count | Should -Be 0
        $scope.DevEnvironmentRun | Should -BeTrue
    }

    It 'calls -Software <Baseline> with -EnableKey a full run' -ForEach @(@{ Baseline = 'defaults' }, @{ Baseline = 'all' }) {
        $scope = Resolve-WindowsRunScope -Baseline $Baseline -ToggleOverride @{ install_kicad9 = $true } -EnvironmentDependentKey $script:Dependent

        $scope.PickedAppsRun | Should -BeFalse
        $scope.DevEnvironmentRun | Should -BeTrue
    }

    It 'calls a run with no selection option at all, the interactive checklist included, a full run' {
        $scope = Resolve-WindowsRunScope -Baseline '' -ToggleOverride $null -EnvironmentDependentKey $script:Dependent

        $scope.PickedAppsRun | Should -BeFalse
        $scope.DevEnvironmentRun | Should -BeTrue
    }
}

Describe 'Get-WindowsGroupVarList' {

    It 'reads env_variables_dependent_toggles out of group_vars/all.yaml' {
        $list = @(Get-WindowsGroupVarList -AllVarsPath (Join-Path $script:AnsibleDir 'group_vars\all.yaml') -Name 'env_variables_dependent_toggles')

        $list | Should -Contain 'install_android_sdk'
        $list | Should -Contain 'install_java'
        $list.Count | Should -BeGreaterOrEqual 3
    }

    It 'reads every item up to the next key, and a comment beside an item does not change it' {
        $vars = Join-Path $TestDrive 'lists.yaml'
        @('---', 'first_list:', '  - install_a  # the reason', '', '  - install_b', 'next_key: true', '  - install_not_mine') |
            Set-Content -LiteralPath $vars

        @(Get-WindowsGroupVarList -AllVarsPath $vars -Name 'first_list') | Should -Be @('install_a', 'install_b')
    }

    It 'throws when the file names no such list, or a list with no item' {
        $vars = Join-Path $TestDrive 'empty.yaml'
        @('---', 'empty_list:', 'next_key: true') | Set-Content -LiteralPath $vars

        { Get-WindowsGroupVarList -AllVarsPath $vars -Name 'absent_list' } | Should -Throw -ExpectedMessage '*absent_list*'
        { Get-WindowsGroupVarList -AllVarsPath $vars -Name 'empty_list' } | Should -Throw -ExpectedMessage '*empty_list*'
    }
}

Describe 'A picked-apps run of setup.ps1 runs only the steps a picked key asks for' {

    # Read from the syntax tree of Invoke-Main and Invoke-WindowsRun, the main path of a run. A step is a
    # call of a function the wizard defines whose verb can change something. It passes when it takes
    # -OnlyKeys and -ToggleOverride, so it does only what the selection names, when an if around it reads
    # $script:RunScope, or when it is named below with the reason it changes nothing on the machine.
    # The Windows half of e2e/tier1/picked_apps_scope.sh, docs/regression_ledger.md 10.310.
    BeforeAll {
        $script:ReadOnlyVerbs = @('Assert', 'Format', 'Get', 'Read', 'Resolve', 'Show', 'Split', 'Test', 'Write')
        $script:AllowedSteps = @{
            'Set-Theme'                       = 'console colours only'
            'Invoke-WindowsSystemUpgrade'     = 'every run upgrades the installed packages, owner decision 43, and only -SkipSystemUpgrade turns it off'
            'Start-WindowsConfigChangeRecord' = 'starts the in-memory record of what the run changes'
            'Initialize-Winget'               = 'installs winget only when it is missing, before the upgrade every run makes, owner decision 51.1'
            'Install-ConsoleGuiTools'        = 'the interactive picker only, and -Software makes a run non-interactive'
            'Invoke-WindowsRun'               = 'the run itself, whose own steps are judged here one by one'
            'Invoke-AndShowVerification'      = 'reads what landed and writes only the run''s own log, installation_verify.log'
        }

        $wizardFiles = @(
            (Join-Path $script:RepoRoot 'setup\setup.ps1')
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'setup\windows') -Filter '*.ps1' | ForEach-Object FullName)
        )
        $defined = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $script:SetupAst = $null
        foreach ($file in $wizardFiles) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
            if ($errors) { throw "$file does not parse: $($errors[0].Message)" }
            if ((Split-Path -Leaf $file) -eq 'setup.ps1') { $script:SetupAst = $ast }
            foreach ($definition in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                $null = $defined.Add($definition.Name)
            }
        }

        $script:MainPath = @($script:SetupAst.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Invoke-Main', 'Invoke-WindowsRun')
        }, $true))

        $script:Steps = foreach ($function in $script:MainPath) {
            foreach ($call in $function.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $name = $call.GetCommandName()
                if (-not $name -or -not $defined.Contains($name)) { continue }
                if (($name -split '-')[0] -in $script:ReadOnlyVerbs) { continue }
                [PSCustomObject]@{ Function = $function.Name; Name = $name; Line = $call.Extent.StartLineNumber; Node = $call; Text = $call.Extent.Text }
            }
        }

        function global:Test-ReadsRunScope {
            param([Parameter(Mandatory)] $Node)

            $at = $Node.Parent
            while ($at) {
                if ($at -is [System.Management.Automation.Language.IfStatementAst]) {
                    foreach ($clause in $at.Clauses) {
                        if ($clause.Item1.Extent.Text -match '\$script:RunScope\.') { return $true }
                    }
                }
                $at = $at.Parent
            }
            return $false
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:Test-ReadsRunScope -ErrorAction SilentlyContinue
    }

    It 'reads both functions of the main path and finds the steps that run whatever is picked' {
        $script:MainPath.Count | Should -Be 2
        $names = @($script:Steps.Name)
        foreach ($name in @('Invoke-WindowsSystemUpgrade', 'Clear-WindowsCacheAndShow', 'Invoke-AndShowDevEnvironment', 'Invoke-AndShowWslAnsible', 'Invoke-WindowsSoftwareInstall')) {
            $names | Should -Contain $name
        }
    }

    It 'runs no step in a picked-apps run that no picked key asks for' {
        $loose = @($script:Steps | Where-Object {
            -not $script:AllowedSteps.ContainsKey($_.Name) -and
            -not ($_.Text -match '-OnlyKeys\b' -and $_.Text -match '-ToggleOverride\b') -and
            -not (Test-ReadsRunScope -Node $_.Node)
        } | ForEach-Object { "$($_.Function) line $($_.Line): $($_.Name)" })

        $loose | Should -BeNullOrEmpty
    }

    It 'names only steps the main path still calls' {
        foreach ($name in $script:AllowedSteps.Keys) {
            @($script:Steps.Name) | Should -Contain $name
        }
    }

    It 'upgrades the installed packages in a picked-apps run too, owner decision 43, docs/regression_ledger.md 10.320' {
        $upgrade = @($script:Steps | Where-Object Name -eq 'Invoke-WindowsSystemUpgrade')
        $upgrade.Count | Should -Be 1
        $upgrade[0].Function | Should -Be 'Invoke-Main'
        Test-ReadsRunScope -Node $upgrade[0].Node | Should -BeFalse
    }

    It 'decides the scope once, in Invoke-Main, from -Software, the selection and env_variables_dependent_toggles' {
        $assignments = @($script:SetupAst.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:RunScope'
        }, $true))

        $assignments.Count | Should -Be 1
        $text = $assignments[0].Right.Extent.Text
        $text | Should -Match 'Resolve-WindowsRunScope'
        $text | Should -Match '-Baseline \$Software\b'
        $text | Should -Match '-ToggleOverride \$toggleOverride\b'
        $text | Should -Match "Get-WindowsGroupVarList .*-Name 'env_variables_dependent_toggles'"
        $owner = $assignments[0].Parent
        while ($owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
        $owner.Name | Should -Be 'Invoke-Main'
    }

    It 'narrows every phase to the picked keys in a picked-apps run' {
        $narrowing = @($script:SetupAst.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $n.Left.Extent.Text -eq '$selectedSoftwareKeys' -and
            $n.Right.Extent.Text -match 'Resolve-PickedSelection -PickedKeys \$script:RunScope\.PickedKeys\b'
        }, $true))

        $narrowing.Count | Should -Be 1
        Test-ReadsRunScope -Node $narrowing[0] | Should -BeTrue
    }
}

Describe 'WindowsConfigBackup.ps1, the backup and record of what the wizard changes' {

    # docs/regression_ledger.md 10.311. WindowsConfigBackup.ps1 is loaded by the BeforeAll at the top.
    BeforeEach {
        Remove-Item -LiteralPath (Join-Path $TestDrive 'backup') -Recurse -Force -ErrorAction SilentlyContinue
        $script:Run = Start-WindowsConfigChangeRecord -BackupRoot (Join-Path $TestDrive 'backup') -Started ([datetime]::new(2026, 11, 13, 5, 59, 34, [DateTimeKind]::Utc))
        $script:Config = Join-Path $TestDrive 'settings.ini'
        Remove-Item -LiteralPath $script:Config -Force -ErrorAction SilentlyContinue
    }

    It 'names the backup folder after the run timestamp in UTC, the shape the Linux backup uses, docs/regression_ledger.md 10.337' {
        $script:Run.BackupFolder | Should -Be (Join-Path (Join-Path $TestDrive 'backup') '2026-11-13T05-59-34Z')
    }

    It 'turns a local start time into UTC for the name' {
        $local = [datetime]::new(2026, 11, 13, 17, 40, 37, [DateTimeKind]::Utc).ToLocalTime()

        $run = Start-WindowsConfigChangeRecord -BackupRoot 'B' -Started $local

        Split-Path -Leaf $run.BackupFolder | Should -BeExactly '2026-11-13T17-40-37Z'
    }

    It 'refuses a backup folder that exists already, so two runs never share one, docs/regression_ledger.md 10.337' {
        $started = [datetime]::new(2026, 11, 13, 17, 40, 37, [DateTimeKind]::Utc)
        $taken = Join-Path (Join-Path $TestDrive 'backup') '2026-11-13T17-40-37Z'
        $null = New-Item -ItemType Directory -Path $taken -Force

        { Start-WindowsConfigChangeRecord -BackupRoot (Join-Path $TestDrive 'backup') -Started $started } |
            Should -Throw -ExpectedMessage "*$([WildcardPattern]::Escape($taken)) exists already*"
    }

    It 'names the backup folder with the Gregorian date whatever the culture, docs/regression_ledger.md 10.330' {
        $saved = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::new('th-TH')
            $run = Start-WindowsConfigChangeRecord -BackupRoot 'B' -Started ([datetime]::new(2026, 11, 13, 5, 59, 34, [DateTimeKind]::Utc))
        } finally {
            [System.Globalization.CultureInfo]::CurrentCulture = $saved
        }

        Split-Path -Leaf $run.BackupFolder | Should -BeExactly '2026-11-13T05-59-34Z'
    }

    It 'treats two spellings of one path as one file, with one copy and one record, docs/regression_ledger.md 10.331' {
        Set-Content -LiteralPath $script:Config -Value 'before'
        $sub = Join-Path $TestDrive 'sub'
        $null = New-Item -ItemType Directory -Path $sub -Force
        $roundabout = Join-Path (Join-Path $sub '..') 'settings.ini'

        Invoke-WindowsConfigFileWrite -Path $roundabout -Write { Set-Content -LiteralPath $script:Config -Value 'one' }
        Invoke-WindowsConfigFileWrite -Path $script:Config -Write { Set-Content -LiteralPath $script:Config -Value 'two' }

        @($script:Run.Files).Count | Should -Be 1
        $script:Run.Files[0].Path | Should -Be ([System.IO.Path]::GetFullPath($script:Config))
        Get-Content -LiteralPath $script:Run.Files[0].Backup | Should -Be 'before'
    }

    It 'hands the write the full path and its argument, docs/regression_ledger.md 10.332' {
        $answer = Invoke-WindowsConfigFileWrite -Path $script:Config -Argument 'extra' -Write { param($Target, $Argument) "$Target|$Argument" }

        $answer | Should -BeExactly "$([System.IO.Path]::GetFullPath($script:Config))|extra"
    }

    It 'records a file the write created before it threw, and passes the exception on' {
        { Invoke-WindowsConfigFileWrite -Path $script:Config -Write { Set-Content -LiteralPath $script:Config -Value 'half'; throw 'the write broke' } } |
            Should -Throw -ExpectedMessage 'the write broke'

        @($script:Run.Files).Count | Should -Be 1
        $script:Run.Files[0].Action | Should -Be 'created'
    }

    It 'hands the read and the write of a registry value their argument, docs/regression_ledger.md 10.332' {
        $global:FakeRegistryValue = 'old'

        Invoke-WindowsRegistryChange -Location 'HKCU\Environment' -Name 'JAVA_HOME' -Argument @{ Value = 'new' } `
            -Read { param($Change) "$global:FakeRegistryValue" } -Write { param($Change) $global:FakeRegistryValue = $Change.Value }

        $script:Run.Registry[0].After | Should -BeExactly 'new'
    }

    It 'keeps a value that was not set apart from an empty one, docs/regression_ledger.md 10.333' {
        $global:FakeRegistryValue = $null

        Invoke-WindowsRegistryChange -Location 'HKCU\Environment' -Name 'EMPTY' -Read { $global:FakeRegistryValue } -Write { $global:FakeRegistryValue = '' }

        @($script:Run.Registry).Count | Should -Be 1
        $null -eq $script:Run.Registry[0].Before | Should -BeTrue
        $script:Run.Registry[0].After | Should -BeOfType [string]
        $script:Run.Registry[0].After | Should -BeExactly ''
    }

    It 'maps a path into the backup folder without the drive colon' {
        Get-WindowsConfigBackupPath -BackupFolder 'B' -Path 'C:\Users\me\.gitconfig' | Should -Be (Join-Path 'B' 'C\Users\me\.gitconfig')
    }

    It 'copies a file that exists before its first change, and the copy holds what the file held' {
        Set-Content -LiteralPath $script:Config -Value 'before'
        $backup = Get-WindowsConfigBackupPath -BackupFolder $script:Run.BackupFolder -Path $script:Config

        Invoke-WindowsConfigFileWrite -Path $script:Config -Write { Set-Content -LiteralPath $script:Config -Value 'after' }

        Get-Content -LiteralPath $backup | Should -Be 'before'
        Get-Content -LiteralPath $script:Config | Should -Be 'after'
        @($script:Run.Files).Count | Should -Be 1
        $script:Run.Files[0].Action | Should -Be 'changed'
        $script:Run.Files[0].Backup | Should -Be $backup
    }

    It 'records a file the write creates, and copies nothing' {
        Invoke-WindowsConfigFileWrite -Path $script:Config -Write { Set-Content -LiteralPath $script:Config -Value 'new' }

        $script:Run.Files[0].Action | Should -Be 'created'
        $script:Run.Files[0].Backup | Should -Be ''
        Test-Path -LiteralPath $script:Run.BackupFolder | Should -BeFalse
    }

    It 'copies a file only before its first change in a run' {
        Set-Content -LiteralPath $script:Config -Value 'before'

        Invoke-WindowsConfigFileWrite -Path $script:Config -Write { Set-Content -LiteralPath $script:Config -Value 'one' }
        Invoke-WindowsConfigFileWrite -Path $script:Config -Write { Set-Content -LiteralPath $script:Config -Value 'two' }

        Get-Content -LiteralPath $script:Run.Files[0].Backup | Should -Be 'before'
        @($script:Run.Files).Count | Should -Be 1
    }

    It 'changes nothing and records nothing when the copy cannot be made' {
        Set-Content -LiteralPath $script:Config -Value 'before'
        $blocker = Join-Path $TestDrive 'blocker'
        Set-Content -LiteralPath $blocker -Value 'a file where the backup folder has to go'
        $null = Start-WindowsConfigChangeRecord -BackupRoot $blocker

        { Invoke-WindowsConfigFileWrite -Path $script:Config -Write { Set-Content -LiteralPath $script:Config -Value 'after' } } | Should -Throw

        Get-Content -LiteralPath $script:Config | Should -Be 'before'
        @((Get-WindowsConfigChangeRecord).Files).Count | Should -Be 0
    }

    It 'hands back what the write returned' {
        Invoke-WindowsConfigFileWrite -Path $script:Config -Write { 'answer' } | Should -Be 'answer'
    }

    It 'records a registry value the write changed, with what it held before' {
        $global:FakeRegistryValue = 'old'

        Invoke-WindowsRegistryChange -Location 'HKCU\Environment' -Name 'JAVA_HOME' -Read { $global:FakeRegistryValue } -Write { $global:FakeRegistryValue = 'new' }

        @($script:Run.Registry).Count | Should -Be 1
        $script:Run.Registry[0].Location | Should -Be 'HKCU\Environment'
        $script:Run.Registry[0].Name | Should -Be 'JAVA_HOME'
        $script:Run.Registry[0].Before | Should -Be 'old'
        $script:Run.Registry[0].After | Should -Be 'new'
    }

    It 'records nothing for a registry value the write left as it was' {
        $global:FakeRegistryValue = 'same'

        Invoke-WindowsRegistryChange -Location 'HKCU\Environment' -Name 'PATH' -Read { $global:FakeRegistryValue } -Write { $global:FakeRegistryValue = 'same' }

        @($script:Run.Registry).Count | Should -Be 0
    }

    It 'keeps one entry, with the value from before the first change, for a value changed twice' {
        $global:FakeRegistryValue = 'old'

        Invoke-WindowsRegistryChange -Location 'HKCU\Environment' -Name 'PATH' -Read { $global:FakeRegistryValue } -Write { $global:FakeRegistryValue = 'a' }
        Invoke-WindowsRegistryChange -Location 'HKCU\Environment' -Name 'PATH' -Read { $global:FakeRegistryValue } -Write { $global:FakeRegistryValue = 'b' }

        @($script:Run.Registry).Count | Should -Be 1
        $script:Run.Registry[0].Before | Should -Be 'old'
        $script:Run.Registry[0].After | Should -Be 'b'
    }

    AfterAll {
        Remove-Variable -Name FakeRegistryValue -Scope Global -ErrorAction SilentlyContinue
    }
}

Describe 'The user environment keeps what HKCU\Environment holds, %VAR% and the value kind' {

    # docs/regression_ledger.md 10.323. The key is a fake, because the real one is the registry of the
    # machine running the suite. Like the real key, the fake expands an ExpandString value unless it is
    # asked not to, so a reader that forgets DoNotExpandEnvironmentNames sees the expanded text here too.
    BeforeAll {
        $script:SavedProfile = $env:USERPROFILE
        $env:USERPROFILE = 'C:\Users\fake'

        function global:New-FakeEnvironmentKey {
            param([hashtable] $Values = @{}, [hashtable] $Kinds = @{})
            $key = [PSCustomObject]@{ Values = $Values; Kinds = $Kinds; Writes = 0 }
            $key | Add-Member -MemberType ScriptMethod -Name GetValue -Value {
                param($Name, $Default, $Options)
                if (-not $this.Values.ContainsKey($Name)) { return $Default }
                if ("$($this.Kinds[$Name])" -eq 'ExpandString' -and "$Options" -ne 'DoNotExpandEnvironmentNames') {
                    return [Environment]::ExpandEnvironmentVariables($this.Values[$Name])
                }
                return $this.Values[$Name]
            }
            $key | Add-Member -MemberType ScriptMethod -Name GetValueKind -Value {
                param($Name)
                if (-not $this.Values.ContainsKey($Name)) { throw [System.IO.IOException]::new("no value named $Name") }
                return $this.Kinds[$Name]
            }
            $key | Add-Member -MemberType ScriptMethod -Name SetValue -Value {
                param($Name, $Value, $Kind)
                $this.Values[$Name] = $Value
                $this.Kinds[$Name] = "$Kind"
                $this.Writes++
            }
            $key | Add-Member -MemberType ScriptMethod -Name Dispose -Value { }
            return $key
        }
    }

    AfterAll {
        $env:USERPROFILE = $script:SavedProfile
        Remove-Item -LiteralPath Function:\global:New-FakeEnvironmentKey -ErrorAction SilentlyContinue
        Remove-Variable -Name FakeEnvironmentKey, Broadcasts -Scope Global -ErrorAction SilentlyContinue
    }

    BeforeEach {
        Remove-Item -LiteralPath (Join-Path $TestDrive 'backup') -Recurse -Force -ErrorAction SilentlyContinue
        $script:Run = Start-WindowsConfigChangeRecord -BackupRoot (Join-Path $TestDrive 'backup')
        $global:FakeEnvironmentKey = New-FakeEnvironmentKey -Values @{ PATH = '%USERPROFILE%\bin;%NVM_HOME%'; JAVA_HOME = 'C:\old' } `
            -Kinds @{ PATH = 'ExpandString'; JAVA_HOME = 'String' }
        $global:Broadcasts = 0
        Mock Open-WindowsUserEnvironmentKey { $global:FakeEnvironmentKey }
        Mock Send-WindowsEnvironmentChange { $global:Broadcasts++ }
    }

    It 'reads a variable as the registry holds it, %VAR% left in, with its kind' {
        $read = Get-WindowsUserEnvironmentValue -Name 'PATH'

        $read.Value | Should -BeExactly '%USERPROFILE%\bin;%NVM_HOME%'
        $read.Kind | Should -Be 'ExpandString'
    }

    It 'answers no value and no kind for a variable that is not set' {
        $read = Get-WindowsUserEnvironmentValue -Name 'NOT_SET'

        $null -eq $read.Value | Should -BeTrue
        $null -eq $read.Kind | Should -BeTrue
    }

    It 'writes PATH back as ExpandString with %VAR% kept, records the value as it was held, and tells Windows' {
        Set-WindowsUserEnvironmentVariable -Name 'PATH' -Value '%USERPROFILE%\bin;%NVM_HOME%;C:\tools'

        $global:FakeEnvironmentKey.Values['PATH'] | Should -BeExactly '%USERPROFILE%\bin;%NVM_HOME%;C:\tools'
        $global:FakeEnvironmentKey.Kinds['PATH'] | Should -Be 'ExpandString'
        $script:Run.Registry[0].Before | Should -BeExactly '%USERPROFILE%\bin;%NVM_HOME%'
        $script:Run.Registry[0].After | Should -BeExactly '%USERPROFILE%\bin;%NVM_HOME%;C:\tools'
        $global:Broadcasts | Should -Be 1
    }

    It 'keeps a String a String, and writes a new value as ExpandString only when it names a variable' {
        Set-WindowsUserEnvironmentVariable -Name 'JAVA_HOME' -Value 'C:\new'
        Set-WindowsUserEnvironmentVariable -Name 'PLAIN' -Value 'C:\plain'
        Set-WindowsUserEnvironmentVariable -Name 'NAMES_ONE' -Value '%USERPROFILE%\x'

        $global:FakeEnvironmentKey.Kinds['JAVA_HOME'] | Should -Be 'String'
        $global:FakeEnvironmentKey.Kinds['PLAIN'] | Should -Be 'String'
        $global:FakeEnvironmentKey.Kinds['NAMES_ONE'] | Should -Be 'ExpandString'
        $null -eq ($script:Run.Registry | Where-Object Name -eq 'PLAIN').Before | Should -BeTrue
    }

    It 'adds a PATH entry by comparing expanded and appending to the text as held' {
        $added = Add-WindowsUserPathEntry -Directory @('C:\Users\fake\bin\', 'C:\tools')

        @($added.Missing) | Should -Be @('C:\tools')
        $added.Written | Should -BeTrue
        $global:FakeEnvironmentKey.Values['PATH'] | Should -BeExactly '%USERPROFILE%\bin;%NVM_HOME%;C:\tools'
        $global:FakeEnvironmentKey.Kinds['PATH'] | Should -Be 'ExpandString'
    }

    It 'writes nothing when every directory is on PATH already' {
        $added = Add-WindowsUserPathEntry -Directory @('c:\users\fake\BIN')

        @($added.Missing).Count | Should -Be 0
        $added.Written | Should -BeFalse
        $global:FakeEnvironmentKey.Writes | Should -Be 0
        $global:Broadcasts | Should -Be 0
    }

    It 'writes nothing under -WhatIf, and still names what it would add' {
        $added = Add-WindowsUserPathEntry -Directory @('C:\tools') -WhatIf

        @($added.Missing) | Should -Be @('C:\tools')
        $added.Written | Should -BeFalse
        $global:FakeEnvironmentKey.Writes | Should -Be 0
    }
}

Describe 'Set-WindowsDevEnvironment writes only what the picked apps own in a picked-apps run' {

    # Owner decision 42, docs/regression_ledger.md 10.321, and owner decision 49: a full run writes an
    # app's variable only when a toggle that owns it is on. The writer is mocked, because a user
    # environment variable is the registry of the machine running the suite.
    BeforeAll {
        $script:SavedProfile = $env:USERPROFILE
        $script:SavedSdkRoot = $script:AndroidSdkRoot
        $env:USERPROFILE = Join-Path $TestDrive 'profile'
        $script:AndroidSdkRoot = Join-Path $TestDrive 'android'
        $script:SharedVariables = @('PROJECTS_DIR')
        $script:AppVariables = @('GRADLE_USER_HOME', 'DOCKER_CONFIG', 'M2_HOME', 'KUBECONFIG')
        $script:AndroidVariables = @('ANDROID_USER_HOME', 'ANDROID_SDK_HOME', 'ANDROID_HOME', 'ANDROID_SDK_ROOT')
        $script:EveryOwner = @(Get-WindowsDevEnvironmentEntry | ForEach-Object { $_.Owner } | Select-Object -Unique)
    }

    AfterAll {
        $env:USERPROFILE = $script:SavedProfile
        $script:AndroidSdkRoot = $script:SavedSdkRoot
        Remove-Variable -Name EnvWrites -Scope Global -ErrorAction SilentlyContinue
    }

    BeforeEach {
        Remove-Item -LiteralPath $env:USERPROFILE -Recurse -Force -ErrorAction SilentlyContinue
        $global:EnvWrites = [System.Collections.Generic.List[string]]::new()
        Mock Set-WindowsUserEnvironmentVariable { $global:EnvWrites.Add($Name) }
        Mock Get-WindowsUserEnvironmentValue { [PSCustomObject]@{ Value = $null; Kind = $null } }
    }

    It 'gives every entry either no owner or an owner from env_variables_dependent_toggles' {
        $dependent = @(Get-WindowsGroupVarList -AllVarsPath (Join-Path $script:AnsibleDir 'group_vars\all.yaml') -Name 'env_variables_dependent_toggles')
        $strays = @(Get-WindowsDevEnvironmentEntry | ForEach-Object {
            $name = $_.Name
            $_.Owner | Where-Object { $_ -notin $dependent } | ForEach-Object { "$name $_" }
        })

        $strays | Should -BeNullOrEmpty
    }

    It 'gives every app variable its owning toggles, owner decision 49, and leaves only PROJECTS_DIR and the two directories shared' {
        $owners = @{}
        foreach ($item in @(Get-WindowsDevEnvironmentEntry)) { $owners[$item.Name] = @($item.Owner) }

        ($owners['GRADLE_USER_HOME'] -join ',') | Should -BeExactly 'install_gradle'
        ($owners['DOCKER_CONFIG'] -join ',') | Should -BeExactly 'install_docker'
        ($owners['M2_HOME'] -join ',') | Should -BeExactly 'install_maven'
        (($owners['KUBECONFIG'] | Sort-Object) -join ',') | Should -BeExactly 'install_helm,install_k3d,install_kubectl,install_lens,install_minikube'
        $shared = @(Get-WindowsDevEnvironmentEntry | Where-Object { $_.Owner.Count -eq 0 } | ForEach-Object { $_.Name })
        ($shared -join ',') | Should -BeExactly 'apps_config,projects_dir,PROJECTS_DIR'
    }

    It 'names each variable and each directory once' {
        $names = @(Get-WindowsDevEnvironmentEntry | Where-Object { $_.Kind -ne 'Path' } | ForEach-Object { $_.Name })

        @($names | Select-Object -Unique).Count | Should -Be $names.Count
    }

    It 'writes every variable and the PATH, and makes both directories, in a full run with every owning app on' {
        Set-WindowsDevEnvironment -OwnerKey $script:EveryOwner | Out-Null

        foreach ($name in ($script:SharedVariables + $script:AppVariables + $script:AndroidVariables + 'PATH')) {
            @($global:EnvWrites) | Should -Contain $name
        }
        Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'apps_config') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'Projects') | Should -BeTrue
    }

    It 'writes only PROJECTS_DIR and makes both directories in a full run with every owning app off, owner decision 49' {
        Set-WindowsDevEnvironment -OwnerKey @() | Out-Null

        ($global:EnvWrites -join ',') | Should -BeExactly 'PROJECTS_DIR'
        Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'apps_config') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'Projects') | Should -BeTrue
    }

    It 'writes <Variable> and the shared entries, and no other app variable, in a full run with only <Key> on' -ForEach @(
        @{ Key = 'install_gradle'; Variable = 'GRADLE_USER_HOME' }
        @{ Key = 'install_docker'; Variable = 'DOCKER_CONFIG' }
        @{ Key = 'install_maven'; Variable = 'M2_HOME' }
        @{ Key = 'install_kubectl'; Variable = 'KUBECONFIG' }
        @{ Key = 'install_minikube'; Variable = 'KUBECONFIG' }
        @{ Key = 'install_k3d'; Variable = 'KUBECONFIG' }
        @{ Key = 'install_helm'; Variable = 'KUBECONFIG' }
        @{ Key = 'install_lens'; Variable = 'KUBECONFIG' }
    ) {
        Set-WindowsDevEnvironment -OwnerKey @($Key, 'install_chrome') | Out-Null

        @($global:EnvWrites | Sort-Object) | Should -Be @(($script:SharedVariables + $Variable) | Sort-Object)
    }

    It 'writes only the Android variables and PATH, and makes no directory, in a picked-apps run of install_android_sdk' {
        Set-WindowsDevEnvironment -OwnerKey @('install_android_sdk', 'install_kicad9') -PickedAppsRun | Out-Null

        @($global:EnvWrites | Sort-Object) | Should -Be @(($script:AndroidVariables + 'PATH') | Sort-Object)
        Test-Path -LiteralPath $env:USERPROFILE | Should -BeFalse
    }

    It 'writes only DOCKER_CONFIG, and makes no directory, in a picked-apps run of install_docker' {
        Set-WindowsDevEnvironment -OwnerKey @('install_docker') -PickedAppsRun | Out-Null

        ($global:EnvWrites -join ',') | Should -BeExactly 'DOCKER_CONFIG'
        Test-Path -LiteralPath $env:USERPROFILE | Should -BeFalse
    }

    It 'writes nothing in a picked-apps run whose keys own no entry' {
        $r = @(Set-WindowsDevEnvironment -OwnerKey @('install_java') -PickedAppsRun)

        $r.Count | Should -Be 0
        $global:EnvWrites.Count | Should -Be 0
    }
}

Describe 'Invoke-AndShowDevEnvironment in setup.ps1, which passes the enabled toggles to Set-WindowsDevEnvironment' {

    # Owner decision 49: a variable is written only when a toggle that owns it is on. The function is
    # read out of the syntax tree for the reason the Install-ConsoleGuiTools tests give, and checked
    # for the toggles it reads and the call it makes.
    BeforeAll {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }
        $script:DevEnvironmentFunction = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-AndShowDevEnvironment'
        }, $true))
        $script:DevEnvironmentCalls = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-AndShowDevEnvironment'
        }, $true))
    }

    It 'reads the toggles with the run''s ToggleOverride and hands only the enabled ones to Set-WindowsDevEnvironment' {
        $script:DevEnvironmentFunction.Count | Should -Be 1
        $body = $script:DevEnvironmentFunction[0].Body.Extent.Text

        $body | Should -Match 'Get-WindowsGroupVarToggle -AllVarsPath \$AllVars -WindowsVarsPath \$WindowsVars -ToggleOverride \$ToggleOverride'
        $body | Should -Match 'Set-WindowsDevEnvironment -OwnerKey \$enabled -PickedAppsRun:\$script:RunScope\.PickedAppsRun'
    }

    It 'is called with the ToggleOverride of the run, once' {
        $script:DevEnvironmentCalls.Count | Should -Be 1
        $script:DevEnvironmentCalls[0].Extent.Text | Should -Match '-ToggleOverride \$ToggleOverride\b'
    }
}

Describe 'Write-ConfigChangeSummary in setup.ps1' {

    # Lifted out of the syntax tree for the reason the Install-ConsoleGuiTools tests give.
    BeforeAll {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }
        $wanted = @('Write-ConfigChangeSummary', 'Write-Section', 'Write-Status', 'Write-Hint')
        $definitions = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in setup.ps1 and found $($definitions.Count)."
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
    }

    BeforeEach {
        Mock Write-Host { }
        Remove-Item -LiteralPath (Join-Path $TestDrive 'backup') -Recurse -Force -ErrorAction SilentlyContinue
        $script:Run = Start-WindowsConfigChangeRecord -BackupRoot (Join-Path $TestDrive 'backup') -Started ([datetime]::new(2026, 11, 13, 5, 59, 34, [DateTimeKind]::Utc))
    }

    It 'names every file changed or created, the copy of each changed one, the backup folder and every registry value' {
        $changed = Join-Path $TestDrive 'changed.ini'
        $created = Join-Path $TestDrive 'created.lnk'
        Set-Content -LiteralPath $changed -Value 'before'
        Invoke-WindowsConfigFileWrite -Path $changed -Write { Set-Content -LiteralPath $changed -Value 'after' }
        Invoke-WindowsConfigFileWrite -Path $created -Write { Set-Content -LiteralPath $created -Value 'new' }
        $global:FakeRegistryValue = $null
        Invoke-WindowsRegistryChange -Location 'HKCU\Environment' -Name 'JAVA_HOME' -Read { $global:FakeRegistryValue } -Write { $global:FakeRegistryValue = 'C:\jdk' }
        $copy = [WildcardPattern]::Escape($script:Run.Files[0].Backup)

        Write-ConfigChangeSummary -Record (Get-WindowsConfigChangeRecord)

        Should -Invoke Write-Host -ParameterFilter { "$Object" -like "*changed*$([WildcardPattern]::Escape($changed))*$copy*" }
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like "*created*$([WildcardPattern]::Escape($created))*" }
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like "*$([WildcardPattern]::Escape($script:Run.BackupFolder))*" }
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*HKCU\Environment\JAVA_HOME*not set*C:\jdk*' }
    }

    It 'says so when the run changed no file and no registry value' {
        Write-ConfigChangeSummary -Record (Get-WindowsConfigChangeRecord)

        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*no configuration file*' }
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*no registry value*' }
    }

    It 'tells a value that was not set from an empty one, docs/regression_ledger.md 10.333' {
        $script:Run.Registry.Add([PSCustomObject]@{ Location = 'HKCU\Environment'; Name = 'WAS_UNSET'; Before = $null; After = 'x' })
        $script:Run.Registry.Add([PSCustomObject]@{ Location = 'HKCU\Environment'; Name = 'WAS_EMPTY'; Before = ''; After = $null })

        Write-ConfigChangeSummary -Record (Get-WindowsConfigChangeRecord)

        Should -Invoke Write-Host -ParameterFilter { "$Object" -like "*\WAS_UNSET: was (not set), now 'x'*" }
        Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*\WAS_EMPTY: was (empty), now (not set)*' }
    }

    It 'prints the configuration summary in a finally around the run, before the exit code is decided, docs/regression_ledger.md 10.324' {
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'setup\setup.ps1'), [ref]$null, [ref]$parseErrors)
        $main = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Main' }, $true)
        $summaries = @($main.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-ConfigChangeSummary' }, $true))
        $summaries.Count | Should -Be 1

        $try = $summaries[0].Parent
        while ($try -and $try -isnot [System.Management.Automation.Language.TryStatementAst]) { $try = $try.Parent }
        $try | Should -Not -BeNullOrEmpty
        $try.Finally | Should -Not -BeNullOrEmpty
        $try.Finally.Extent.StartOffset -le $summaries[0].Extent.StartOffset | Should -BeTrue
        $inBody = @($try.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $inBody | Should -Contain 'Invoke-WindowsRun'
        $inBody | Should -Contain 'Write-RunSummary'
        @($try.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true)).Count | Should -Be 0
        @($main.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] -and $n.Extent.StartOffset -gt $try.Extent.EndOffset }, $true)).Count | Should -BeGreaterThan 0
    }

    AfterAll {
        Remove-Variable -Name FakeRegistryValue -Scope Global -ErrorAction SilentlyContinue
    }
}

Describe 'Every configuration file and registry value the Windows wizard writes goes through the backup record' {

    # Read from the syntax tree, so a new write that skips the backup fails here by name. A write passes
    # when it sits inline in a script block handed to Invoke-WindowsConfigFileWrite or
    # Invoke-WindowsRegistryChange, when it is inside WindowsConfigBackup.ps1, which makes the copies, or
    # when it is named below with the reason it is no configuration. docs/regression_ledger.md 10.311.
    BeforeAll {
        $script:Recorders = @('Invoke-WindowsConfigFileWrite', 'Invoke-WindowsRegistryChange')
        $script:RecorderFile = 'WindowsConfigBackup.ps1'
        $script:AllowedWrites = @{
            'WindowsCustomInstalls.ps1|Invoke-AndroidSdkManager|Set-Content' = 'a temporary file of answers for sdkmanager, removed in the same function'
            'WindowsCustomInstalls.ps1|Install-AndroidSdk|Move-Item'         = 'moves the unpacked command line tools into the SDK, software rather than configuration, and only when sdkmanager is absent'
            'WindowsVerify.ps1|Invoke-WindowsVerification|Set-Content'       = 'the run''s own log, installation_verify.log, which every run writes anew'
        }
        $fileWriters = @('Copy-Item', 'Move-Item', 'Rename-Item', 'Set-Content', 'Add-Content', 'Out-File', 'Set-Item',
                         'Set-ItemProperty', 'New-ItemProperty', 'Remove-ItemProperty')

        function global:Get-EnclosingFunctionName {
            param([Parameter(Mandatory)] $Node)
            $at = $Node.Parent
            while ($at -and $at -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $at = $at.Parent }
            if ($at) { return $at.Name }
            return '(script)'
        }

        function global:Test-InsideRecorder {
            param([Parameter(Mandatory)] $Node, [Parameter(Mandatory)] [string[]] $Recorder)
            $at = $Node.Parent
            while ($at) {
                if ($at -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and
                    $at.Parent -is [System.Management.Automation.Language.CommandAst] -and
                    $Recorder -contains $at.Parent.GetCommandName()) {
                    return $true
                }
                $at = $at.Parent
            }
            return $false
        }

        $wizardFiles = @(
            (Join-Path $script:RepoRoot 'setup\setup.ps1')
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'setup\windows') -Filter '*.ps1' | ForEach-Object FullName)
        )
        $script:WizardAsts = @{}
        $script:Writes = foreach ($file in $wizardFiles) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
            if ($errors) { throw "$file does not parse: $($errors[0].Message)" }
            $leaf = Split-Path -Leaf $file
            $script:WizardAsts[$leaf] = $ast
            foreach ($node in $ast.FindAll({ param($n)
                    ($n -is [System.Management.Automation.Language.CommandAst]) -or
                    ($n -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) }, $true)) {
                $kind = $null
                if ($node -is [System.Management.Automation.Language.CommandAst]) {
                    if ($fileWriters -contains $node.GetCommandName()) { $kind = $node.GetCommandName() }
                } else {
                    $member = $node.Member.Extent.Text
                    if ($member -eq 'Save') { $kind = '.Save()' }
                    elseif ($member -eq 'SetValue') { $kind = '.SetValue()' }
                    elseif ($member -eq 'SetEnvironmentVariable' -and @($node.Arguments).Count -eq 3 -and $node.Arguments[2].Extent.Text -notmatch 'Process') {
                        $kind = 'SetEnvironmentVariable'
                    } elseif ($node.Expression.Extent.Text -match 'IO\.File\]$' -and $member -match '^(Write|Append|Copy|Move|Replace)') {
                        $kind = "[IO.File]::$member"
                    }
                }
                if (-not $kind) { continue }
                [PSCustomObject]@{ File = $leaf; Function = (Get-EnclosingFunctionName -Node $node); Kind = $kind; Line = $node.Extent.StartLineNumber; Node = $node }
            }
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\global:Get-EnclosingFunctionName, Function:\global:Test-InsideRecorder -ErrorAction SilentlyContinue
    }

    It 'finds the writes it is meant to judge' {
        $kinds = @($script:Writes.Kind)
        foreach ($kind in @('Copy-Item', 'Set-ItemProperty', '.Save()', '.SetValue()', 'Set-Content')) {
            $kinds | Should -Contain $kind
        }
    }

    It 'backs up or records every write, apart from the named temporary file and log' {
        $loose = @($script:Writes | Where-Object {
            $_.File -ne $script:RecorderFile -and
            -not $script:AllowedWrites.ContainsKey("$($_.File)|$($_.Function)|$($_.Kind)") -and
            -not (Test-InsideRecorder -Node $_.Node -Recorder $script:Recorders)
        } | ForEach-Object { "$($_.File):$($_.Line) $($_.Function) $($_.Kind)" })

        $loose | Should -BeNullOrEmpty
    }

    It 'names only writes that are still there' {
        foreach ($key in $script:AllowedWrites.Keys) {
            @($script:Writes | ForEach-Object { "$($_.File)|$($_.Function)|$($_.Kind)" }) | Should -Contain $key
        }
    }

    It 'hands every script block given to a recorder its values as arguments, docs/regression_ledger.md 10.332' {
        # A recorder runs the block in its own scope, so a variable the block takes from the function
        # around it is looked up through the recorder's variables first. Allowed: the block's own
        # parameters and assignments, loop variables, scope-qualified names and automatic variables.
        $automatic = @('_', 'PSItem', 'true', 'false', 'null', 'args', 'this', 'input', 'Matches', 'LASTEXITCODE')
        $loose = foreach ($leaf in $script:WizardAsts.Keys) {
            $calls = $script:WizardAsts[$leaf].FindAll({ param($n)
                $n -is [System.Management.Automation.Language.CommandAst] -and
                @('Invoke-WindowsConfigFileWrite', 'Invoke-WindowsRegistryChange') -contains $n.GetCommandName() }, $true)
            foreach ($call in $calls) {
                foreach ($element in @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] })) {
                    $block = $element.ScriptBlock
                    $own = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                    foreach ($parameter in $block.FindAll({ param($n) $n -is [System.Management.Automation.Language.ParameterAst] }, $true)) {
                        $null = $own.Add($parameter.Name.VariablePath.UserPath)
                    }
                    foreach ($assignment in $block.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
                        if ($assignment.Left -is [System.Management.Automation.Language.VariableExpressionAst]) { $null = $own.Add($assignment.Left.VariablePath.UserPath) }
                    }
                    foreach ($loop in $block.FindAll({ param($n) $n -is [System.Management.Automation.Language.ForEachStatementAst] }, $true)) {
                        $null = $own.Add($loop.Variable.VariablePath.UserPath)
                    }
                    foreach ($variable in $block.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) {
                        $path = $variable.VariablePath
                        if (-not $path.IsUnqualified -or $own.Contains($path.UserPath) -or $automatic -contains $path.UserPath) { continue }
                        "$($leaf):$($variable.Extent.StartLineNumber) `$$($path.UserPath)"
                    }
                }
            }
        }

        @($script:WizardAsts.Keys).Count | Should -BeGreaterThan 1
        @($loose) | Should -BeNullOrEmpty
    }
}

Describe 'Get-WindowsTogglePrerequisite reads toggle_prerequisites out of group_vars/all.yaml, owner decision 61' {

    # vars/Windows.yaml maps gradle to the Chocolatey package gradle, which declares no dependency and only
    # unzips Gradle, so on Windows Gradle needs the default Java whatever install_java says. The entry is the
    # one setup.sh and the playbook read on Linux and macOS, docs/regression_ledger.md 10.360.
    It 'reads that install_gradle needs install_java on Windows and brings the default Java, from the real group_vars/all.yaml' {
        $entries = @(Get-WindowsTogglePrerequisite -AllVarsPath (Join-Path $script:AnsibleDir 'group_vars\all.yaml'))

        $gradle = @($entries | Where-Object { $_.Toggle -eq 'install_gradle' })
        $gradle.Count | Should -Be 1
        $gradle[0].Needs | Should -BeExactly 'install_java'
        $gradle[0].Brings | Should -BeExactly 'the default Java'
    }

    It 'leaves out an entry with no windows_brings, which applies on Linux and macOS alone, and stops at the next key' {
        $vars = Join-Path $TestDrive 'prerequisites.yaml'
        @('---', 'toggle_prerequisites:',
          '  install_a: { needs: install_b, brings: "B on Linux", windows_brings: "B on Windows" }  # the reason',
          '',
          '  install_c: { needs: install_d, brings: "D on Linux" }',
          'next_key: true',
          '  install_e: { needs: install_f, brings: "F", windows_brings: "F" }') | Set-Content -LiteralPath $vars

        $entries = @(Get-WindowsTogglePrerequisite -AllVarsPath $vars)

        $entries.Count | Should -Be 1
        $entries[0].Toggle | Should -BeExactly 'install_a'
        $entries[0].Needs | Should -BeExactly 'install_b'
        $entries[0].Brings | Should -BeExactly 'B on Windows'
    }

    It 'throws when the file names no such list, or a line of the list does not parse' {
        $absent = Join-Path $TestDrive 'absent.yaml'
        @('---', 'other_list:', '  - install_a') | Set-Content -LiteralPath $absent
        $broken = Join-Path $TestDrive 'broken.yaml'
        @('---', 'toggle_prerequisites:', '  install_a: { needs: install_b }') | Set-Content -LiteralPath $broken

        { Get-WindowsTogglePrerequisite -AllVarsPath $absent } | Should -Throw -ExpectedMessage '*toggle_prerequisites*'
        { Get-WindowsTogglePrerequisite -AllVarsPath $broken } | Should -Throw -ExpectedMessage '*install_a: { needs: install_b }*'
    }
}

Describe 'Resolve-WindowsBroughtInToggle, the one answer the install, the verification and the plan read' {

    BeforeAll {
        $script:GradlePrerequisite = @([PSCustomObject]@{ Toggle = 'install_gradle'; Needs = 'install_java'; Brings = 'the default Java' })
    }

    It 'brings install_java in with <Case>' -ForEach @(
        @{ Case = 'Gradle on and Java off'; Toggles = @{ gradle = $true; java = $false }; OnlyKeys = @() }
        @{ Case = 'a picked-apps run of Gradle alone, with Java on in group_vars'; Toggles = @{ gradle = $true; java = $true }; OnlyKeys = @('gradle') }
    ) {
        $r = @(Resolve-WindowsBroughtInToggle -Prerequisite $script:GradlePrerequisite -Toggles $Toggles -OnlyKeys $OnlyKeys)

        $r.Count | Should -Be 1
        $r[0].Toggle | Should -BeExactly 'install_gradle'
        $r[0].Needs | Should -BeExactly 'install_java'
    }

    It 'brings nothing in with <Case>' -ForEach @(
        @{ Case = 'Java on'; Toggles = @{ gradle = $true; java = $true }; OnlyKeys = @(); NoEntry = $false }
        @{ Case = 'both off'; Toggles = @{ gradle = $false; java = $false }; OnlyKeys = @(); NoEntry = $false }
        @{ Case = 'Gradle left out of a picked-apps run'; Toggles = @{ gradle = $true; java = $false }; OnlyKeys = @('kicad9'); NoEntry = $false }
        @{ Case = 'no entry that applies on Windows'; Toggles = @{ gradle = $true; java = $false }; OnlyKeys = @(); NoEntry = $true }
    ) {
        $prerequisite = @(if (-not $NoEntry) { $script:GradlePrerequisite })

        $r = @(Resolve-WindowsBroughtInToggle -Prerequisite $prerequisite -Toggles $Toggles -OnlyKeys $OnlyKeys)

        $r.Count | Should -Be 0
    }
}

Describe 'Invoke-WindowsCustomInstall installs the default Java alone when Gradle needs it, owner decision 61' {

    # A run with Gradle on and Java off installed the Chocolatey Gradle and no JDK to run it,
    # docs/regression_ledger.md 10.360. winget and the user environment are mocked, because the packages
    # and the registry are those of the machine running the suite. Each JDK install leaves the directory a
    # Temurin package leaves, so JAVA_HOME is discovered the way a real run discovers it.
    BeforeAll {
        $script:Prerequisites = @(Get-WindowsTogglePrerequisite -AllVarsPath (Join-Path $script:AnsibleDir 'group_vars\all.yaml'))
        $script:Pins = Get-PinnedValueMap
        $script:DefaultMajor = Get-TemurinMajor -SdkmanId $script:Pins['default_java']
        $script:EveryMajor = @(@('java11_id', 'java17_id', 'java21_id', 'java25_id') | ForEach-Object { Get-TemurinMajor -SdkmanId $script:Pins[$_] })
    }

    BeforeEach {
        $script:SavedProgramFiles = $env:ProgramFiles
        $env:ProgramFiles = Join-Path $TestDrive 'Program Files'
        Remove-Item -LiteralPath $env:ProgramFiles -Recurse -Force -ErrorAction SilentlyContinue
        $script:Adoptium = Join-Path $env:ProgramFiles 'Eclipse Adoptium'
        $global:WingetInstalls = [System.Collections.Generic.List[string]]::new()
        $global:EnvWrites = [System.Collections.Generic.List[string]]::new()
        $global:PresentJavaHome = $null
        Mock Get-WingetPath { 'winget.exe' }
        Mock Install-WingetPackage {
            $global:WingetInstalls.Add($PackageId)
            if ($PackageId -match '^EclipseAdoptium\.Temurin\.(\d+)\.JDK$') {
                New-Item -ItemType Directory -Path (Join-Path (Join-Path $env:ProgramFiles 'Eclipse Adoptium') "jdk-$($Matches[1]).0.0.1-hotspot") -Force | Out-Null
            }
            [PSCustomObject]@{ Package = $PackageId; Status = 'installed'; Detail = '' }
        }
        Mock Set-WindowsUserEnvironmentVariable { $global:EnvWrites.Add("$Name=$Value") }
        Mock Get-WindowsUserEnvironmentValue { [PSCustomObject]@{ Value = $global:PresentJavaHome; Kind = $(if ($global:PresentJavaHome) { 'String' } else { $null }) } }
        Mock Get-WindowsCustomInstallProof { [ordered]@{} }
    }

    AfterEach {
        $env:ProgramFiles = $script:SavedProgramFiles
    }

    AfterAll {
        Remove-Variable -Name WingetInstalls, EnvWrites, PresentJavaHome -Scope Global -ErrorAction SilentlyContinue
    }

    It 'installs only the JDK of the default_java pin and points JAVA_HOME at it, in <Case>' -ForEach @(
        @{ Case = 'a full run with Gradle on and Java off'; Toggles = @{ gradle = $true; java = $false }; OnlyKeys = @() }
        @{ Case = 'a picked-apps run of Gradle alone'; Toggles = @{ gradle = $true; java = $false }; OnlyKeys = @('gradle') }
    ) {
        $r = Invoke-WindowsCustomInstall -Toggles $Toggles -OnlyKeys $OnlyKeys -Prerequisite $script:Prerequisites

        @($global:WingetInstalls) | Should -Be @("EclipseAdoptium.Temurin.$($script:DefaultMajor).JDK")
        @($global:EnvWrites) | Should -Be @("JAVA_HOME=$(Join-Path $script:Adoptium "jdk-$($script:DefaultMajor).0.0.1-hotspot")")
        @($r.Failed).Count | Should -Be 0
        @($r.Results | Where-Object { $_.Key -ne 'java' }).Count | Should -Be 0
    }

    It 'installs all four pinned JDKs and points JAVA_HOME at the default one with Java on' {
        $r = Invoke-WindowsCustomInstall -Toggles @{ gradle = $true; java = $true } -Prerequisite $script:Prerequisites

        @($global:WingetInstalls) | Should -Be @($script:EveryMajor | ForEach-Object { "EclipseAdoptium.Temurin.$_.JDK" })
        @($global:EnvWrites) | Should -Be @("JAVA_HOME=$(Join-Path $script:Adoptium "jdk-$($script:DefaultMajor).0.0.1-hotspot")")
        @($r.Failed).Count | Should -Be 0
    }

    It 'installs no JDK and writes no JAVA_HOME with Gradle and Java both off' {
        $r = Invoke-WindowsCustomInstall -Toggles @{ gradle = $false; java = $false } -Prerequisite $script:Prerequisites

        $global:WingetInstalls.Count | Should -Be 0
        $global:EnvWrites.Count | Should -Be 0
        @($r.Results).Count | Should -Be 0
    }

    It 'writes JAVA_HOME once: a run that finds it naming that JDK already reports it present and writes nothing' {
        $global:PresentJavaHome = Join-Path $script:Adoptium "jdk-$($script:DefaultMajor).0.0.1-hotspot"

        $r = Invoke-WindowsCustomInstall -Toggles @{ gradle = $true; java = $false } -Prerequisite $script:Prerequisites

        $global:EnvWrites.Count | Should -Be 0
        $row = @($r.Results | Where-Object { $_.Package -eq 'JAVA_HOME' })
        $row.Count | Should -Be 1
        $row[0].Status | Should -Be 'present'
    }

    It 'leaves a JAVA_HOME that names another JDK on this machine, in a run that installs Java only because Gradle needs it' {
        $global:PresentJavaHome = Join-Path $TestDrive 'own-jdk'
        New-Item -ItemType Directory -Path $global:PresentJavaHome -Force | Out-Null

        $r = Invoke-WindowsCustomInstall -Toggles @{ gradle = $true; java = $false } -Prerequisite $script:Prerequisites

        @($global:WingetInstalls) | Should -Be @("EclipseAdoptium.Temurin.$($script:DefaultMajor).JDK")
        $global:EnvWrites.Count | Should -Be 0
        $row = @($r.Results | Where-Object { $_.Package -eq 'JAVA_HOME' })
        $row.Count | Should -Be 1
        $row[0].Status | Should -Be 'present'
        $row[0].Detail | Should -BeLike "*$([WildcardPattern]::Escape($global:PresentJavaHome))*"
    }

    It 'points JAVA_HOME at the default JDK with Java on, whatever it named before, as it always has' {
        $global:PresentJavaHome = Join-Path $TestDrive 'own-jdk'
        New-Item -ItemType Directory -Path $global:PresentJavaHome -Force | Out-Null

        Invoke-WindowsCustomInstall -Toggles @{ gradle = $false; java = $true } -Prerequisite $script:Prerequisites | Out-Null

        @($global:EnvWrites) | Should -Be @("JAVA_HOME=$(Join-Path $script:Adoptium "jdk-$($script:DefaultMajor).0.0.1-hotspot")")
    }

    It 'is handed the prerequisites by setup.ps1, read from group_vars/all.yaml' {
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$null)
        $calls = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-WindowsCustomInstall'
        }, $true))

        $calls.Count | Should -Be 1
        $calls[0].Extent.Text | Should -Match '-Prerequisite @\(Get-WindowsTogglePrerequisite -AllVarsPath '
    }
}

Describe 'Get-WindowsCustomInstallProof asks for the default JDK alone when Gradle brought Java in' {

    BeforeEach {
        $script:SavedEnvironment = @{}
        foreach ($name in @('ProgramFiles', 'ProgramData', 'APPDATA', 'LOCALAPPDATA', 'USERPROFILE')) {
            $script:SavedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, (Join-Path $TestDrive $name))
        }
        $script:SavedSdkRoot = $script:AndroidSdkRoot
        $script:AndroidSdkRoot = Join-Path $TestDrive 'android'
        $script:Pins = Get-PinnedValueMap
    }

    AfterEach {
        foreach ($name in $script:SavedEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:SavedEnvironment[$name])
        }
        $script:AndroidSdkRoot = $script:SavedSdkRoot
    }

    It 'gives Java the one directory of the default_java pin with -DefaultJavaOnly, and the four pinned ones without it' {
        $default = @((Get-WindowsCustomInstallProof -Versions $script:Pins -DefaultJavaOnly)['java'].Path)
        $every = @((Get-WindowsCustomInstallProof -Versions $script:Pins)['java'].Path)

        $default.Count | Should -Be 1
        Split-Path -Leaf $default[0] | Should -BeExactly "jdk-$(Get-TemurinMajor -SdkmanId $script:Pins['default_java'])*"
        $every.Count | Should -Be 4
    }
}

Describe 'Invoke-WindowsVerification asks for the JDK Gradle brought in, owner decision 61' {

    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsNpmTools.ps1')
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsVerify.ps1')
    }

    BeforeEach {
        Mock Get-Command { [PSCustomObject]@{ Source = 'choco.exe' } } -ParameterFilter { $Name -contains 'choco' }
        Mock Get-ChocolateyInstalledPackage { @('gradle') }
        Mock Get-WindowsMachineFact { [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @() } }
        $global:DefaultJdk = Join-Path $TestDrive 'jdk-default'
        $global:EveryJdk = @((Join-Path $TestDrive 'jdk-a'), (Join-Path $TestDrive 'jdk-b'))
        Remove-Item -LiteralPath (@($global:DefaultJdk) + $global:EveryJdk) -Recurse -Force -ErrorAction SilentlyContinue
        Mock Get-WindowsCustomInstallProof {
            $paths = if ($DefaultJavaOnly) { @($global:DefaultJdk) } else { $global:EveryJdk }
            [ordered]@{ java = [PSCustomObject]@{ Path = $paths; Mode = 'All'; Description = 'the Temurin JDKs' } }
        }
        # An installed Gradle is also asked to start, 10.368, which the Describe after this one tests.
        Mock Get-GradleStartVerdict { [PSCustomObject]@{ Started = $true; Gradle = '9.7.0'; Jvm = '21'; Note = 'gradle --version: Gradle 9.7.0, JVM 21' } }
    }

    AfterAll {
        Remove-Variable -Name DefaultJdk, EveryJdk -Scope Global -ErrorAction SilentlyContinue
    }

    It 'reports the default JDK installed, and asks for it alone, in a picked-apps run of Gradle' {
        New-Item -ItemType Directory -Path $global:DefaultJdk -Force | Out-Null

        $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('gradle') `
            -ToggleOverride @{ install_gradle = $true; install_java = $false } -LogPath (Join-Path $TestDrive 'verify.log')

        @($r.Results | Where-Object { $_.Key -eq 'java' })[0].Verdict | Should -Be 'installed'
        @($r.Results | Where-Object { $_.Key -eq 'gradle' })[0].Verdict | Should -Be 'installed'
        @($r.Failed).Count | Should -Be 0
        Should -Invoke Get-WindowsCustomInstallProof -ParameterFilter { $DefaultJavaOnly }
    }

    It 'reports the default JDK MISSING when Gradle brought Java in and it is not there' {
        $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('gradle') `
            -ToggleOverride @{ install_gradle = $true; install_java = $false } -LogPath (Join-Path $TestDrive 'verify.log')

        @($r.Results | Where-Object { $_.Key -eq 'java' })[0].Verdict | Should -Be 'MISSING'
        @($r.Failed | Where-Object { $_.Key -eq 'java' }).Count | Should -Be 1
    }

    It 'asks for every pinned JDK with Java on' {
        foreach ($jdk in $global:EveryJdk) { New-Item -ItemType Directory -Path $jdk -Force | Out-Null }

        $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('gradle', 'java') `
            -ToggleOverride @{ install_gradle = $true; install_java = $true } -LogPath (Join-Path $TestDrive 'verify.log')

        @($r.Results | Where-Object { $_.Key -eq 'java' })[0].Verdict | Should -Be 'installed'
        Should -Invoke Get-WindowsCustomInstallProof -Times 1 -Exactly
        Should -Invoke Get-WindowsCustomInstallProof -Times 0 -Exactly -ParameterFilter { $DefaultJavaOnly }
    }
}

# Chocolatey listing gradle says the package unzipped, and Gradle cannot run without a Java runtime,
# docs/regression_ledger.md 10.368. Owner decision of 2026-11-21: the verification starts gradle --version
# in a new process with the user's environment, with a timeout, and counts Gradle installed only when it
# exits 0 and names a Gradle version and a JVM. The cases are the ones e2e/tier1/gradle_starts.sh hands
# the Ansible reader, so both readers are held to the same answers.
Describe 'Gradle counts as installed on Windows only when gradle --version starts, 10.368' {

    BeforeDiscovery {
        $discoveryRoot = if ($env:E2E_REPO_ROOT) { $env:E2E_REPO_ROOT } else { Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) }
        $fixtureDir = Join-Path $discoveryRoot 'e2e\tier1\gradle_version_fixtures'
        $gradleCases = @(foreach ($raw in Get-Content -LiteralPath (Join-Path $fixtureDir 'cases.txt')) {
            $text = $raw.Trim()
            if (-not $text -or $text.StartsWith('#')) { continue }
            $parts = @($text -split '\|' | ForEach-Object { $_.Trim() })
            @{ File = $parts[0]; Code = [int] $parts[1]; Version = $parts[2]; Jvm = $parts[3]; Fixture = (Join-Path $fixtureDir $parts[0]) }
        })
    }

    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsNpmTools.ps1')
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsVerify.ps1')
    }

    Context 'ConvertFrom-GradleVersionOutput' {

        It 'reads all of gradle_version_fixtures/cases.txt, at least the five cases it was written with' -ForEach @(@{ Count = $gradleCases.Count }) {
            $Count | Should -BeGreaterOrEqual 5
        }

        It 'reads <File> exiting <Code> as Gradle <Version> on JVM <Jvm>, with LF and with CRLF line ends' -ForEach $gradleCases {
            $lf = (Get-Content -LiteralPath $Fixture -Raw) -replace '\r\n', "`n"
            $started = $Code -eq 0 -and $Version -ne '-' -and $Jvm -ne '-'
            $lastTwo = @(@($lf -split "`n" | Where-Object { $_.Trim() }) | Select-Object -Last 2) -join ' '
            $note = if ($started) { "gradle --version: Gradle $Version, JVM $Jvm" }
                    elseif ($Code -ne 0) { "gradle --version exited ${Code}: $lastTwo" }
                    elseif ($Version -eq '-') { 'gradle --version exited 0 and named no Gradle version' }
                    else { 'gradle --version exited 0 and named no JVM' }

            foreach ($output in @($lf, ($lf -replace "`n", "`r`n"))) {
                $r = ConvertFrom-GradleVersionOutput -TimeoutSeconds 120 `
                    -Run ([PSCustomObject]@{ Started = $true; Output = $output; ExitCode = $Code; TimedOut = $false })

                $r.Started | Should -Be $started
                $r.Gradle | Should -BeExactly $(if ($Version -eq '-') { '' } else { $Version })
                $r.Jvm | Should -BeExactly $(if ($Jvm -eq '-') { '' } else { $Jvm })
                $r.Note | Should -BeExactly $note
            }
        }

        It 'names the last two lines a failing gradle printed, or that it printed nothing' {
            $printed = ConvertFrom-GradleVersionOutput -TimeoutSeconds 120 `
                -Run ([PSCustomObject]@{ Started = $true; Output = "first`r`n`r`nsecond  `r`nthird`r`n"; ExitCode = 1; TimedOut = $false })
            $silent = ConvertFrom-GradleVersionOutput -TimeoutSeconds 120 `
                -Run ([PSCustomObject]@{ Started = $true; Output = ''; ExitCode = 1; TimedOut = $false })

            $printed.Note | Should -BeExactly 'gradle --version exited 1: second   third'
            $silent.Note | Should -BeExactly 'gradle --version exited 1: and printed nothing'
        }

        It 'does not count a gradle --version that was stopped at the deadline, even when it had printed both lines' {
            $r = ConvertFrom-GradleVersionOutput -TimeoutSeconds 7 `
                -Run ([PSCustomObject]@{ Started = $true; Output = "Gradle 9.7.0`nLauncher JVM:  21.0.11"; ExitCode = -1; TimedOut = $true })

            $r.Started | Should -BeFalse
            $r.Note | Should -BeExactly 'gradle --version did not finish within 7 seconds and was stopped'
        }

        It 'does not count a gradle --version that could not be started, and says why' {
            $r = ConvertFrom-GradleVersionOutput -TimeoutSeconds 120 `
                -Run ([PSCustomObject]@{ Started = $false; Output = 'The system cannot find the file specified.'; ExitCode = -1; TimedOut = $false })

            $r.Started | Should -BeFalse
            $r.Note | Should -BeExactly 'gradle --version could not be started: The system cannot find the file specified.'
        }

        It 'does not read a Daemon JVM line or a lower-case gradle line as the answer' {
            $r = ConvertFrom-GradleVersionOutput -TimeoutSeconds 120 `
                -Run ([PSCustomObject]@{ Started = $true; Output = "gradle 9.7.0`nDaemon JVM:   21.0.11"; ExitCode = 0; TimedOut = $false })

            $r.Started | Should -BeFalse
            $r.Gradle | Should -BeExactly ''
            $r.Jvm | Should -BeExactly ''
        }
    }

    Context 'Get-WindowsUserEnvironment' {

        It 'puts the user variables over the machine ones over the process ones, and PATH as the machine PATH then the user PATH' {
            Mock Get-WindowsEnvironmentScope { @{ PATH = 'C:\process-only'; ProcessOnly = 'kept'; Shared = 'process' } } -ParameterFilter { $Scope -eq 'Process' }
            Mock Get-WindowsEnvironmentScope { @{ Path = 'C:\Windows;%JAVA_HOME%\bin;'; Shared = 'machine'; JAVA_HOME = 'C:\jdk-21' } } -ParameterFilter { $Scope -eq 'Machine' }
            Mock Get-WindowsEnvironmentScope { @{ Path = 'C:\Users\me\bin;%NEVER_SET%'; Shared = 'user' } } -ParameterFilter { $Scope -eq 'User' }

            $r = Get-WindowsUserEnvironment

            $r -is [System.Collections.Generic.Dictionary[string, string]] | Should -BeTrue
            $r['path'] | Should -BeExactly 'C:\Windows;C:\jdk-21\bin;C:\Users\me\bin;%NEVER_SET%'
            $r['Shared'] | Should -BeExactly 'user'
            $r['JAVA_HOME'] | Should -BeExactly 'C:\jdk-21'
            $r['ProcessOnly'] | Should -BeExactly 'kept'
            @($r.Keys | Where-Object { $_ -eq 'PATH' }).Count | Should -Be 1
        }

        It 'keeps the process PATH where the registry holds none, as on Linux and macOS' {
            Mock Get-WindowsEnvironmentScope { @{ PATH = '/usr/bin:/bin' } } -ParameterFilter { $Scope -eq 'Process' }
            Mock Get-WindowsEnvironmentScope { @{} } -ParameterFilter { $Scope -ne 'Process' }

            (Get-WindowsUserEnvironment)['PATH'] | Should -BeExactly '/usr/bin:/bin'
        }
    }

    Context 'Get-WindowsSignInPath, the one PATH rule of this process and of a program started from the desktop' {

        BeforeEach {
            $script:PathBefore = [Environment]::GetEnvironmentVariable('PATH', 'Process')
        }

        AfterEach {
            [Environment]::SetEnvironmentVariable('PATH', $script:PathBefore, 'Process')
            foreach ($name in @('IH_PESTER_PROCESS_HOME', 'IH_PESTER_MACHINE_ONLY', 'IH_PESTER_NVM_HOME', 'IH_PESTER_NVM_SYMLINK')) {
                [Environment]::SetEnvironmentVariable($name, $null, 'Process')
            }
        }

        It 'joins the machine PATH and the user PATH without their trailing semicolons, and leaves out an empty one' {
            Get-WindowsSignInPath -Machine @{ Path = 'C:\Windows;;' } -User @{ PATH = '' } -Environment @{} |
                Should -BeExactly 'C:\Windows'
            Get-WindowsSignInPath -Machine @{} -User @{ path = 'C:\Users\me\bin;' } -Environment @{} |
                Should -BeExactly 'C:\Users\me\bin'
        }

        It 'answers $null where neither scope holds a PATH' {
            $null -eq (Get-WindowsSignInPath -Machine @{ Other = 'x' } -User @{} -Environment @{ PATH = 'C:\process' }) | Should -BeTrue
        }

        It 'takes a %VARIABLE% the registry read left from the environment it is handed, by any case, and keeps one it does not hold' {
            Get-WindowsSignInPath -Machine @{ Path = '%java_home%\bin' } -User @{ Path = '%NEVER_SET%' } -Environment @{ JAVA_HOME = 'C:\jdk-21' } |
                Should -BeExactly 'C:\jdk-21\bin;%NEVER_SET%'
        }

        It 'gives this process through Update-ProcessPath the PATH Get-WindowsUserEnvironment builds, for the same machine and user values' {
            [Environment]::SetEnvironmentVariable('IH_PESTER_PROCESS_HOME', 'C:\process-home', 'Process')
            Mock Get-WindowsEnvironmentScope { @{ Path = 'C:\Windows;%IH_PESTER_PROCESS_HOME%\bin;'; IH_PESTER_MACHINE_ONLY = 'C:\machine' } } -ParameterFilter { $Scope -eq 'Machine' }
            Mock Get-WindowsEnvironmentScope { @{ Path = 'C:\Users\me\bin;%IH_PESTER_NEVER_SET%;' } } -ParameterFilter { $Scope -eq 'User' }

            $desktop = (Get-WindowsUserEnvironment)['PATH']
            Update-ProcessPath
            $process = [Environment]::GetEnvironmentVariable('PATH', 'Process')

            $desktop | Should -BeExactly 'C:\Windows;C:\process-home\bin;C:\Users\me\bin;%IH_PESTER_NEVER_SET%'
            $process | Should -BeExactly $desktop
        }

        It 'gives this process through Update-ProcessEnvironment the same PATH where it names variables only the user scope holds, the shape nvm-windows writes' {
            Mock Get-WindowsEnvironmentScope { @{ Path = 'C:\Windows;' } } -ParameterFilter { $Scope -eq 'Machine' }
            Mock Get-WindowsEnvironmentScope { @{ Path = '%IH_PESTER_NVM_HOME%;%IH_PESTER_NVM_SYMLINK%'; IH_PESTER_NVM_HOME = 'C:\nvm'; IH_PESTER_NVM_SYMLINK = 'C:\nodejs' } } -ParameterFilter { $Scope -eq 'User' }

            $desktop = (Get-WindowsUserEnvironment)['PATH']
            Update-ProcessEnvironment
            $process = [Environment]::GetEnvironmentVariable('PATH', 'Process')

            $desktop | Should -BeExactly 'C:\Windows;C:\nvm;C:\nodejs'
            $process | Should -BeExactly $desktop
            [Environment]::GetEnvironmentVariable('IH_PESTER_NVM_HOME', 'Process') | Should -BeExactly 'C:\nvm'
        }
    }

    Context 'Invoke-UserEnvironmentCommand, on a real child PowerShell' {

        BeforeAll {
            $script:ChildShell = (Get-Process -Id $PID).Path
        }

        BeforeEach {
            $env:IH_PESTER_NOT_GIVEN = 'leaked'
            $script:Given = [System.Collections.Generic.Dictionary[string, string]]::new()
            foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
                if ($entry.Key -ne 'IH_PESTER_NOT_GIVEN') { $script:Given[[string] $entry.Key] = [string] $entry.Value }
            }
            $script:Given['IH_PESTER_GIVEN'] = 'given'
        }

        AfterEach {
            Remove-Item -LiteralPath Env:\IH_PESTER_NOT_GIVEN -ErrorAction SilentlyContinue
        }

        It 'gives the program the environment it was handed and none of this process''s own, and its exit code' {
            $r = Invoke-UserEnvironmentCommand -FilePath $script:ChildShell -Environment $script:Given -TimeoutSeconds 120 -ArgumentList @(
                '-NoProfile', '-NonInteractive', '-Command',
                '[Console]::Out.WriteLine("$env:IH_PESTER_GIVEN|$env:IH_PESTER_NOT_GIVEN|" + [Console]::In.ReadToEnd().Length); exit 7')

            $r.Started | Should -BeTrue
            $r.TimedOut | Should -BeFalse
            $r.ExitCode | Should -Be 7
            @($r.Output -split '\r?\n')[0] | Should -BeExactly 'given||0'
        }

        It 'ends a program still running at the deadline, and says so' {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-UserEnvironmentCommand -FilePath $script:ChildShell -Environment $script:Given -TimeoutSeconds 2 `
                -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 60')
            $clock.Stop()

            $r.Started | Should -BeTrue
            $r.TimedOut | Should -BeTrue
            $r.ExitCode | Should -Be -1
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 45
        }

        It 'reports a program that does not exist as not started, without throwing' {
            $r = Invoke-UserEnvironmentCommand -FilePath 'ih-pester-no-such-program' -ArgumentList @('--version') -Environment $script:Given

            $r.Started | Should -BeFalse
            $r.ExitCode | Should -Be -1
            $r.Output | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Get-GradleStartVerdict' {

        BeforeEach {
            Mock Invoke-UserEnvironmentCommand { [PSCustomObject]@{ Started = $true; Output = "Gradle 9.7.0`r`nLauncher JVM:  21.0.11 (Eclipse Adoptium 21.0.11+10-LTS)`r`n"; ExitCode = 0; TimedOut = $false } }
        }

        It 'runs gradle --version through the ComSpec of the user environment, with that environment and the deadline' {
            Mock Get-WindowsUserEnvironment {
                $built = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                $built['ComSpec'] = 'C:\Windows\system32\cmd.exe'
                $built['JAVA_HOME'] = 'C:\jdk-21'
                return , $built
            }

            $r = Get-GradleStartVerdict -TimeoutSeconds 9

            $r.Started | Should -BeTrue
            $r.Note | Should -BeExactly 'gradle --version: Gradle 9.7.0, JVM 21.0.11 (Eclipse Adoptium 21.0.11+10-LTS)'
            Should -Invoke Invoke-UserEnvironmentCommand -Times 1 -Exactly -ParameterFilter {
                $FilePath -eq 'C:\Windows\system32\cmd.exe' -and ($ArgumentList -join ' ') -eq '/d /c gradle --version' -and
                $Environment['JAVA_HOME'] -eq 'C:\jdk-21' -and $TimeoutSeconds -eq 9
            }
        }

        It 'falls back to cmd.exe where the user environment names no ComSpec' {
            Mock Get-WindowsUserEnvironment {
                return , [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            }

            $null = Get-GradleStartVerdict

            Should -Invoke Invoke-UserEnvironmentCommand -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'cmd.exe' -and $TimeoutSeconds -eq 120 }
        }
    }

    Context 'Invoke-WindowsVerification' {

        BeforeEach {
            Mock Get-Command { [PSCustomObject]@{ Source = 'choco.exe' } } -ParameterFilter { $Name -contains 'choco' }
            Mock Get-ChocolateyInstalledPackage { @('gradle') }
            Mock Get-WindowsMachineFact { [PSCustomObject]@{ InstallationType = 'Client'; IsElevated = $false; NvidiaAdapters = @() } }
            $global:GradleJdk = Join-Path $TestDrive 'jdk-default'
            New-Item -ItemType Directory -Path $global:GradleJdk -Force | Out-Null
            Mock Get-WindowsCustomInstallProof {
                [ordered]@{ java = [PSCustomObject]@{ Path = @($global:GradleJdk); Mode = 'All'; Description = 'the Temurin JDKs' } }
            }
        }

        AfterAll {
            Remove-Variable -Name GradleJdk -Scope Global -ErrorAction SilentlyContinue
        }

        It 'reports Gradle DOES NOT START with what gradle --version answered, and fails the run' {
            Mock Get-GradleStartVerdict { [PSCustomObject]@{ Started = $false; Gradle = ''; Jvm = ''; Note = 'gradle --version exited 1: ERROR: JAVA_HOME is not set' } }

            $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('gradle') `
                -ToggleOverride @{ install_gradle = $true; install_java = $false } -LogPath (Join-Path $TestDrive 'verify.log')

            $row = @($r.Results | Where-Object { $_.Key -eq 'gradle' })
            $row.Count | Should -Be 1
            $row[0].Verdict | Should -BeExactly 'DOES NOT START'
            @($r.Installed | Where-Object { $_.Key -eq 'gradle' }).Count | Should -Be 0
            @($r.Failed | Where-Object { $_.Key -eq 'gradle' })[0].Detail | Should -BeExactly 'gradle --version exited 1: ERROR: JAVA_HOME is not set'
            ($r.Report -join "`n") | Should -BeLike '*gradle*DOES NOT START*gradle (gradle --version exited 1: ERROR: JAVA_HOME is not set)*'
        }

        It 'reports Gradle installed with the Gradle and JVM it named when it starts' {
            Mock Get-GradleStartVerdict { [PSCustomObject]@{ Started = $true; Gradle = '9.7.0'; Jvm = '21.0.11'; Note = 'gradle --version: Gradle 9.7.0, JVM 21.0.11' } }

            $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('gradle') `
                -ToggleOverride @{ install_gradle = $true; install_java = $false } -LogPath (Join-Path $TestDrive 'verify.log')

            @($r.Results | Where-Object { $_.Key -eq 'gradle' })[0].Verdict | Should -BeExactly 'installed'
            @($r.Failed).Count | Should -Be 0
            ($r.Report -join "`n") | Should -BeLike '*gradle*installed*gradle (gradle --version: Gradle 9.7.0, JVM 21.0.11)*'
            Should -Invoke Get-GradleStartVerdict -Times 1 -Exactly
        }

        It 'does not start Gradle when Chocolatey does not list it, and reports it MISSING' {
            Mock Get-ChocolateyInstalledPackage { @() }
            Mock Get-GradleStartVerdict { throw 'must not be asked' }

            $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('gradle') `
                -ToggleOverride @{ install_gradle = $true; install_java = $false } -LogPath (Join-Path $TestDrive 'verify.log')

            @($r.Results | Where-Object { $_.Key -eq 'gradle' })[0].Verdict | Should -BeExactly 'MISSING'
            Should -Invoke Get-GradleStartVerdict -Times 0 -Exactly
        }

        It 'does not start Gradle when Gradle was not asked for' {
            Mock Get-GradleStartVerdict { throw 'must not be asked' }

            $r = Invoke-WindowsVerification -AnsibleDir $script:AnsibleDir -OnlyKeys @('gradle') `
                -ToggleOverride @{ install_gradle = $false; install_java = $false } -LogPath (Join-Path $TestDrive 'verify.log')

            @($r.Results | Where-Object { $_.Key -eq 'gradle' -and $_.Verdict -in @('installed', 'DOES NOT START') }).Count | Should -Be 0
            Should -Invoke Get-GradleStartVerdict -Times 0 -Exactly
        }
    }
}

Describe 'The plan of setup.ps1 names Java as brought in by Gradle with the sentence setup.sh prints, owner decision 61' {

    # Lifted out of the syntax tree for the reason the Install-ConsoleGuiTools tests give: setup.ps1 runs
    # Invoke-Main when it is loaded. The sentence is compared with the printf format of prerequisite_notes
    # in setup.sh, so the two wizards cannot drift apart, docs/regression_ledger.md 10.360.
    BeforeAll {
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsNpmTools.ps1')
        . (Join-Path $script:RepoRoot 'setup\windows\WindowsSettings.ps1')
        $setupScript = Join-Path $script:RepoRoot 'setup\setup.ps1'
        $parseErrors = $null
        $script:PlanAst = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$null, [ref]$parseErrors)
        if ($parseErrors) { throw "setup.ps1 does not parse: $($parseErrors[0].Message)" }
        $wanted = @('Get-PrerequisiteNote', 'Write-PrerequisiteNote', 'Get-ToggleLabel', 'Show-ResolvedPlan', 'Split-KeyList', 'Write-Status')
        $definitions = @($script:PlanAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true))
        if ($definitions.Count -ne $wanted.Count) {
            throw "Expected $($wanted.Count) function definitions in setup.ps1 and found $($definitions.Count)."
        }
        foreach ($definition in $definitions) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        $labels = @($script:PlanAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$LabelOverrides'
        }, $false))
        $script:LabelOverrides = & ([scriptblock]::Create($labels[0].Right.Extent.Text))
        $script:AllVars = Join-Path $script:AnsibleDir 'group_vars\all.yaml'
        $script:WindowsVars = Join-Path $script:AnsibleDir 'group_vars\windows.yaml'

        $format = [regex]::Match((Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'setup\setup.sh')),
            "printf '(?<format>%s: brought in by %s[^']*)\\n'").Groups['format'].Value
        $parts = @($format -split '%s')
        $script:BashSentence = if ($parts.Count -eq 4) {
            $parts[0] + 'Java' + $parts[1] + 'Gradle' + $parts[2] + 'the default Java' + $parts[3]
        } else { '' }
        $script:Expected = 'Java: brought in by Gradle, which needs it on this machine, so this run also installs the default Java.'

        $script:EveryOff = @{}
        $toggles = Get-WindowsGroupVarToggle -AllVarsPath $script:AllVars -WindowsVarsPath $script:WindowsVars
        foreach ($key in $toggles.Keys) { $script:EveryOff[$key] = $false }
    }

    BeforeEach {
        $script:SavedProfileDir = $env:USERPROFILE
        $env:USERPROFILE = Join-Path $TestDrive 'profile'
        $script:SavedSdkRoot = $script:AndroidSdkRoot
        $script:AndroidSdkRoot = Join-Path $TestDrive 'android'
        $script:Software = 'none'
        $script:EnableKey = @('install_gradle')
        $script:DisableKey = @()
        $script:Profile = ''
        $script:SkipSystemUpgrade = $true
    }

    AfterEach {
        $env:USERPROFILE = $script:SavedProfileDir
        $script:AndroidSdkRoot = $script:SavedSdkRoot
    }

    AfterAll {
        foreach ($name in @('Software', 'EnableKey', 'DisableKey', 'Profile', 'SkipSystemUpgrade', 'LabelOverrides', 'AllVars', 'WindowsVars')) {
            Remove-Variable -Name $name -Scope Script -ErrorAction SilentlyContinue
        }
    }

    It 'says what setup.sh says, with the Windows words for what is brought in' {
        $notes = @(Get-PrerequisiteNote -ToggleOverride @{ install_gradle = $true; install_java = $false })

        $script:BashSentence | Should -BeExactly $script:Expected
        $notes | Should -Be @($script:Expected)
    }

    It 'says nothing with <Case>' -ForEach @(
        @{ Case = 'Java on'; Override = @{ install_gradle = $true; install_java = $true }; OnlyKeys = @() }
        @{ Case = 'both off'; Override = @{ install_gradle = $false; install_java = $false }; OnlyKeys = @() }
        @{ Case = 'Gradle and Java picked together'; Override = @{ install_gradle = $true; install_java = $true }; OnlyKeys = @('gradle', 'java') }
    ) {
        @(Get-PrerequisiteNote -ToggleOverride $Override -OnlyKeys $OnlyKeys).Count | Should -Be 0
    }

    It 'prints the sentence in -PrintPlan for -Software none -EnableKey install_gradle, and not when Java is picked too' {
        $gradleOnly = $script:EveryOff.Clone()
        $gradleOnly['install_gradle'] = $true
        $both = $gradleOnly.Clone()
        $both['install_java'] = $true
        $scope = [PSCustomObject]@{ PickedAppsRun = $true; PickedKeys = @('install_gradle'); DevEnvironmentRun = $true }

        $plan = @(Show-ResolvedPlan -ToggleOverride $gradleOnly -RunScope $scope)
        $planBoth = @(Show-ResolvedPlan -ToggleOverride $both -RunScope $scope)

        @($plan | Where-Object { $_ -eq "  $($script:Expected)" }).Count | Should -Be 1
        @($planBoth | Where-Object { $_ -like '*brought in by*' }).Count | Should -Be 0
    }

    It 'prints the sentence before the run starts, on the scripted path and before the confirmation question alike' {
        $main = @($script:PlanAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Main'
        }, $true))[0]
        $calls = @($main.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $notes = @($calls | Where-Object { $_.GetCommandName() -eq 'Write-PrerequisiteNote' })
        $confirm = @($calls | Where-Object { $_.GetCommandName() -eq 'Show-YesNo' })
        $run = @($calls | Where-Object { $_.GetCommandName() -eq 'Invoke-WindowsRun' })

        $confirm.Count | Should -Be 1
        $run.Count | Should -Be 1
        $notes.Count | Should -Be 2
        foreach ($note in $notes) {
            $note.Extent.Text | Should -Match '-ToggleOverride \$toggleOverride -OnlyKeys \$selectedSoftwareKeys$'
            $note.Extent.StartOffset | Should -BeLessThan $run[0].Extent.StartOffset
        }
        # The interactive branch is the statement block of the if that holds the confirmation question.
        $branch = $confirm[0].Parent
        while ($branch -and -not ($branch -is [System.Management.Automation.Language.StatementBlockAst] -and
                                  $branch.Parent -is [System.Management.Automation.Language.IfStatementAst])) {
            $branch = $branch.Parent
        }
        $inBranch = @($notes | Where-Object {
            $_.Extent.StartOffset -gt $branch.Extent.StartOffset -and $_.Extent.EndOffset -lt $branch.Extent.EndOffset
        })
        $inBranch.Count | Should -Be 1
        $inBranch[0].Extent.StartOffset | Should -BeLessThan $confirm[0].Extent.StartOffset
    }
}
