#Requires -Version 5.1
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0'; MaximumVersion = '5.99.99' }
<#
.SYNOPSIS
    Pester 5 tests for the health report. They run on made-up data and never read the real device.
#>

BeforeAll {
    $projectCopy = Join-Path -Path $TestDrive -ChildPath 'project'
    & (Join-Path -Path $PSScriptRoot -ChildPath 'Copy-ProjectWithFakeWindows.ps1') -Destination $projectCopy
    $savedEnvironment = @{}
    $fakeEnvironment = @{
        SystemRoot = 'C:\Windows'; SystemDrive = 'C:'; ProgramData = 'C:\ProgramData'
        COMPUTERNAME = 'SAMPLE-LAPTOP'; USERNAME = 'jsample'; USERDOMAIN = 'SAMPLE-LAPTOP'
    }
    foreach ($name in $fakeEnvironment.Keys) {
        $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $fakeEnvironment[$name])
    }
    foreach ($moduleName in 'DeviceInventory', 'HealthChecks', 'HealthRunner', 'HealthReport') {
        Import-Module -Name (Join-Path -Path $projectCopy -ChildPath "modules\$moduleName.psm1") -Force
    }
    $settings = Import-PowerShellDataFile -Path (Join-Path -Path $projectCopy -ChildPath 'config\HealthSettings.psd1')
}

AfterAll {
    foreach ($name in $savedEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name])
    }
}

Describe 'Storage checks' {
    It 'rates <FreeGB> GB free of <SizeGB> GB as <Expected>' -TestCases @(
        @{ SizeGB = 200; FreeGB = 100; Expected = 'Healthy' }
        @{ SizeGB = 200; FreeGB = 20; Expected = 'Warning' }
        @{ SizeGB = 200; FreeGB = 5; Expected = 'Problem' }
        @{ SizeGB = 4000; FreeGB = 160; Expected = 'Healthy' }
    ) {
        Mock Get-CimInstance -ModuleName HealthChecks {
            [PSCustomObject]@{ DeviceID = 'C:'; Size = $SizeGB * 1GB; FreeSpace = $FreeGB * 1GB }
        }.GetNewClosure()
        (Get-FreeSpaceCheck -Settings $settings).Status | Should -Be $Expected
    }

    It 'does not call a locked drive healthy' {
        Mock Get-CimInstance -ModuleName HealthChecks {
            [PSCustomObject]@{ DeviceID = 'E:'; Size = $null; FreeSpace = $null }
        }
        (Get-FreeSpaceCheck -Settings $settings).Status | Should -Be 'CouldNotCheck'
    }

    It 'rates drive health <Reported> as <Expected>' -TestCases @(
        @{ Reported = 'Healthy'; Expected = 'Healthy' }
        @{ Reported = 'Warning'; Expected = 'Warning' }
        @{ Reported = 'Unhealthy'; Expected = 'Problem' }
        @{ Reported = 'Unknown'; Expected = 'CouldNotCheck' }
    ) {
        Mock Get-PhysicalDisk -ModuleName HealthChecks {
            [PSCustomObject]@{ FriendlyName = 'Disk'; HealthStatus = $Reported; MediaType = 'SSD'; BusType = 'NVMe' }
        }.GetNewClosure()
        (Get-DriveHealthCheck).Status | Should -Be $Expected
    }

    It 'says so when a drive does not report wear' {
        $results = @(Get-DriveWearCheck -Settings $settings)
        ($results | Where-Object { $_.Name -like '*USB*' }).Reason | Should -Be 'NotReported'
    }

    It 'ignores the same event ID from a program that is not storage' {
        Mock Get-RecentEvent -ModuleName HealthChecks {
            [PSCustomObject]@{ ProviderName = 'Microsoft-Windows-Time-Service'; Id = 129; TimeCreated = Get-Date }
        }
        (Get-DiskErrorCheck -Settings $settings).Status | Should -Be 'Healthy'
    }
}

