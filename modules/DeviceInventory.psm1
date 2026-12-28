#Requires -Version 5.1
<#
.SYNOPSIS
    Reads facts about the device: hardware, battery, drivers, programs, log locations and log contents.

.DESCRIPTION
    Nothing here judges health; HealthChecks.psm1 does that. The results name the device and its
    addresses, so mask them before they leave the device.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-DeviceSummary {
    <#
    .SYNOPSIS
        Returns the device's name, make, model, serial number, main hardware and Windows edition.

    .EXAMPLE
        Get-DeviceSummary
    #>
    [CmdletBinding()]
    param()

    $computer = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $windows = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $firmware = Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop
    $processors = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)
    $graphics = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)

    $membership = "Workgroup $($computer.Workgroup)"
    if ($computer.PartOfDomain) { $membership = "Domain $($computer.Domain)" }
    [PSCustomObject]@{
        'Computer name' = $computer.Name
        'Joined to' = $membership
        'Make and model' = "$($computer.Manufacturer) $($computer.Model)".Trim()
        'Serial number' = [string]$firmware.SerialNumber
        'Windows' = "$($windows.Caption) (build $($windows.BuildNumber))"
        'Processor' = @($processors | ForEach-Object { ([string]$_.Name).Trim() }) -join ', '
        'Memory' = '{0:N0} GB' -f ($computer.TotalPhysicalMemory / 1GB)
        'Graphics' = @($graphics | ForEach-Object { $_.Name }) -join ', '
        'Windows installed' = '{0:yyyy-MM-dd}' -f $windows.InstallDate
        'Last started' = '{0:yyyy-MM-dd HH:mm}' -f $windows.LastBootUpTime
    }
}

function Get-NetworkInventory {
    <#
    .SYNOPSIS
        Lists every network adapter with its addresses, connected ones first.

    .EXAMPLE
        Get-NetworkInventory
    #>
    [CmdletBinding()]
    param()

    $configurations = @{}
    foreach ($entry in (Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -ErrorAction Stop)) {
        $configurations[[int]$entry.InterfaceIndex] = $entry
    }

    $adapters = Get-NetAdapter -ErrorAction Stop |
        Sort-Object -Property @{ Expression = { $_.Status -eq 'Up' } } -Descending
    foreach ($adapter in $adapters) {
        $row = [ordered]@{
            Name = $adapter.Name
            Hardware = $adapter.InterfaceDescription
            Status = [string]$adapter.Status
            Speed = [string]$adapter.LinkSpeed
            IPAddresses = ''
            Gateway = ''
            DNSServers = ''
            DHCP = ''
            MacAddress = [string]$adapter.MacAddress
        }
        $configuration = $configurations[[int]$adapter.InterfaceIndex]
        if ($null -ne $configuration) {
            $row.IPAddresses = @($configuration.IPAddress | Where-Object { $_ }) -join ', '
            $row.Gateway = @($configuration.DefaultIPGateway | Where-Object { $_ }) -join ', '
            $row.DNSServers = @($configuration.DNSServerSearchOrder | Where-Object { $_ }) -join ', '
            $row.DHCP = 'Off, address set by hand'
            if ($configuration.DHCPEnabled) { $row.DHCP = 'On' }
        }
        [PSCustomObject]$row
    }
}

function Get-MemoryInventory {
    <#
    .SYNOPSIS
        Lists each memory module with its slot, size and speed.

    .EXAMPLE
        Get-MemoryInventory
    #>
    [CmdletBinding()]
    param()

    foreach ($module in (Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop)) {
        [PSCustomObject]@{
            Slot = [string]$module.DeviceLocator
            Size = '{0:N0} GB' -f ($module.Capacity / 1GB)
            Speed = "$($module.ConfiguredClockSpeed) MT/s"
            Maker = ([string]$module.Manufacturer).Trim()
            PartNumber = ([string]$module.PartNumber).Trim()
        }
    }
}

