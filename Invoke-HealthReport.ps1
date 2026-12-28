#Requires -Version 5.1
<#
.SYNOPSIS
    Checks the health of this Windows 11 device and builds an offline HTML report.

.DESCRIPTION
    Runs read-only checks, saves the results as JSON and builds an HTML page from them. It also combines
    recent log errors into one text file for an LLM. It changes no Windows settings; it only writes
    its own report and log files. It never asks for input, so it can also run unattended.

    Without admin rights, the checks that need them are reported as "Couldn't check".

.PARAMETER OutputPath
    Folder for reports. Each run gets its own folder inside it. Default: reports, beside this script.

.PARAMETER LogPath
    Folder for this script's own log files. Default: logs, beside this script.

.PARAMETER SettingsPath
    Settings file with the thresholds and time limits. Default: config\HealthSettings.psd1.

.PARAMETER Open
    What to open when done: Report (in the browser), Folder (this run's files) or WindowsLogs (the Windows
    event log folder in File Explorer). Leave it out for unattended runs.

.PARAMETER SkipLogExport
    Leaves out the combined log file for an LLM.

.PARAMETER MaskReport
    Also masks names, addresses and serial numbers in the report and results.json. The log file for an LLM
    is always masked.

.EXAMPLE
    .\Invoke-HealthReport.ps1 -Open Report
    Runs every check and opens the report.

.EXAMPLE
    .\Invoke-HealthReport.ps1 -SkipLogExport -OutputPath 'D:\Reports'
    Runs every check and saves the report without the combined log file.
#>
[CmdletBinding()]
param(
    [string]$OutputPath = '',

    [string]$LogPath = '',

    [string]$SettingsPath = '',

    [ValidateSet('Report', 'Folder', 'WindowsLogs')]
    [string[]]$Open = @(),

    [switch]$SkipLogExport,

    [switch]$MaskReport
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 can leave $PSScriptRoot empty inside param(), so the defaults are set here.
if (-not $OutputPath) { $OutputPath = Join-Path -Path $PSScriptRoot -ChildPath 'reports' }
if (-not $LogPath) { $LogPath = Join-Path -Path $PSScriptRoot -ChildPath 'logs' }
if (-not $SettingsPath) { $SettingsPath = Join-Path -Path $PSScriptRoot -ChildPath 'config\HealthSettings.psd1' }

$scriptVersion = '0.1.0'
$modulePath = Join-Path -Path $PSScriptRoot -ChildPath 'modules'
foreach ($moduleName in 'HealthChecks', 'HealthRunner', 'HealthReport') {
    Import-Module -Name (Join-Path -Path $modulePath -ChildPath "$moduleName.psm1") -Force
}

function Write-RunLog {
    <#
    .SYNOPSIS
        Adds one line to this run's log file.

    .PARAMETER Path
        Log file.

    .PARAMETER Level
        Error, Warning, Success or Info.

    .PARAMETER Message
        What happened.

    .EXAMPLE
        Write-RunLog -Path $logFile -Level 'Info' -Message 'Started'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('Error', 'Warning', 'Success', 'Info')][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )

    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] [Invoke-HealthReport] {2}' -f (Get-Date), $Level, $Message
    Add-Content -Path $Path -Value $line -Encoding UTF8
    Write-Verbose $line
}

function Get-ReportSection {
    <#
    .SYNOPSIS
        Collects one list of facts, and records why if it could not be collected.

    .PARAMETER FunctionName
        Function in DeviceInventory.psm1.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .EXAMPLE
        Get-ReportSection -FunctionName 'Get-DriverInventory' -Settings $settings
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FunctionName,
        [Parameter(Mandatory)][hashtable]$Settings
    )

    $inventoryModule = Join-Path -Path $modulePath -ChildPath 'DeviceInventory.psm1'
    $outcome = Invoke-WithTimeLimit -ModulePath $inventoryModule -FunctionName $FunctionName -Settings $Settings
    [PSCustomObject]@{
        State = $outcome.State
        Message = $outcome.Message
        Seconds = $outcome.Seconds
        # Running in another runspace wraps each item; Select-Object gives back a plain object.
        Items = @($outcome.Output | Select-Object -Property *)
    }
}

