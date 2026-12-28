#Requires -Version 5.1
<#
.SYNOPSIS
    Stands in for the Windows commands the checks use, with made-up data. For tests and the sample report only.
#>

Set-StrictMode -Version Latest

$now = Get-Date

function New-FakeEvent {
    <#
    .SYNOPSIS
        Builds an event that looks like Get-WinEvent output.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only builds an object in memory.')]
    [CmdletBinding()]
    param(
        [string]$Provider, [int]$Id, [int]$Level, [double]$DaysAgo, [string]$Message = '',
        [hashtable]$Data = @{}, [string[]]$Values = @()
    )

    $dataXml = @($Data.Keys | ForEach-Object { "<Data Name='$_'>$($Data[$_])</Data>" }) -join ''
    $record = [PSCustomObject]@{
        ProviderName = $Provider
        Id = $Id
        Level = $Level
        TimeCreated = $now.AddDays(-$DaysAgo)
        Message = $Message
        Properties = @($Values | ForEach-Object { [PSCustomObject]@{ Value = $_ } })
        Xml = "<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><EventData>$dataXml</EventData></Event>"
    }
    $record | Add-Member -MemberType ScriptMethod -Name ToXml -Value { $this.Xml }
    $record
}

function Get-FakeEventSet {
    <#
    .SYNOPSIS
        Returns the made-up events for one log.
    #>
    [CmdletBinding()]
    param([string]$LogName)

    if ($LogName -eq 'System') {
        $power = 'Microsoft-Windows-Kernel-Power'
        $rebooted = 'The system has rebooted without cleanly shutting down first.'
        New-FakeEvent $power 41 1 2.1 $rebooted @{ BugcheckCode = 159; PowerButtonTimestamp = 0 }
        New-FakeEvent $power 41 1 9.4 $rebooted @{ BugcheckCode = 0; PowerButtonTimestamp = 131728546170882432 }
        $bugcheck = 'The computer has rebooted from a bugcheck. The bugcheck was: 0x0000009f.'
        New-FakeEvent 'Microsoft-Windows-WER-SystemErrorReporting' 1001 2 2.1 $bugcheck
        foreach ($day in 3, 5, 8, 13) {
            $lease = "SAMPLE-LAPTOP lost its lease on 192.0.2.44 for the card with address 00-00-5E-00-53-01."
            New-FakeEvent 'Microsoft-Windows-Dhcp-Client' 1003 3 $day $lease
        }
        $hive = 'A registry file was corrupted and it has been recovered. Some data might have been lost.'
        $kernel = 'Microsoft-Windows-Kernel-General'
        New-FakeEvent $kernel 5 2 2.1 $hive @{} @('0', '\SystemRoot\System32\Config\SOFTWARE')
        New-FakeEvent $kernel 5 2 6 $hive @{} @('0', '\??\Volume{0}\System Volume Information\SPP\SppCbsHiveStore{0}')
        foreach ($day in 1, 3, 6) {
            $stopped = 'The Sample Sync Service service terminated unexpectedly.'
            New-FakeEvent 'Service Control Manager' 7034 2 $day $stopped @{} @('Sample Sync Service', '1')
        }
        foreach ($day in 2, 5) {
            $popup = @{
                Caption = 'SampleGame.exe - System Error'
                Message = 'The code execution cannot proceed because sample140.dll was not found.'
            }
            New-FakeEvent 'Application Popup' 26 4 $day $popup.Message $popup
        }
    } elseif ($LogName -eq 'Microsoft-Windows-AppLocker/EXE and DLL') {
        $blocked = 'SAMPLETOOL.EXE was prevented from running.'
        New-FakeEvent 'Microsoft-Windows-AppLocker' 8004 2 4 $blocked @{} @('EXE', '%OSDRIVE%\USERS\JSAMPLE\SAMPLETOOL.EXE')
    } elseif ($LogName -eq 'Application') {
        foreach ($day in 1, 2, 4, 6, 7, 11) {
            $crash = 'Faulting application name: SampleEditor.exe. Path: C:\Users\jsample\AppData\Local\SampleEditor.exe'
            New-FakeEvent 'Application Error' 1000 2 $day $crash @{} @(
                'SampleEditor.exe', '1.0', '0', 'SamplePlugin.dll', '1.0', '0', 'c0000005'
            )
        }
        $temporary = 'Windows cannot find the local profile and is logging you on with a temporary profile.'
        New-FakeEvent 'Microsoft-Windows-User Profiles Service' 1511 2 8 $temporary
        New-FakeEvent 'Application Hang' 1002 2 5 'SampleViewer.exe stopped responding.' @{} @('SampleViewer.exe', '2.0')
    }
}