function Get-FirmwareInventory {
    <#
    .SYNOPSIS
        Lists the BIOS facts and settings that Windows can see.

    .DESCRIPTION
        Windows has no standard way to read every BIOS setting. Dell, HP and Lenovo business models publish
        theirs to Windows; other devices show only the facts Windows knows itself.

    .EXAMPLE
        Get-FirmwareInventory
    #>
    [CmdletBinding()]
    param()

    $firmware = Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop
    $board = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction Stop | Select-Object -First 1
    $computer = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $processor = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1

    # While a hypervisor runs, Windows reports virtualization as off in firmware, though it must be on.
    $virtualization = 'Off'
    if ($computer.HypervisorPresent -or $processor.VirtualizationFirmwareEnabled) { $virtualization = 'On' }
    $releaseDate = 'Not reported'
    if ($firmware.ReleaseDate) { $releaseDate = '{0:yyyy-MM-dd}' -f $firmware.ReleaseDate }
    $bootMode = 'Not reported'
    if ($env:firmware_type) { $bootMode = $env:firmware_type }

    $facts = [ordered]@{
        'BIOS maker' = $firmware.Manufacturer
        'BIOS version' = $firmware.SMBIOSBIOSVersion
        'BIOS date' = $releaseDate
        'Motherboard' = "$($board.Manufacturer) $($board.Product)".Trim()
        'Boot mode' = $bootMode
        'Virtualization' = $virtualization
    }
    foreach ($name in $facts.Keys) {
        [PSCustomObject]@{ Setting = $name; Value = [string]$facts[$name]; Source = 'Windows' }
    }
    Get-MakerFirmwareSetting -Maker $computer.Manufacturer
}

function Get-MakerFirmwareSetting {
    <#
    .SYNOPSIS
        Lists BIOS settings that Dell, HP or Lenovo publishes to Windows. Settings about passwords are left out.

    .PARAMETER Maker
        Computer maker, as Windows reports it.

    .EXAMPLE
        Get-MakerFirmwareSetting -Maker 'LENOVO'
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Maker)

    $notListed = [PSCustomObject]@{
        Setting = 'Other BIOS settings'
        Value = 'This maker doesn''t publish them to Windows. Open the BIOS at startup to see them.'
        Source = 'Not available'
    }
    if ($Maker -notmatch '^(Dell|HP|Hewlett|Lenovo)') { return $notListed }

    try {
        $settings = @(switch -Regex ($Maker) {
                '^Dell' {
                    $namespace = 'root/dcim/sysman/biosattributes'
                    foreach ($className in 'EnumerationAttribute', 'IntegerAttribute') {
                        Get-CimInstance -Namespace $namespace -ClassName $className -ErrorAction Stop |
                            ForEach-Object { @{ Name = $_.AttributeName; Value = @($_.CurrentValue) -join ', ' } }
                    }
                }
                '^(HP|Hewlett)' {
                    $namespace = 'root/HP/InstrumentedBIOS'
                    Get-CimInstance -Namespace $namespace -ClassName HP_BIOSEnumeration -ErrorAction Stop |
                        ForEach-Object { @{ Name = $_.Name; Value = $_.CurrentValue } }
                }
                '^Lenovo' {
                    # Lenovo returns one "Name,Value" text for each setting. Unused entries are empty.
                    Get-CimInstance -Namespace 'root/wmi' -ClassName Lenovo_BiosSetting -ErrorAction Stop |
                        Where-Object { $_.CurrentSetting -match ',' } | ForEach-Object {
                            $name, $value = $_.CurrentSetting -split ',', 2
                            @{ Name = $name; Value = ($value -split ';')[0] }
                        }
                }
            })
    } catch {
        # Home models from these makers often lack this, and some need admin rights, so say so and carry on.
        $notListed.Value = "Could not be read on this model: $($_.Exception.Message)"
        return $notListed
    }
    foreach ($setting in ($settings | Where-Object { $_.Name -notmatch 'password|passphrase|PIN\b' })) {
        [PSCustomObject]@{ Setting = [string]$setting.Name; Value = [string]$setting.Value; Source = $Maker }
    }
}

function Get-PatchInventory {
    <#
    .SYNOPSIS
        Lists installed Windows patches, newest first.

    .EXAMPLE
        Get-PatchInventory
    #>
    [CmdletBinding()]
    param()

    foreach ($patch in (Get-HotFix -ErrorAction Stop | Sort-Object -Property InstalledOn -Descending)) {
        $installed = 'Not recorded'
        if ($patch.InstalledOn) { $installed = '{0:yyyy-MM-dd}' -f $patch.InstalledOn }
        [PSCustomObject]@{ Patch = $patch.HotFixID; Type = $patch.Description; Installed = $installed }
    }
}

