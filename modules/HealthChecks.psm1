#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only Windows 11 health checks. Each check returns one or more results in the same shape.

.DESCRIPTION
    Every check takes the settings from config\HealthSettings.psd1 and only reads from the device.
    A check that can't get an answer says so or throws; it never reports the item as healthy.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'DeviceInventory.psm1')

#region Shared helpers

function ConvertTo-HealthResult {
    <#
    .SYNOPSIS
        Builds one result in the shape that every check returns.

    .PARAMETER Name
        What was checked, in plain words.

    .PARAMETER Status
        Healthy, Warning, Problem, CouldNotCheck, or NotApplicable when the device has nothing to check.

    .PARAMETER Value
        What was found.

    .PARAMETER Threshold
        What counts as healthy.

    .PARAMETER Fix
        What to do about it. Leave empty for a healthy result.

    .PARAMETER Details
        Extra lines for the details section.

    .PARAMETER Reason
        Why it could not be checked: NeedsAdmin, NotReported, Failed or TimedOut.

    .EXAMPLE
        ConvertTo-HealthResult -Name 'Uptime' -Status 'Healthy' -Value '2 days' -Threshold 'Under 14 days'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Name,
        [Parameter(Mandatory)]
        [ValidateSet('Healthy', 'Warning', 'Problem', 'CouldNotCheck', 'NotApplicable')]
        [string]$Status,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Value,
        [string]$Threshold = '',
        [string]$Fix = '',
        [string[]]$Details = @(),
        [ValidateSet('', 'NeedsAdmin', 'NotReported', 'Failed', 'TimedOut')][string]$Reason = ''
    )

    [PSCustomObject]@{
        Name = $Name
        Status = $Status
        Value = $Value
        Threshold = $Threshold
        Fix = $Fix
        Details = $Details
        Reason = $Reason
    }
}

function Get-HighValueStatus {
    <#
    .SYNOPSIS
        Rates a number where higher is worse.

    .PARAMETER Value
        The number to rate.

    .PARAMETER Warning
        Warning from this number up.

    .PARAMETER Problem
        Problem from this number up.

    .EXAMPLE
        Get-HighValueStatus -Value 4 -Warning 3 -Problem 7
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][double]$Value,
        [Parameter(Mandatory)][double]$Warning,
        [double]$Problem = [double]::MaxValue
    )

    if ($Value -ge $Problem) { return 'Problem' }
    if ($Value -ge $Warning) { return 'Warning' }
    'Healthy'
}

function Get-RegistryValue {
    <#
    .SYNOPSIS
        Reads one registry value, or returns nothing when the key or value is missing.

    .PARAMETER Path
        Registry key, such as HKLM:\SOFTWARE\Example.

    .PARAMETER Name
        Value name.

    .EXAMPLE
        Get-RegistryValue -Path 'HKLM:\SOFTWARE\Example' -Name 'Version'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )

    if (-not (Test-Path -Path $Path)) { return }
    $properties = Get-ItemProperty -Path $Path
    if ($properties.PSObject.Properties[$Name]) { $properties.$Name }
}

function Get-RecentEvent {
    <#
    .SYNOPSIS
        Returns events with the given IDs from the last few days, or nothing when there are none.

    .PARAMETER LogName
        Event log, such as System.

    .PARAMETER Id
        Event IDs to find.

    .PARAMETER Days
        How many days back to look.

    .EXAMPLE
        Get-RecentEvent -LogName 'System' -Id 41 -Days 30
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LogName,
        [Parameter(Mandatory)][int[]]$Id,
        [Parameter(Mandatory)][int]$Days
    )

    $filter = @{ LogName = $LogName; Id = $Id; StartTime = (Get-Date).AddDays(-$Days) }
    try {
        Get-WinEvent -FilterHashtable $filter -ErrorAction Stop
    } catch {
        # Windows raises an error when nothing matches. That is a real "none"; any other error is a failure.
        if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
    }
}

function Get-EventLogCoverage {
    <#
    .SYNOPSIS
        Says how many of the requested days the event log still holds.

    .PARAMETER LogName
        Event log, such as System.

    .PARAMETER Days
        How many days back the check looks.

    .EXAMPLE
        Get-EventLogCoverage -LogName 'System' -Days 30
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$LogName,
        [Parameter(Mandatory)][int]$Days
    )

    # Windows overwrites old events, so "none found" only covers the days the log still holds.
    $oldestEvent = Get-WinEvent -LogName $LogName -Oldest -MaxEvents 1 -ErrorAction Stop
    $heldDays = [math]::Floor(((Get-Date) - $oldestEvent.TimeCreated).TotalDays)
    $coveredDays = [math]::Min($Days, $heldDays)
    if ($coveredDays -lt $Days) {
        return "The $LogName log only goes back $coveredDays days, so older events are not counted."
    }
    "The $LogName log covers the full $Days days."
}

function Get-EventDataValue {
    <#
    .SYNOPSIS
        Reads one named value from an event's data.

    .PARAMETER EventRecord
        Event from Get-WinEvent.

    .PARAMETER Name
        Name of the data item, such as BugcheckCode.

    .EXAMPLE
        Get-EventDataValue -EventRecord $event -Name 'BugcheckCode'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$EventRecord,
        [Parameter(Mandatory)][string]$Name
    )

    $eventXml = [xml]$EventRecord.ToXml()
    $node = $eventXml.SelectSingleNode("//*[local-name()='Data'][@Name='$Name']")
    if ($null -ne $node) { $node.InnerText }
}

