# Read-only Azure data adapter. Tokens stay in memory and are managed by Azure CLI.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\BillingCredits.ps1"

function Invoke-AzureCli {
    param([string[]]$Arguments)
    $az = Get-Command az -ErrorAction SilentlyContinue
    if (-not $az) { throw 'Azure CLI is missing. Install it from https://aka.ms/installazurecliwindows and reopen the app.' }
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $az.Source @Arguments --only-show-errors --output json 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    $text = ($output | ForEach-Object { $_.ToString() }) -join "`n"
    if ($code -ne 0) { throw $text }
    if ($text.Trim()) { $text | ConvertFrom-Json }
}

function Connect-AzureData {
    param([string]$SubscriptionId)
    $accounts = @(Invoke-AzureCli @('account', 'list'))
    if (-not $accounts.Count) { throw 'No Azure session found. Click Sign in to connect with Azure CLI.' }
    if ($SubscriptionId) { $account = $accounts | Where-Object id -eq $SubscriptionId | Select-Object -First 1 }
    else { $account = $accounts | Where-Object isDefault | Select-Object -First 1 }
    if (-not $account) { $account = $accounts[0] }
    $cloud = Invoke-AzureCli @('cloud', 'show')
    $script:Arm = $cloud.endpoints.resourceManager.TrimEnd('/')
    $token = Invoke-AzureCli @('account', 'get-access-token', '--subscription', $account.id, '--resource', $cloud.endpoints.activeDirectoryResourceId)
    $script:Headers = @{ Authorization = "Bearer $($token.accessToken)" }
    [pscustomobject]@{ Account = $account; Accounts = $accounts }
}

function Invoke-Arm {
    param([string]$Path, [string]$Method = 'GET', $Body)
    $url = if ($Path.StartsWith('https://')) { $Path } else { "$script:Arm$Path" }
    if (([uri]$url).Host -ne ([uri]$script:Arm).Host) { throw 'Azure returned an unexpected pagination host.' }
    $parameters = @{ Uri = $url; Headers = $script:Headers; Method = $Method; TimeoutSec = 60; ErrorAction = 'Stop' }
    if ($Body) { $parameters.Body = $Body | ConvertTo-Json -Depth 20 -Compress; $parameters.ContentType = 'application/json' }
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        try { return Invoke-RestMethod @parameters }
        catch {
            $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
            if ($status -eq 429 -and $attempt -lt 3) {
                $seconds = 30 * ($attempt + 1)
                foreach ($header in @('Retry-After', 'x-ms-ratelimit-microsoft.costmanagement-qpu-retry-after', 'x-ms-ratelimit-microsoft.costmanagement-entity-retry-after', 'x-ms-ratelimit-microsoft.costmanagement-client-retry-after')) {
                    $value = $_.Exception.Response.Headers[$header]
                    $number = 0
                    if ([int]::TryParse([string]$value, [ref]$number)) { $seconds = [math]::Max($seconds, $number) }
                    elseif ($header -eq 'Retry-After' -and $value) {
                        $date = [datetime]::MinValue
                        if ([datetime]::TryParse([string]$value, [ref]$date)) { $seconds = [math]::Max($seconds, [math]::Ceiling(($date.ToUniversalTime() - [datetime]::UtcNow).TotalSeconds)) }
                    }
                }
                Start-Sleep -Seconds ([math]::Min(120, $seconds))
                continue
            }
            $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            if ($status -eq 401) { throw 'Azure session expired. Click Sign in, finish authentication, then Refresh.' }
            if ($status -eq 403) { throw "Access denied by Azure. Cost data needs Cost Management Reader; billing details need billing-account/profile read access. $detail" }
            throw $detail
        }
    }
}

function Get-ArmList {
    param([string]$Path)
    do {
        $page = Invoke-Arm $Path
        foreach ($item in $page.value) { $item }
        $Path = $page.nextLink
    } while ($Path)
}

function Get-CostRows {
    param([string]$Path, $Body)
    do {
        $page = Invoke-Arm $Path 'POST' $Body
        foreach ($row in $page.properties.rows) {
            $record = [ordered]@{}
            for ($i = 0; $i -lt $page.properties.columns.Count; $i++) { $record[$page.properties.columns[$i].name] = $row[$i] }
            [pscustomobject]$record
        }
        $Path = $page.properties.nextLink
    } while ($Path)
}