function Get-UpdateHistory {
    <#
    .SYNOPSIS
        Lists Windows Update installs and removals from the last few days, newest first.

    .PARAMETER Days
        How many days back to look.

    .EXAMPLE
        Get-UpdateHistory -Days 90
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Days)

    $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $historyCount = $searcher.GetTotalHistoryCount()
    # QueryHistory fails when asked for zero entries.
    if ($historyCount -eq 0) { return }

    $since = (Get-Date).AddDays(-$Days)
    $actions = @{ 1 = 'Install'; 2 = 'Remove' }
    $outcomes = @('Not started', 'In progress', 'Done', 'Done with errors', 'Failed', 'Cancelled')
    foreach ($entry in $searcher.QueryHistory(0, $historyCount)) {
        if ($entry.Date -lt $since -or -not $entry.Title) { continue }
        [PSCustomObject]@{
            Date = $entry.Date
            Update = $entry.Title
            Action = [string]$actions[[int]$entry.Operation]
            Result = [string]$outcomes[[int]$entry.ResultCode]
            ErrorCode = '0x{0:X8}' -f $entry.HResult
        }
    }
}

function Get-UpdateHistoryInventory {
    <#
    .SYNOPSIS
        Lists recent update activity for the report, without the daily virus definition updates.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-UpdateHistoryInventory -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    # KB2267602 is Defender's definition update. It installs daily and would bury everything else.
    $entries = Get-UpdateHistory -Days $Settings.ChangeHistoryDays | Where-Object { $_.Update -notmatch 'KB2267602' }
    foreach ($entry in ($entries | Sort-Object -Property Date -Descending)) {
        $result = $entry.Result
        if ($result -in 'Failed', 'Cancelled') { $result += " ($($entry.ErrorCode))" }
        [PSCustomObject]@{
            Date = '{0:yyyy-MM-dd}' -f $entry.Date
            Update = $entry.Update
            Action = $entry.Action
            Result = $result
        }
    }
}

function Get-RecentDriverInventory {
    <#
    .SYNOPSIS
        Lists connected devices whose driver was installed or updated recently, newest first.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-RecentDriverInventory -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $since = (Get-Date).AddDays(-$Settings.ChangeHistoryDays)
    $devices = @{}
    foreach ($device in (Get-PnpDevice -PresentOnly -ErrorAction Stop)) { $devices[$device.InstanceId] = $device }
    if ($devices.Count -eq 0) { throw 'Windows listed no devices.' }

    $query = @{ InstanceId = @($devices.Keys); KeyName = 'DEVPKEY_Device_InstallDate'; ErrorAction = 'Stop' }
    $installDates = Get-PnpDeviceProperty @query | Where-Object { $_.Data -is [datetime] -and $_.Data -ge $since }
    foreach ($installDate in ($installDates | Sort-Object -Property Data -Descending)) {
        $device = $devices[$installDate.InstanceId]
        [PSCustomObject]@{
            Installed = '{0:yyyy-MM-dd HH:mm}' -f $installDate.Data
            Device = [string]$device.FriendlyName
            Type = [string]$device.Class
        }
    }
}

function Get-XmlValue {
    <#
    .SYNOPSIS
        Reads a named child element or attribute, or nothing when it is missing.

    .PARAMETER Node
        XML node to read from.

    .PARAMETER Name
        Element or attribute name.

    .EXAMPLE
        Get-XmlValue -Node $battery -Name 'CycleCount'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Xml.XmlNode]$Node,
        [Parameter(Mandatory)][string]$Name
    )

    $attribute = $Node.Attributes[$Name]
    if ($null -ne $attribute) { return $attribute.Value }
    $element = $Node.SelectSingleNode("*[local-name()='$Name']")
    if ($null -ne $element) { $element.InnerText }
}