function Get-WinEvent {
    <#
    .SYNOPSIS
        Filters the made-up events the way the real command would.
    #>
    [CmdletBinding()]
    param([hashtable]$FilterHashtable, [string]$LogName, [switch]$Oldest, [int]$MaxEvents = 1000)

    if ($Oldest) { return New-FakeEvent 'Sample' 1 4 64 }
    if ($FilterHashtable.LogName -like '*Packaged app*') {
        Write-Error -Message 'There is not an event log that matches.' -ErrorId 'NoMatchingLogsFound'
        return
    }
    $found = Get-FakeEventSet -LogName $FilterHashtable.LogName | Where-Object {
        $_.TimeCreated -ge $FilterHashtable.StartTime -and
        (-not $FilterHashtable.ContainsKey('Id') -or $_.Id -in $FilterHashtable.Id) -and
        (-not $FilterHashtable.ContainsKey('Level') -or $_.Level -in $FilterHashtable.Level)
    }
    if (-not $found) { Write-Error -Message 'No events were found.' -ErrorId 'NoMatchingEventsFound'; return }
    $found | Sort-Object -Property TimeCreated -Descending | Select-Object -First $MaxEvents
}

function Get-CimInstance {
    <#
    .SYNOPSIS
        Returns made-up objects for each class the checks read.
    #>
    [CmdletBinding()]
    param([string]$ClassName, [string]$Namespace, [string]$Filter)

    $rows = switch ($ClassName) {
        'Win32_LogicalDisk' {
            @{ DeviceID = 'C:'; Size = 238GB; FreeSpace = 9GB }
            @{ DeviceID = 'D:'; Size = 931GB; FreeSpace = 412GB }
        }
        'Win32_ComputerSystem' {
            @{
                Name = 'SAMPLE-LAPTOP'; PartOfDomain = $false; Domain = 'WORKGROUP'; Workgroup = 'WORKGROUP'
                Manufacturer = 'LENOVO'; Model = 'Sample Laptop 14'; TotalPhysicalMemory = 16GB; HypervisorPresent = $true
            }
        }
        'Win32_OperatingSystem' {
            @{
                Caption = 'Microsoft Windows 11 Pro'; BuildNumber = '26100'
                InstallDate = $now.AddDays(-400); LastBootUpTime = $now.AddDays(-2.1)
            }
        }
        'Win32_BIOS' {
            @{
                SerialNumber = 'SAMPLE00123'; Manufacturer = 'Sample Firmware'; SMBIOSBIOSVersion = 'S1.23'
                ReleaseDate = [datetime]'2025-03-14'
            }
        }
        'Win32_BaseBoard' { @{ Manufacturer = 'Sample Boards'; Product = 'SB-100' } }
        'Win32_Processor' { @{ Name = 'Sample CPU 8-Core'; VirtualizationFirmwareEnabled = $false } }
        'Win32_VideoController' { @{ Name = 'Sample Graphics' } }
        'Win32_PhysicalMemory' {
            foreach ($slot in 'DIMM 0', 'DIMM 1') {
                @{
                    DeviceLocator = $slot; Capacity = 8GB; ConfiguredClockSpeed = 5600
                    Manufacturer = 'Sample Memory'; PartNumber = 'SM-8G-5600 '
                }
            }
        }
        'Win32_Battery' { @{ Name = 'Battery' } }
        'Win32_NetworkAdapterConfiguration' {
            @{
                InterfaceIndex = 5; IPAddress = @('192.0.2.44', '2001:db8::44'); DefaultIPGateway = @('192.0.2.1')
                DNSServerSearchOrder = @('192.0.2.53', '198.51.100.53'); DHCPEnabled = $true
            }
            @{
                InterfaceIndex = 9; IPAddress = $null; DefaultIPGateway = $null
                DNSServerSearchOrder = $null; DHCPEnabled = $true
            }
        }
        'Lenovo_BiosSetting' {
            foreach ($text in 'SecureBoot,Enable', 'WakeOnLAN,ACOnly', 'ThunderboltAccess,Enable', 'PasswordBeep,Disable', '') {
                @{ CurrentSetting = $text }
            }
        }
        'Win32_ReliabilityStabilityMetrics' {
            @{ SystemStabilityIndex = 4.36; TimeGenerated = $now.AddHours(-3) }
        }
        'AntiVirusProduct' { @{ displayName = 'Windows Defender' } }
        'Win32_PnPEntity' {
            @{ Name = 'Sample Fingerprint Reader'; ConfigManagerErrorCode = 28 }
            @{ Name = 'Sample Camera'; ConfigManagerErrorCode = 22 }
        }
        'Win32_PnPSignedDriver' {
            @(
                , @('Sample Wi-Fi Adapter', 'NET', 'Sample Wireless', '23.60.1.2', '2025-06-02')
                , @('Sample Graphics', 'DISPLAY', 'Sample Graphics', '32.0.15.6094', '2026-10-21')
                , @('Sample Audio', 'MEDIA', 'Sample Audio', '6.0.9700.1', '2025-01-15')
                , @('System timer', 'SYSTEM', 'Microsoft', '10.0.26100.1', '2006-06-21')
            ) | ForEach-Object {
                @{
                    DeviceName = $_[0]; DeviceClass = $_[1]; DriverProviderName = $_[2]
                    DriverVersion = $_[3]; DriverDate = [datetime]$_[4]; IsSigned = $true
                }
            }
        }
        'Win32_StartupCommand' {
            @{ Name = 'SampleSync'; Command = '"C:\Users\jsample\AppData\Local\SampleSync\SampleSync.exe" /background' }
        }
        'Win32_UserProfile' {
            @{ LocalPath = 'C:\Users\jsample'; Status = 0; Special = $false }
            @{ LocalPath = 'C:\Windows\ServiceProfiles\LocalService'; Status = 0; Special = $true }
        }
        'Win32_Service' {
            @{ DisplayName = 'Sample Host'; PathName = 'C:\Windows\system32\svchost.exe -k sample'; StartMode = 'Auto' }
            @{ DisplayName = 'Sample Updater'; PathName = '"C:\Program Files\Removed\Update.exe" /svc'; StartMode = 'Auto' }
            @{ DisplayName = 'Sample Helper'; PathName = 'C:\Program Files\Removed\Helper.exe'; StartMode = 'Manual' }
            @{ DisplayName = 'Sample Protected'; PathName = $null; StartMode = 'Manual' }
            @{ DisplayName = 'Sample Off'; PathName = 'C:\Removed\Off.exe'; StartMode = 'Disabled' }
        }
        default { throw "The fake device has no class named $ClassName." }
    }
    foreach ($row in $rows) { [PSCustomObject]$row }
}

