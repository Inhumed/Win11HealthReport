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
    # Windows returns nothing for a key that holds no values.
    if ($null -ne $properties -and $properties.PSObject.Properties[$Name]) { $properties.$Name }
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

function Get-EventProgramPath {
    <#
    .SYNOPSIS
        Finds the program, script or app that an event is about, or returns nothing when it names none.

    .DESCRIPTION
        Each kind of event keeps this in a different place, so take the first value that looks like
        a file path or a Store app ID.

    .PARAMETER EventRecord
        Event from Get-WinEvent.

    .EXAMPLE
        Get-EventProgramPath -EventRecord $event
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$EventRecord)

    # A backslash, then a file name with an extension at the very end: C:\Apps\Sample.exe
    $filePath = '\\[^\\/:*?"<>|]+\.[A-Za-z0-9]{2,5}$'
    # Package name, exclamation mark, app name: Sample.App_8wekyb3d8bbwe!App
    $storeAppId = '^[^\s\\]+![^\s\\]+$'
    foreach ($property in $EventRecord.Properties) {
        $text = ([string]$property.Value).Trim()
        if ($text -match $filePath -or $text -match $storeAppId) { return $text }
    }
}

function Get-FileState {
    <#
    .SYNOPSIS
        Says whether a file is Found, Missing, or Unknown when Windows won't let this account look.

    .PARAMETER Path
        Full path of the file.

    .EXAMPLE
        Get-FileState -Path 'C:\Windows\explorer.exe'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    # A drive that isn't there now may be a USB or network drive, so its files can't be judged.
    if (-not [System.IO.Directory]::Exists([System.IO.Path]::GetPathRoot($Path))) { return 'Unknown' }
    # Test-Path and File.Exists can't tell "not there" from "access denied". This call can.
    try {
        $attributes = [System.IO.File]::GetAttributes($Path)
    } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        return 'Missing'
    } catch {
        return 'Unknown'
    }
    if ($attributes -band [System.IO.FileAttributes]::Directory) { return 'Missing' }
    'Found'
}

function Get-CommandPathCandidate {
    <#
    .SYNOPSIS
        Lists the files that a startup or service command could mean, or nothing when it gives no full path.

    .PARAMETER Command
        Command line, such as "C:\Program Files\Sample\Sample.exe" /background.

    .EXAMPLE
        Get-CommandPathCandidate -Command '"C:\Program Files\Sample\Sample.exe" /background'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Command)

    $line = [Environment]::ExpandEnvironmentVariables($Command).Trim()
    $quoted = $line -match '^"([^"]+)"'
    if ($quoted) { $line = $Matches[1] }

    # Services can use these short forms for the Windows folder.
    $line = $line -replace '^\\\?\?\\', ''
    $line = $line -replace '^\\?SystemRoot\\', "$env:SystemRoot\"
    $line = $line -replace '^(System32|SysWOW64)\\', "$env:SystemRoot\`$1\"

    # Without a drive letter, Windows searches several folders. Network paths can hang. Judge neither.
    if ($line -notmatch '^[A-Za-z]:\\') { return }

    $paths = @($line)
    if (-not $quoted) {
        # An unquoted path can hold spaces, so Windows tries it up to each space in turn.
        $words = $line -split ' '
        $paths = @(for ($last = 0; $last -lt $words.Count; $last++) { $words[0..$last] -join ' ' })
    }
    foreach ($path in $paths) {
        # A quote, slash or second colon means the words so far include the program's options.
        if ($path.Substring(2) -match '["<>|:*?/]') { break }
        $path
        # Windows adds .exe when the command leaves it out.
        if ($path -notmatch '\.[A-Za-z0-9]{2,4}$') { "$path.exe" }
    }
}

function Get-CommandState {
    <#
    .SYNOPSIS
        Says whether the program behind a command is Found, Missing or Unknown.

    .PARAMETER Command
        Command line from a startup entry or a service.

    .EXAMPLE
        Get-CommandState -Command 'C:\Windows\System32\svchost.exe -k netsvcs'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Command)

    $states = @(Get-CommandPathCandidate -Command $Command | ForEach-Object { Get-FileState -Path $_ })
    if ($states -contains 'Found') { return 'Found' }
    if ($states.Count -eq 0 -or $states -contains 'Unknown') { return 'Unknown' }
    'Missing'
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

