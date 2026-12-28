# Win11HealthReport

## What it does
Checks a Windows 11 PC and builds an offline HTML report with problems first. It also writes a masked text file of results and recent log errors for an LLM. It changes no Windows settings.

⚠ Not yet run on a real Windows 11 device, only tested with made-up data. See [open items](docs/open-items.md).

It checks:
- **Storage:** free space, drive health and wear, disk errors.
- **Stability:** blue screens, abrupt shutdowns, app crashes and the file they crashed in, apps that won't open or were blocked, failing services and scheduled tasks.
- **Updates:** Windows version, security updates, failed updates, pending restart.
- **Registry:** damage, user profiles, startup entries and services that point to missing files, file size.
- **Security and hardware:** antivirus, firewall, encryption, TPM, Secure Boot, battery, devices.

It only reads the registry. It doesn't look for unused keys, because removing them can break Windows.

Samples made from invented data: [report](docs/sample/report.html) (download it to view it as a page) and [log file for an LLM](docs/sample/logs-for-llm.md).

## Requirements
- Windows 11 with 64-bit Windows PowerShell 5.1, which is built in. Nothing to install.
- Admin rights are optional. Without them, drive wear, registry size, encryption, TPM and Secure Boot show as "Couldn't check".

## How to run
⚠ These commands are untested on Windows. Open PowerShell (as administrator for every check), go to the folder you downloaded or cloned, then run:

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-HealthReport.ps1 -Open Report
```

To mask names and addresses in the report too:

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-HealthReport.ps1 -MaskReport
```

`-Open` also takes `Folder` or `WindowsLogs`. For every option: `Get-Help .\Invoke-HealthReport.ps1 -Full`. Thresholds are in `config\HealthSettings.psd1`.

## Output and logs
Each run makes `reports\HealthReport-<date>_<time>\` with:

| File | What it holds |
|---|---|
| `report.html` | The report. It shows the computer name, IP addresses and serial number. |
| `results.json` | The same data, for automation. |
| `logs-for-llm.md` | Results and recent errors, always masked. Read it before you share it. |

This script's own log is in `logs\`.

⚠ Reports and logs describe a real PC, so don't post them publicly. `.gitignore` keeps the default `reports\` and `logs\` folders out of Git.

## Exit codes
| Code | Meaning | What to do |
|---|---|---|
| 0 | Finished. The report may still list problems with the PC. | Read the report |
| 1 | Finished, but a check failed or timed out. | See "Couldn't check" in the report |
| 2 | Could not run or finish. | Read the message and the log |

## Troubleshooting
- **"This window is 32-bit":** open Windows PowerShell, not Windows PowerShell (x86).
- **A check times out:** raise `CheckTimeoutSeconds` in the settings file.
- **"Build ... is not in the settings file":** add that Windows version from Microsoft's release page.
- **A log folder link shows access denied:** paste the path into File Explorer, which can ask for admin rights.

## Tests
The tests need Pester 5 and use made-up data, not your PC's:

```
Invoke-Pester -Path .\tests
```

## License
GNU General Public License v3.0. See [LICENSE](LICENSE).
