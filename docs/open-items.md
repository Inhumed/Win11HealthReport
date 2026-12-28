# Open items

| # | Item | Why it matters | Next step |
|---|---|---|---|
| 1 | Never run on Windows 11 or Windows PowerShell 5.1. Tests ran on PowerShell 7.5 on Linux with made-up data. | Real devices can return shapes the tests don't cover. | Run it once on a real PC, normal and as admin, and compare with what Windows shows. |
| 2 | Full BIOS settings lists for Dell, HP and Lenovo are untested on real hardware. | Home models may publish nothing, and some may need admin rights. | Test on one of each. |
| 3 | The Windows version dates in `config/HealthSettings.psd1` are updated by hand. | A new Windows version shows as "Couldn't check" until it is added. | Check Microsoft's release page when a new version ships. |
| 4 | Thresholds are this project's own starting values. | Some may warn too often or too late. | Adjust after a few real reports. |
| 5 | Old reports and logs are never deleted. | Fine by hand, but they pile up if scheduled. | Add cleanup when automation starts. |
| 6 | Masking in the LLM file works by pattern. | It can miss a person's name in a file name or message. | Read the file before sharing it. |
| 7 | Not covered: DISM and SFC scans, temperatures, Wi-Fi quality, Entra and Intune state. | A healthy report says nothing about these. | Add as a full mode if wanted. |