function Get-CrashModuleText {
    <#
    .SYNOPSIS
        Says which file an app crashed in most often, or returns empty text when no crash names one.

    .PARAMETER CrashEvent
        Crash and freeze events for one app.

    .EXAMPLE
        Get-CrashModuleText -CrashEvent $events
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object[]]$CrashEvent)

    # Only a crash (event 1000) names the file. Its data holds that file in item 3 and the error code in item 6.
    $crashes = @($CrashEvent | Where-Object { $_.Id -eq 1000 -and @($_.Properties).Count -gt 6 })
    if ($crashes.Count -eq 0) { return '' }
    $crashesByFile = $crashes | Group-Object -Property {
        '{0} (error 0x{1})' -f $_.Properties[3].Value, ([string]$_.Properties[6].Value -replace '^0x', '')
    }
    $most = $crashesByFile | Sort-Object -Property Count -Descending | Select-Object -First 1
    ", $($most.Count) of them in $($most.Name)"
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
    foreach ($app in ($crashesByApp | Select-Object -First 5)) {
        $details += "$($app.Name): $($app.Count)$(Get-CrashModuleText -CrashEvent $app.Group)"
    }
    if ($crashEvents.Count -gt 0) {
        $details += 'The file named is where the crash showed up. Windows files such as ntdll.dll are rarely the cause.'
    }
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

function Get-FailureGroup {
    <#
    .SYNOPSIS
        Groups failures by name, most frequent first, with a line that sums up each group.

    .PARAMETER Failure
        Objects with Name, Cause and Time.

    .EXAMPLE
        Get-FailureGroup -Failure $failures
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Failure)

    foreach ($group in ($Failure | Group-Object -Property Name | Sort-Object -Property Count -Descending)) {
        $newest = $group.Group | Sort-Object -Property Time -Descending | Select-Object -First 1
        [PSCustomObject]@{
            Name = $group.Name
            Count = $group.Count
            Line = '{0}: {1}, last {2:yyyy-MM-dd HH:mm}. {3}' -f $group.Name, $group.Count, $newest.Time, $newest.Cause
        }
    }
}

function Get-AppLaunchFailure {
    <#
    .SYNOPSIS
        Lists apps that Windows recorded as failing to open, each with its cause and time.

    .PARAMETER Days
        How many days back to look.

    .EXAMPLE
        Get-AppLaunchFailure -Days 30
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Days)

    $componentEvents = @(Get-RecentEvent -LogName 'Application' -Id 33, 35, 59, 80 -Days $Days |
            Where-Object { $_.ProviderName -eq 'SideBySide' })
    foreach ($record in $componentEvents) {
        $program = Get-EventProgramPath -EventRecord $record
        # The same event for a .dll is common and doesn't stop the app that uses it.
        if ($program -notlike '*.exe') { continue }
        $cause = "A shared component is missing or conflicts (event $($record.Id))"
        [PSCustomObject]@{ Name = ($program -split '\\')[-1]; Cause = $cause; Time = $record.TimeCreated }
    }

    # Every error window is logged as event 26. Keep missing .dll files, and the codes for a program that
    # could not start: 0xc000007b, 0xc0000135 and 0xc0000142. Both read the same in every language.
    $windowEvents = @(Get-RecentEvent -LogName 'System' -Id 26 -Days $Days |
            Where-Object { $_.ProviderName -eq 'Application Popup' })
    foreach ($record in $windowEvents) {
        $message = [string](Get-EventDataValue -EventRecord $record -Name 'Message')
        if ($message -notmatch '\.dll\b|0xc000007b|0xc0000135|0xc0000142') { continue }
        $caption = [string](Get-EventDataValue -EventRecord $record -Name 'Caption')
        [PSCustomObject]@{ Name = ($caption -split ' - ')[0]; Cause = $message.Trim(); Time = $record.TimeCreated }
    }

    $storeEvents = @(Get-RecentEvent -LogName 'Application' -Id 5973 -Days $Days |
            Where-Object { $_.ProviderName -eq 'Microsoft-Windows-Immersive-Shell' })
    foreach ($record in $storeEvents) {
        $app = Get-EventProgramPath -EventRecord $record
        if (-not $app) { $app = 'Store app, not named' }
        $cause = 'The Store app did not start (event 5973)'
        [PSCustomObject]@{ Name = $app; Cause = $cause; Time = $record.TimeCreated }
    }
}