function Get-EventDateLine {
    <#
    .SYNOPSIS
        Lists when events happened, newest first, up to ten.

    .PARAMETER EventRecord
        Events from Get-WinEvent.

    .PARAMETER Label
        Text to put before each date.

    .EXAMPLE
        Get-EventDateLine -EventRecord $events -Label 'Blue screen'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$EventRecord,
        [Parameter(Mandatory)][string]$Label
    )

    $newestFirst = $EventRecord | Sort-Object -Property TimeCreated -Descending | Select-Object -First 10
    foreach ($record in $newestFirst) {
        '{0}: {1:yyyy-MM-dd HH:mm}' -f $Label, $record.TimeCreated
    }
}

#endregion

#region Storage

function Get-FreeSpaceCheck {
    <#
    .SYNOPSIS
        Checks free space on every fixed drive that has a letter.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-FreeSpaceCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $limits = $Settings.FreeSpace
    $threshold = "Over $($limits.WarningPercent)% or $($limits.WarningGB) GB free"
    # DriveType 3 is a local fixed disk.
    $drives = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)

    foreach ($drive in $drives) {
        $name = "Free space on drive $($drive.DeviceID.TrimEnd(':'))"
        if (-not $drive.Size) {
            $result = @{
                Name = $name
                Status = 'CouldNotCheck'
                Reason = 'NotReported'
                Threshold = $threshold
                Value = 'Windows reports no size for this drive. It may be locked.'
            }
            ConvertTo-HealthResult @result
            continue
        }

        $freeGB = $drive.FreeSpace / 1GB
        $freePercent = 100 * $drive.FreeSpace / $drive.Size
        $status = 'Healthy'
        if ($freePercent -lt $limits.ProblemPercent -and $freeGB -lt $limits.ProblemGB) {
            $status = 'Problem'
        } elseif ($freePercent -lt $limits.WarningPercent -and $freeGB -lt $limits.WarningGB) {
            $status = 'Warning'
        }

        $fix = ''
        if ($status -ne 'Healthy') {
            $fix = 'Open Settings > System > Storage and use Cleanup recommendations, or move large files elsewhere.'
        }
        $value = '{0:N0} GB free of {1:N0} GB ({2:N0}%)' -f $freeGB, ($drive.Size / 1GB), $freePercent
        ConvertTo-HealthResult -Name $name -Status $status -Value $value -Threshold $threshold -Fix $fix
    }
}

function Get-DriveHealthCheck {
    <#
    .SYNOPSIS
        Reads the health that Windows reports for each physical drive.

    .EXAMPLE
        Get-DriveHealthCheck
    #>
    [CmdletBinding()]
    param()

    foreach ($disk in @(Get-PhysicalDisk -ErrorAction Stop)) {
        $reportedHealth = [string]$disk.HealthStatus
        $common = @{
            Name = "Drive health: $($disk.FriendlyName)"
            Value = "Windows reports: $reportedHealth"
            Threshold = 'Healthy'
            Details = @("Type: $($disk.MediaType), connected by $($disk.BusType)")
        }
        $backUpFirst = 'Back up this drive now, then run the drive maker''s test tool and plan a replacement.'
        switch ($reportedHealth) {
            'Healthy' { ConvertTo-HealthResult @common -Status 'Healthy' }
            'Warning' { ConvertTo-HealthResult @common -Status 'Warning' -Fix $backUpFirst }
            'Unhealthy' { ConvertTo-HealthResult @common -Status 'Problem' -Fix $backUpFirst }
            default { ConvertTo-HealthResult @common -Status 'CouldNotCheck' -Reason 'NotReported' }
        }
    }
}

function Get-DriveWearCheck {
    <#
    .SYNOPSIS
        Checks wear and uncorrected errors on each physical drive. Needs admin rights.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-DriveWearCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $limits = $Settings.DriveWear
    $threshold = "Wear under $($limits.WarningPercent)% and no uncorrected errors"

    foreach ($disk in @(Get-PhysicalDisk -ErrorAction Stop)) {
        $name = "Drive wear: $($disk.FriendlyName)"
        $counter = $disk | Get-StorageReliabilityCounter -ErrorAction Stop
        if ($null -eq $counter -or $null -eq $counter.Wear) {
            $result = @{
                Name = $name
                Status = 'CouldNotCheck'
                Reason = 'NotReported'
                Threshold = $threshold
                Value = 'This drive doesn''t report its wear to Windows.'
            }
            ConvertTo-HealthResult @result
            continue
        }

        # A counter the drive doesn't support comes back empty; that is not the same as zero errors.
        $errorCounts = @($counter.ReadErrorsUncorrected, $counter.WriteErrorsUncorrected) |
            Where-Object { $null -ne $_ }
        $errorsReported = @($errorCounts).Count -gt 0
        $uncorrectedErrors = 0
        if ($errorsReported) { $uncorrectedErrors = ($errorCounts | Measure-Object -Sum).Sum }

        $rating = @{
            Value = $counter.Wear
            Warning = $limits.WarningPercent
            Problem = $limits.ProblemPercent
        }
        $status = Get-HighValueStatus @rating
        if ($uncorrectedErrors -gt 0 -and $status -eq 'Healthy') { $status = 'Warning' }

        $errorText = 'uncorrected errors not reported'
        if ($errorsReported) { $errorText = "$uncorrectedErrors uncorrected errors" }
        $fix = ''
        if ($status -ne 'Healthy') { $fix = 'Back up this drive and plan a replacement.' }

        $details = @()
        if ($counter.Temperature) { $details += "Temperature: $($counter.Temperature) C" }
        if ($counter.PowerOnHours) { $details += "Powered on for $($counter.PowerOnHours) hours" }
        $result = @{
            Name = $name
            Status = $status
            Value = "$($counter.Wear)% worn, $errorText"
            Threshold = $threshold
            Fix = $fix
            Details = $details
        }
        ConvertTo-HealthResult @result
    }
}