function Get-HealthReportData {
    <#
    .SYNOPSIS
        Runs every check and collects the device facts into one object.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .PARAMETER IsAdmin
        Whether this window has admin rights.

    .PARAMETER LogFile
        This run's log file.

    .EXAMPLE
        Get-HealthReportData -Settings $settings -IsAdmin $true -LogFile $logFile
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Settings,
        [Parameter(Mandatory)][bool]$IsAdmin,
        [Parameter(Mandatory)][string]$LogFile
    )

    $checksModule = Join-Path -Path $modulePath -ChildPath 'HealthChecks.psm1'
    $checks = foreach ($definition in Get-HealthCheckDefinition) {
        $run = @{ Definition = $definition; ModulePath = $checksModule; Settings = $Settings; IsAdmin = $IsAdmin }
        $results = @(Invoke-HealthCheck @run)
        $level = 'Info'
        if (@($results | Where-Object { $_.Reason -in 'Failed', 'TimedOut' }).Count -gt 0) { $level = 'Warning' }
        $message = "$($definition.Id): $(@($results.Status) -join ', ') in $($results[0].Seconds) s"
        Write-RunLog -Path $LogFile -Level $level -Message $message
        $results
    }

    $summary = [ordered]@{}
    foreach ($status in 'Problem', 'Warning', 'CouldNotCheck', 'Healthy', 'NotApplicable') {
        $summary[$status] = @($checks | Where-Object { $_.Status -eq $status }).Count
    }

    $sectionFunctions = [ordered]@{
        Device = 'Get-DeviceSummary'
        Network = 'Get-NetworkInventory'
        Firmware = 'Get-FirmwareInventory'
        Memory = 'Get-MemoryInventory'
        Battery = 'Get-BatteryInventory'
        BatteryHistory = 'Get-BatteryHistory'
        Patches = 'Get-PatchInventory'
        UpdateHistory = 'Get-UpdateHistoryInventory'
        RecentDrivers = 'Get-RecentDriverInventory'
        RecentSoftware = 'Get-RecentSoftwareInventory'
        Drivers = 'Get-DriverInventory'
        Startup = 'Get-StartupInventory'
        Logs = 'Get-LogLocation'
    }
    $sections = [ordered]@{}
    foreach ($sectionName in $sectionFunctions.Keys) {
        $section = Get-ReportSection -FunctionName $sectionFunctions[$sectionName] -Settings $Settings
        $sections[$sectionName] = $section
        $message = "$($sectionName): $($section.State), $($section.Items.Count) items in $($section.Seconds) s"
        Write-RunLog -Path $LogFile -Level 'Info' -Message $message
    }

    [PSCustomObject]@{
        SchemaVersion = 1
        GeneratedAt = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        IsAdmin = $IsAdmin
        Masked = $false
        HistoryDays = $Settings.HistoryDays
        ChangeHistoryDays = $Settings.ChangeHistoryDays
        Summary = [PSCustomObject]$summary
        Checks = @($checks)
        Sections = [PSCustomObject]$sections
    }
}

function Save-HealthReport {
    <#
    .SYNOPSIS
        Writes results.json, the masked log export and the HTML report.

    .PARAMETER ReportData
        Output of Get-HealthReportData.

    .PARAMETER Folder
        Folder for this run.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .PARAMETER PrivateName
        Names to mask, from Get-PrivateName.

    .PARAMETER MaskReport
        Whether to mask the report and results.json too.

    .PARAMETER IncludeLogExport
        Whether to write the combined log file for an LLM.

    .EXAMPLE
        Save-HealthReport -ReportData $data -Folder $folder -Settings $settings -PrivateName $names
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][PSCustomObject]$ReportData,
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][hashtable]$Settings,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PrivateName,
        [switch]$MaskReport,
        [switch]$IncludeLogExport
    )

    $maskedReport = ConvertTo-MaskedReport -Report $ReportData -PrivateName $PrivateName
    if ($MaskReport) { $ReportData = $maskedReport }
    $jsonFile = Join-Path -Path $Folder -ChildPath 'results.json'
    ConvertTo-Json -InputObject $ReportData -Depth 10 | Set-Content -Path $jsonFile -Encoding UTF8
    # Build from the saved file, so the page always matches the data that automation would read.
    $savedReport = Get-Content -Path $jsonFile -Raw -Encoding UTF8 | ConvertFrom-Json

    $exportFileName = ''
    if ($IncludeLogExport) {
        $logSections = foreach ($functionName in 'Get-EventSummary', 'Get-TextLogError') {
            $section = Get-ReportSection -FunctionName $functionName -Settings $Settings
            ConvertTo-MaskedObject -InputObject $section -PrivateName $PrivateName -IncludeAddress
        }
        $exportFileName = 'logs-for-llm.md'
        $exportFile = Join-Path -Path $Folder -ChildPath $exportFileName
        $export = @{ Report = $maskedReport; EventSection = $logSections[0]; TextLogSection = $logSections[1] }
        ConvertTo-LlmExport @export | Set-Content -Path $exportFile -Encoding UTF8
    }

    $htmlFile = Join-Path -Path $Folder -ChildPath 'report.html'
    ConvertTo-HealthReportHtml -Report $savedReport -ExportFileName $exportFileName |
        Set-Content -Path $htmlFile -Encoding UTF8
}