function Get-AppLaunchCheck {
    <#
    .SYNOPSIS
        Finds apps that failed to open: missing components, missing files, and Store apps that didn't start.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-AppLaunchCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $perAppLimit = $Settings.AppLaunchFailures.WarningCountPerApp
    $failures = @(Get-AppLaunchFailure -Days $days)
    $apps = @(Get-FailureGroup -Failure $failures)
    $repeatApps = @($apps | Where-Object { $_.Count -ge $perAppLimit })

    $status = 'Healthy'
    $fix = ''
    if ($repeatApps.Count -gt 0) {
        $status = 'Warning'
        $fix = "If these don't open, repair or reinstall them: $($repeatApps.Name -join ', ')."
    }
    $details = @($apps | Select-Object -First 10 | ForEach-Object { $_.Line })
    $details += 'Windows doesn''t record every failed launch, so an app that closes quietly can be missed.'
    $details += @(Get-EventLogCoverage -LogName 'Application' -Days $days)
    $details += @(Get-EventLogCoverage -LogName 'System' -Days $days)
    $result = @{
        Name = 'Apps that won''t open'
        Status = $status
        Threshold = "Under $perAppLimit for any one app"
        Fix = $fix
        Details = $details
        Value = "$($failures.Count) failed launches in the last $days days"
    }
    ConvertTo-HealthResult @result
}

function Get-BlockedAppCheck {
    <#
    .SYNOPSIS
        Finds apps and scripts that a Windows security rule stopped from running.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-BlockedAppCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    # Only the events for a real block. The audit events (8003, 8006, 8021 and 3076) let the app run.
    $blockEvents = [ordered]@{
        'Microsoft-Windows-AppLocker/EXE and DLL' = 8004
        'Microsoft-Windows-AppLocker/MSI and Script' = 8007
        'Microsoft-Windows-AppLocker/Packaged app-Execution' = 8022
        'Microsoft-Windows-CodeIntegrity/Operational' = 3077
    }
    $blocks = @()
    $missingLogs = @()
    foreach ($logName in $blockEvents.Keys) {
        try {
            $records = @(Get-RecentEvent -LogName $logName -Id $blockEvents[$logName] -Days $days)
        } catch {
            # Not every PC has every one of these logs. Any other error means the check can't answer.
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingLogsFound*') { throw }
            $missingLogs += $logName
            continue
        }
        foreach ($record in $records) {
            $file = [string](Get-EventProgramPath -EventRecord $record)
            # PowerShell writes this file to test for a script rule. A block here is the rule working as planned.
            if ($file -like '*__PSScriptPolicyTest_*') { continue }
            $name = 'App not named in the event'
            if ($file) { $name = ($file -split '\\')[-1] }
            $cause = "Blocked by a security rule (event $($record.Id))"
            $blocks += [PSCustomObject]@{ Name = $name; Cause = $cause; Time = $record.TimeCreated }
        }
    }

    $common = @{ Name = 'Blocked apps'; Threshold = 'None' }
    if ($missingLogs.Count -eq $blockEvents.Count) {
        $value = 'This PC has none of the logs that record blocked apps.'
        return ConvertTo-HealthResult @common -Status 'CouldNotCheck' -Reason 'NotReported' -Value $value
    }

    $details = @(Get-FailureGroup -Failure $blocks | Select-Object -First 10 | ForEach-Object { $_.Line })
    foreach ($logName in $missingLogs) { $details += "This PC has no log named $logName" }
    $result = @{ Status = 'Healthy'; Value = "$($blocks.Count) in the last $days days"; Details = $details }
    if ($blocks.Count -gt 0) {
        $result.Status = 'Warning'
        $result.Fix = 'If you need one of these apps, ask whoever manages this PC. Leave blocks you don''t recognize.'
    }
    ConvertTo-HealthResult @common @result
}