function Get-DiskErrorCheck {
    <#
    .SYNOPSIS
        Looks for disk and file system errors in the System log.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-DiskErrorCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $meanings = @{
        7 = 'Bad block on a drive'
        51 = 'Error while paging to a drive'
        55 = 'File system damage'
        129 = 'Drive stopped answering and was reset'
        153 = 'Read or write had to be retried'
    }

    # Other programs reuse these event IDs, so keep only events from storage sources.
    $diskEvents = @(Get-RecentEvent -LogName 'System' -Id @($meanings.Keys) -Days $days |
            Where-Object { $_.ProviderName -match '^(disk|(Microsoft-Windows-)?Ntfs|stor.*|iaStor.*)$' })

    $status = 'Healthy'
    $fix = ''
    if ($diskEvents.Count -gt 0) {
        $status = 'Warning'
        $fix = 'Back up first. Then check cables on desktop PCs, run "chkdsk" and watch if the errors return.'
    }
    if (@($diskEvents | Where-Object { $_.Id -in 7, 55 }).Count -gt 0) { $status = 'Problem' }

    $details = @(Get-EventLogCoverage -LogName 'System' -Days $days)
    foreach ($group in ($diskEvents | Group-Object -Property Id)) {
        $details += "$($meanings[[int]$group.Name]) (event $($group.Name)): $($group.Count)"
    }
    $result = @{
        Name = 'Disk errors'
        Status = $status
        Threshold = 'None'
        Fix = $fix
        Details = $details
        Value = "$($diskEvents.Count) in the last $days days"
    }
    ConvertTo-HealthResult @result
}

#endregion

#region Stability

function Get-BlueScreenCheck {
    <#
    .SYNOPSIS
        Counts blue screens (stop errors).

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-BlueScreenCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $limits = $Settings.BlueScreens
    $bugcheckReports = @(Get-RecentEvent -LogName 'System' -Id 1001 -Days $days |
            Where-Object { $_.ProviderName -in 'Microsoft-Windows-WER-SystemErrorReporting', 'BugCheck' })
    $crashRestarts = @(Get-RecentEvent -LogName 'System' -Id 41 -Days $days | Where-Object {
            $_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and
            [long](Get-EventDataValue -EventRecord $_ -Name 'BugcheckCode') -ne 0
        })

    # One blue screen usually logs both events, but either can be missing. Use the longer list, not the sum.
    $blueScreens = $bugcheckReports
    if ($crashRestarts.Count -gt $bugcheckReports.Count) { $blueScreens = $crashRestarts }

    $status = Get-HighValueStatus -Value $blueScreens.Count -Warning $limits.WarningCount -Problem $limits.ProblemCount
    $fix = ''
    if ($status -ne 'Healthy') {
        $fix = 'Install driver and firmware updates from the PC maker, and undo any recent hardware or driver change.'
    }
    $details = @(Get-EventLogCoverage -LogName 'System' -Days $days)
    $details += @(Get-EventDateLine -EventRecord $blueScreens -Label 'Blue screen')
    foreach ($restart in ($crashRestarts | Select-Object -First 10)) {
        $code = [long](Get-EventDataValue -EventRecord $restart -Name 'BugcheckCode')
        $details += 'Stop code 0x{0:X8} on {1:yyyy-MM-dd HH:mm}' -f $code, $restart.TimeCreated
    }
    $result = @{
        Name = 'Blue screens'
        Status = $status
        Threshold = 'None'
        Fix = $fix
        Details = $details
        Value = "$($blueScreens.Count) in the last $days days"
    }
    ConvertTo-HealthResult @result
}

function Get-AbruptShutdownCheck {
    <#
    .SYNOPSIS
        Counts restarts with no clean shutdown and no blue screen, such as power loss or a freeze.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-AbruptShutdownCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $limits = $Settings.AbruptShutdowns
    $abruptRestarts = @(Get-RecentEvent -LogName 'System' -Id 41 -Days $days | Where-Object {
            $_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and
            [long](Get-EventDataValue -EventRecord $_ -Name 'BugcheckCode') -eq 0
        })
    $heldPowerButton = @($abruptRestarts | Where-Object {
            [long](Get-EventDataValue -EventRecord $_ -Name 'PowerButtonTimestamp') -ne 0
        })

    $rating = @{
        Value = $abruptRestarts.Count
        Warning = $limits.WarningCount
        Problem = $limits.ProblemCount
    }
    $status = Get-HighValueStatus @rating
    $fix = ''
    if ($status -ne 'Healthy') {
        $fix = 'If you didn''t cut the power yourself, check the power supply, battery, overheating and freezes.'
    }
    $details = @(Get-EventLogCoverage -LogName 'System' -Days $days)
    $details += "Power button held down: $($heldPowerButton.Count)"
    $details += @(Get-EventDateLine -EventRecord $abruptRestarts -Label 'Abrupt restart')
    $result = @{
        Name = 'Abrupt shutdowns'
        Status = $status
        Threshold = 'None'
        Fix = $fix
        Details = $details
        Value = "$($abruptRestarts.Count) in the last $days days"
    }
    ConvertTo-HealthResult @result
}