function New-CostQuery {
    param([datetime]$From, [datetime]$To, [string]$Granularity = 'Daily', [switch]$Resources)
    $dataset = @{ granularity = $Granularity; aggregation = @{ totalCost = @{ name = 'Cost'; function = 'Sum' } } }
    if ($Resources) { $dataset.grouping = @(@{ type = 'Dimension'; name = 'ResourceId' }, @{ type = 'Dimension'; name = 'ServiceName' }) }
    @{ type = 'ActualCost'; timeframe = 'Custom'; timePeriod = @{ from = $From.ToString('yyyy-MM-ddT00:00:00Z'); to = $To.ToString('yyyy-MM-ddT23:59:59Z') }; dataset = $dataset }
}

function Get-Amount($Row) {
    foreach ($name in @('Cost', 'PreTaxCost', 'CostUSD')) {
        if ($Row.PSObject.Properties[$name]) { return [decimal]$Row.$name }
    }
    throw 'Azure returned a cost response without an amount column.'
}

function Get-DailyResourceCosts {
    param([object[]]$Rows, [string]$Currency)
    foreach ($group in $Rows | Group-Object Date, Id) {
        $first = $group.Group[0]
        $parts = [string]$first.Id -split '/'
        [pscustomobject]@{
            Date = $first.Date
            ResourceId = if ($first.Id) { ([string]$first.Id).ToLowerInvariant() } else { '__unassigned__' }
            Name = if ($first.Id) { $parts[-1] } else { 'Unassigned charges' }
            Group = if ($parts.Count -gt 4) { $parts[4] } else { '' }
            Cost = [decimal](($group.Group | Measure-Object Amount -Sum).Sum)
            Currency = $Currency
        }
    }
}

