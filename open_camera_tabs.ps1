Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$form = New-Object System.Windows.Forms.Form
$form.Text = "Open IPs in Brave"
$form.Size = New-Object System.Drawing.Size(420, 360)
$form.StartPosition = "CenterScreen"

$label = New-Object System.Windows.Forms.Label
$label.Text = "Paste IP addresses below (one per line) and click Open Tabs:"
$label.Dock = "Top"
$label.Height = 25
$label.Padding = New-Object System.Windows.Forms.Padding(10, 8, 10, 0)

$panel = New-Object System.Windows.Forms.Panel
$panel.Dock = "Bottom"
$panel.Height = 50

$btnOpen = New-Object System.Windows.Forms.Button
$btnOpen.Text = "Open Tabs"
$btnOpen.Size = New-Object System.Drawing.Size(110, 32)
$btnOpen.Location = New-Object System.Drawing.Point(10, 9)

$btnPaste = New-Object System.Windows.Forms.Button
$btnPaste.Text = "Paste && Open"
$btnPaste.Size = New-Object System.Drawing.Size(110, 32)
$btnPaste.Location = New-Object System.Drawing.Point(130, 9)

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = "Clear"
$btnClear.Size = New-Object System.Drawing.Size(80, 32)
$btnClear.Location = New-Object System.Drawing.Point(250, 9)

$textBox = New-Object System.Windows.Forms.TextBox
$textBox.Multiline = $true
$textBox.ScrollBars = "Vertical"
$textBox.Dock = "Fill"
$textBox.Font = New-Object System.Drawing.Font("Consolas", 10)

function Launch-Brave($rawText) {
    $lines = $rawText -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" }
    if ($lines.Count -eq 0) { return }

    $urls = $lines | ForEach-Object {
        if ($_ -match "^https?://") { $_ } else { "http://$_" }
    }

    $bravePaths = @(
        "$env:ProgramFiles\BraveSoftware\Brave-Browser\Application\brave.exe",
        "${env:ProgramFiles(x86)}\BraveSoftware\Brave-Browser\Application\brave.exe",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\Application\brave.exe"
    )
    $brave = $bravePaths | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $brave) { $brave = "brave.exe" }

    Start-Process -FilePath $brave -ArgumentList $urls
    $form.Close()
}

$btnOpen.Add_Click({ Launch-Brave $textBox.Text })
$btnPaste.Add_Click({
    $textBox.Text = [System.Windows.Forms.Clipboard]::GetText()
    Launch-Brave $textBox.Text
})
$btnClear.Add_Click({ $textBox.Clear() })

$panel.Controls.AddRange(@($btnOpen, $btnPaste, $btnClear))
$form.Controls.Add($textBox)
$form.Controls.Add($label)
$form.Controls.Add($panel)

[void]$form.ShowDialog()