function Get-ServiceFailureCheck {
    <#
    .SYNOPSIS
        Finds services that failed to start or stopped unexpectedly.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-ServiceFailureCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $perServiceLimit = $Settings.ServiceFailures.WarningCountPerService
    # Left out on purpose: 7009, a startup time-out, because Windows logs event 7000 for the same failure.
    $meanings = @{
        7000 = 'Failed to start'
        7001 = 'Failed to start because a service it needs failed'
        7022 = 'Hung while starting'
        7023 = 'Stopped with an error'
        7024 = 'Stopped with an error'
        7031 = 'Stopped unexpectedly'
        7034 = 'Stopped unexpectedly'
        7038 = 'Could not sign in to its account'
        7041 = 'Its account may not run as a service'
    }
    $serviceEvents = @(Get-RecentEvent -LogName 'System' -Id @($meanings.Keys) -Days $days |
            Where-Object { $_.ProviderName -eq 'Service Control Manager' })
    # The first data item of all these events is the service's name.
    $failures = @(foreach ($record in $serviceEvents) {
            [PSCustomObject]@{
                Name = [string]$record.Properties[0].Value
                Cause = "$($meanings[[int]$record.Id]) (event $($record.Id))"
                Time = $record.TimeCreated
            }
        })
    $services = @(Get-FailureGroup -Failure $failures)
    $repeatServices = @($services | Where-Object { $_.Count -ge $perServiceLimit })

    $status = 'Healthy'
    $fix = ''
    if ($repeatServices.Count -gt 0) {
        $status = 'Warning'
        $fix = "Update or reinstall the program behind: $($repeatServices.Name -join ', ')."
    }
    $details = @($services | Select-Object -First 10 | ForEach-Object { $_.Line })
    $details += @(Get-EventLogCoverage -LogName 'System' -Days $days)
    $result = @{
        Name = 'Service failures'
        Status = $status
        Threshold = "Under $perServiceLimit for any one service"
        Fix = $fix
        Details = $details
        Value = "$($failures.Count) in the last $days days"
    }
    ConvertTo-HealthResult @result
}

function Get-TaskOutcome {
    <#
    .SYNOPSIS
        Says whether a scheduled task's last result code means Ok, Failed or Unclear.

    .PARAMETER ResultCode
        LastTaskResult from Get-ScheduledTaskInfo.

    .EXAMPLE
        Get-TaskOutcome -ResultCode 2147942402
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][long]$ResultCode)

    # The same code can arrive as a negative number. Turn it back into the one Task Scheduler shows.
    if ($ResultCode -lt 0) { $ResultCode += 4294967296 }
    # Task Scheduler's own status codes, such as 0x41301 (running now) and 0x41303 (not run yet).
    if ($ResultCode -eq 0 -or ($ResultCode -ge 0x41300 -and $ResultCode -le 0x413FF)) { return 'Ok' }
    # The task was held back or closed, which is not a fault.
    $heldBack = @(
        '8004131F' # Already running
        '80041320' # The user was not signed in
        '80041324' # A condition was not met, such as being on battery
        '80041326' # Turned off
        '800710E0' # Request refused, usually because a condition was not met
        'C000013A' # Closed by the user or by sign-out
        '40010004' # Closed by sign-out or shutdown
    )
    if (('{0:X8}' -f $ResultCode) -in $heldBack) { return 'Ok' }
    # Windows' own error codes start at 0x80000000. Below that, each program decides what its number means.
    if ($ResultCode -ge 2147483648) { return 'Failed' }
    'Unclear'
}