function Get-PhysicalDisk {
    <#
    .SYNOPSIS
        Returns two made-up drives.
    #>
    [CmdletBinding()]
    param()

    [PSCustomObject]@{ FriendlyName = 'Sample NVMe 256GB'; HealthStatus = 'Healthy'; MediaType = 'SSD'; BusType = 'NVMe' }
    [PSCustomObject]@{ FriendlyName = 'Sample USB Drive'; HealthStatus = 'Healthy'; MediaType = 'Unspecified'; BusType = 'USB' }
}

function Get-StorageReliabilityCounter {
    <#
    .SYNOPSIS
        Returns made-up wear counters. The USB drive reports none, as many do.
    #>
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)][object]$InputObject)

    process {
        $wear = 12
        if ($InputObject.BusType -eq 'USB') { $wear = $null }
        [PSCustomObject]@{
            Wear = $wear; ReadErrorsUncorrected = 0; WriteErrorsUncorrected = $null; Temperature = 41; PowerOnHours = 5210
        }
    }
}

function Get-HotFix {
    <#
    .SYNOPSIS
        Returns made-up patches, one with no install date.
    #>
    [CmdletBinding()]
    param()

    [PSCustomObject]@{ HotFixID = 'KB0000001'; Description = 'Security Update'; InstalledOn = $now.AddDays(-52).Date }
    [PSCustomObject]@{ HotFixID = 'KB0000002'; Description = 'Update'; InstalledOn = $now.AddDays(-80).Date }
    [PSCustomObject]@{ HotFixID = 'KB0000003'; Description = 'Update'; InstalledOn = $null }
}

