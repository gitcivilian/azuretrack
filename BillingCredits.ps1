# Offer allowances, consumption credits and invoice-settlement balances have
# different meanings. Preserve Azure's source/status and never infer a balance.
function Read-CreditAmount($Amount) {
    if ($null -ne $Amount -and $Amount.PSObject.Properties['value'] -and $null -ne $Amount.value) { return [decimal]$Amount.value }
    return $null
}
function Format-CreditDate($Date) {
    if (-not $Date) { return '' }
    try { return ([datetime]$Date).ToString('yyyy-MM-dd') } catch { return [string]$Date }
}
function Convert-BillingOffers($BillingProperty) {
    foreach ($offer in $BillingProperty.billingProfileSpendingLimitDetails) {
        if ($offer.type -in @('None','Other') -or -not $offer.type) { continue }
        [pscustomobject]@{
            Profile = $BillingProperty.billingProfileDisplayName; ProfileId = $BillingProperty.billingProfileId
            Offer = $offer.type; Original = if ($null -ne $offer.amount) { [decimal]$offer.amount } else { $null }
            Remaining = $null; Estimated = $null; Currency = $offer.currency
            Start = (Format-CreditDate $offer.startDate); End = (Format-CreditDate $offer.endDate)
            Status = "$($offer.status) (spending limit)"; Source = 'Subscription offer metadata; remaining credit not reported'
        }
    }
}
function Get-AzureCreditDetails {
    param($BillingProperty, [object[]]$Profiles)
    $credits = [System.Collections.Generic.List[object]]::new()
    $messages = [System.Collections.Generic.List[string]]::new()
    foreach ($offer in @(Convert-BillingOffers $BillingProperty)) { $credits.Add($offer) }
    foreach ($profile in $Profiles) {
        if ($profile.Agreement -ne 'MicrosoftCustomerAgreement') {
            $messages.Add("$($profile.Profile): MCA credit APIs do not support this agreement. Sponsorship-specific balances may require the Azure Sponsorship portal.")
            continue
        }
        $hasBalance = $false
        # Consumption resolves the older system ID, even when Billing accepts a
        # new GUID ID. This is the same scope used by the Azure portal credit view.
        $creditScope = if ($profile.SystemId) { $profile.Id.Substring(0, $profile.Id.LastIndexOf('/') + 1) + $profile.SystemId } else { $profile.Id }
        try {
            $lots = @(Get-ArmList "$creditScope/providers/Microsoft.Consumption/lots?api-version=2023-03-01&ShowMultipleLots=true")
            foreach ($lot in $lots) {
                $p = $lot.properties
                if ($p.source -eq 'ConsumptionCommitment') { continue }
                $balance = Read-CreditAmount $p.closedBalance
                if ($null -ne $balance) { $hasBalance = $true }
                $original = Read-CreditAmount $p.originalAmount
                $start = Format-CreditDate $p.startDate; $end = Format-CreditDate $p.expirationDate
                foreach ($metadata in @($credits.ToArray() | Where-Object {
                    $_.Source -like 'Subscription offer metadata*' -and $_.ProfileId -eq $profile.Id -and
                    $null -ne $original -and $_.Original -eq $original -and $_.Currency -eq $p.creditCurrency -and $_.Start -eq $start -and $_.End -eq $end
                })) { [void]$credits.Remove($metadata) }
                $credits.Add([pscustomobject]@{
                    Profile=$profile.Profile; ProfileId=$profile.Id; Offer=if ($p.source) { $p.source } else { $lot.name }
                    Original=(Read-CreditAmount $p.originalAmount); Remaining=$balance; Estimated=$null
                    Currency=if ($p.creditCurrency) { $p.creditCurrency } else { $p.closedBalance.currency }
                    Start=$start; End=$end
                    Status=if ($p.status) { $p.status } elseif ($p.expirationDate -and ([datetime]$p.expirationDate).ToUniversalTime() -lt [datetime]::UtcNow) { 'Expired (offer date)' } else { 'Reported' }
                    Source=if ($p.isEstimatedBalance) { "Credit lot - estimated closing balance ($($lot.name))" } else { "Credit lot - balance at last invoice ($($lot.name))" }
                })
            }
        } catch { $messages.Add("Credit grants for $($profile.Profile): $($_.Exception.Message)") }
        try {
            $summary = Invoke-Arm "$creditScope/providers/Microsoft.Consumption/credits/balanceSummary?api-version=2024-08-01"
            $p = $summary.properties
            $current = Read-CreditAmount $p.balanceSummary.currentBalance
            $estimated = Read-CreditAmount $p.balanceSummary.estimatedBalance
            if ($null -ne $current -or $null -ne $estimated) {
                $hasBalance = $true
                $credits.Add([pscustomobject]@{
                    Profile=$profile.Profile; ProfileId=$profile.Id; Offer='Profile-wide consumption credit balance'
                    Original=$null; Remaining=$current; Estimated=$estimated
                    Currency=if ($p.creditCurrency) { $p.creditCurrency } elseif ($p.balanceSummary.currentBalance.currency) { $p.balanceSummary.currentBalance.currency } else { $p.balanceSummary.estimatedBalance.currency }
                    Start=''; End=''; Status=if ($p.isEstimatedBalance) { 'Estimated' } else { 'Reported' }; Source="Consumption balance summary; estimated balance accounts for pending usage. Pending eligible adjustment: $(Read-CreditAmount $p.pendingEligibleCharges) $($p.pendingEligibleCharges.currency). Includes the listed credit lots; do not sum these rows."
                })
            }
        } catch { $messages.Add("Credit balance for $($profile.Profile): $($_.Exception.Message)") }
        try {
            $available = Invoke-Arm "$($profile.Id)/availableBalance/default?api-version=2024-04-01"
            $value = Read-CreditAmount $available.properties.amount
            if ($null -ne $value) {
                $credits.Add([pscustomobject]@{
                    Profile=$profile.Profile; ProfileId=$profile.Id; Offer='Invoice-settlement credit'; Original=$null
                    Remaining=$value; Estimated=$null; Currency=$available.properties.amount.currency
                    Start=''; End=''; Status='Reported'; Source='Available balance - settles due/past-due invoices; not the Startup allowance'
                })
            }
            $prepaid = Read-CreditAmount $available.properties.totalPaymentsOnAccount
            if ($null -ne $prepaid -and $prepaid -ne 0) {
                $credits.Add([pscustomobject]@{
                    Profile=$profile.Profile; ProfileId=$profile.Id; Offer='Payments on account'; Original=$null
                    Remaining=$prepaid; Estimated=$null; Currency=$available.properties.totalPaymentsOnAccount.currency
                    Start=''; End=''; Status='Reported'; Source='Prepaid payments - not promotional credit'
                })
            }
        } catch { $messages.Add("Invoice credit balance for $($profile.Profile): $($_.Exception.Message)") }
        if (-not $hasBalance) {
            $messages.Add("$($profile.Profile): Azure did not return a consumption-credit balance. An unknown remaining amount is not zero and is not the original offer allowance.")
        }
    }
    [pscustomobject]@{ Credits=@($credits.ToArray()); Messages=@($messages.ToArray()) }
}