function Get-AppCrashCheck {
    <#
    .SYNOPSIS
        Finds apps that keep crashing or freezing.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-AppCrashCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $perAppLimit = $Settings.AppCrashes.WarningCountPerApp
    $crashEvents = @(Get-RecentEvent -LogName 'Application' -Id 1000, 1002 -Days $days |
            Where-Object { $_.ProviderName -in 'Application Error', 'Application Hang' })
    # The first data item of both events is the program's file name.
    $crashesByApp = @($crashEvents | Group-Object -Property { [string]$_.Properties[0].Value } |
            Sort-Object -Property Count -Descending)
    $repeatCrashers = @($crashesByApp | Where-Object { $_.Count -ge $perAppLimit })

    $status = 'Healthy'
    $fix = ''
    if ($repeatCrashers.Count -gt 0) {
        $status = 'Warning'
        $fix = "Update, repair or reinstall: $($repeatCrashers.Name -join ', ')."
    }
    $details = @(Get-EventLogCoverage -LogName 'Application' -Days $days)
    foreach ($app in ($crashesByApp | Select-Object -First 5)) { $details += "$($app.Name): $($app.Count)" }
    $result = @{
        Name = 'App crashes and freezes'
        Status = $status
        Fix = $fix
        Details = $details
        Value = "$($crashEvents.Count) in the last $days days"
        Threshold = "Under $perAppLimit for any one app"
    }
    ConvertTo-HealthResult @result
}

function Get-ReliabilityCheck {
    <#
    .SYNOPSIS
        Reads the 1 to 10 stability score from Windows Reliability Monitor.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-ReliabilityCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $limits = $Settings.ReliabilityIndex
    $threshold = "$($limits.WarningBelow) or higher out of 10"
    $latest = Get-CimInstance -ClassName Win32_ReliabilityStabilityMetrics -ErrorAction Stop |
        Sort-Object -Property TimeGenerated -Descending | Select-Object -First 1
    if ($null -eq $latest) {
        $result = @{
            Name = 'Reliability score'
            Status = 'CouldNotCheck'
            Reason = 'NotReported'
            Value = 'Windows has no reliability data on this device.'
            Threshold = $threshold
        }
        return ConvertTo-HealthResult @result
    }

    $score = [math]::Round($latest.SystemStabilityIndex, 1)
    $status = 'Healthy'
    if ($score -lt $limits.ProblemBelow) {
        $status = 'Problem'
    } elseif ($score -lt $limits.WarningBelow) {
        $status = 'Warning'
    }
    $fix = ''
    if ($status -ne 'Healthy') { $fix = 'Run "perfmon /rel" to see which days and programs pulled the score down.' }
    $result = @{
        Name = 'Reliability score'
        Status = $status
        Value = "$score out of 10"
        Fix = $fix
        Threshold = $threshold
        Details = @('Scored {0:yyyy-MM-dd HH:mm}' -f $latest.TimeGenerated)
    }
    ConvertTo-HealthResult @result
}

function Get-UptimeCheck {
    <#
    .SYNOPSIS
        Checks how long ago Windows last fully started.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-UptimeCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $warningDays = $Settings.UptimeDays.Warning
    $lastStart = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
    $uptimeDays = [math]::Floor(((Get-Date) - $lastStart).TotalDays)
    $status = Get-HighValueStatus -Value $uptimeDays -Warning $warningDays
    $fix = ''
    if ($status -ne 'Healthy') {
        # With Fast Startup on, Shut down saves the Windows session instead of ending it.
        $fix = 'Choose Restart, not Shut down. Shut down may not fully restart Windows.'
    }
    $result = @{
        Name = 'Time since last restart'
        Status = $status
        Value = "$uptimeDays days"
        Fix = $fix
        Threshold = "Under $warningDays days"
        Details = @('Last start: {0:yyyy-MM-dd HH:mm}' -f $lastStart)
    }
    ConvertTo-HealthResult @result
}

#endregion

#region Updates

