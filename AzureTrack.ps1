param([switch]$SmokeTest, [switch]$LiveCheck)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
. "$root\AzureData.ps1"
if ($LiveCheck) {
    $data = Get-AzureDashboard
    $data | Select-Object Updated, Currency, MonthCost, PeriodCost, LatestDate, LatestCost, Forecast, ForecastSource, CostReady,
        @{n='Resources';e={$_.Resources.Count}}, @{n='DailyRows';e={$_.Daily.Count}}, @{n='MonthlyRows';e={$_.Monthly.Count}}, @{n='Profiles';e={$_.Profiles.Count}}, @{n='Payments';e={$_.Payments.Count}}, Notices | ConvertTo-Json -Depth 6
    exit
}
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
. "$root\CostChart.ps1"
$reader = [System.Xml.XmlReader]::Create("$root\MainWindow.xaml")
try { $window = [Windows.Markup.XamlReader]::Load($reader) } finally { $reader.Close() }
$ui = @{}
foreach ($name in @('SignIn','Refresh','Subscription','Identity','ConnectionInfo','ConnectionBadge','ConnectionState','DailyAmount','DailyDate','MonthAmount','MonthLabel','PeriodAmount','ForecastAmount','ForecastLabel','ResourceCount','RunningLabel','Resources','Search','ResourceFilter','ClearSearch','ResourceSummary','ResourceDetail','CopyResource','CostWatch','ShowVms','DailyChart','ChartScale','ChartLegend','ChartHover','Daily','Services','Monthly','Profiles','Payments','Credits','CreditDetail','CreditNote','FundingInfo','BillingNote','Notices','Progress','Status','Tabs')) { $ui[$name] = $window.FindName($name) }
$script:busy = $false; $script:binding = $false; $script:data = $null; $script:work = $null
$script:lastRefresh = [datetime]::MinValue
$cacheDirectory = Join-Path $env:LOCALAPPDATA 'AzureTrack'
$cacheFile = Join-Path $cacheDirectory 'snapshot.dpapi'
$settingsFile = Join-Path $cacheDirectory 'settings.json'
Add-Type -AssemblyName System.Security