function New-Object {
    <#
    .SYNOPSIS
        Stands in for the Windows Update COM object and passes everything else to the real command.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only builds an object in memory.')]
    [CmdletBinding()]
    param([string]$TypeName, [string]$ComObject, [object[]]$ArgumentList)

    if (-not $ComObject) { return Microsoft.PowerShell.Utility\New-Object @PSBoundParameters }
    $entries = @(
        , @(12, 'Sample Wireless - Net - 23.60.1.2', 1, 2, 0)
        , @(18, '2026-12 Security Update (KB0000004) (26100.0000)', 1, 4, -2145124329)
        , @(19, 'Security Intelligence Update for Microsoft Defender Antivirus - KB2267602', 1, 2, 0)
        , @(52, '2026-11 Security Update (KB0000001) (26100.0000)', 1, 2, 0)
    ) | ForEach-Object {
        [PSCustomObject]@{
            Date = $now.AddDays(-$_[0]); Title = $_[1]; Operation = $_[2]; ResultCode = $_[3]; HResult = $_[4]
        }
    }
    $searcher = [PSCustomObject]@{ Entries = $entries }
    $searcher | Add-Member -MemberType ScriptMethod -Name GetTotalHistoryCount -Value { $this.Entries.Count }
    $searcher | Add-Member -MemberType ScriptMethod -Name QueryHistory -Value { $this.Entries }
    $session = [PSCustomObject]@{ Searcher = $searcher }
    $session | Add-Member -MemberType ScriptMethod -Name CreateUpdateSearcher -Value { $this.Searcher }
    $session
}

function Get-MpComputerStatus {
    <#
    .SYNOPSIS
        Returns a made-up Defender status that has never run a full scan.
    #>
    [CmdletBinding()]
    param()

    [PSCustomObject]@{
        RealTimeProtectionEnabled = $true; AntivirusSignatureAge = [uint32]0
        QuickScanAge = [uint32]3; FullScanAge = [uint32]::MaxValue
    }
}

function Get-NetFirewallProfile {
    <#
    .SYNOPSIS
        Returns three made-up firewall profiles, all on.
    #>
    [CmdletBinding()]
    param([string]$PolicyStore)

    Write-Verbose "Fake policy store: $PolicyStore"
    foreach ($name in 'Domain', 'Private', 'Public') { [PSCustomObject]@{ Name = $name; Enabled = 'True' } }
}

function Get-BitLockerVolume {
    <#
    .SYNOPSIS
        Returns a made-up encrypted Windows drive.
    #>
    [CmdletBinding()]
    param([string]$MountPoint)

    [PSCustomObject]@{
        MountPoint = $MountPoint; ProtectionStatus = 'On'; VolumeStatus = 'FullyEncrypted'; EncryptionPercentage = 100
    }
}

function Get-Tpm {
    <#
    .SYNOPSIS
        Returns a made-up TPM that is ready.
    #>
    [CmdletBinding()]
    param()

    [PSCustomObject]@{ TpmPresent = $true; TpmReady = $true }
}

function Confirm-SecureBootUEFI {
    <#
    .SYNOPSIS
        Says Secure Boot is on.
    #>
    [CmdletBinding()]
    param()

    $true
}

function Get-NetAdapter {
    <#
    .SYNOPSIS
        Returns a connected and an unplugged made-up network adapter.
    #>
    [CmdletBinding()]
    param()

    [PSCustomObject]@{
        Name = 'Ethernet'; InterfaceDescription = 'Sample Ethernet'; Status = 'Disconnected'; LinkSpeed = '0 bps'
        InterfaceIndex = 9; MacAddress = '00-00-5E-00-53-02'
    }
    [PSCustomObject]@{
        Name = 'Wi-Fi'; InterfaceDescription = 'Sample Wi-Fi Adapter'; Status = 'Up'; LinkSpeed = '866.7 Mbps'
        InterfaceIndex = 5; MacAddress = '00-00-5E-00-53-01'
    }
}