function Get-WindowsVersionCheck {
    <#
    .SYNOPSIS
        Checks whether this Windows 11 version still gets updates from Microsoft.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-WindowsVersionCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $build = [int](Get-RegistryValue -Path $key -Name 'CurrentBuild')
    $revision = Get-RegistryValue -Path $key -Name 'UBR'
    $edition = [string](Get-RegistryValue -Path $key -Name 'EditionID')
    $release = $Settings.WindowsReleases | Where-Object { $_.Build -eq $build }
    $common = @{ Name = 'Windows version support'; Threshold = 'Still gets updates from Microsoft' }

    # Long-term (LTSC) editions end in S and have their own dates, which the settings file doesn't hold.
    $isLongTermEdition = $edition -match '^(IoT)?EnterpriseS'
    $isHomeOrPro = $edition -match '^(Core|Professional)'
    $isEnterprise = $edition -match '^(Enterprise|Education|IoTEnterprise|ServerRdsh)'
    if ($null -eq $release -or $isLongTermEdition -or -not ($isHomeOrPro -or $isEnterprise)) {
        return ConvertTo-HealthResult @common -Status 'CouldNotCheck' -Reason 'NotReported' -Value (
            "Build $build.$revision ($edition) is not in the settings file. Add it from Microsoft's release page.")
    }

    $endText = $release.EnterpriseEnd
    if ($isHomeOrPro) { $endText = $release.HomeProEnd }
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $lastUpdateDay = [datetime]::ParseExact($endText, 'yyyy-MM-dd', $culture)
    $daysLeft = [math]::Floor(($lastUpdateDay - (Get-Date).Date).TotalDays)

    $status = 'Healthy'
    $value = "$($release.Version), updates until $endText"
    $fix = ''
    if ($daysLeft -lt 0) {
        $status = 'Problem'
        $value = "$($release.Version), updates ended $endText"
        $fix = 'Install the newest Windows 11 version from Settings > Windows Update.'
    } elseif ($daysLeft -le $Settings.SupportEndDays.Warning) {
        $status = 'Warning'
        $fix = "Move to a newer Windows 11 version within $daysLeft days."
    }
    $result = @{
        Status = $status
        Value = $value
        Fix = $fix
        Details = @("Build $build.$revision, edition $edition")
    }
    ConvertTo-HealthResult @common @result
}

function Get-SecurityUpdateCheck {
    <#
    .SYNOPSIS
        Checks how long ago the last Windows security update was installed.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-SecurityUpdateCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $limits = $Settings.SecurityUpdateDays
    $threshold = "Under $($limits.Warning) days ago"
    $latest = Get-HotFix -ErrorAction Stop |
        Where-Object { $_.Description -eq 'Security Update' -and $_.InstalledOn } |
        Sort-Object -Property InstalledOn -Descending | Select-Object -First 1
    if ($null -eq $latest) {
        $result = @{
            Name = 'Last security update'
            Status = 'CouldNotCheck'
            Reason = 'NotReported'
            Value = 'Windows lists no security update with an install date.'
            Threshold = $threshold
        }
        return ConvertTo-HealthResult @result
    }

    $ageDays = [math]::Floor(((Get-Date) - $latest.InstalledOn).TotalDays)
    $status = Get-HighValueStatus -Value $ageDays -Warning $limits.Warning -Problem $limits.Problem
    $fix = ''
    if ($status -ne 'Healthy') { $fix = 'Open Settings > Windows Update and install what is waiting.' }
    $result = @{
        Name = 'Last security update'
        Status = $status
        Threshold = $threshold
        Fix = $fix
        Value = "$($latest.HotFixID), $ageDays days ago"
        Details = @('Installed {0:yyyy-MM-dd}' -f $latest.InstalledOn)
    }
    ConvertTo-HealthResult @result
}

function Get-FailedUpdateCheck {
    <#
    .SYNOPSIS
        Finds recent updates that failed and have not installed since.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-FailedUpdateCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $recentInstalls = @(Get-UpdateHistory -Days $days | Where-Object { $_.Action -eq 'Install' })
    $stillFailing = @()
    foreach ($attempts in ($recentInstalls | Group-Object -Property Update)) {
        $newest = $attempts.Group | Sort-Object -Property Date -Descending | Select-Object -First 1
        if ($newest.Result -in 'Failed', 'Cancelled') {
            $stillFailing += "$($newest.Update) (error $($newest.ErrorCode))"
        }
    }

    $status = 'Healthy'
    $fix = ''
    if ($stillFailing.Count -gt 0) {
        $status = 'Warning'
        $fix = 'Restart, then retry in Settings > Windows Update. If it fails again, look up the error code.'
    }
    $details = @("$($recentInstalls.Count) install attempts in the last $days days") + $stillFailing
    $result = @{
        Name = 'Failed updates'
        Status = $status
        Threshold = 'None'
        Fix = $fix
        Details = $details
        Value = "$($stillFailing.Count) still failing"
    }
    ConvertTo-HealthResult @result
}

function Get-PendingRestartCheck {
    <#
    .SYNOPSIS
        Checks whether Windows is waiting for a restart to finish an update.

    .EXAMPLE
        Get-PendingRestartCheck
    #>
    [CmdletBinding()]
    param()

    $currentVersion = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion'
    $waiting = @()
    if (Test-Path -Path "$currentVersion\Component Based Servicing\RebootPending") {
        $waiting += 'Windows component changes are waiting'
    }
    if (Test-Path -Path "$currentVersion\WindowsUpdate\Auto Update\RebootRequired") {
        $waiting += 'Windows Update is waiting'
    }

    $details = $waiting
    $sessionManager = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
    if (Get-RegistryValue -Path $sessionManager -Name 'PendingFileRenameOperations') {
        # Ordinary apps set this all the time, so it is worth a note but not a warning.
        $details += 'Some files will be replaced at the next restart. This is common and not counted.'
    }

    if ($waiting.Count -gt 0) {
        $result = @{
            Name = 'Pending restart'
            Status = 'Warning'
            Value = 'Restart needed'
            Threshold = 'No restart waiting'
            Fix = 'Save your work and restart.'
            Details = $details
        }
        return ConvertTo-HealthResult @result
    }
    $result = @{
        Name = 'Pending restart'
        Status = 'Healthy'
        Value = 'None waiting'
        Threshold = 'No restart waiting'
        Details = $details
    }
    ConvertTo-HealthResult @result
}