function Get-BatteryReportXml {
    <#
    .SYNOPSIS
        Runs the Windows battery report and returns it as XML. The temporary file is deleted.

    .EXAMPLE
        Get-BatteryReportXml
    #>
    [CmdletBinding()]
    param()

    $temporaryFile = Join-Path -Path $env:TEMP -ChildPath "battery-$([guid]::NewGuid()).xml"
    try {
        $message = & "$env:SystemRoot\System32\powercfg.exe" /batteryreport /xml /output $temporaryFile
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -Path $temporaryFile)) {
            throw "powercfg could not write a battery report (code $LASTEXITCODE): $message"
        }
        $report = New-Object -TypeName System.Xml.XmlDocument
        $report.Load($temporaryFile)
        $report
    } finally {
        # The raw report holds the computer name and battery serial number, so don't leave it behind.
        if (Test-Path -Path $temporaryFile) { Remove-Item -Path $temporaryFile }
    }
}

function Get-BatteryInventory {
    <#
    .SYNOPSIS
        Returns each battery's capacity, health and charge cycles, or nothing when there is no battery.

    .EXAMPLE
        Get-BatteryInventory
    #>
    [CmdletBinding()]
    param()

    if (@(Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop).Count -eq 0) { return }

    $batteryNodes = @((Get-BatteryReportXml).SelectNodes("//*[local-name()='Batteries']/*[local-name()='Battery']"))
    if ($batteryNodes.Count -eq 0) { throw 'Windows sees a battery, but its battery report lists none.' }
    $number = 0
    foreach ($node in $batteryNodes) {
        $number++
        $designCapacity = [double](Get-XmlValue -Node $node -Name 'DesignCapacity')
        $fullCapacity = [double](Get-XmlValue -Node $node -Name 'FullChargeCapacity')
        $healthPercent = $null
        if ($designCapacity -gt 0 -and $fullCapacity -gt 0) {
            $healthPercent = [math]::Round(100 * $fullCapacity / $designCapacity)
        }
        # Many batteries report 0 cycles when they simply don't count them.
        $cycleCount = Get-XmlValue -Node $node -Name 'CycleCount'
        if (-not $cycleCount -or $cycleCount -eq '0') { $cycleCount = 'not reported' }
        [PSCustomObject]@{
            Number = $number
            HealthPercent = $healthPercent
            DesignCapacityWh = [math]::Round($designCapacity / 1000, 1)
            FullChargeCapacityWh = [math]::Round($fullCapacity / 1000, 1)
            CycleCount = $cycleCount
            Chemistry = [string](Get-XmlValue -Node $node -Name 'Chemistry')
        }
    }
}

function Get-BatteryHistory {
    <#
    .SYNOPSIS
        Returns the full-charge capacity at the end of each recorded month, for all batteries together.

    .EXAMPLE
        Get-BatteryHistory
    #>
    [CmdletBinding()]
    param()

    if (@(Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop).Count -eq 0) { return }

    $entries = foreach ($node in (Get-BatteryReportXml).SelectNodes("//*[local-name()='HistoryEntry']")) {
        $endDate = [string](Get-XmlValue -Node $node -Name 'LocalEndDate')
        $capacity = [double](Get-XmlValue -Node $node -Name 'FullChargeCapacity')
        if ($endDate.Length -ge 10 -and $capacity -gt 0) {
            [PSCustomObject]@{
                Date = $endDate.Substring(0, 10)
                FullChargeCapacityWh = [math]::Round($capacity / 1000, 1)
            }
        }
    }
    # Dates are year first, so sorting them as text puts them in time order. The month is the first 7 characters.
    foreach ($month in ($entries | Sort-Object -Property Date | Group-Object -Property { $_.Date.Substring(0, 7) })) {
        $month.Group[-1]
    }
}

function Get-DriverInventory {
    <#
    .SYNOPSIS
        Lists installed device drivers with version, date and signing, newest first.

    .EXAMPLE
        Get-DriverInventory
    #>
    [CmdletBinding()]
    param()

    $drivers = Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction Stop |
        Where-Object { $_.DeviceName -and $_.DriverVersion }
    $listed = foreach ($sameDriver in ($drivers | Group-Object -Property DeviceName, DriverVersion)) {
        $driver = $sameDriver.Group[0]
        $driverDate = ''
        if ($driver.DriverDate) { $driverDate = '{0:yyyy-MM-dd}' -f $driver.DriverDate }
        [PSCustomObject]@{
            Device = $driver.DeviceName
            Type = [string]$driver.DeviceClass
            Provider = [string]$driver.DriverProviderName
            Version = $driver.DriverVersion
            Date = $driverDate
            Signed = [bool]$driver.IsSigned
            Copies = $sameDriver.Count
        }
    }
    $listed | Sort-Object -Property Date -Descending
}