function Get-PnpDevice {
    <#
    .SYNOPSIS
        Returns two made-up devices.
    #>
    [CmdletBinding()]
    param([switch]$PresentOnly)

    Write-Verbose "Fake present only: $PresentOnly"
    [PSCustomObject]@{ InstanceId = 'PCI\SAMPLE1'; FriendlyName = 'Sample Graphics'; Class = 'Display' }
    [PSCustomObject]@{ InstanceId = 'PCI\SAMPLE2'; FriendlyName = 'Sample Audio'; Class = 'MEDIA' }
}

function Get-PnpDeviceProperty {
    <#
    .SYNOPSIS
        Returns made-up driver install dates, one recent and one old.
    #>
    [CmdletBinding()]
    param([string[]]$InstanceId, [string]$KeyName)

    foreach ($id in $InstanceId) {
        $daysAgo = 300
        if ($id -like '*1') { $daysAgo = 4 }
        [PSCustomObject]@{ InstanceId = $id; KeyName = $KeyName; Data = $now.AddDays(-$daysAgo) }
    }
}

function Test-Path {
    <#
    .SYNOPSIS
        Answers for the Windows folders and registry keys the checks read, and passes the rest on.
    #>
    [CmdletBinding()]
    param([string]$Path, [string]$PathType = 'Any')

    if ($Path -match '^HK(LM|CU):') { return $Path -notmatch 'RebootPending|HKCU:|WOW6432Node' }
    if ($Path -match '^C:\\') { return $Path -notmatch 'Minidump|Panther' }
    Microsoft.PowerShell.Management\Test-Path -Path $Path -PathType $PathType
}

function Get-ItemProperty {
    <#
    .SYNOPSIS
        Returns made-up registry values.
    #>
    [CmdletBinding()]
    param([string]$Path)

    Write-Verbose "Fake registry key: $Path"
    if ($Path -like '*StartupApproved*') { return [PSCustomObject]@{ SampleOff = [byte[]](3, 0, 0, 0) } }
    if ($Path -like '*\CurrentVersion\Run') {
        return [PSCustomObject]@{
            SampleSync = '"C:\Users\jsample\AppData\Local\SampleSync\SampleSync.exe" /background'
            SampleGone = 'C:\Program Files\Removed App\Gone.exe -tray'
            SampleOff = 'C:\Removed\Off.exe'
            SampleShort = 'sample.exe'
            PSPath = $Path
        }
    }
    [PSCustomObject]@{ CurrentBuild = '26100'; UBR = 9999; EditionID = 'Professional'; UEFICA2023Status = 'InProgress' }
}

function Get-ChildItem {
    <#
    .SYNOPSIS
        Returns made-up user folders, installed programs, profile entries and startup shortcuts.
    #>
    [CmdletBinding()]
    param([string]$Path)

    if ($Path -like '*Users') { return [PSCustomObject]@{ Name = 'jsample'; PSIsContainer = $true } }
    if ($Path -like '*\Startup') { return [PSCustomObject]@{ Name = 'Sample.lnk'; FullName = "$Path\Sample.lnk" } }
    if ($Path -like '*\ProfileList') {
        $entry = [PSCustomObject]@{ PSChildName = 'S-1-5-21-1-2-3-1001.bak' }
        $entry | Add-Member -MemberType ScriptMethod -Name GetValue -Value { 'C:\Users\jsample' }
        return $entry
    }
    $values = @{
        DisplayName = 'Sample Editor'; DisplayVersion = '4.2'; Publisher = 'Sample Software'
        InstallDate = $now.AddDays(-15).ToString('yyyyMMdd')
    }
    $program = [PSCustomObject]@{ Values = $values }
    $program | Add-Member -MemberType ScriptMethod -Name GetValue -Value { param($Name) $this.Values[$Name] }
    $program
}