#endregion

#region Security

function Get-AntivirusCheck {
    <#
    .SYNOPSIS
        Checks that antivirus is on, its definitions are recent and a scan ran lately.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-AntivirusCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $antivirusQuery = @{ Namespace = 'root/SecurityCenter2'; ClassName = 'AntiVirusProduct'; ErrorAction = 'Stop' }
    $otherAntivirus = @(Get-CimInstance @antivirusQuery | Where-Object { $_.displayName -notmatch 'Defender' })
    $threshold = 'Real-time protection on'
    $defender = $null
    try {
        $defender = Get-MpComputerStatus -ErrorAction Stop
    } catch {
        # Defender's service can be off when another antivirus is installed. Without one, this is a real failure.
        if ($otherAntivirus.Count -eq 0) { throw }
    }

    if ($null -ne $defender -and $defender.RealTimeProtectionEnabled) {
        $result = @{
            Name = 'Antivirus'
            Status = 'Healthy'
            Threshold = $threshold
            Value = 'Microsoft Defender real-time protection is on'
        }
        ConvertTo-HealthResult @result
        return Get-DefenderFreshness -DefenderStatus $defender -Settings $Settings
    }
    if ($otherAntivirus.Count -gt 0) {
        # Windows doesn't document how to read another antivirus product's state, so don't guess at it.
        $result = @{
            Name = 'Antivirus'
            Status = 'CouldNotCheck'
            Reason = 'NotReported'
            Value = "Another antivirus is installed: $($otherAntivirus.displayName -join ', ')"
            Threshold = $threshold
            Fix = 'Open that program and confirm it is on and up to date.'
        }
        return ConvertTo-HealthResult @result
    }
    $result = @{
        Name = 'Antivirus'
        Status = 'Problem'
        Value = 'Real-time protection is off'
        Threshold = $threshold
        Fix = 'Open Windows Security > Virus & threat protection and turn on real-time protection.'
    }
    ConvertTo-HealthResult @result
}

function Get-DefenderFreshness {
    <#
    .SYNOPSIS
        Rates the age of Defender's definitions and last scan.

    .PARAMETER DefenderStatus
        Output of Get-MpComputerStatus.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-DefenderFreshness -DefenderStatus (Get-MpComputerStatus) -Settings $settings
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$DefenderStatus,
        [Parameter(Mandatory)][hashtable]$Settings
    )

    $definitionLimits = $Settings.VirusDefinitionDays
    $definitionAge = $DefenderStatus.AntivirusSignatureAge
    $rating = @{
        Value = $definitionAge
        Warning = $definitionLimits.Warning
        Problem = $definitionLimits.Problem
    }
    $status = Get-HighValueStatus @rating
    $fix = ''
    if ($status -ne 'Healthy') { $fix = 'Open Windows Security > Protection updates and check for updates.' }
    $result = @{
        Name = 'Virus definitions'
        Status = $status
        Value = "$definitionAge days old"
        Fix = $fix
        Threshold = "Under $($definitionLimits.Warning) days old"
    }
    ConvertTo-HealthResult @result

    # Defender reports the largest 32-bit number when a scan type has never run.
    $scanAges = @($DefenderStatus.QuickScanAge, $DefenderStatus.FullScanAge |
            Where-Object { $_ -lt [uint32]::MaxValue })
    $scanWarningDays = $Settings.VirusScanDays.Warning
    $scanThreshold = "Under $scanWarningDays days ago"
    $scanFix = 'Open Windows Security > Virus & threat protection and run a Quick scan.'
    if ($scanAges.Count -eq 0) {
        $result = @{
            Name = 'Last virus scan'
            Status = 'Warning'
            Value = 'No scan on record'
            Threshold = $scanThreshold
            Fix = $scanFix
        }
        return ConvertTo-HealthResult @result
    }
    $newestScan = ($scanAges | Measure-Object -Minimum).Minimum
    $scanStatus = Get-HighValueStatus -Value $newestScan -Warning $scanWarningDays
    if ($scanStatus -eq 'Healthy') { $scanFix = '' }
    $result = @{
        Name = 'Last virus scan'
        Status = $scanStatus
        Value = "$newestScan days ago"
        Threshold = $scanThreshold
        Fix = $scanFix
    }
    ConvertTo-HealthResult @result
}

function Get-FirewallCheck {
    <#
    .SYNOPSIS
        Checks that Windows Firewall is on for every network type.

    .EXAMPLE
        Get-FirewallCheck
    #>
    [CmdletBinding()]
    param()

    # ActiveStore is what is really in force once group policy is applied. The default store is not.
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop)
    if ($profiles.Count -eq 0) { throw 'Windows returned no firewall profiles.' }
    $profilesOff = @($profiles | Where-Object { [string]$_.Enabled -ne 'True' })
    $details = @($profiles | ForEach-Object { "$($_.Name): enabled = $($_.Enabled)" })

    if ($profilesOff.Count -gt 0) {
        $result = @{
            Name = 'Windows Firewall'
            Status = 'Problem'
            Threshold = 'On for every network type'
            Value = "Off for: $($profilesOff.Name -join ', ')"
            Details = $details
            Fix = 'Turn it on in Windows Security > Firewall, unless another firewall is meant to replace it.'
        }
        return ConvertTo-HealthResult @result
    }
    $result = @{
        Name = 'Windows Firewall'
        Status = 'Healthy'
        Value = 'On for every network type'
        Threshold = 'On for every network type'
        Details = $details
    }
    ConvertTo-HealthResult @result
}