function Get-ScheduledTaskCheck {
    <#
    .SYNOPSIS
        Finds scheduled tasks from installed programs whose last run failed.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-ScheduledTaskCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $since = (Get-Date).AddDays(-$days)
    $enabledTasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { [string]$_.State -ne 'Disabled' })
    if ($enabledTasks.Count -eq 0) { throw 'Windows returned no scheduled tasks.' }
    # Windows' own tasks often end with codes that look like errors but aren't, so they would only add noise.
    $programTasks = @($enabledTasks | Where-Object { $_.TaskPath -notlike '\Microsoft\*' })

    $failed = @()
    $unclear = @()
    $unreadCount = 0
    foreach ($task in $programTasks) {
        try {
            $run = Get-ScheduledTaskInfo -InputObject $task -ErrorAction Stop
        } catch {
            $unreadCount++
            continue
        }
        if ($null -eq $run.LastRunTime -or $run.LastRunTime -lt $since) { continue }
        $code = [long]$run.LastTaskResult
        $line = "$($task.TaskPath)$($task.TaskName): "
        $line += 'result 0x{0:X}, {1:yyyy-MM-dd HH:mm}' -f $code, $run.LastRunTime
        switch (Get-TaskOutcome -ResultCode $code) {
            'Failed' { $failed += $line }
            'Unclear' { $unclear += "$line (this program's own code, may not be an error, not counted)" }
        }
    }
    if ($unreadCount -gt 0 -and $unreadCount -eq $programTasks.Count) {
        throw 'Windows gave no results for any scheduled task.'
    }

    $details = $failed + @($unclear | Select-Object -First 10)
    $details += "$($programTasks.Count) tasks looked at. Without admin rights, Windows can leave some out."
    $details += "$($enabledTasks.Count - $programTasks.Count) of Windows' own tasks skipped"
    if ($unreadCount -gt 0) { $details += "$unreadCount could not be read" }
    $status = 'Healthy'
    $fix = ''
    if ($failed.Count -gt 0) {
        $status = 'Warning'
        $fix = 'Open Task Scheduler and check these tasks. Code 0x80070002 means the program to run is missing.'
    }
    $result = @{
        Name = 'Scheduled tasks'
        Status = $status
        Threshold = "No failed last run in the last $days days"
        Fix = $fix
        Details = $details
        Value = "$($failed.Count) failed on their last run"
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

#region Registry

function Get-RegistryDamageCheck {
    <#
    .SYNOPSIS
        Counts registry files that Windows found damaged and had to recover.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-RegistryDamageCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    $limits = $Settings.RegistryRecoveries
    $recoveries = @(Get-RecentEvent -LogName 'System' -Id 5 -Days $days |
            Where-Object { $_.ProviderName -eq 'Microsoft-Windows-Kernel-General' })

    # The files Windows and user accounts depend on. Backups and Store apps keep small registry files of their own.
    $mainFile = '\\config\\(SYSTEM|SOFTWARE|SAM|SECURITY|DEFAULT|COMPONENTS|DRIVERS)$|\\(ntuser|usrclass)\.dat$'
    $mainRecoveries = @()
    $details = @(Get-EventLogCoverage -LogName 'System' -Days $days)
    foreach ($recovery in $recoveries) {
        $file = [string]($recovery.Properties | Where-Object { [string]$_.Value -match '\\' } |
                Select-Object -First 1 -ExpandProperty Value)
        $line = '{0:yyyy-MM-dd HH:mm}: {1}' -f $recovery.TimeCreated, $file
        # Count an event that names no file, so that damage is never hidden.
        if (-not $file -or $file.TrimEnd([char]0, ' ') -match $mainFile) {
            $mainRecoveries += $recovery
            if (-not $file) { $line += 'file not named' }
        } else {
            $line += ' (belongs to a backup or an app, not counted)'
        }
        if ($details.Count -le 10) { $details += $line }
    }

    $rating = @{ Value = $mainRecoveries.Count; Warning = $limits.WarningCount; Problem = $limits.ProblemCount }
    $status = Get-HighValueStatus @rating
    $fix = ''
    if ($status -ne 'Healthy') {
        $fix = 'Back up your files, then check the drive results in this report. Damage often follows a power cut ' +
        'or a failing drive. Don''t use a registry cleaner.'
    }
    $result = @{
        Name = 'Registry damage'
        Status = $status
        Threshold = 'None'
        Fix = $fix
        Details = $details
        Value = "$($mainRecoveries.Count) recovered in the last $days days"
    }
    ConvertTo-HealthResult @result
}

function Get-UserProfileFault {
    <#
    .SYNOPSIS
        Lists user profiles that are temporary, damaged or set aside as a backup right now.

    .EXAMPLE
        Get-UserProfileFault
    #>
    [CmdletBinding()]
    param()

    foreach ($userProfile in @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop)) {
        # Status adds up flags: 1 is temporary, 8 is corrupted.
        if ($userProfile.Status -band 1) {
            [PSCustomObject]@{ Serious = $true; Text = "Temporary profile: $($userProfile.LocalPath)" }
        }
        if ($userProfile.Status -band 8) {
            [PSCustomObject]@{ Serious = $true; Text = "Damaged profile: $($userProfile.LocalPath)" }
        }
    }

    # Windows renames a profile's key to end in .bak when it can't load the profile.
    $profileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    foreach ($key in @(Get-ChildItem -Path $profileList | Where-Object { $_.PSChildName -like '*.bak' })) {
        $text = "Leftover backup entry: $($key.PSChildName) for $($key.GetValue('ProfileImagePath'))"
        [PSCustomObject]@{ Serious = $false; Text = $text }
    }
}