function Get-BatteryReportXml {
    <#
    .SYNOPSIS
        Returns a made-up battery report with six months of history.
    #>
    [CmdletBinding()]
    param()

    $history = foreach ($month in 5..0) {
        $date = $now.AddMonths(-$month).ToString('yyyy-MM-ddTHH:mm:ss')
        "<HistoryEntry LocalEndDate='$date' FullChargeCapacity='$(38000 + 600 * $month)' DesignCapacity='57000'/>"
    }
    [xml]("<BatteryReport xmlns='http://schemas.microsoft.com/battery/2012'><Batteries><Battery><Id>Sample</Id>" +
        '<Chemistry>LiP</Chemistry><DesignCapacity>57000</DesignCapacity><FullChargeCapacity>38000</FullChargeCapacity>' +
        "<CycleCount>412</CycleCount></Battery></Batteries><History>$($history -join '')</History></BatteryReport>")
}

function Get-FileState {
    <#
    .SYNOPSIS
        Says that files in a folder with Removed in its name are missing, and all others exist.
    #>
    [CmdletBinding()]
    param([string]$Path)

    if ($Path -match 'Removed|^C:\\Program\.exe$' -or $Path -notmatch '\.exe$') { return 'Missing' }
    'Found'
}

function Get-FileSizeMB {
    <#
    .SYNOPSIS
        Returns made-up registry file sizes. One user file doesn't exist.
    #>
    [CmdletBinding()]
    param([string]$Path)

    switch -Wildcard ($Path) {
        '*UsrClass.dat' { return }
        '*\SOFTWARE' { return 118.5 }
        default { 21.3 }
    }
}

function Get-ShortcutTarget {
    <#
    .SYNOPSIS
        Returns the made-up program behind a shortcut.
    #>
    [CmdletBinding()]
    param([string]$Path)

    Write-Verbose "Fake shortcut: $Path"
    'C:\Program Files\Sample App\Sample.exe'
}

function Get-ScheduledTask {
    <#
    .SYNOPSIS
        Returns made-up scheduled tasks, one of them built into Windows.
    #>
    [CmdletBinding()]
    param()

    [PSCustomObject]@{ TaskPath = '\'; TaskName = 'Sample Backup'; State = 'Ready'; Result = 2147942402 }
    [PSCustomObject]@{ TaskPath = '\Sample\'; TaskName = 'Sample Check'; State = 'Ready'; Result = 1 }
    [PSCustomObject]@{ TaskPath = '\Sample\'; TaskName = 'Sample Waiting'; State = 'Ready'; Result = 267011 }
    [PSCustomObject]@{ TaskPath = '\Sample\'; TaskName = 'Sample Off'; State = 'Disabled'; Result = 2147942402 }
    [PSCustomObject]@{ TaskPath = '\Microsoft\Windows\Sample\'; TaskName = 'Built in'; State = 'Ready'; Result = 2147942402 }
}

function Get-ScheduledTaskInfo {
    <#
    .SYNOPSIS
        Returns the made-up last run of a task.
    #>
    [CmdletBinding()]
    param([object]$InputObject)

    [PSCustomObject]@{ LastRunTime = $now.AddDays(-2); LastTaskResult = $InputObject.Result }
}

function Read-LogTail {
    <#
    .SYNOPSIS
        Returns made-up log lines in the format of each Windows log.
    #>
    [CmdletBinding()]
    param([string]$Path, [int]$MaxMB)

    Write-Verbose "Fake read of the last $MaxMB MB"
    if ($Path -like '*setupapi*') {
        '!!!  dvi: Device install failed for USB\VID_0000&PID_0001\SAMPLESERIAL1'
        '     dvi: An ordinary line'
    } else {
        '2026-12-20 09:14:02, Info                  CBS    An ordinary line'
        '2026-12-20 09:14:03, Error                 CBS    Failed to resolve C:\Users\jsample\Sample.cab [HRESULT = 0x80070002]'
    }
}

function Test-IsAdmin {
    <#
    .SYNOPSIS
        Says this window has admin rights, unless the test asks otherwise.
    #>
    [CmdletBinding()]
    param()

    $env:HEALTH_REPORT_FAKE_ADMIN -ne 'no'
}
