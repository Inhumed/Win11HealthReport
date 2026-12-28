#Requires -Version 5.1
<#
.SYNOPSIS
    Runs checks one at a time with a time limit, and masks personal details in what they return.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Test-IsAdmin {
    <#
    .SYNOPSIS
        Returns true when this window has admin rights.

    .EXAMPLE
        Test-IsAdmin
    #>
    [CmdletBinding()]
    param()

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object -TypeName Security.Principal.WindowsPrincipal -ArgumentList $identity
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-WithTimeLimit {
    <#
    .SYNOPSIS
        Runs one module function in its own runspace, and gives up on it after a time limit.

    .PARAMETER ModulePath
        Module file that holds the function.

    .PARAMETER FunctionName
        Function to run.

    .PARAMETER Settings
        Settings to pass, if the function takes them.

    .EXAMPLE
        Invoke-WithTimeLimit -ModulePath $module -FunctionName 'Get-UptimeCheck' -Settings $settings
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ModulePath,
        [Parameter(Mandatory)][string]$FunctionName,
        [Parameter(Mandatory)][hashtable]$Settings
    )

    $shell = [PowerShell]::Create()
    [void]$shell.AddScript({
            param($ModulePath, $FunctionName, $Settings)
            # Set globally so that Windows' own script-based commands also stop on their first error.
            $global:ErrorActionPreference = 'Stop'
            $global:ProgressPreference = 'SilentlyContinue'
            Import-Module -Name $ModulePath
            $arguments = @{}
            $command = Get-Command -Name $FunctionName
            if ($command.Parameters.ContainsKey('Settings')) { $arguments.Settings = $Settings }
            & $FunctionName @arguments
        }.ToString())
    [void]$shell.AddParameters(@{ ModulePath = $ModulePath; FunctionName = $FunctionName; Settings = $Settings })

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $outcome = [PSCustomObject]@{ State = 'Done'; Output = @(); Message = ''; Seconds = 0 }
    $running = $shell.BeginInvoke()
    if ($running.AsyncWaitHandle.WaitOne([timespan]::FromSeconds($Settings.CheckTimeoutSeconds))) {
        try {
            $outcome.Output = @($shell.EndInvoke($running))
        } catch {
            $outcome.State = 'Failed'
            $outcome.Message = $_.Exception.GetBaseException().Message
        }
        $shell.Dispose()
    } else {
        # Ask it to stop, but don't wait: a stuck Windows call may never answer. It ends when the script exits.
        [void]$shell.BeginStop($null, $null)
        $outcome.State = 'TimedOut'
        $outcome.Message = "No answer within $($Settings.CheckTimeoutSeconds) seconds."
    }
    $outcome.Seconds = [math]::Round($timer.Elapsed.TotalSeconds, 1)
    $outcome
}

function Invoke-HealthCheck {
    <#
    .SYNOPSIS
        Runs one check and always returns at least one result, even when the check fails.

    .PARAMETER Definition
        One entry from Get-HealthCheckDefinition.

    .PARAMETER ModulePath
        Module file that holds the check.

    .PARAMETER Settings
        Settings from config\HealthSettings.psd1.

    .PARAMETER IsAdmin
        Whether this window has admin rights.

    .EXAMPLE
        Invoke-HealthCheck -Definition $definition -ModulePath $module -Settings $settings -IsAdmin $true
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][PSCustomObject]$Definition,
        [Parameter(Mandatory)][string]$ModulePath,
        [Parameter(Mandatory)][hashtable]$Settings,
        [Parameter(Mandatory)][bool]$IsAdmin
    )

    $seconds = 0
    if ($Definition.RequiresAdmin -and -not $IsAdmin) {
        $message = 'Needs admin rights.'
        $results = @(ConvertTo-UncheckedResult -Name $Definition.Name -Reason 'NeedsAdmin' -Message $message)
    } else {
        $run = @{ ModulePath = $ModulePath; FunctionName = $Definition.FunctionName; Settings = $Settings }
        $outcome = Invoke-WithTimeLimit @run
        $seconds = $outcome.Seconds
        $results = $outcome.Output
        if ($outcome.State -ne 'Done') {
            $unchecked = @{ Name = $Definition.Name; Reason = $outcome.State; Message = $outcome.Message }
            $results = @(ConvertTo-UncheckedResult @unchecked)
        } elseif ($results.Count -eq 0) {
            $message = 'The check returned nothing.'
            $results = @(ConvertTo-UncheckedResult -Name $Definition.Name -Reason 'Failed' -Message $message)
        }
    }

    foreach ($result in $results) {
        [PSCustomObject]@{
            Id = $Definition.Id
            Category = $Definition.Category
            Name = $result.Name
            Status = $result.Status
            Value = $result.Value
            Threshold = $result.Threshold
            Fix = $result.Fix
            Details = @($result.Details)
            Reason = $result.Reason
            Seconds = $seconds
        }
    }
}