function Get-UserProfileCheck {
    <#
    .SYNOPSIS
        Looks for user profiles that failed to load, are temporary or left a backup entry behind.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-UserProfileCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $days = $Settings.HistoryDays
    # Left out on purpose: 1530 and 1533, a profile still in use at sign-out. Microsoft says to ignore 1530.
    $meanings = @{
        1500 = 'Sign-in failed because the profile could not load'
        1502 = 'Profile could not load'
        1508 = 'Profile''s registry file could not load'
        1511 = 'Signed in with a temporary profile'
        1515 = 'Profile set aside as a backup'
        1542 = 'Profile''s app settings file could not load'
    }
    $faults = @(Get-UserProfileFault)
    $profileEvents = @(Get-RecentEvent -LogName 'Application' -Id @($meanings.Keys) -Days $days |
            Where-Object { $_.ProviderName -eq 'Microsoft-Windows-User Profiles Service' })

    $details = @($faults | ForEach-Object { $_.Text })
    $details += @(Get-EventLogCoverage -LogName 'Application' -Days $days)
    foreach ($group in ($profileEvents | Group-Object -Property Id)) {
        $newest = ($group.Group | Sort-Object -Property TimeCreated -Descending | Select-Object -First 1).TimeCreated
        $line = '{0} (event {1}): {2}, last {3:yyyy-MM-dd HH:mm}'
        $details += $line -f $meanings[[int]$group.Name], $group.Name, $group.Count, $newest
    }

    $status = 'Healthy'
    $fix = ''
    if ($faults.Count + $profileEvents.Count -gt 0) {
        $status = 'Warning'
        $fix = 'If sign-in works and your files are there, no rush. Otherwise restart and sign in again, then see ' +
        'Microsoft''s "We can''t sign in to your account" page. Back up C:\Users before any repair.'
    }
    if (@($faults | Where-Object { $_.Serious }).Count -gt 0) { $status = 'Problem' }
    $result = @{
        Name = 'User profiles'
        Status = $status
        Threshold = 'No faults'
        Fix = $fix
        Details = $details
        Value = "$($faults.Count) faulty now, $($profileEvents.Count) load errors in the last $days days"
    }
    ConvertTo-HealthResult @result
}

function Get-ShortcutTarget {
    <#
    .SYNOPSIS
        Reads which file a shortcut opens. Returns nothing for shortcuts that don't point to a file.

    .PARAMETER Path
        Shortcut file ending in .lnk.

    .EXAMPLE
        Get-ShortcutTarget -Path 'C:\Sample\Sample.lnk'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    # Despite its name, CreateShortcut opens an existing shortcut. Nothing is written without calling Save.
    (New-Object -ComObject WScript.Shell).CreateShortcut($Path).TargetPath
}