function Open-HealthReport {
    <#
    .SYNOPSIS
        Opens the report, its folder or the Windows event log folder.

    .PARAMETER Target
        Report, Folder or WindowsLogs.

    .PARAMETER Folder
        Folder for this run.

    .EXAMPLE
        Open-HealthReport -Target 'Report' -Folder $folder
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Report', 'Folder', 'WindowsLogs')][string]$Target,
        [Parameter(Mandatory)][string]$Folder
    )

    switch ($Target) {
        'Report' { Invoke-Item -Path (Join-Path -Path $Folder -ChildPath 'report.html') }
        'Folder' { Invoke-Item -Path $Folder }
        'WindowsLogs' { Invoke-Item -Path (Join-Path -Path $env:SystemRoot -ChildPath 'System32\winevt\Logs') }
    }
}

# Run only when executed, not when dot-sourced by tests.
# Exit codes: 0 every check gave an answer or an expected skip, 1 a check failed or timed out, 2 could not run.
if ($MyInvocation.InvocationName -ne '.') {
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $logFile = $null
    $exitCode = 0
    try {
        # A 32-bit window on 64-bit Windows sees different registry keys and would report wrong answers.
        if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
            throw 'Run this from 64-bit Windows PowerShell. This window is 32-bit.'
        }
        $runTime = Get-Date -Format 'yyyyMMdd_HHmmss'
        [void](New-Item -Path $LogPath -ItemType Directory -Force)
        $newLogFile = Join-Path -Path $LogPath -ChildPath "WindowsHealth-Report-$runTime.log"
        $settings = Import-PowerShellDataFile -Path $SettingsPath
        $isAdmin = Test-IsAdmin
        $privateNames = @(Get-PrivateName)
        $deviceName = $env:COMPUTERNAME
        $accountName = $env:USERNAME
        if ($MaskReport) {
            $deviceName = '[device]'
            $accountName = '[user]'
        }

        $logFile = $newLogFile
        $startMessage = @(
            "Started version $scriptVersion on $deviceName as $accountName", "admin: $isAdmin"
            "PowerShell $($PSVersionTable.PSVersion)", "log export: $(-not $SkipLogExport)"
            "masked report: $MaskReport"
        ) -join ', '
        Write-RunLog -Path $logFile -Level 'Info' -Message $startMessage

        $gather = @{ Settings = $settings; IsAdmin = $isAdmin; LogFile = $logFile }
        $reportData = Get-HealthReportData @gather

        $runFolder = Join-Path -Path $OutputPath -ChildPath "HealthReport-$runTime"
        [void](New-Item -Path $runFolder -ItemType Directory -Force)
        $save = @{ ReportData = $reportData; Folder = $runFolder; Settings = $settings; PrivateName = $privateNames }
        Save-HealthReport @save -MaskReport:$MaskReport -IncludeLogExport:(-not $SkipLogExport)

        $unanswered = @($reportData.Checks | Where-Object { $_.Reason -in 'Failed', 'TimedOut' })
        $missingSections = @($reportData.Sections.PSObject.Properties | Where-Object { $_.Value.State -ne 'Done' })
        if ($unanswered.Count + $missingSections.Count -gt 0) { $exitCode = 1 }

        foreach ($target in $Open) { Open-HealthReport -Target $target -Folder $runFolder }
        [PSCustomObject]@{
            Report = Join-Path -Path $runFolder -ChildPath 'report.html'
            Problems = $reportData.Summary.Problem
            Warnings = $reportData.Summary.Warning
            NotChecked = $reportData.Summary.CouldNotCheck
            FailedChecks = @($unanswered | ForEach-Object { $_.Id }) + @($missingSections | ForEach-Object { $_.Name })
        }
    } catch {
        $exitCode = 2
        $failure = "Could not finish: $($_.Exception.Message)"
        if ($logFile) { Write-RunLog -Path $logFile -Level 'Error' -Message $failure }
        Write-Error -Message $failure -ErrorAction Continue
    }
    if ($logFile) {
        $endMessage = "Ended with exit code $exitCode after $([math]::Round($timer.Elapsed.TotalSeconds, 1)) s"
        Write-RunLog -Path $logFile -Level 'Info' -Message $endMessage
    }
    exit $exitCode
}