function ConvertTo-UncheckedResult {
    <#
    .SYNOPSIS
        Builds the result for a check that gave no answer.

    .PARAMETER Name
        What should have been checked.

    .PARAMETER Reason
        NeedsAdmin, Failed or TimedOut.

    .PARAMETER Message
        What went wrong, in plain words.

    .EXAMPLE
        ConvertTo-UncheckedResult -Name 'Drive wear' -Reason 'NeedsAdmin' -Message 'Needs admin rights.'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message
    )

    $fix = ''
    if ($Reason -eq 'NeedsAdmin') { $fix = 'Run the report again from an admin PowerShell window.' }
    [PSCustomObject]@{
        Name = $Name
        Status = 'CouldNotCheck'
        Value = $Message
        Threshold = ''
        Fix = $fix
        Details = @()
        Reason = $Reason
    }
}

function Get-PrivateName {
    <#
    .SYNOPSIS
        Lists the names to mask on this device, longest first, each with its replacement.

    .EXAMPLE
        Get-PrivateName
    #>
    [CmdletBinding()]
    param()

    $names = @{}
    $sharedProfiles = 'Public', 'Default', 'Default User', 'All Users'
    $profileRoot = "$env:SystemDrive\Users"
    if (Test-Path -Path $profileRoot) {
        foreach ($profileFolder in (Get-ChildItem -Path $profileRoot | Where-Object { $_.PSIsContainer })) {
            if ($profileFolder.Name -notin $sharedProfiles) { $names[$profileFolder.Name] = '[user]' }
        }
    }
    if ($env:USERNAME) { $names[$env:USERNAME] = '[user]' }
    foreach ($domain in $env:USERDOMAIN, $env:USERDNSDOMAIN) {
        if ($domain -and $domain -ne 'WORKGROUP') { $names[$domain] = '[domain]' }
    }
    if ($env:COMPUTERNAME) { $names[$env:COMPUTERNAME] = '[device]' }
    $serialNumber = [string](Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop).SerialNumber
    # Some makers leave filler such as "0" or "Default string" here. Only a real-looking serial is worth masking.
    if ($serialNumber -match '^[A-Za-z0-9-]*\d[A-Za-z0-9-]*$' -and $serialNumber.Length -ge 5) {
        $names[$serialNumber] = '[serial]'
    }

    # Longest first, so a short name can't break up a longer one that contains it.
    foreach ($name in ($names.Keys | Sort-Object -Property Length -Descending)) {
        [PSCustomObject]@{ Name = $name; Replacement = $names[$name] }
    }
}

