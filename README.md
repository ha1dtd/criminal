# criminal

PowerShell scripts for navigating `2gold.biz`, inspecting the `report-interest-detail` page, and capturing frontend screenshots for debugging.

## Setup

Set credentials in your shell before running any script:

```powershell
$env:TWO_GOLD_USERNAME = "your-username"
$env:TWO_GOLD_PASSWORD = "your-password"
```

## Scripts

- `capture-2gold-screens.ps1`: capture screenshots from the management UI.
- `capture-report-interest-detail.ps1`: open the report page, set the date range, and capture the first few screens.
- `debug-2gold-login.ps1`: inspect the login flow.
- `inspect-report-interest-detail.ps1`: dump page structure for the report page.
- `inspect-react-report-inputs.ps1`: inspect frontend input wiring on the report page.
- `test-report-date-picker.ps1`: probe the date-picker behavior.
- `trace-report-interest-detail.ps1`: trace frontend state changes while interacting with the report page.
