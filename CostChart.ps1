# Stacked costs use the same resource colour on every day. Full-height hit areas
# make even very small charges accessible, rather than requiring pixel-perfect hover.
$script:ChartResourceColors = @{}
function Get-ChartColor([string]$ResourceId) {
    if (-not $script:ChartResourceColors.ContainsKey($ResourceId)) {
        $palette = @('#2563EB','#E05A33','#16A085','#9333EA','#D49B00','#D44888','#0085AD','#769523',
            '#B54B43','#5969C5','#00796B','#A36B24','#A64BA3','#417D32','#C16E65','#456477',
            '#B85B00','#725AC1','#2B9BC0','#879126','#AD3862','#5079A6','#688247','#826057')
        $index = $script:ChartResourceColors.Count
        if ($index -lt $palette.Count) { $color = $palette[$index] }
        else {
            # Additional resources receive unique generated RGB colours.
            $value = (0x345678 + ($index - $palette.Count) * 0x49B123) -band 0xFFFFFF
            $color = '#{0:X6}' -f $value
            while ($color -in $script:ChartResourceColors.Values) {
                $value = ($value + 0x1F3579) -band 0xFFFFFF; $color = '#{0:X6}' -f $value
            }
        }
        $script:ChartResourceColors[$ResourceId] = $color
    }
    $script:ChartResourceColors[$ResourceId]
}
function New-ChartText([string]$Text, [switch]$Bold) {
    $label = [Windows.Controls.TextBlock]::new()
    $label.Text = $Text; $label.FontSize = 12
    if ($Bold) { $label.FontWeight = [Windows.FontWeights]::SemiBold }
    $label
}
function Show-ResourceCostChart {
    param($Chart, $Legend, $HoverLabel, $ScaleLabel, $Data)
    $Chart.Children.Clear(); $Legend.Children.Clear()
    if (-not $Data -or $Chart.ActualWidth -lt 10) { return }
    $daily = @{}; $byDate = @{}; $resourceNames = @{}
    foreach ($row in $Data.Daily) { $daily[$row.Date] = [decimal]$row.Cost }
    foreach ($row in $Data.DailyResources) {
        if (-not $byDate.ContainsKey($row.Date)) { $byDate[$row.Date] = [System.Collections.Generic.List[object]]::new() }
        $byDate[$row.Date].Add($row)
        if ($row.Cost -ne 0) { $resourceNames[$row.ResourceId] = $row }
    }
    $keys = @($resourceNames.Keys | Sort-Object)
    foreach ($key in $keys) {
        $color = Get-ChartColor $key
        $item = [Windows.Controls.StackPanel]::new(); $item.Orientation = 'Horizontal'; $item.Margin = [Windows.Thickness]::new(0,3,14,3)
        $swatch = [Windows.Controls.Border]::new(); $swatch.Width = 10; $swatch.Height = 10; $swatch.Margin = [Windows.Thickness]::new(0,0,5,0)
        $swatch.Background = [Windows.Media.BrushConverter]::new().ConvertFromString($color)
        $row = $resourceNames[$key]
        $name = if ($row.Group) { "$($row.Name) ($($row.Group))" } else { $row.Name }
        $text = New-ChartText $name; $text.FontSize = 10
        [void]$item.Children.Add($swatch); [void]$item.Children.Add($text)
        $item.ToolTip = $key
        [void]$Legend.Children.Add($item)
    }
    # Scale gross positive/negative stacks separately: refunds never hide charges.
    $maxPositive = 0.0; $maxNegative = 0.0
    foreach ($date in $daily.Keys) {
        $rows = @(if ($byDate.ContainsKey($date)) { $byDate[$date].ToArray() })
        $positive = [double](($rows | Where-Object Cost -gt 0 | Measure-Object Cost -Sum).Sum)
        $negative = [math]::Abs([double](($rows | Where-Object Cost -lt 0 | Measure-Object Cost -Sum).Sum))
        if (-not $rows.Count) { $positive = [math]::Max(0, [double]$daily[$date]); $negative = [math]::Max(0, -[double]$daily[$date]) }
        $maxPositive = [math]::Max($maxPositive, $positive); $maxNegative = [math]::Max($maxNegative, $negative)
    }
    $baseline = if ($maxNegative -gt 0) { 100.0 } else { 126.0 }
    $positiveScale = ($baseline - 8) / [math]::Max(1, $maxPositive)
    $negativeScale = 26 / [math]::Max(1, $maxNegative)
    $step = $Chart.ActualWidth / 30.0
    $axis = [Windows.Shapes.Line]::new(); $axis.X1 = 0; $axis.X2 = $Chart.ActualWidth; $axis.Y1 = $baseline; $axis.Y2 = $baseline
    $axis.Stroke = [Windows.Media.Brushes]::LightSlateGray; $axis.IsHitTestVisible = $false
    [void]$Chart.Children.Add($axis)
    for ($i = 0; $i -lt 30; $i++) {
        $date = ([datetime]$Data.PeriodStart).AddDays($i).ToString('yyyy-MM-dd')
        $hasData = $daily.ContainsKey($date)
        $rows = @(if ($byDate.ContainsKey($date)) { $byDate[$date].ToArray() | Sort-Object ResourceId })
        # Older encrypted snapshots contain only daily totals; label this fallback.
        if ($hasData -and -not $rows.Count) {
            $rows = @([pscustomobject]@{ ResourceId='__saved_total__'; Name='Saved total (resource breakdown pending refresh)'; Group=''; Cost=$daily[$date] })
        }
        $up = $baseline; $down = $baseline
        foreach ($row in $rows) {
            if ($row.Cost -eq 0) { continue }
            $height = if ($row.Cost -gt 0) { [double]$row.Cost * $positiveScale } else { -[double]$row.Cost * $negativeScale }
            $top = if ($row.Cost -gt 0) { $up -= $height; $up } else { $position = $down; $down += $height; $position }
            $segment = [Windows.Controls.Border]::new(); $segment.Width = [math]::Max(2, $step - 4); $segment.Height = $height
            $segment.Background = [Windows.Media.BrushConverter]::new().ConvertFromString((Get-ChartColor $row.ResourceId))
            $segment.IsHitTestVisible = $false
            $segment.Tag = [pscustomobject]@{ Kind='Segment'; Date=$date; ResourceId=$row.ResourceId; Cost=$row.Cost }
            [Windows.Controls.Canvas]::SetLeft($segment, $i * $step + 2); [Windows.Controls.Canvas]::SetTop($segment, $top)
            [void]$Chart.Children.Add($segment)
        }
        if (-not $hasData -or -not @($rows | Where-Object Cost -ne 0).Count) {
            $marker = [Windows.Controls.Border]::new(); $marker.Width = [math]::Max(2, $step - 4); $marker.Height = 2
            $marker.Background = [Windows.Media.Brushes]::LightGray; $marker.IsHitTestVisible = $false
            [Windows.Controls.Canvas]::SetLeft($marker, $i * $step + 2); [Windows.Controls.Canvas]::SetTop($marker, $baseline - 2)
            [void]$Chart.Children.Add($marker)
        }
        $partial = if ($date -eq $Data.PeriodEnd) { ' (today - partial)' } else { '' }
        $summary = if ($hasData) { "$date - Total: $(Format-Money $daily[$date] $Data.Currency)$partial" } else { "$date - No reported data (not a verified zero charge)" }
        $content = [Windows.Controls.StackPanel]::new()
        [void]$content.Children.Add((New-ChartText $summary -Bold))
        $breakdown = [Windows.Controls.StackPanel]::new(); $breakdown.Margin = [Windows.Thickness]::new(0,8,0,0)
        foreach ($row in $rows | Sort-Object Cost -Descending) {
            if ($row.Cost -eq 0) { continue }
            $line = [Windows.Controls.DockPanel]::new(); $line.Margin = [Windows.Thickness]::new(0,2,0,2)
            $swatch = [Windows.Controls.Border]::new(); $swatch.Width = 10; $swatch.Height = 10; $swatch.Margin = [Windows.Thickness]::new(0,0,8,0)
            $swatch.Background = [Windows.Media.BrushConverter]::new().ConvertFromString((Get-ChartColor $row.ResourceId))
            [Windows.Controls.DockPanel]::SetDock($swatch, 'Left'); [void]$line.Children.Add($swatch)
            $amount = New-ChartText (Format-Money $row.Cost $Data.Currency) -Bold
            $amount.Margin = [Windows.Thickness]::new(20,0,0,0); [Windows.Controls.DockPanel]::SetDock($amount, 'Right'); [void]$line.Children.Add($amount)
            $name = if ($row.Group) { "$($row.Name) ($($row.Group))" } else { $row.Name }
            [void]$line.Children.Add((New-ChartText $name)); [void]$breakdown.Children.Add($line)
        }
        $scroll = [Windows.Controls.ScrollViewer]::new(); $scroll.MaxHeight = 280; $scroll.VerticalScrollBarVisibility = 'Auto'; $scroll.Content = $breakdown
        [void]$content.Children.Add($scroll)
        $tip = [Windows.Controls.ToolTip]::new(); $tip.Content = $content; $tip.Placement = 'Mouse'; $tip.MaxWidth = 650
        $hit = [Windows.Controls.Border]::new(); $hit.Width = $step; $hit.Height = 132; $hit.Background = [Windows.Media.Brushes]::Transparent
        $hit.ToolTip = $tip; $tip.PlacementTarget = $hit
        $leaders = @($rows | Where-Object Cost -ne 0 | Sort-Object Cost -Descending)
        $quick = @($leaders | Select-Object -First 3 | ForEach-Object { "$($_.Name): $(Format-Money $_.Cost $Data.Currency)" }) -join ' | '
        $hoverSummary = if ($quick) { "$summary | $quick" } else { $summary }
        if ($leaders.Count -gt 3) { $hoverSummary += " | +$($leaders.Count - 3) more in tooltip" }
        $hit.Tag = [pscustomobject]@{ Kind='DayHover'; Date=$date; Total=if ($hasData) { $daily[$date] } else { $null }; Rows=$rows; Summary=$summary; HoverSummary=$hoverSummary; HoverLabel=$HoverLabel }
        [Windows.Automation.AutomationProperties]::SetName($hit, $summary)
        [Windows.Controls.ToolTipService]::SetInitialShowDelay($hit, 0)
        [Windows.Controls.ToolTipService]::SetBetweenShowDelay($hit, 0)
        [Windows.Controls.ToolTipService]::SetShowDuration($hit, 60000)
        [Windows.Controls.ToolTipService]::SetShowOnDisabled($hit, $true)
        # Explicit opening also handles moving directly between adjacent day targets.
        $hit.Add_MouseEnter({ param($sender,$eventArgs) $sender.Tag.HoverLabel.Text = $sender.Tag.HoverSummary; $sender.ToolTip.IsOpen = $true })
        $hit.Add_MouseLeave({ param($sender,$eventArgs) $sender.ToolTip.IsOpen = $false })
        [Windows.Controls.Canvas]::SetLeft($hit, $i * $step); [Windows.Controls.Canvas]::SetTop($hit, 0)
        [Windows.Controls.Panel]::SetZIndex($hit, 10)
        [void]$Chart.Children.Add($hit)
    }
    foreach ($end in @(0,1)) {
        $label = New-ChartText $(if ($end -eq 0) { $Data.PeriodStart } else { $Data.PeriodEnd })
        $label.FontSize = 10; $label.Foreground = [Windows.Media.Brushes]::SlateGray; $label.IsHitTestVisible = $false
        if ($end -eq 0) { [Windows.Controls.Canvas]::SetLeft($label, 0) } else { [Windows.Controls.Canvas]::SetRight($label, 0) }
        [Windows.Controls.Canvas]::SetTop($label, 136); [void]$Chart.Children.Add($label)
    }
    $ScaleLabel.Text = if ($Data.CostReady) { 'Colour = resource | Below baseline = credits | Today is partial' } else { 'Cost data unavailable - see notices' }
    $HoverLabel.Text = 'Hover anywhere above a date for its total and colour-matched resource breakdown.'
}