function ConvertTo-MaskedText {
    <#
    .SYNOPSIS
        Replaces personal details in text with labels such as [user].

    .DESCRIPTION
        Works from known names and patterns, so it can't catch everything. For example, it can't
        recognize a person's name inside a file name.

    .PARAMETER Text
        Text to mask.

    .PARAMETER PrivateName
        Names from Get-PrivateName.

    .PARAMETER IncludeAddress
        Also masks IP addresses, network names and device serial numbers. Use this for log text only,
        because some driver version numbers look exactly like IP addresses.

    .EXAMPLE
        ConvertTo-MaskedText -Text $line -PrivateName $names -IncludeAddress
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PrivateName,
        [switch]$IncludeAddress
    )

    $masked = $Text
    foreach ($private in $PrivateName) {
        # Whole words only, so the user name "sam" doesn't change "sample".
        $wholeName = '(?<![A-Za-z0-9])' + [regex]::Escape($private.Name) + '(?![A-Za-z0-9])'
        $masked = $masked -replace $wholeName, $private.Replacement
    }

    # The folder after \Users\, for profiles that no longer exist.
    $masked = $masked -replace '(\\Users\\)(?!Public\\|Default\\|\[user\])[^\\/:*?"<>|\r\n]+', '$1[user]'
    # Account IDs, such as S-1-5-21-1-2-3-1001.
    $masked = $masked -replace 'S-1-(5-21|12-1)(-\d+)+', '[account id]'
    $masked = $masked -replace '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[email]'
    if (-not $IncludeAddress) { return $masked }

    # Four numbers from 0 to 255 joined by dots.
    $octet = '(25[0-5]|2[0-4]\d|1?\d?\d)'
    $masked = $masked -replace "(?<![\d.])($octet\.){3}$octet(?![\d.]*\d)", '[ip]'
    # IPv6: eight groups, or fewer with a double colon.
    $fullIPv6 = '(?<![\w:])([0-9a-f]{1,4}:){7}[0-9a-f]{1,4}(?![\w:])'
    $shortIPv6 = '(?<![\w:])([0-9a-f]{1,4}:)+(:[0-9a-f]{1,4})+(?![\w:])'
    $masked = $masked -replace "$fullIPv6|$shortIPv6", '[ip]'
    # Network card addresses, such as 00-11-22-33-44-55.
    $masked = $masked -replace '(?<![\w-])([0-9a-f]{2}[:-]){5}[0-9a-f]{2}(?![\w-])', '[mac]'
    $masked = $masked -replace '(SSID\s*[:=]\s*)[^\r\n,;]+', '$1[network]'
    # The last part of a device ID, such as USB\VID_1234&PID_5678\SERIAL, is often a serial number.
    $masked -replace '\b((USB|USBSTOR|SCSI|HID|BTHENUM|BTHLE|SWD|DISPLAY)\\[^\\\s]+\\)[^\\\s"\]]+', '$1[id]'
}

function ConvertTo-MaskedReport {
    <#
    .SYNOPSIS
        Masks names, addresses and serial numbers in the whole report.

    .PARAMETER Report
        Report data.

    .PARAMETER PrivateName
        Names from Get-PrivateName.

    .EXAMPLE
        ConvertTo-MaskedReport -Report $report -PrivateName $names
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][PSCustomObject]$Report,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PrivateName
    )

    $masked = ConvertTo-MaskedObject -InputObject $Report -PrivateName $PrivateName
    # Only the network list holds addresses. Elsewhere, driver versions can look exactly like IP addresses.
    $network = @{ InputObject = $masked.Sections.Network; PrivateName = $PrivateName; IncludeAddress = $true }
    $masked.Sections.Network = ConvertTo-MaskedObject @network
    $masked.Masked = $true
    $masked
}

function ConvertTo-MaskedObject {
    <#
    .SYNOPSIS
        Masks every piece of text in an object, including lists and objects inside it.

    .PARAMETER InputObject
        Object to mask.

    .PARAMETER PrivateName
        Names from Get-PrivateName.

    .PARAMETER IncludeAddress
        Passed on to ConvertTo-MaskedText.

    .EXAMPLE
        ConvertTo-MaskedObject -InputObject $report -PrivateName $names
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$InputObject,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PrivateName,
        [switch]$IncludeAddress
    )

    $masking = @{ PrivateName = $PrivateName; IncludeAddress = $IncludeAddress }
    if ($InputObject -is [string]) { return ConvertTo-MaskedText -Text $InputObject @masking }
    if ($InputObject -is [array]) {
        $items = @(foreach ($item in $InputObject) { ConvertTo-MaskedObject -InputObject $item @masking })
        # The comma keeps a list of one as a list.
        return , $items
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $copy = [ordered]@{}
        foreach ($property in $InputObject.PSObject.Properties) {
            $copy[$property.Name] = ConvertTo-MaskedObject -InputObject $property.Value @masking
        }
        return [PSCustomObject]$copy
    }
    $InputObject
}

Export-ModuleMember -Function @(
    'Test-IsAdmin', 'Invoke-WithTimeLimit', 'Invoke-HealthCheck', 'Get-PrivateName'
    'ConvertTo-MaskedText', 'ConvertTo-MaskedObject', 'ConvertTo-MaskedReport'
)