function Get-DriveEncryptionCheck {
    <#
    .SYNOPSIS
        Checks that BitLocker or device encryption protects the Windows drive. Needs admin rights.

    .EXAMPLE
        Get-DriveEncryptionCheck
    #>
    [CmdletBinding()]
    param()

    $volume = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
    $common = @{
        Name = 'Windows drive encryption'
        Threshold = 'Protection on'
        Details = @("State: $($volume.VolumeStatus), $($volume.EncryptionPercentage)% encrypted")
    }
    if ([string]$volume.ProtectionStatus -eq 'On') {
        return ConvertTo-HealthResult @common -Status 'Healthy' -Value 'Protection is on'
    }
    if ([string]$volume.VolumeStatus -eq 'FullyEncrypted') {
        $result = @{
            Status = 'Warning'
            Value = 'Encrypted, but protection is paused'
            Fix = 'Resume protection in Control Panel > BitLocker Drive Encryption.'
        }
        return ConvertTo-HealthResult @common @result
    }
    $result = @{
        Status = 'Warning'
        Value = 'Protection is off'
        Fix = 'Turn on device encryption or BitLocker in Settings, and save the recovery key somewhere safe first.'
    }
    ConvertTo-HealthResult @common @result
}

function Get-TpmCheck {
    <#
    .SYNOPSIS
        Checks that the security chip (TPM) is present and ready. Needs admin rights.

    .EXAMPLE
        Get-TpmCheck
    #>
    [CmdletBinding()]
    param()

    $tpm = Get-Tpm -ErrorAction Stop
    $common = @{ Name = 'Security chip (TPM)'; Threshold = 'Present and ready' }
    if ($tpm.TpmPresent -and $tpm.TpmReady) {
        return ConvertTo-HealthResult @common -Status 'Healthy' -Value 'Present and ready'
    }
    if ($tpm.TpmPresent) {
        $result = @{
            Status = 'Warning'
            Value = 'Present but not ready'
            Fix = 'Open Windows Security > Device security > Security processor details for the reason.'
        }
        return ConvertTo-HealthResult @common @result
    }
    $result = @{
        Status = 'Warning'
        Value = 'Not found'
        Fix = 'Turn on the TPM (also called fTPM or PTT) in the PC''s firmware settings.'
    }
    ConvertTo-HealthResult @common @result
}

function Get-SecureBootCheck {
    <#
    .SYNOPSIS
        Checks that Secure Boot is on and has its 2023 certificates. Needs admin rights.

    .EXAMPLE
        Get-SecureBootCheck
    #>
    [CmdletBinding()]
    param()

    if (-not (Confirm-SecureBootUEFI -ErrorAction Stop)) {
        $result = @{
            Name = 'Secure Boot'
            Status = 'Warning'
            Value = 'Off'
            Threshold = 'On'
            Fix = 'Turn on Secure Boot in firmware settings. Have the BitLocker recovery key ready first.'
        }
        return ConvertTo-HealthResult @result
    }
    ConvertTo-HealthResult -Name 'Secure Boot' -Status 'Healthy' -Value 'On' -Threshold 'On'

    # The 2011 certificates expired in 2026. Without the 2023 ones, a PC still starts but gets no new boot protections.
    $servicing = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\Servicing'
    $certificateStatus = Get-RegistryValue -Path $servicing -Name 'UEFICA2023Status'
    $certificateError = Get-RegistryValue -Path $servicing -Name 'UEFICA2023Error'
    $common = @{ Name = 'Secure Boot certificates'; Threshold = '2023 certificates installed' }
    $details = @()
    if ($certificateError) { $details += 'Windows recorded error 0x{0:X8}' -f $certificateError }

    if (-not $certificateStatus) {
        $result = @{
            Status = 'CouldNotCheck'
            Reason = 'NotReported'
            Value = 'Windows has not recorded a certificate status.'
            Details = $details
        }
        return ConvertTo-HealthResult @common @result
    }
    if ($certificateStatus -eq 'Updated') {
        return ConvertTo-HealthResult @common -Status 'Healthy' -Value '2023 certificates installed' -Details $details
    }
    $result = @{
        Status = 'Warning'
        Value = "Update status: $certificateStatus"
        Details = $details
        Fix = 'Install Windows updates and the PC maker''s latest firmware. See support.microsoft.com/help/5062710.'
    }
    ConvertTo-HealthResult @common @result
}

#endregion

#region Hardware