function Get-AzureDashboard {
    param([string]$SubscriptionId, [datetime]$Now = [datetime]::UtcNow)
    $connection = Connect-AzureData $SubscriptionId
    $id = $connection.Account.id
    $scope = "/subscriptions/$id"
    $today = $Now.Date
    $month = [datetime]::new($today.Year, $today.Month, 1)
    $from = $today.AddDays(-29)
    $queryFrom = if ($month -lt $from) { $month } else { $from }
    $result = [ordered]@{ Account = $connection.Account; Accounts = $connection.Accounts; Updated = $Now.ToString('o'); PeriodStart = $from.ToString('yyyy-MM-dd'); PeriodEnd = $today.ToString('yyyy-MM-dd'); Resources = @(); Daily = @(); DailyResources = @(); Monthly = @(); Services = @(); Profiles = @(); Payments = @(); Credits = @(); CreditMessages = @(); BillingContext = $null; Notices = @(); Currency = ''; MonthCost = $null; PeriodCost = $null; LatestCost = $null; LatestDate = ''; Forecast = $null; ForecastSource = 'Unavailable'; CostReady = $false; ResourceReady = $false }
    $notices = [System.Collections.Generic.List[string]]::new()
    try {
        $resources = @(Get-ArmList "$scope/resources?api-version=2021-04-01")
        $result.Resources = @($resources | ForEach-Object {
            [pscustomobject]@{ Name = $_.name; Service = $_.type; Group = ($_.id -split '/')[4]; Region = $_.location; Status = 'Provisioned (runtime not exposed)'; DayCost = $null; MonthCost = $null; PeriodCost = $null; Id = $_.id }
        })
        $result.ResourceReady = $true
    } catch { $notices.Add("Resources: $($_.Exception.Message)") }
    try {
        $vms = @(Get-ArmList "$scope/providers/Microsoft.Compute/virtualMachines?api-version=2024-07-01&statusOnly=true")
        foreach ($vm in $vms) {
            $state = @($vm.properties.instanceView.statuses | Where-Object code -like 'PowerState/*' | ForEach-Object displayStatus) -join ', '
            if ($state) { foreach ($r in $result.Resources | Where-Object Id -eq $vm.id) { $r.Status = $state } }
        }
    } catch { $notices.Add("VM runtime status: $($_.Exception.Message)") }
    try {
        $sites = @(Get-ArmList "$scope/providers/Microsoft.Web/sites?api-version=2023-12-01")
        foreach ($site in $sites) { foreach ($r in $result.Resources | Where-Object Id -eq $site.id) { $r.Status = $site.properties.state } }
    } catch { $notices.Add("App Service runtime status: $($_.Exception.Message)") }
    try {
        $rows = @(Get-CostRows "$scope/providers/Microsoft.CostManagement/query?api-version=2025-03-01" (New-CostQuery $queryFrom $today -Resources))
        $currencies = @($rows | ForEach-Object Currency | Where-Object { $_ } | Sort-Object -Unique)
        if ($currencies.Count -gt 1) { throw 'Multiple currencies returned; costs cannot be combined safely.' }
        $result.Currency = if ($currencies.Count) { $currencies[0] } else { '' }
        $normalized = @($rows | ForEach-Object {
            $date = [datetime]::ParseExact([string]$_.UsageDate, 'yyyyMMdd', [cultureinfo]::InvariantCulture)
            [pscustomobject]@{ Date = $date.ToString('yyyy-MM-dd'); Amount = (Get-Amount $_); Id = $_.ResourceId; Service = $_.ServiceName }
        })
        $periodRows = @($normalized | Where-Object Date -ge $from.ToString('yyyy-MM-dd'))
        $monthRows = @($normalized | Where-Object Date -ge $month.ToString('yyyy-MM-dd'))
        $result.PeriodCost = [decimal](($periodRows | Measure-Object Amount -Sum).Sum)
        $result.MonthCost = [decimal](($monthRows | Measure-Object Amount -Sum).Sum)
        $result.Daily = @($periodRows | Group-Object Date | Sort-Object Name -Descending | ForEach-Object { [pscustomobject]@{ Date = $_.Name; Cost = [decimal](($_.Group | Measure-Object Amount -Sum).Sum); Currency = $result.Currency } })
        $result.DailyResources = @(Get-DailyResourceCosts $periodRows $result.Currency)
        if ($result.Daily.Count) { $result.LatestCost = $result.Daily[0].Cost; $result.LatestDate = $result.Daily[0].Date }
        $result.Services = @($periodRows | Group-Object Service | ForEach-Object { [pscustomobject]@{ Service = $_.Name; Cost = [decimal](($_.Group | Measure-Object Amount -Sum).Sum); Currency = $result.Currency } } | Sort-Object Cost -Descending)
        $periodMap = @{}; $monthMap = @{}; $dayMap = @{}
        foreach ($g in $periodRows | Where-Object Date -eq $result.LatestDate | Group-Object Id) { if ($g.Name) { $dayMap[$g.Name] = [decimal](($g.Group | Measure-Object Amount -Sum).Sum) } }
        foreach ($g in $periodRows | Group-Object Id) { if ($g.Name) { $periodMap[$g.Name] = [decimal](($g.Group | Measure-Object Amount -Sum).Sum) } }
        foreach ($g in $monthRows | Group-Object Id) { if ($g.Name) { $monthMap[$g.Name] = [decimal](($g.Group | Measure-Object Amount -Sum).Sum) } }
        foreach ($r in $result.Resources) {
            $r.DayCost = if (-not $result.LatestDate) { $null } elseif ($dayMap.ContainsKey($r.Id)) { $dayMap[$r.Id] } else { 0 }
            $r.PeriodCost = if ($periodMap.ContainsKey($r.Id)) { $periodMap[$r.Id] } else { 0 }
            $r.MonthCost = if ($monthMap.ContainsKey($r.Id)) { $monthMap[$r.Id] } else { 0 }
        }
        # Include historical/deleted resources that still incurred charges.
        foreach ($key in $periodMap.Keys) {
            if (-not ($result.Resources | Where-Object Id -eq $key)) {
                $parts = $key -split '/'
                $result.Resources += [pscustomobject]@{ Name = $parts[-1]; Service = 'Historical cost resource'; Group = if ($parts.Count -gt 4) { $parts[4] } else { '' }; Region = ''; Status = 'Not in current inventory'; DayCost = if ($dayMap.ContainsKey($key)) { $dayMap[$key] } else { 0 }; MonthCost = if ($monthMap.ContainsKey($key)) { $monthMap[$key] } else { 0 }; PeriodCost = $periodMap[$key]; Id = $key }
            }
        }
        $result.CostReady = $true
    } catch { $notices.Add("Costs: $($_.Exception.Message)") }
    try {
        $history = @(Get-CostRows "$scope/providers/Microsoft.CostManagement/query?api-version=2025-03-01" (New-CostQuery $month.AddMonths(-5) $today 'Monthly'))
        $result.Monthly = @($history | ForEach-Object { [pscustomobject]@{ Month = ([datetime]$_.BillingMonth).ToString('yyyy-MM'); Cost = (Get-Amount $_); Currency = $_.Currency } } | Sort-Object Month -Descending)
    } catch { $notices.Add("Monthly history: $($_.Exception.Message)") }
    try {
        $body = New-CostQuery $month $month.AddMonths(1).AddDays(-1)
        $body.type = 'Usage'; $body.includeActualCost = $true; $body.includeFreshPartialCost = $false
        $forecastRows = @(Get-CostRows "$scope/providers/Microsoft.CostManagement/forecast?api-version=2025-03-01" $body)
        if (-not $forecastRows.Count) { throw 'Azure has not provided a forecast yet.' }
        $fcCurrencies = @($forecastRows | ForEach-Object Currency | Where-Object { $_ } | Sort-Object -Unique)
        if ($fcCurrencies.Count -gt 1 -or ($result.Currency -and $fcCurrencies.Count -and $fcCurrencies[0] -ne $result.Currency)) { throw 'Forecast currency does not match cost currency.' }
        if (-not $result.Currency -and $fcCurrencies.Count) { $result.Currency = $fcCurrencies[0] }
        $result.Forecast = [decimal](($forecastRows | ForEach-Object { Get-Amount $_ } | Measure-Object -Sum).Sum)
        $result.ForecastSource = 'Azure forecast - month-end total'
    } catch {
        $notices.Add("Forecast: $($_.Exception.Message)")
        # Use only completed reported days, and clearly label the local estimate.
        $complete = @($result.Daily | Where-Object { $_.Date -ge $month.ToString('yyyy-MM-dd') -and $_.Date -lt $today.ToString('yyyy-MM-dd') })
        if ($result.CostReady -and $complete.Count) {
            $latest = [datetime]($complete | Sort-Object Date -Descending | Select-Object -First 1).Date
            $elapsed = ($latest - $month).Days + 1
            $sum = [decimal](($complete | Measure-Object Cost -Sum).Sum)
            $result.Forecast = $sum / $elapsed * [datetime]::DaysInMonth($month.Year, $month.Month)
            $result.ForecastSource = 'Local run-rate estimate - not an Azure forecast'
        }
    }
    try {
        $billing = Invoke-Arm "$scope/providers/Microsoft.Billing/billingProperty/default?api-version=2024-04-01"
        $result.BillingContext = $billing.properties | Select-Object billingProfileDisplayName, billingProfileId, subscriptionBillingType, billingProfileSpendingLimit, billingProfileSpendingLimitDetails, billingProfilePaymentMethodFamily, subscriptionBillingStatus
    } catch { $result.CreditMessages += "Subscription offer metadata: $($_.Exception.Message)" }
    try {
        $accounts = @(Get-ArmList '/providers/Microsoft.Billing/billingAccounts?api-version=2024-04-01')
        foreach ($a in $accounts) {
            try {
                $profiles = @(Get-ArmList "$($a.id)/billingProfiles?api-version=2024-04-01")
                foreach ($p in $profiles) {
                    $result.Profiles += [pscustomobject]@{ Account = $a.properties.displayName; Agreement = $a.properties.agreementType; Profile = $p.properties.displayName; Status = $p.properties.status; Currency = $p.properties.currency; InvoiceDay = $p.properties.invoiceDay; Id = $p.id; SystemId = $p.properties.systemId }
                    try {
                        $payments = @(Get-ArmList "$($p.id)/paymentMethodLinks?api-version=2024-04-01")
                        foreach ($pm in $payments) {
                            $result.Payments += [pscustomobject]@{ Profile = $p.properties.displayName; Method = $pm.properties.displayName; Type = $pm.properties.family; LastFour = $pm.properties.lastFourDigits; Expires = $pm.properties.expiration; Status = $pm.properties.status }
                        }
                    } catch { $notices.Add("Payment methods for $($p.properties.displayName): $($_.Exception.Message)") }
                }
            } catch { $notices.Add("Billing profiles for $($a.properties.displayName): $($_.Exception.Message)") }
        }
        if (-not $accounts.Count) { $notices.Add('No billing accounts visible to this Azure identity.') }
    } catch { $notices.Add("Billing: $($_.Exception.Message)") }
    $creditData = Get-AzureCreditDetails $result.BillingContext $result.Profiles
    $result.Credits = $creditData.Credits
    $result.CreditMessages += $creditData.Messages
    $result.Notices = @($notices.ToArray())
    [pscustomobject]$result
}
