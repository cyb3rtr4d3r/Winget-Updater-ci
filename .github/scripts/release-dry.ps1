# Runs release.ps1 up to the password prompt; nothing is published (no console, read-only token).
param([string]$variant)
$src = "$env:RUNNER_TEMP/src"
git clone -q . $src
Push-Location $src
git checkout -q -B main
$keys = 1..2 | % { '"' + [Convert]::ToBase64String([Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256).ExportSubjectPublicKeyInfo()) + '"' }
$f = "$src/src/WingetUpdater/Services/ReleaseSignatureVerifier.cs"
[IO.File]::WriteAllText($f, [IO.File]::ReadAllText($f).Replace('TrustedPublicKeys { get; } = [];', "TrustedPublicKeys { get; } = [$($keys -join ', ')];"))
git -c user.name=t -c user.email=t@example.com commit -qam keys
$sha = git rev-parse HEAD
Pop-Location
$script = "$env:RUNNER_TEMP/release.ps1"
if ($variant -eq 'main') { git show HEAD~2:scripts/release.ps1 | Out-Null; cmd /c "git show HEAD~2:scripts/release.ps1 > `"$script`"" } else { Copy-Item scripts/release.ps1 $script }
dotnet tool install -g vpk --version 1.2.161 | Out-Null
'x' | Set-Content "$env:RUNNER_TEMP/dummy.p8"
powershell -NoProfile -ExecutionPolicy Bypass -File $script -Commit $sha -PrivateKeyPath "$env:RUNNER_TEMP/dummy.p8" -RepoUrl $src 2> "$env:RUNNER_TEMP/err.txt" | Tee-Object "$env:RUNNER_TEMP/log.txt"
$log = Get-Content "$env:RUNNER_TEMP/log.txt" -Raw
$err = Get-Content "$env:RUNNER_TEMP/err.txt" -Raw
Write-Host $err
$steps = ([regex]::Matches($log, '=== \d\.') | % Value) -join ' '
$errs = (($log -split "`n" | Select-String 'error CS|Chyba' | Select-Object -First 3) -join ' / ') + ' | ' + ($err -replace '\s+', ' ')
Write-Host "::notice::$variant steps: $steps"
Write-Host "::notice::$variant errors: $($errs.Substring(0, [Math]::Min(900, $errs.Length)))"
exit 0