Describe 'Stability checks' {
    It 'counts one blue screen once when Windows logs it twice' {
        (Get-BlueScreenCheck -Settings $settings).Value | Should -Be '1 in the last 30 days'
    }

    It 'keeps blue screens out of the abrupt shutdown count' {
        (Get-AbruptShutdownCheck -Settings $settings).Value | Should -Be '1 in the last 30 days'
    }

    It 'says when the log does not reach back far enough' {
        Mock Get-WinEvent -ModuleName HealthChecks -ParameterFilter { $Oldest } {
            [PSCustomObject]@{ TimeCreated = (Get-Date).AddDays(-6.5) }
        }
        (Get-AbruptShutdownCheck -Settings $settings).Details | Should -Contain (
            'The System log only goes back 6 days, so older events are not counted.')
    }

    It 'fails instead of reporting zero when the log cannot be read' {
        Mock Get-WinEvent -ModuleName HealthChecks { throw 'Access is denied' }
        { Get-BlueScreenCheck -Settings $settings } | Should -Throw '*denied*'
    }
}

Describe 'Update checks' {
    It 'rates build <Build> <Edition> as <Expected>' -TestCases @(
        @{ Build = '22000'; Edition = 'Professional'; Expected = 'Problem' }
        @{ Build = '99999'; Edition = 'Professional'; Expected = 'CouldNotCheck' }
        @{ Build = '26100'; Edition = 'EnterpriseS'; Expected = 'CouldNotCheck' }
        @{ Build = '26100'; Edition = 'IoTEnterpriseS'; Expected = 'CouldNotCheck' }
    ) {
        Mock Get-ItemProperty -ModuleName HealthChecks {
            [PSCustomObject]@{ CurrentBuild = $Build; UBR = 1; EditionID = $Edition }
        }.GetNewClosure()
        (Get-WindowsVersionCheck -Settings $settings).Status | Should -Be $Expected
    }

    It 'uses the Enterprise date for Enterprise and the Home date for Pro' {
        $dates = @{ Build = 26100; Version = 'Test'; HomeProEnd = '2000-01-01'; EnterpriseEnd = '2999-01-01' }
        $testSettings = @{ WindowsReleases = @($dates); SupportEndDays = @{ Warning = 90 } }
        (Get-WindowsVersionCheck -Settings $testSettings).Status | Should -Be 'Problem'
        Mock Get-ItemProperty -ModuleName HealthChecks {
            [PSCustomObject]@{ CurrentBuild = '26100'; UBR = 1; EditionID = 'Enterprise' }
        }
        (Get-WindowsVersionCheck -Settings $testSettings).Status | Should -Be 'Healthy'
    }

    It 'lists only the update that has not installed since it failed' {
        $result = Get-FailedUpdateCheck -Settings $settings
        $result.Value | Should -Be '1 still failing'
        $result.Details[-1] | Should -BeLike '*KB0000004*0x80240017*'
    }

    It 'leaves daily virus definitions out of the update history' {
        (Get-UpdateHistoryInventory -Settings $settings).Update -join ' ' | Should -Not -Match 'KB2267602'
    }
}

Describe 'Security checks' {
    It 'reports Defender off with no other antivirus as a problem' {
        Mock Get-MpComputerStatus -ModuleName HealthChecks { [PSCustomObject]@{ RealTimeProtectionEnabled = $false } }
        (Get-AntivirusCheck -Settings $settings).Status | Should -Be 'Problem'
    }

    It 'does not vouch for another antivirus product' {
        Mock Get-MpComputerStatus -ModuleName HealthChecks { throw 'Service stopped' }
        Mock Get-CimInstance -ModuleName HealthChecks { [PSCustomObject]@{ displayName = 'Sample AV' } }
        (Get-AntivirusCheck -Settings $settings).Status | Should -Be 'CouldNotCheck'
    }

    It 'reports one firewall profile off as a problem' {
        Mock Get-NetFirewallProfile -ModuleName HealthChecks {
            [PSCustomObject]@{ Name = 'Private'; Enabled = 'True' }
            [PSCustomObject]@{ Name = 'Public'; Enabled = 'False' }
        }
        (Get-FirewallCheck).Status | Should -Be 'Problem'
    }

    It 'warns when encryption is paused' {
        Mock Get-BitLockerVolume -ModuleName HealthChecks {
            [PSCustomObject]@{ ProtectionStatus = 'Off'; VolumeStatus = 'FullyEncrypted'; EncryptionPercentage = 100 }
        }
        (Get-DriveEncryptionCheck).Value | Should -Be 'Encrypted, but protection is paused'
    }
}