function Get-StartupInventory {
    <#
    .SYNOPSIS
        Lists programs that start with Windows or at sign-in.

    .EXAMPLE
        Get-StartupInventory
    #>
    [CmdletBinding()]
    param()

    $entries = Get-CimInstance -ClassName Win32_StartupCommand -ErrorAction Stop | Sort-Object -Property Name
    foreach ($entry in $entries) {
        [PSCustomObject]@{ Name = $entry.Name; Command = [string]$entry.Command }
    }
}

function Get-RecentSoftwareInventory {
    <#
    .SYNOPSIS
        Lists programs installed or updated in the last few days, newest first.

    .DESCRIPTION
        Reads the same registry keys as Installed apps. Store apps, and programs that don't record
        an install date, are not listed.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-RecentSoftwareInventory -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    # Install dates are stored as text, year first, such as 20261219.
    $since = (Get-Date).AddDays(-$Settings.ChangeHistoryDays).ToString('yyyyMMdd')
    $uninstallKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $programs = foreach ($uninstallKey in ($uninstallKeys | Where-Object { Test-Path -Path $_ })) {
        foreach ($programKey in (Get-ChildItem -Path $uninstallKey)) {
            $installDate = [string]$programKey.GetValue('InstallDate')
            $programName = [string]$programKey.GetValue('DisplayName')
            if ($programName -and $installDate -match '^\d{8}$' -and $installDate -ge $since) {
                [PSCustomObject]@{
                    Name = $programName
                    Version = [string]$programKey.GetValue('DisplayVersion')
                    Publisher = [string]$programKey.GetValue('Publisher')
                    Installed = $installDate.Insert(6, '-').Insert(4, '-')
                }
            }
        }
    }
    $programs | Sort-Object -Property Installed, Name -Descending -Unique
}

function Get-LogLocation {
    <#
    .SYNOPSIS
        Lists the Windows logs most useful for troubleshooting, and whether each one exists here.

    .EXAMPLE
        Get-LogLocation
    #>
    [CmdletBinding()]
    param()

    $windows = $env:SystemRoot
    # The leading comma keeps each row as one entry.
    $locations = @(
        , @('Event logs', "$windows\System32\winevt\Logs", 'Crashes, errors and warnings. Open in Event Viewer.')
        , @('Windows component log', "$windows\Logs\CBS\CBS.log", 'System file repairs and update installs')
        , @('Windows image log', "$windows\Logs\DISM\dism.log", 'DISM repairs and feature changes')
        , @('Driver install log', "$windows\INF\setupapi.dev.log", 'Every driver and device install')
        , @('Windows setup errors', "$windows\Panther\setuperr.log", 'Errors from Windows setup and upgrades')
        , @('Blue screen dumps', "$windows\Minidump", 'One file for each blue screen. Open with WinDbg.')
        , @('App crash reports', "$env:ProgramData\Microsoft\Windows\WER\ReportArchive", 'Crash reports Windows saved')
    )
    foreach ($location in $locations) {
        $folder = $location[1]
        # A path with a file extension is a file; the link should open the folder that holds it.
        if ([System.IO.Path]::HasExtension($folder)) { $folder = Split-Path -Path $folder -Parent }
        [PSCustomObject]@{
            Name = $location[0]
            Path = $location[1]
            Folder = $folder
            Purpose = $location[2]
            Exists = Test-Path -Path $location[1]
        }
    }
}

