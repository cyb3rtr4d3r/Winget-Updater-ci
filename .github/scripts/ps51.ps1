$ErrorActionPreference = 'Stop'
$MaxText = 200
Remove-TypeData System.Array -ErrorAction SilentlyContinue
function Short($v) { $s = [string]$v; if ($s.Length -gt $MaxText) { return $s.Substring(0, $MaxText) }; return $s }
function Get-Outdated($lines) {
    if ($null -eq $lines) { return $null }
    $found = [ordered]@{}
    foreach ($line in @($lines)) {
        $tok = New-Object System.Collections.Generic.List[string]
        foreach ($t in ([string]$line -split '\s+' | Where-Object { $_ })) {
            if ($tok.Count -and $t -match '^\(\d+\)$') { $tok[$tok.Count - 1] += " $t" } else { $tok.Add($t) }
        }
        if ($tok.Count -lt 5 -or $tok[$tok.Count - 1] -notin 'winget', 'msstore' -or $tok[$tok.Count - 2].EndsWith(':')) { continue }
        $last = $tok.Count - 4
        $current = $tok[$tok.Count - 3]
        if ($last -ge 1 -and $tok[$last] -in '<', '>') { $current = "$($tok[$last]) $current"; $last-- }
        if ($last -lt 1) { continue }
        $found[$tok[$last]] = [ordered]@{
            id = Short $tok[$last]; name = Short ($tok.GetRange(0, $last) -join ' '); current = Short $current
            available = Short $tok[$tok.Count - 2]; versionKnown = $current -ne 'Unknown'
        }
    }
    if (-not $found.Count) {
        $text = @($lines | Where-Object { [string]$_ -match '\p{L}' })
        $none = @($text | Where-Object { $_ -match '^\s*No (installed package|available upgrade|applicable upgrade|packages need)|nainstalovan\w* bal' }).Count
        if (-not $none -or @($text | Where-Object { $_ -match '[:;]|0x[0-9a-f]{8}' }).Count) { return $null }
    }
    @{ items = @($found.Values) }
}
function Set-AppConfig([string]$path) {
    $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64')
    try {
        if ($path) { $key = $hklm.CreateSubKey('SOFTWARE\Winget-Updater') } else { $key = $hklm.OpenSubKey('SOFTWARE\Winget-Updater', $true) }
        if (-not $key) { return }
        try { if ($path) { $key.SetValue('SecurityAgentConfig', $path) } else { $key.DeleteValue('SecurityAgentConfig', $false) } } finally { $key.Dispose() }
    } finally { $hklm.Dispose() }
}

$script:bad = 0; $script:n = 0
function Check($ok, $text) { $script:n++; if (-not $ok) { $script:bad++; Write-Host "::error::$text" } }
function Json($o) { $o | ConvertTo-Json -Depth 6 -Compress }
Check ($PSVersionTable.PSVersion.Major -eq 5) "PowerShell $($PSVersionTable.PSVersion)"
$head = 'Name  Id  Version  Available Source', '-----------------------------------'
$one = $head + 'Demo App  Demo.App  1.0  2.0  winget'
$many = $one + 'Low Tool  Low.Tool  < 1.2.3  1.3  winget' + 'Odd  Odd.App  Unknown  3.0  winget' + ('Long' + [char]0x2026 + '  Long.App  1  2  msstore')
$r = Get-Outdated $one
Check ((Json ([ordered]@{ outdated = @($r.items) })) -match '^\{"outdated":\[\{"id":"Demo\.App".*\}\]\}$') "one program stays a list: $(Json @{ o = @($r.items) })"
$r = Get-Outdated $many
Check (@($r.items).Count -eq 4) "four programs: $(@($r.items).Count)"
Check (@($r.items | Where-Object { $_.versionKnown }).Count -eq 3) 'three known versions'
Check (@($r.items)[1].current -eq '< 1.2.3') "less-than version: $(@($r.items)[1].current)"
$r = Get-Outdated @('No installed package found matching input criteria.')
Check ($r -and (Json ([ordered]@{ outdated = @($r.items) })) -eq '{"outdated":[]}') "nothing to upgrade is an empty list: $(Json @{ o = @($r.items) })"
Check ($null -eq (Get-Outdated $null)) 'missing output = undetermined'
Check ($null -eq (Get-Outdated @('Failed when opening source(s); try again', '0x8a15000f : Data missing'))) 'error = undetermined'
Check ($null -eq (Get-Outdated @('The following source could not be included: winget'))) 'source error = undetermined'

function Value { $h = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64'); $k = $h.OpenSubKey('SOFTWARE\Winget-Updater'); if ($k) { $k.GetValue('SecurityAgentConfig') } }
Set-AppConfig ''
Check ($null -eq (Value)) 'removing a missing value is harmless'
Set-AppConfig 'C:\ProgramData\Example\public\gui.json'
Check ((Value) -eq 'C:\ProgramData\Example\public\gui.json') 'value written to the 64-bit view'
Set-AppConfig ''
Check ($null -eq (Value)) 'value removed'

# Real winget output, when the runner has winget
$real = 'winget not available'
if (Get-Command winget -ErrorAction SilentlyContinue) {
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $out = @(winget upgrade --include-unknown --accept-source-agreements --disable-interactivity 2>$null)
    $g = Get-Outdated $out
    $real = "real winget: lines=$($out.Count) programs=$(if ($g) { @($g.items).Count } else { 'undetermined' }) last=$($out | Select-Object -Last 1)"
}
Write-Host "::notice::$real"
Write-Host "::notice::PowerShell $($PSVersionTable.PSVersion): $($script:n) checks, $($script:bad) failed"
exit [int]($script:bad -gt 0)