Describe 'Hardware and inventory' {
    It 'marks the battery check as not applicable on a desktop' {
        Mock Get-CimInstance -ModuleName DeviceInventory { }
        (Get-BatteryCheck -Settings $settings).Status | Should -Be 'NotApplicable'
    }

    It 'works out battery health and one history row a month' {
        (Get-BatteryInventory).HealthPercent | Should -Be 67
        @(Get-BatteryHistory).Count | Should -Be 6
    }

    It 'leaves password settings out of the BIOS list' {
        (Get-FirmwareInventory).Setting | Should -Not -Contain 'PasswordBeep'
        (Get-FirmwareInventory).Setting | Should -Contain 'WakeOnLAN'
    }

    It 'explains when the maker publishes no BIOS settings' {
        InModuleScope DeviceInventory {
            (Get-MakerFirmwareSetting -Maker 'Sample Maker').Source | Should -Be 'Not available'
            (Get-MakerFirmwareSetting -Maker 'Dell Inc.').Value | Should -BeLike 'Could not be read*'
        }
    }

    It 'lists every network adapter, connected ones first' {
        $adapters = @(Get-NetworkInventory)
        $adapters.Name | Should -Be @('Wi-Fi', 'Ethernet')
        $adapters[0].IPAddresses | Should -Be '192.0.2.44, 2001:db8::44'
    }

    It 'reads only the end of a large log' {
        $logFile = Join-Path -Path $TestDrive -ChildPath 'big.log'
        Set-Content -Path $logFile -Value (@('first line') + @('x' * 1000) * 2100 + @('last line'))
        InModuleScope DeviceInventory -Parameters @{ LogFile = $logFile } {
            $lines = Read-LogTail-Real -Path $LogFile -MaxMB 1
            $lines | Should -Contain 'last line'
            $lines | Should -Not -Contain 'first line'
        }
    }
}

Describe 'Runner' {
    BeforeAll {
        $testModule = Join-Path -Path $TestDrive -ChildPath 'TestChecks.psm1'
        Set-Content -Path $testModule -Value @'
function Get-SlowCheck { Start-Sleep -Seconds 30 }
function Get-BrokenCheck { throw 'Sample failure' }
function Get-SilentCheck { }
'@
        $definition = { param($Name, $Admin) [PSCustomObject]@{
                Id = $Name; Category = 'Test'; Name = $Name; FunctionName = "Get-$($Name)Check"; RequiresAdmin = $Admin
            } }
    }

    It 'reports <Name> as <Reason>, never healthy' -TestCases @(
        @{ Name = 'Slow'; Admin = $false; Reason = 'TimedOut' }
        @{ Name = 'Broken'; Admin = $false; Reason = 'Failed' }
        @{ Name = 'Silent'; Admin = $false; Reason = 'Failed' }
        @{ Name = 'Broken'; Admin = $true; Reason = 'NeedsAdmin' }
    ) {
        $run = @{
            Definition = & $definition $Name $Admin; ModulePath = $testModule
            Settings = @{ CheckTimeoutSeconds = 2 }; IsAdmin = $false
        }
        $result = Invoke-HealthCheck @run
        $result.Status | Should -Be 'CouldNotCheck'
        $result.Reason | Should -Be $Reason
    }

    It 'has a function for every check in the list' {
        foreach ($entry in Get-HealthCheckDefinition) {
            Get-Command -Name $entry.FunctionName -Module HealthChecks | Should -Not -BeNullOrEmpty
        }
    }
}