function Get-BatteryCheck {
    <#
    .SYNOPSIS
        Compares what each battery can hold now with what it held when new.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-BatteryCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $limits = $Settings.BatteryHealth
    $threshold = "$($limits.WarningBelowPercent)% or more of its original capacity"
    $batteries = @(Get-BatteryInventory)
    if ($batteries.Count -eq 0) {
        return ConvertTo-HealthResult -Name 'Battery' -Status 'NotApplicable' -Value 'This device has no battery.'
    }

    foreach ($battery in $batteries) {
        $result = @{ Name = "Battery $($battery.Number)"; Threshold = $threshold }
        if ($null -eq $battery.HealthPercent) {
            $result.Status = 'CouldNotCheck'
            $result.Reason = 'NotReported'
            $result.Value = 'This battery doesn''t report its capacity to Windows.'
            ConvertTo-HealthResult @result
            continue
        }

        $result.Status = 'Healthy'
        $result.Value = "Holds $($battery.HealthPercent)% of its original capacity"
        $result.Details = @("Charge cycles: $($battery.CycleCount)")
        if ($battery.HealthPercent -lt $limits.ProblemBelowPercent) {
            $result.Status = 'Problem'
            $result.Fix = 'Replace the battery. Stop using it at once if it is swollen.'
        } elseif ($battery.HealthPercent -lt $limits.WarningBelowPercent) {
            $result.Status = 'Warning'
            $result.Fix = 'Expect shorter battery life, and plan a replacement if that gets in the way.'
        }
        ConvertTo-HealthResult @result
    }
}

function Get-DeviceProblemCheck {
    <#
    .SYNOPSIS
        Finds hardware that Device Manager marks as not working.

    .EXAMPLE
        Get-DeviceProblemCheck
    #>
    [CmdletBinding()]
    param()

    $flagged = @(Get-CimInstance -ClassName Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0' -ErrorAction Stop)
    # Code 22 means someone turned the device off, and 45 that it is unplugged. Neither is a fault.
    $faulty = @($flagged | Where-Object { $_.ConfigManagerErrorCode -notin 22, 45 })
    $disabledCount = @($flagged | Where-Object { $_.ConfigManagerErrorCode -eq 22 }).Count

    $details = @()
    foreach ($device in $faulty) {
        $deviceName = $device.Name
        if (-not $deviceName) { $deviceName = 'Unknown device' }
        $details += "${deviceName}: Device Manager code $($device.ConfigManagerErrorCode)"
    }
    if ($disabledCount -gt 0) { $details += "$disabledCount turned off on purpose, not counted" }

    $result = @{
        Name = 'Devices and drivers'
        Status = 'Healthy'
        Value = 'No device reports a fault'
        Threshold = 'No faults in Device Manager'
        Details = $details
    }
    if ($faulty.Count -gt 0) {
        $result.Status = 'Warning'
        $result.Value = "$($faulty.Count) not working properly"
        $result.Fix = 'Install the driver from the PC maker. Code 28 means no driver is installed.'
    }
    ConvertTo-HealthResult @result
}

#endregion

function Get-HealthCheckDefinition {
    <#
    .SYNOPSIS
        Lists the quick-mode checks in the order they run.

    .EXAMPLE
        Get-HealthCheckDefinition | Where-Object Category -eq 'Storage'
    #>
    [CmdletBinding()]
    param()

    # The leading comma keeps each row as one entry.
    $rows = @(
        , @('FreeSpace', 'Storage', 'Free space', 'Get-FreeSpaceCheck', $false)
        , @('DriveHealth', 'Storage', 'Drive health', 'Get-DriveHealthCheck', $false)
        , @('DriveWear', 'Storage', 'Drive wear', 'Get-DriveWearCheck', $true)
        , @('DiskErrors', 'Storage', 'Disk errors', 'Get-DiskErrorCheck', $false)
        , @('BlueScreens', 'Stability', 'Blue screens', 'Get-BlueScreenCheck', $false)
        , @('AbruptShutdowns', 'Stability', 'Abrupt shutdowns', 'Get-AbruptShutdownCheck', $false)
        , @('AppCrashes', 'Stability', 'App crashes and freezes', 'Get-AppCrashCheck', $false)
        , @('Reliability', 'Stability', 'Reliability score', 'Get-ReliabilityCheck', $false)
        , @('Uptime', 'Stability', 'Time since last restart', 'Get-UptimeCheck', $false)
        , @('WindowsVersion', 'Updates', 'Windows version support', 'Get-WindowsVersionCheck', $false)
        , @('SecurityUpdate', 'Updates', 'Last security update', 'Get-SecurityUpdateCheck', $false)
        , @('FailedUpdates', 'Updates', 'Failed updates', 'Get-FailedUpdateCheck', $false)
        , @('PendingRestart', 'Updates', 'Pending restart', 'Get-PendingRestartCheck', $false)
        , @('Antivirus', 'Security', 'Antivirus', 'Get-AntivirusCheck', $false)
        , @('Firewall', 'Security', 'Windows Firewall', 'Get-FirewallCheck', $false)
        , @('DriveEncryption', 'Security', 'Windows drive encryption', 'Get-DriveEncryptionCheck', $true)
        , @('Tpm', 'Security', 'Security chip (TPM)', 'Get-TpmCheck', $true)
        , @('SecureBoot', 'Security', 'Secure Boot', 'Get-SecureBootCheck', $true)
        , @('Battery', 'Hardware', 'Battery', 'Get-BatteryCheck', $false)
        , @('DeviceProblems', 'Hardware', 'Devices and drivers', 'Get-DeviceProblemCheck', $false)
    )
    foreach ($row in $rows) {
        [PSCustomObject]@{
            Id = $row[0]
            Category = $row[1]
            Name = $row[2]
            FunctionName = $row[3]
            RequiresAdmin = $row[4]
        }
    }
}

Export-ModuleMember -Function 'ConvertTo-HealthResult', 'Get-HealthCheckDefinition', 'Get-*Check'