function Format-Money($Value, [string]$Currency) {
    if ($null -eq $Value) { return '--' }
    if ($Currency) { return ('{0:N2} {1}' -f [decimal]$Value, $Currency) }
    return ('{0:N2}' -f [decimal]$Value)
}
function Get-FriendlyService([string]$Type) {
    $names = @{
        'Microsoft.Compute/virtualMachines' = 'Virtual machine'; 'Microsoft.Compute/disks' = 'Managed disk'
        'Microsoft.Compute/virtualMachines/extensions' = 'VM extension'; 'Microsoft.Compute/sshPublicKeys' = 'SSH key'
        'Microsoft.Web/sites' = 'Web app'; 'Microsoft.Web/serverFarms' = 'App Service plan'; 'Microsoft.Web/certificates' = 'Certificate'
        'Microsoft.CognitiveServices/accounts' = 'AI / Foundry'; 'Microsoft.CognitiveServices/accounts/projects' = 'Foundry project'
        'Microsoft.Storage/storageAccounts' = 'Storage account'; 'Microsoft.DBforPostgreSQL/flexibleServers' = 'PostgreSQL'
        'Microsoft.Network/publicIPAddresses' = 'Public IP'; 'Microsoft.Network/networkInterfaces' = 'Network interface'
        'Microsoft.Network/virtualNetworks' = 'Virtual network'; 'Microsoft.Network/bastionHosts' = 'Bastion'
        'Microsoft.Network/networkSecurityGroups' = 'Security group'; 'Microsoft.Network/networkWatchers' = 'Network Watcher'
        'Microsoft.OperationalInsights/workspaces' = 'Log Analytics'; 'Microsoft.Insights/components' = 'Application Insights'
        'Microsoft.Insights/actiongroups' = 'Alert action group'; 'Microsoft.Maps/accounts' = 'Azure Maps'
    }
    if ($names.ContainsKey($Type)) { return $names[$Type] }
    return $Type
}
function Get-ResourceView($Resource) {
    $label = 'Provisioned'; $background = '#EAF0F8'; $foreground = '#536783'
    switch ($Resource.Status) {
        { $_ -in @('VM running', 'Running') } { $label = 'Running'; $background = '#DCF5E7'; $foreground = '#176440'; break }
        'VM deallocated' { $label = 'Deallocated'; $background = '#FFF0D6'; $foreground = '#875A15'; break }
        'VM stopped' { $label = 'Stopped (allocated)'; $background = '#FFF0D6'; $foreground = '#875A15'; break }
        'Stopped' { $label = 'Stopped'; $background = '#FFF0D6'; $foreground = '#875A15'; break }
        'Not in current inventory' { $label = 'Historical'; break }
        'Provisioned (runtime not exposed)' { break }
        default { $label = if ($Resource.Status) { $Resource.Status } else { 'Unknown' } }
    }
    [pscustomobject]@{
        Name = $Resource.Name; Service = $Resource.Service; FriendlyService = (Get-FriendlyService $Resource.Service)
        Group = $Resource.Group; Region = $Resource.Region; Status = $Resource.Status; StatusLabel = $label
        StatusBackground = $background; StatusForeground = $foreground; DayCost = $Resource.DayCost
        MonthCost = $Resource.MonthCost; PeriodCost = $Resource.PeriodCost; Id = $Resource.Id
    }
}
function Show-ResourceDetail {
    $selected = $ui.Resources.SelectedItem
    $ui.CopyResource.IsEnabled = [bool]$selected.Id
    if (-not $selected) {
        $ui.ResourceDetail.Text = 'Select a resource for details. Inventory is not a health check; deallocated VMs can still incur disk and network charges.'
        return
    }
    $hint = if ($selected.Status -eq 'VM deallocated') { 'Compute allocation released. Disks and public IPs may still incur charges.' }
        elseif ($selected.Status -eq 'VM stopped') { 'This VM is still allocated and compute billing can continue. Deallocation releases the compute allocation.' }
        elseif ($selected.Service -in @('Microsoft.Web/serverFarms', 'Microsoft.Web/sites')) { 'Stopping a web app does not stop charges for its App Service plan.' }
        elseif ($selected.Status -eq 'Not in current inventory') { 'This resource is no longer visible in the current inventory; historical charges remain.' }
        else { 'Latest-day charges may be partial. Inventory state does not guarantee service health.' }
    $ui.ResourceDetail.Text = "$($selected.Name) | $($selected.Status) | $($selected.Group) / $($selected.Region)`n$($selected.Service) - $hint"
    $ui.ResourceDetail.ToolTip = $selected.Id
}
function Show-Resources {
    if (-not $script:data) { return }
    $term = $ui.Search.Text.Trim()
    $filter = $ui.ResourceFilter.SelectedIndex
    $items = @($script:data.Resources | ForEach-Object { Get-ResourceView $_ } | Where-Object {
        $resource = $_
        $match = -not $term -or (($_.Name, $_.Service, $_.FriendlyService, $_.Group, $_.Status, $_.Region -join ' ').IndexOf($term, [StringComparison]::OrdinalIgnoreCase) -ge 0)
        $category = switch ($filter) {
            1 { $resource.Status -ne 'Not in current inventory' }
            2 { $resource.Service -eq 'Microsoft.Compute/virtualMachines' }
            3 { $resource.Status -in @('VM running', 'Running') }
            4 { $resource.Status -in @('VM deallocated', 'VM stopped', 'Stopped') }
            5 { ($null -ne $resource.PeriodCost -and $resource.PeriodCost -ne 0) -or ($null -ne $resource.MonthCost -and $resource.MonthCost -ne 0) }
            6 { $resource.Status -eq 'Not in current inventory' }
            default { $true }
        }
        $match -and $category
    } | Sort-Object PeriodCost -Descending)
    $ui.Resources.ItemsSource = $items
    $currency = if ($script:data.Currency) { $script:data.Currency } else { 'not yet available' }
    $ui.ResourceSummary.Text = "$($items.Count) of $(@($script:data.Resources).Count) resources | Costs in $currency | Latest day: $($script:data.LatestDate) | Click a column to sort"
    Show-ResourceDetail
}
function Show-DailyChart {
    Show-ResourceCostChart $ui.DailyChart $ui.ChartLegend $ui.ChartHover $ui.ChartScale $script:data
}
function Show-CreditDetails {
    $credit = $ui.Credits.SelectedItem
    $ui.CreditDetail.Text = if ($credit) { "Source: $($credit.Source) | Start: $($credit.Start) | Profile: $($credit.Profile). Balances from different sources may overlap; do not add them together." } else { 'Select a credit or offer to see its data source. Original allowance is not the remaining balance.' }
}
function Show-BillingCredits($Data) {
    $ui.Credits.ItemsSource = @($Data.Credits | Where-Object { $null -ne $_ } | ForEach-Object {
        [pscustomobject]@{
            Profile=$_.Profile; Offer=$_.Offer; OriginalText=(Format-Money $_.Original $_.Currency)
            RemainingText=if ($null -eq $_.Remaining) { 'Unavailable' } else { Format-Money $_.Remaining $_.Currency }
            EstimatedText=(Format-Money $_.Estimated $_.Currency); Start=$_.Start; End=$_.End
            Status=$_.Status; Source=$_.Source
        }
    })
    $context = $Data.BillingContext
    $ui.FundingInfo.Text = if ($context) { "Selected subscription: $($context.billingProfileDisplayName) | Billing type: $($context.subscriptionBillingType) | Spending cap: $($context.billingProfileSpendingLimit)" } else { 'Subscription credit / offer metadata is not available yet.' }
    $summary = $Data.Credits | Where-Object { $_.ProfileId -eq $context.billingProfileId -and $_.Offer -eq 'Profile-wide consumption credit balance' } | Select-Object -First 1
    if ($summary) { $ui.FundingInfo.Text += "`nCredit balance: $(Format-Money $summary.Remaining $summary.Currency) | Estimated after pending usage: $(Format-Money $summary.Estimated $summary.Currency)" }
    $messages = @($Data.CreditMessages | Where-Object { $_ })
    $ui.CreditNote.Text = if ($messages.Count) { $messages -join "`n" } else { 'Remaining credit is displayed only when Azure returns it. A saved card does not establish which charges will be covered by credits.' }
    Show-CreditDetails
}
function Show-Dashboard($Data, [switch]$Cached) {
    $script:data = $Data; $script:binding = $true
    try { $ui.Subscription.ItemsSource = @($Data.Accounts); $ui.Subscription.SelectedValue = $Data.Account.id } finally { $script:binding = $false }
    $ui.Identity.Text = "$($Data.Account.user.name)  |  $($Data.Account.name)"
    $ui.ConnectionInfo.Text = "$($Data.Account.state) subscription | Azure CLI sign-in | Refreshes every 15 min"
    $ui.ConnectionInfo.ToolTip = "Subscription: $($Data.Account.id)"
    $ui.ConnectionState.Text = if ($Cached) { 'Saved snapshot' } elseif (@($Data.Notices).Count) { 'Check notices' } else { 'Connected' }
    $badgeColor = if ($Cached -or @($Data.Notices).Count) { '#FFF0D6' } else { '#DCF5E7' }
    $ui.ConnectionBadge.Background = [Windows.Media.BrushConverter]::new().ConvertFromString($badgeColor)
    $ui.DailyAmount.Text = Format-Money $Data.LatestCost $Data.Currency
    $ui.DailyDate.Text = if ($Data.LatestDate -eq $Data.PeriodEnd) { "$($Data.LatestDate) (UTC, partial)" } elseif ($Data.LatestDate) { "$($Data.LatestDate) (UTC)" } else { 'No reported daily charges' }
    $ui.MonthAmount.Text = Format-Money $Data.MonthCost $Data.Currency
    $ui.MonthLabel.Text = ([datetime]$Data.Updated).ToString('MMMM yyyy')
    $ui.PeriodAmount.Text = Format-Money $Data.PeriodCost $Data.Currency
    $ui.ForecastAmount.Text = Format-Money $Data.Forecast $Data.Currency
    foreach ($name in @('DailyAmount', 'MonthAmount', 'PeriodAmount', 'ForecastAmount')) { $ui[$name].ToolTip = $ui[$name].Text }
    $ui.ForecastLabel.Text = $Data.ForecastSource
    $current = @($Data.Resources | Where-Object Status -ne 'Not in current inventory')
    $ui.ResourceCount.Text = if ($Data.ResourceReady) { [string]$current.Count } else { '--' }
    $running = @($current | Where-Object Status -in @('VM running','Running')).Count
    $ui.RunningLabel.Text = "$running VMs / web apps running"
    $deallocated = @($current | Where-Object { $_.Service -eq 'Microsoft.Compute/virtualMachines' -and $_.Status -eq 'VM deallocated' }).Count
    $watch = if ($deallocated) { "$deallocated VM(s) deallocated. Disks and public IPs can still bill." } else { 'Deallocate unused VMs to release their compute allocation.' }
    $top = $current | Where-Object { $null -ne $_.MonthCost -and $_.MonthCost -gt 0 } | Sort-Object MonthCost -Descending | Select-Object -First 1
    if ($top) { $watch += " Largest month-to-date: $($top.Name) ($(Format-Money $top.MonthCost $Data.Currency))." }
    $ui.CostWatch.Text = $watch
    foreach ($name in @('Daily','Services','Monthly','Profiles','Payments')) { $ui[$name].ItemsSource = @($Data.$name) }
    Show-BillingCredits $Data
    $ui.BillingNote.Text = "Account-wide profiles: $(@($Data.Profiles).Count). Attached payment methods: $(@($Data.Payments).Count). See notices for any access errors."
    $ui.Notices.Text = if (@($Data.Notices).Count) { $Data.Notices -join "`r`n`r`n" } else { 'All requested Azure sections loaded successfully.' }
    $prefix = if ($Cached) { 'OFFLINE / SAVED SNAPSHOT' } else { 'Updated' }
    $ui.Status.Text = "$prefix $(([datetime]$Data.Updated).ToLocalTime().ToString('dd MMM yyyy HH:mm')) | $($Data.PeriodStart) to $($Data.PeriodEnd) UTC | Currency: $($Data.Currency) | $(@($Data.Notices).Count) notices | Auto-refresh: 15 min"
    Show-Resources
    Show-DailyChart
}
function Save-Snapshot($Data) {
    [void][IO.Directory]::CreateDirectory($cacheDirectory)
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Data | ConvertTo-Json -Depth 20 -Compress))
    $protected = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    [IO.File]::WriteAllBytes($cacheFile, $protected)
    [IO.File]::WriteAllText($settingsFile, (@{ SubscriptionId = $Data.Account.id } | ConvertTo-Json))
}
function Start-Refresh {
    if ($script:busy) { return }
    $script:busy = $true; $ui.Refresh.IsEnabled = $false; $ui.Subscription.IsEnabled = $false; $ui.SignIn.IsEnabled = $false
    $ui.Progress.Visibility = 'Visible'; $ui.Status.Text = 'Reading Azure resources, costs, forecast and billing details... You can browse the saved data while this loads.'
    $ui.ConnectionState.Text = 'Refreshing'
    $ui.ConnectionBadge.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#DBEAFE')
    $subscriptionId = [string]$ui.Subscription.SelectedValue
    if (-not $subscriptionId -and [IO.File]::Exists($settingsFile)) {
        try { $subscriptionId = ([IO.File]::ReadAllText($settingsFile) | ConvertFrom-Json).SubscriptionId } catch { }
    }
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({ param($Root, $Id) . "$Root\AzureData.ps1"; Get-AzureDashboard -SubscriptionId $Id }).AddArgument($root).AddArgument($subscriptionId)
    $script:work = @{ PowerShell = $ps; Handle = $ps.BeginInvoke() }
}
$ui.Refresh.Add_Click({ Start-Refresh })
$ui.Search.Add_TextChanged({ Show-Resources })
$ui.ResourceFilter.Add_SelectionChanged({ Show-Resources })
$ui.ClearSearch.Add_Click({ $ui.Search.Clear(); [void]$ui.Search.Focus() })
$ui.ShowVms.Add_Click({ $ui.Tabs.SelectedIndex = 0; $ui.Search.Clear(); $ui.ResourceFilter.SelectedIndex = 2 })
$ui.Resources.Add_SelectionChanged({ Show-ResourceDetail })
$ui.Credits.Add_SelectionChanged({ Show-CreditDetails })
$ui.CopyResource.Add_Click({
    try { [Windows.Clipboard]::SetText([string]$ui.Resources.SelectedItem.Id); $ui.Status.Text = 'Resource ID copied to the clipboard.' }
    catch { $ui.Status.Text = 'Could not copy resource ID. Try again.' }
})
$ui.DailyChart.Add_SizeChanged({ Show-DailyChart })
$ui.Subscription.Add_SelectionChanged({ if (-not $script:binding -and -not $script:busy) { Start-Refresh } })
$ui.SignIn.Add_Click({
    try {
        $az = (Get-Command az -ErrorAction Stop).Source
        # Visible terminal supports Microsoft's browser/WAM or device-code prompts.
        $command = "& '$($az.Replace("'", "''"))' login; Read-Host 'Sign-in finished. Return to AzureTrack and click Refresh. Press Enter to close'"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        Start-Process powershell.exe -ArgumentList "-NoProfile -EncodedCommand $encoded"
        $ui.Status.Text = 'Complete sign-in in the opened window, then click Refresh.'
    } catch { $ui.Status.Text = $_.Exception.Message }
})
$timer = [Windows.Threading.DispatcherTimer]::new()
$timer.Interval = [timespan]::FromMilliseconds(500)
$timer.Add_Tick({
    if ($script:work -and $script:work.Handle.IsCompleted) {
        try {
            $output = $script:work.PowerShell.EndInvoke($script:work.Handle)
            if ($script:work.PowerShell.HadErrors) { throw ($script:work.PowerShell.Streams.Error | Out-String) }
            $fresh = $output | Select-Object -Last 1
            if (-not $fresh.Account) { throw 'Azure did not return a dashboard.' }
            Show-Dashboard $fresh
            try { Save-Snapshot $fresh } catch { $ui.Status.Text += ' | Could not save offline snapshot.' }
        } catch {
            $ui.Status.Text = "Refresh failed. $($_.Exception.Message)"
            $ui.ConnectionState.Text = 'Refresh failed'
            $ui.ConnectionBadge.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#FFF0D6')
            if ($script:data) { $ui.Status.Text += " | Showing saved data from $($script:data.Updated)." }
            $ui.Notices.Text = $_.Exception.Message
        } finally {
            $script:work.PowerShell.Dispose(); $script:work = $null; $script:busy = $false
            $script:lastRefresh = [datetime]::Now
            $ui.Refresh.IsEnabled = $true; $ui.Subscription.IsEnabled = $true; $ui.SignIn.IsEnabled = $true; $ui.Progress.Visibility = 'Collapsed'
        }
    }
    if (-not $script:busy -and ([datetime]::Now - $script:lastRefresh).TotalMinutes -ge 15) { Start-Refresh }
})
$window.Add_Closed({ $timer.Stop(); if ($script:work) { $script:work.PowerShell.Stop(); $script:work.PowerShell.Dispose() } })
if ($SmokeTest) {
    $fixture = [pscustomobject]@{ Account = [pscustomobject]@{ id='test'; name='Test subscription'; state='Enabled'; user=@{name='UI test'} }; Accounts=@([pscustomobject]@{id='test';name='Test subscription'}); Updated=[datetime]::UtcNow.ToString('o'); PeriodStart='2026-10-08'; PeriodEnd='2026-11-06'; Currency='USD'; LatestCost=12.5; LatestDate='2026-11-05'; MonthCost=75; PeriodCost=350; Forecast=450; ForecastSource='Test forecast'; ResourceReady=$true; CostReady=$true; Resources=@([pscustomobject]@{Name='test-vm';Service='Microsoft.Compute/virtualMachines';Group='test';Region='eastus';Status='VM running';DayCost=12.5;MonthCost=75;PeriodCost=350;Id='/test/vm'}); Daily=@([pscustomobject]@{Date='2026-11-05';Cost=12.5;Currency='USD'}); Services=@(); Monthly=@(); Profiles=@(); Payments=@(); Notices=@() }
    Show-Dashboard $fixture
    if ($ui.DailyAmount.Text -ne '12.50 USD' -or $ui.Resources.Items.Count -ne 1) { throw 'Dashboard rendering failed.' }
    $ui.Search.Text='missing'; Show-Resources
    if ($ui.Resources.Items.Count -ne 0) { throw 'Resource search failed.' }
    $ui.Search.Text='VM running'; Show-Resources
    if ($ui.Resources.Items.Count -ne 1) { throw 'Resource status search failed.' }
    $ui.Search.Clear(); $ui.ResourceFilter.SelectedIndex=4; Show-Resources
    if ($ui.Resources.Items.Count -ne 0) { throw 'Stopped resource filter failed.' }
    $fixture.Resources[0].Status='VM deallocated'; Show-Dashboard $fixture
    if ($ui.Resources.Items.Count -ne 1 -or $ui.Resources.Items[0].StatusLabel -ne 'Deallocated') { throw 'Deallocated state presentation failed.' }
    $ui.Resources.SelectedIndex=0; Show-ResourceDetail
    if ($ui.ResourceDetail.Text -notlike '*Compute allocation released*') { throw 'Selected VM details failed.' }
    $ui.ResourceFilter.SelectedIndex=3; Show-Resources
    if ($ui.Resources.Items.Count -ne 0) { throw 'Running resource filter failed.' }
    $ui.ResourceFilter.SelectedIndex=2; Show-Resources
    if ($ui.Resources.Items.Count -ne 1 -or $ui.Resources.Items[0].FriendlyService -ne 'Virtual machine') { throw 'VM service filter failed.' }
    $ui.Tabs.SelectedIndex=1; $window.Show(); $window.UpdateLayout(); Show-DailyChart
    $source = @(
        [pscustomobject]@{Date='2026-11-05';Id='/subscriptions/test/resourceGroups/test/providers/Microsoft.Compute/virtualMachines/test-vm';Amount=5;Service='Virtual Machines'},
        [pscustomobject]@{Date='2026-11-05';Id='/subscriptions/test/resourceGroups/test/providers/Microsoft.Compute/virtualMachines/test-vm';Amount=2.5;Service='Bandwidth'},
        [pscustomobject]@{Date='2026-11-05';Id='/subscriptions/test/resourceGroups/test/providers/Microsoft.Storage/storageAccounts/test-storage';Amount=5;Service='Storage'}
    )
    $fixture | Add-Member NoteProperty DailyResources @(Get-DailyResourceCosts $source 'USD')
    if ($fixture.DailyResources.Count -ne 2 -or ($fixture.DailyResources | Measure-Object Cost -Sum).Sum -ne 12.5) { throw 'Per-resource service charges did not reconcile.' }
    Show-DailyChart
    $hits = @($ui.DailyChart.Children | Where-Object { $_.Tag.Kind -eq 'DayHover' })
    $segments = @($ui.DailyChart.Children | Where-Object { $_.Tag.Kind -eq 'Segment' })
    if ($hits.Count -ne 30 -or $segments.Count -ne 2) { throw 'Resource chart layout failed.' }
    if (@($hits | Where-Object { $null -eq $_.Tag.Total }).Count -ne 29) { throw 'Missing daily data markers failed.' }
    if ($segments[0].Background.ToString() -eq $segments[1].Background.ToString() -or $ui.ChartLegend.Children.Count -ne 2) { throw 'Resource colours or legend failed.' }
    $hit = $hits | Where-Object { $_.Tag.Date -eq '2026-11-05' }
    $event = [Windows.Input.MouseEventArgs]::new([Windows.Input.Mouse]::PrimaryDevice, 0)
    $event.RoutedEvent = [Windows.UIElement]::MouseEnterEvent; $hit.RaiseEvent($event)
    if (-not $hit.ToolTip.IsOpen -or $ui.ChartHover.Text -notlike '*12.50 USD*') { throw 'Cost hover did not open or show the day total.' }
    $hit.ToolTip.IsOpen=$false
    $firstColor = $segments[0].Background.ToString()
    $fixture.DailyResources += [pscustomobject]@{Date='2026-11-04';ResourceId=$segments[0].Tag.ResourceId;Name='test-vm';Group='test';Cost=-2;Currency='USD'}
    $fixture.Daily += [pscustomobject]@{Date='2026-11-04';Cost=-2;Currency='USD'}
    Show-Dashboard $fixture
    $refund = $ui.DailyChart.Children | Where-Object { $_.Tag.Kind -eq 'Segment' -and $_.Tag.Date -eq '2026-11-04' }
    if ($refund.Background.ToString() -ne $firstColor -or [Windows.Controls.Canvas]::GetTop($refund) -lt 100) { throw 'Resource colour consistency or negative cost placement failed.' }
    $offerFixture = [pscustomobject]@{billingProfileDisplayName='Test startup';billingProfileId='/test/profile';subscriptionBillingType='Benefit';billingProfileSpendingLimit='Off';billingProfileSpendingLimitDetails=@([pscustomobject]@{type='StartupSponsorship';amount=10000;currency='USD';startDate='2026-03-14';endDate='2028-03-08';status='LimitRemoved'})}
    $offers = @(Convert-BillingOffers $offerFixture)
    if ($offers.Count -ne 1 -or $offers[0].Original -ne 10000 -or $null -ne $offers[0].Remaining) { throw 'Offer allowance was confused with a remaining balance.' }
    $creditFixture = [pscustomobject]@{Credits=$offers;BillingContext=$offerFixture;CreditMessages=@('Balance not exposed by Azure')}
    Show-BillingCredits $creditFixture
    if ($ui.Credits.Items[0].RemainingText -ne 'Unavailable' -or $ui.Credits.Items[0].OriginalText -ne '10,000.00 USD') { throw 'Unknown Startup credit presentation failed.' }
    $offers[0].Remaining=0; Show-BillingCredits $creditFixture
    if ($ui.Credits.Items[0].RemainingText -ne '0.00 USD') { throw 'Known zero credit balance was hidden as unavailable.' }
    # Regression: newer billing-profile GUIDs must resolve their legacy scope for credits.
    function Get-ArmList([string]$Path) {
        if ($Path -ne '/test/legacy/providers/Microsoft.Consumption/lots?api-version=2023-03-01&ShowMultipleLots=true') { throw "Wrong credit grant scope: $Path" }
        [pscustomobject]@{name='Startup test credit';properties=[pscustomobject]@{source='Azure startup sponsorship credit';creditCurrency='USD';originalAmount=[pscustomobject]@{value=10000;currency='USD'};closedBalance=[pscustomobject]@{value=3185.83;currency='USD'};startDate='2026-03-14';expirationDate='2028-03-08'}}
    }
    function Invoke-Arm([string]$Path) {
        if ($Path -eq '/test/legacy/providers/Microsoft.Consumption/credits/balanceSummary?api-version=2024-08-01') {
            return [pscustomobject]@{properties=[pscustomobject]@{creditCurrency='USD';balanceSummary=[pscustomobject]@{currentBalance=[pscustomobject]@{value=3185.83;currency='USD'};estimatedBalance=[pscustomobject]@{value=2803.53;currency='USD'}};pendingEligibleCharges=[pscustomobject]@{value=-382.30;currency='USD'}}}
        }
        if ($Path -eq '/test/profile/availableBalance/default?api-version=2024-04-01') { return [pscustomobject]@{properties=[pscustomobject]@{totalPaymentsOnAccount=[pscustomobject]@{value=0;currency='USD'}}} }
        throw "Wrong credit balance scope: $Path"
    }
    $resolved = Get-AzureCreditDetails $offerFixture @([pscustomobject]@{Profile='Test startup';Id='/test/profile';SystemId='legacy';Agreement='MicrosoftCustomerAgreement'})
    if ($resolved.Credits.Count -ne 2 -or $resolved.Messages.Count) { throw 'Legacy credit scope lookup or duplicate offer removal failed.' }
    $creditFixture.Credits=$resolved.Credits; $creditFixture.CreditMessages=@(); Show-BillingCredits $creditFixture
    if ($ui.Credits.Items[0].RemainingText -ne '3,185.83 USD' -or $ui.Credits.Items[1].EstimatedText -ne '2,803.53 USD' -or $ui.FundingInfo.Text -notlike '*Estimated after pending usage: 2,803.53 USD*') { throw 'Current versus estimated credit balances were not displayed correctly.' }
    $ui.Tabs.SelectedIndex=3; $window.UpdateLayout(); $window.Close()
    'PASS: resource-coloured chart and hover, daily aggregation, legacy credit scope, Startup grant deduplication, current/estimated/unknown/zero balances and UI filters.'
    exit
}
if ([IO.File]::Exists($cacheFile)) {
    try {
        $bytes = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($cacheFile), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        $saved = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
        Show-Dashboard $saved -Cached
    } catch { $ui.Status.Text = 'Saved snapshot unavailable; fetching fresh Azure data.' }
}
$window.Add_ContentRendered({ $timer.Start(); Start-Refresh })
[void]$window.ShowDialog()