Describe 'Masking' {
    BeforeAll { $names = @(Get-PrivateName) }

    It 'masks <Text>' -TestCases @(
        @{ Text = 'SAMPLE-LAPTOP\jsample signed in'; Expected = '[device]\[user] signed in' }
        @{ Text = 'C:\Users\Old Person\a.txt'; Expected = 'C:\Users\[user]\a.txt' }
        @{ Text = 'from 192.0.2.44, port 5'; Expected = 'from [ip], port 5' }
        @{ Text = 'from 192.0.2.44.'; Expected = 'from [ip].' }
        @{ Text = 'from fe80::1 now'; Expected = 'from [ip] now' }
        @{ Text = 'card 00-00-5E-00-53-01'; Expected = 'card [mac]' }
        @{ Text = 'mail j.sample@example.com'; Expected = 'mail [email]' }
        @{ Text = 'id S-1-5-21-1-2-3-1001'; Expected = 'id [account id]' }
        @{ Text = 'serial SAMPLE00123'; Expected = 'serial [serial]' }
        @{ Text = 'USB\VID_0000&PID_0001\ABC123 failed'; Expected = 'USB\VID_0000&PID_0001\[id] failed' }
    ) {
        ConvertTo-MaskedText -Text $Text -PrivateName $names -IncludeAddress | Should -Be $Expected
    }

    It 'leaves <Text> alone' -TestCases @(
        @{ Text = '2026-12-20 09:14:02 Info' }
        @{ Text = 'driver 32.0.15.6094' }
        @{ Text = 'jsamples and a sample' }
    ) {
        ConvertTo-MaskedText -Text $Text -PrivateName $names -IncludeAddress | Should -Be $Text
    }

    It 'keeps a list of one as a list' {
        $masked = ConvertTo-MaskedObject -InputObject ([PSCustomObject]@{ Lines = @('jsample') }) -PrivateName $names
        , $masked.Lines | Should -BeOfType [array]
    }
}

Describe 'Whole run' {
    BeforeAll {
        $powerShell = (Get-Process -Id $PID).Path
        $script = Join-Path -Path $projectCopy -ChildPath 'Invoke-HealthReport.ps1'
        $runReport = {
            param($OutputName, [string[]]$Extra = @())
            $folder = Join-Path -Path $TestDrive -ChildPath $OutputName
            $null = & $powerShell -NoProfile -ExecutionPolicy Bypass -File $script -OutputPath $folder @Extra
            [PSCustomObject]@{
                ExitCode = $LASTEXITCODE
                Folder = (Get-ChildItem -Path $folder | Select-Object -First 1).FullName
            }
        }
        $private = 'SAMPLE-LAPTOP|jsample|SAMPLE00123|192\.0\.2\.|00-00-5E'
        $normal = & $runReport 'normal'
        $html = Get-Content -Path (Join-Path -Path $normal.Folder -ChildPath 'report.html') -Raw
    }

    It 'finishes with exit code 0 and writes all three files' {
        $normal.ExitCode | Should -Be 0
        $files = (Get-ChildItem -Path $normal.Folder).Name | Sort-Object
        $files | Should -Be 'logs-for-llm.md', 'report.html', 'results.json'
    }

    It 'names the computer and its addresses in the report but not in the log export' {
        $html | Should -Match 'SAMPLE-LAPTOP'
        $html | Should -Match '192\.0\.2\.44'
        $export = Get-Content -Path (Join-Path -Path $normal.Folder -ChildPath 'logs-for-llm.md') -Raw
        $export | Should -Not -Match $private
    }

    It 'masks everything with -MaskReport' {
        $masked = & $runReport 'masked' @('-MaskReport')
        foreach ($file in Get-ChildItem -Path $masked.Folder) {
            Get-Content -Path $file.FullName -Raw | Should -Not -Match $private
        }
    }

    It 'returns 2 when the settings file is missing' {
        $missingFile = Join-Path -Path $TestDrive -ChildPath 'missing.psd1'
        $null = & $powerShell -NoProfile -File $script -SettingsPath $missingFile 2>&1
        $LASTEXITCODE | Should -Be 2
    }

    It 'returns 1 and still writes the report when a check times out' {
        $tight = Join-Path -Path $TestDrive -ChildPath 'tight.psd1'
        $settingsFile = Join-Path -Path $projectCopy -ChildPath 'config\HealthSettings.psd1'
        (Get-Content -Path $settingsFile -Raw) -replace 'CheckTimeoutSeconds = 60', 'CheckTimeoutSeconds = 0' |
            Set-Content -Path $tight
        $slow = & $runReport 'slow' @('-SettingsPath', $tight)
        $slow.ExitCode | Should -Be 1
        Join-Path -Path $slow.Folder -ChildPath 'report.html' | Should -Exist
    }

    It 'escapes text from the device so it cannot act as HTML' {
        $report = Get-Content -Path (Join-Path -Path $normal.Folder -ChildPath 'results.json') -Raw | ConvertFrom-Json
        $report.Checks[0].Value = '<script>alert(1)</script>'
        ConvertTo-HealthReportHtml -Report $report | Should -Not -Match '<script'
    }
}
