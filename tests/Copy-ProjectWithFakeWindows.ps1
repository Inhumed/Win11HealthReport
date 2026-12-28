#Requires -Version 5.1
<#
.SYNOPSIS
    Copies the project to a folder and wires the copy to the made-up Windows data in FakeWindows.psm1.

.DESCRIPTION
    For tests and for making the sample report. The copy never reads the real device.

.PARAMETER Destination
    Empty folder for the copy.

.EXAMPLE
    .\Copy-ProjectWithFakeWindows.ps1 -Destination 'C:\Temp\FakeHealthReport'
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Destination)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectPath = Split-Path -Path $PSScriptRoot -Parent
[void](New-Item -Path (Join-Path -Path $Destination -ChildPath 'modules') -ItemType Directory -Force)
Copy-Item -Path (Join-Path -Path $projectPath -ChildPath 'config') -Destination $Destination -Recurse
Copy-Item -Path (Join-Path -Path $projectPath -ChildPath 'Invoke-HealthReport.ps1') -Destination $Destination
$fakeModule = Join-Path -Path $PSScriptRoot -ChildPath 'FakeWindows.psm1'

# These are defined inside the modules, so rename the real ones to let the fakes take their place.
$replaced = @(
    'Get-BatteryReportXml', 'Read-LogTail', 'Test-IsAdmin', 'Get-FileState', 'Get-FileSizeMB', 'Get-ShortcutTarget'
)
foreach ($moduleName in 'DeviceInventory', 'HealthChecks', 'HealthRunner', 'HealthReport') {
    $source = Join-Path -Path $projectPath -ChildPath "modules\$moduleName.psm1"
    $text = Get-Content -Path $source -Raw -Encoding UTF8
    foreach ($functionName in $replaced) { $text = $text.Replace("function $functionName {", "function $functionName-Real {") }
    $text = $text.Replace("Set-StrictMode -Version Latest", "Import-Module -Name '$fakeModule'`nSet-StrictMode -Version Latest")
    $target = Join-Path -Path $Destination -ChildPath "modules\$moduleName.psm1"
    Set-Content -Path $target -Value $text -Encoding UTF8
}
