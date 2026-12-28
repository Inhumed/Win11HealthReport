@{
    # How far back to look for crashes, shutdowns, failures, registry damage, disk errors and failed updates.
    HistoryDays = 30

    # How far back to list installed updates, drivers and programs.
    ChangeHistoryDays = 90

    # A check that runs longer than this is reported as "couldn't check".
    CheckTimeoutSeconds = 60

    # These limits are this project's own starting values, not Microsoft's. Adjust them to taste.
    # Free space counts as low only when it is under both the percentage and the gigabytes,
    # so a large drive with plenty of room left isn't flagged.
    FreeSpace = @{
        WarningPercent = 15
        WarningGB = 50
        ProblemPercent = 5
        ProblemGB = 15
    }
    DriveWear = @{ WarningPercent = 80; ProblemPercent = 95 }
    BlueScreens = @{ WarningCount = 1; ProblemCount = 3 }
    AbruptShutdowns = @{ WarningCount = 1; ProblemCount = 5 }
    AppCrashes = @{ WarningCountPerApp = 5 }
    AppLaunchFailures = @{ WarningCountPerApp = 2 }
    ServiceFailures = @{ WarningCountPerService = 2 }
    RegistryRecoveries = @{ WarningCount = 1; ProblemCount = 3 }
    # Size of each registry file. Microsoft's own maximum is 2 GB, but for SYSTEM it is half the memory, up to 1.5 GB.
    # Source: https://learn.microsoft.com/en-us/windows/win32/sysinfo/registry-storage-space
    RegistrySizeMB = @{ Warning = 500; Problem = 1000; SystemWarning = 250; SystemProblem = 500 }
    ReliabilityIndex = @{ WarningBelow = 5; ProblemBelow = 3 }
    UptimeDays = @{ Warning = 14 }
    SecurityUpdateDays = @{ Warning = 45; Problem = 90 }
    SupportEndDays = @{ Warning = 90 }
    VirusDefinitionDays = @{ Warning = 3; Problem = 7 }
    VirusScanDays = @{ Warning = 14 }
    BatteryHealth = @{ WarningBelowPercent = 70; ProblemBelowPercent = 50 }

    # Limits for the log export, so the file stays small enough for an LLM to read.
    LogExport = @{
        MaxEvents = 3000
        MaxEventGroups = 100
        MaxMessageChars = 400
        MaxLinesPerFile = 60
        MaxFileReadMB = 5
    }

    # Last day of updates for each Windows 11 build. New versions must be added by hand.
    # Source: https://learn.microsoft.com/en-us/windows/release-health/windows11-release-information
    # and the Microsoft lifecycle pages for Home and Pro, and for Enterprise and Education.
    WindowsReleases = @(
        @{ Build = 22000; Version = '21H2'; HomeProEnd = '2023-10-10'; EnterpriseEnd = '2024-10-08' }
        @{ Build = 22621; Version = '22H2'; HomeProEnd = '2024-10-08'; EnterpriseEnd = '2025-10-14' }
        @{ Build = 22631; Version = '23H2'; HomeProEnd = '2025-11-11'; EnterpriseEnd = '2026-11-10' }
        @{ Build = 26100; Version = '24H2'; HomeProEnd = '2026-10-13'; EnterpriseEnd = '2027-10-12' }
        @{ Build = 26200; Version = '25H2'; HomeProEnd = '2027-10-12'; EnterpriseEnd = '2028-10-10' }
        @{ Build = 26300; Version = '26H2'; HomeProEnd = '2028-10-10'; EnterpriseEnd = '2029-10-09' }
        @{ Build = 28000; Version = '26H1'; HomeProEnd = '2028-03-14'; EnterpriseEnd = '2029-03-13' }
    )
}