function Get-EventSummary {
    <#
    .SYNOPSIS
        Groups recent errors and warnings from the System and Application logs, most frequent first.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-EventSummary -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $limits = $Settings.LogExport
    foreach ($logName in 'System', 'Application') {
        # Levels 1, 2 and 3 are critical, error and warning.
        $filter = @{ LogName = $logName; Level = 1, 2, 3; StartTime = (Get-Date).AddDays(-$Settings.HistoryDays) }
        $events = @()
        try {
            $events = @(Get-WinEvent -FilterHashtable $filter -MaxEvents $limits.MaxEvents -ErrorAction Stop)
        } catch {
            # Windows raises an error when nothing matches. That is a real "none"; any other error is a failure.
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
        }

        $groups = @($events | Group-Object -Property ProviderName, Id | Sort-Object -Property Count -Descending)
        $listed = foreach ($group in ($groups | Select-Object -First $limits.MaxEventGroups)) {
            $newest = $group.Group[0]
            # Put the message on one line and cut it, so one long event can't crowd out the rest.
            $message = ([string]$newest.Message -replace '\s+', ' ').Trim()
            if ($message.Length -gt $limits.MaxMessageChars) {
                $message = $message.Substring(0, $limits.MaxMessageChars) + '...'
            }
            [PSCustomObject]@{
                Source = $newest.ProviderName
                EventId = $newest.Id
                Level = @('', 'Critical', 'Error', 'Warning')[$newest.Level]
                Count = $group.Count
                First = '{0:yyyy-MM-dd HH:mm}' -f $group.Group[-1].TimeCreated
                Last = '{0:yyyy-MM-dd HH:mm}' -f $newest.TimeCreated
                LatestMessage = $message
            }
        }
        [PSCustomObject]@{
            LogName = $logName
            EventCount = $events.Count
            ReachedEventLimit = $events.Count -ge $limits.MaxEvents
            GroupsLeftOut = [math]::Max(0, $groups.Count - $limits.MaxEventGroups)
            Groups = @($listed)
        }
    }
}

function Read-LogTail {
    <#
    .SYNOPSIS
        Reads the end of a text log, even while Windows is writing to it.

    .PARAMETER Path
        Log file.

    .PARAMETER MaxMB
        How much of the end of the file to read.

    .EXAMPLE
        Read-LogTail -Path 'C:\Windows\Logs\CBS\CBS.log' -MaxMB 5
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][int]$MaxMB
    )

    $stream = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        $maxBytes = $MaxMB * 1MB
        if ($stream.Length -gt $maxBytes) { [void]$stream.Seek(-$maxBytes, 'End') }
        $reader = New-Object -TypeName System.IO.StreamReader -ArgumentList $stream
        $reader.ReadToEnd() -split '\r?\n'
    } finally {
        $stream.Dispose()
    }
}

function Get-TextLogError {
    <#
    .SYNOPSIS
        Returns the latest error lines from the main Windows text logs.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-TextLogError -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $limits = $Settings.LogExport
    # CBS and DISM write the level after the time. The driver log marks errors with !!! at the start of a line.
    $errorPatterns = @{
        'Windows component log' = '^\S+ \S+ Error\b'
        'Windows image log' = '^\S+ \S+ Error\b'
        'Driver install log' = '^!!!'
        'Windows setup errors' = '\S'
    }
    foreach ($log in (Get-LogLocation | Where-Object { $errorPatterns.ContainsKey($_.Name) })) {
        $result = [PSCustomObject]@{ Name = $log.Name; Path = $log.Path; Note = ''; Lines = @() }
        if (-not $log.Exists) {
            $result.Note = 'Not on this device'
        } else {
            try {
                $allLines = @(Read-LogTail -Path $log.Path -MaxMB $limits.MaxFileReadMB)
                $errorLines = @($allLines | Where-Object { $_ -match $errorPatterns[$log.Name] })
                $result.Lines = @($errorLines | Select-Object -Last $limits.MaxLinesPerFile)
                $result.Note = "$($errorLines.Count) error lines in the last $($limits.MaxFileReadMB) MB of the file"
            } catch {
                # One locked or protected log shouldn't lose the others.
                $result.Note = "Could not be read: $($_.Exception.Message)"
            }
        }
        $result
    }
}

Export-ModuleMember -Function @(
    'Get-DeviceSummary', 'Get-NetworkInventory', 'Get-MemoryInventory', 'Get-FirmwareInventory'
    'Get-PatchInventory', 'Get-UpdateHistory', 'Get-UpdateHistoryInventory', 'Get-RecentDriverInventory'
    'Get-BatteryInventory', 'Get-BatteryHistory', 'Get-DriverInventory'
    'Get-StartupInventory', 'Get-RecentSoftwareInventory', 'Get-LogLocation', 'Get-EventSummary', 'Get-TextLogError'
)