function Get-StartupEntry {
    <#
    .SYNOPSIS
        Lists startup entries for this device and the current user, with whether each is turned off.

    .EXAMPLE
        Get-StartupEntry
    #>
    [CmdletBinding()]
    param()

    $approved = 'Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
    $entries = @()

    # Each Run key, then the key where Windows notes the entries turned off in Startup apps.
    $runKeys = [ordered]@{
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' = "HKLM:\SOFTWARE\$approved\Run"
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run' = "HKLM:\SOFTWARE\$approved\Run32"
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' = "HKCU:\SOFTWARE\$approved\Run"
    }
    foreach ($runKey in ($runKeys.Keys | Where-Object { Test-Path -Path $_ })) {
        $added = 'PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider'
        $keyValues = Get-ItemProperty -Path $runKey
        # Windows returns nothing for a key that holds no values.
        if ($null -eq $keyValues) { continue }
        $values = $keyValues.PSObject.Properties | Where-Object { $_.Name -notin $added }
        foreach ($value in $values) {
            $entries += [PSCustomObject]@{
                Name = $value.Name; Command = [string]$value.Value; ApprovedKey = $runKeys[$runKey]
            }
        }
    }

    $startMenu = 'Microsoft\Windows\Start Menu\Programs\Startup'
    $folders = [ordered]@{
        "$env:ProgramData\$startMenu" = "HKLM:\SOFTWARE\$approved\StartupFolder"
        "$env:APPDATA\$startMenu" = "HKCU:\SOFTWARE\$approved\StartupFolder"
    }
    foreach ($folder in ($folders.Keys | Where-Object { Test-Path -Path $_ })) {
        foreach ($shortcut in @(Get-ChildItem -Path $folder | Where-Object { $_.Name -like '*.lnk' })) {
            $target = [string](Get-ShortcutTarget -Path $shortcut.FullName)
            # Quoted, because a shortcut's target is one whole path.
            if ($target) { $target = "`"$target`"" }
            $entries += [PSCustomObject]@{
                Name = $shortcut.Name; Command = $target; ApprovedKey = $folders[$folder]
            }
        }
    }

    foreach ($entry in $entries) {
        $mark = @(Get-RegistryValue -Path $entry.ApprovedKey -Name $entry.Name)
        # Not documented by Microsoft: the first byte is even when the entry is on and odd when it is off.
        $isOff = $mark.Count -gt 0 -and ($mark[0] -band 1) -eq 1
        [PSCustomObject]@{ Name = $entry.Name; Command = $entry.Command; IsOff = $isOff }
    }
}

function Get-BrokenStartupCheck {
    <#
    .SYNOPSIS
        Finds startup entries that point to a program that no longer exists.

    .EXAMPLE
        Get-BrokenStartupCheck
    #>
    [CmdletBinding()]
    param()

    $entries = @(Get-StartupEntry)
    $active = @($entries | Where-Object { -not $_.IsOff })
    $broken = @()
    $unknownCount = 0
    foreach ($entry in $active) {
        $state = Get-CommandState -Command $entry.Command
        if ($state -eq 'Missing') { $broken += "$($entry.Name): $($entry.Command)" }
        if ($state -eq 'Unknown') { $unknownCount++ }
    }

    $details = $broken
    $details += "$($active.Count) entries looked at, $($entries.Count - $active.Count) turned off and skipped"
    if ($unknownCount -gt 0) { $details += "$unknownCount could not be judged: no full path, or access denied" }
    $status = 'Healthy'
    $fix = ''
    if ($broken.Count -gt 0) {
        $status = 'Warning'
        $fix = 'Turn these off in Settings > Apps > Startup, or reinstall the program if you still use it.'
    }
    $result = @{
        Name = 'Broken startup entries'
        Status = $status
        Threshold = 'None'
        Fix = $fix
        Details = $details
        Value = "$($broken.Count) point to a missing file"
    }
    ConvertTo-HealthResult @result
}

function Get-BrokenServiceCheck {
    <#
    .SYNOPSIS
        Finds services whose program no longer exists.

    .EXAMPLE
        Get-BrokenServiceCheck
    #>
    [CmdletBinding()]
    param()

    $services = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop |
            Where-Object { $_.StartMode -ne 'Disabled' })
    if ($services.Count -eq 0) { throw 'Windows returned no services.' }

    $broken = @()
    $brokenManual = @()
    $unknownCount = 0
    foreach ($service in $services) {
        $command = [string]$service.PathName
        $state = Get-CommandState -Command $command
        if ($state -eq 'Unknown') { $unknownCount++ }
        if ($state -ne 'Missing') { continue }
        # A leftover service that only starts on request does no harm until something asks for it.
        if ($service.StartMode -eq 'Auto') {
            $broken += "$($service.DisplayName): $command"
        } else {
            $brokenManual += "$($service.DisplayName): $command (starts only on request, not counted)"
        }
    }

    $details = $broken + $brokenManual
    $details += "$($services.Count) services looked at"
    if ($unknownCount -gt 0) { $details += "$unknownCount could not be judged: no full path, or access denied" }
    $status = 'Healthy'
    $fix = ''
    if ($broken.Count -gt 0) {
        $status = 'Warning'
        $fix = 'Reinstall the program, or install and then uninstall it to clear the leftover service.'
    }
    $result = @{
        Name = 'Broken services'
        Status = $status
        Threshold = 'None that start with Windows'
        Fix = $fix
        Details = $details
        Value = "$($broken.Count) point to a missing file"
    }
    ConvertTo-HealthResult @result
}

function Get-FileSizeMB {
    <#
    .SYNOPSIS
        Returns a file's size in MB, or nothing when the file doesn't exist.

    .PARAMETER Path
        Full path of the file.

    .EXAMPLE
        Get-FileSizeMB -Path 'C:\Windows\System32\config\SOFTWARE'
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    # Works on registry files that are in use, because it reads only the size.
    try {
        # PowerShell hides errors from .Length and would report 0. The method form reports them.
        [math]::Round(([System.IO.FileInfo]$Path).get_Length() / 1MB, 1)
    } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        return
    }
}

function Get-RegistrySizeCheck {
    <#
    .SYNOPSIS
        Finds registry files that have grown unusually large. Needs admin rights.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-RegistrySizeCheck -Settings $settings
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)

    $limits = $Settings.RegistrySizeMB
    $paths = @('SYSTEM', 'SOFTWARE', 'SAM', 'SECURITY', 'DEFAULT', 'COMPONENTS' |
            ForEach-Object { "$env:SystemRoot\System32\config\$_" })
    $profiles = @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop |
            Where-Object { -not $_.Special -and $_.LocalPath })
    foreach ($userProfile in $profiles) {
        $paths += "$($userProfile.LocalPath)\ntuser.dat"
        $paths += "$($userProfile.LocalPath)\AppData\Local\Microsoft\Windows\UsrClass.dat"
    }

    $files = @(foreach ($path in $paths) {
            $sizeMB = Get-FileSizeMB -Path $path
            if ($null -eq $sizeMB) { continue }
            $rating = @{ Value = $sizeMB; Warning = $limits.Warning; Problem = $limits.Problem }
            # Windows allows the SYSTEM file less room than the others, and needs it to start.
            if ($path -like '*\config\SYSTEM') {
                $rating.Warning = $limits.SystemWarning
                $rating.Problem = $limits.SystemProblem
            }
            [PSCustomObject]@{ Path = $path; SizeMB = $sizeMB; Status = Get-HighValueStatus @rating }
        })
    if ($files.Count -eq 0) { throw 'No registry files were found.' }

    $tooLarge = @($files | Where-Object { $_.Status -ne 'Healthy' })
    $largest = @($files | Sort-Object -Property SizeMB -Descending | Select-Object -First 5)
    $status = 'Healthy'
    $value = "Largest is $($largest[0].SizeMB) MB"
    $fix = ''
    if ($tooLarge.Count -gt 0) {
        $status = 'Warning'
        if (@($tooLarge.Status) -contains 'Problem') { $status = 'Problem' }
        $value = "$($tooLarge.Count) unusually large"
        $fix = 'A program is probably writing too much to the registry. Look at what was installed before it grew. ' +
        'Don''t use a registry cleaner.'
    }
    $result = @{
        Name = 'Registry size'
        Status = $status
        Value = $value
        Threshold = "Under $($limits.Warning) MB a file, and $($limits.SystemWarning) MB for SYSTEM"
        Fix = $fix
        Details = @(@($tooLarge) + @($largest) | Select-Object -Property Path, SizeMB -Unique |
                ForEach-Object { "$($_.Path): $($_.SizeMB) MB" })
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
        , @('AppLaunch', 'Stability', 'Apps that won''t open', 'Get-AppLaunchCheck', $false)
        , @('BlockedApps', 'Stability', 'Blocked apps', 'Get-BlockedAppCheck', $false)
        , @('ServiceFailures', 'Stability', 'Service failures', 'Get-ServiceFailureCheck', $false)
        , @('ScheduledTasks', 'Stability', 'Scheduled tasks', 'Get-ScheduledTaskCheck', $false)
        , @('Reliability', 'Stability', 'Reliability score', 'Get-ReliabilityCheck', $false)
        , @('Uptime', 'Stability', 'Time since last restart', 'Get-UptimeCheck', $false)
        , @('WindowsVersion', 'Updates', 'Windows version support', 'Get-WindowsVersionCheck', $false)
        , @('SecurityUpdate', 'Updates', 'Last security update', 'Get-SecurityUpdateCheck', $false)
        , @('FailedUpdates', 'Updates', 'Failed updates', 'Get-FailedUpdateCheck', $false)
        , @('PendingRestart', 'Updates', 'Pending restart', 'Get-PendingRestartCheck', $false)
        , @('RegistryDamage', 'Registry', 'Registry damage', 'Get-RegistryDamageCheck', $false)
        , @('UserProfiles', 'Registry', 'User profiles', 'Get-UserProfileCheck', $false)
        , @('BrokenStartup', 'Registry', 'Broken startup entries', 'Get-BrokenStartupCheck', $false)
        , @('BrokenServices', 'Registry', 'Broken services', 'Get-BrokenServiceCheck', $false)
        , @('RegistrySize', 'Registry', 'Registry size', 'Get-RegistrySizeCheck', $true)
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
