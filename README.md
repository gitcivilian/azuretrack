# AzureTrack

A lightweight native Windows dashboard using Windows PowerShell 5.1 / WPF and your existing Azure CLI session. No Node runtime, web server or app password required.

## Open the app

Double-click **Launch AzureTrack.vbs**, or use the **AzureTrack** Desktop / Start menu shortcut. Keep this folder in place because the shortcuts launch these files.

If script launching is restricted, run:

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\AzureTrack.ps1
```

Install/recreate shortcuts:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\Install Shortcut.ps1"
```

## Dashboard

- Existing Azure CLI sign-in is reused; **Sign in / reconnect** opens `az login` when needed.
- Choose a subscription without changing the CLI's default subscription.
- Latest reported day's cost, calendar month-to-date, full last-30-days cost and month-end forecast.
- Per-resource latest-day/monthly/30-day costs, resource search, VM power states and web app runtime states. Today's cost is explicitly marked partial.
- Friendly service names, colour-coded running/deallocated states, quick resource filters and selected-resource details with copyable resource IDs.
- A 30-day stacked spending chart with a different colour per resource and a matching legend. Hover anywhere above a date for its total and colour-matched per-resource costs. Today's charges are labeled partial; grey markers indicate missing reported rows, and credits appear below the baseline.
- A cost-watch strip highlights deallocated VMs and the largest current resource's month-to-date cost. The View VMs button jumps directly to the VM filter.
- Daily costs and service-level totals for the last 30 days, plus six calendar months of monthly totals.
- Billing profiles and attached payment methods, including only the card's last four digits.
- Credits & free offers shows subscription benefit metadata (including StartupSponsorship), offer allowance/end date and spending-limit status. It also reads MCA credit lots, consumption-credit summaries and invoice-settlement balances when Azure exposes them. Unknown remaining balances are labeled Unavailable, not zero or the original allowance. Credits apply only to eligible charges; saved cards can cover other charges or usage after credit exhaustion/expiry. Different balance sources can overlap and are not summed.
  Consumption credits are queried using the billing profile's legacy system ID, matching the Azure portal. Credit/closing balance and estimated balance after pending usage are displayed separately. A credit lot's closing balance is the amount as of the last invoice, not necessarily the current available estimate.
- Fetches on opening, manually, and every 15 minutes while open. Sections that fail show notices while successful sections remain usable.
- The last dashboard and subscription choice are saved under `%LOCALAPPDATA%\AzureTrack`. The dashboard is encrypted using Windows DPAPI for the current Windows user; Azure access tokens are never stored by this app. Saved data is visibly marked when a refresh fails or before new data loads.

## Azure data details

Cost/resource views cover the selected subscription, while billing profiles are account-wide for the signed-in identity. Resource totals can differ from the headline because some charges do not have a resource ID. Historical/deleted resources with reported costs are included and labeled.

Azure Cost Management data can lag 8–24 hours or longer. Missing days mean no reported rows, not verified zero usage. `ActualCost` includes reported charges; it is not the final invoice, which can include taxes, credits and adjustments. Costs are shown in Azure's returned currency.

The forecast uses Azure's forecast API with actual costs included. If unavailable, the app may show a clearly labeled local run-rate estimate from completed reported days of the current month. Neither forecast is a final bill.

Runtime state is read for VMs and App Service web apps. Other resource types are listed as provisioned inventory, not asserted to be running or healthy.

Cost access normally needs **Cost Management Reader** or equivalent permissions. Billing profiles and payment methods require separate billing permissions, and the payment-method-link API supports Microsoft Customer Agreement accounts. Access failures appear in **Connection & notices**.

Azure CLI refreshes its cached session as Microsoft permits. A fixed month of unattended access cannot be guaranteed because Microsoft/tenant MFA and session rules can require reauthentication. There is no custom credential or Azure resource creation in this app.

## Verification

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\AzureTrack.ps1 -SmokeTest
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\AzureTrack.ps1 -LiveCheck
```

SmokeTest checks the real WPF window and data bindings with a local fixture. LiveCheck reads real Azure APIs and reports section results without storing the dashboard or printing access tokens.
