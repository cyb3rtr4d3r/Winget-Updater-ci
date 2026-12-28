# End-to-end trial on a throwaway runner: install, reject bad updates, apply a good one.
# Signing keys and the HTTPS certificate exist only for this run.
$ErrorActionPreference = 'Stop'
$vpkVersion = '1.2.161'
$work = Join-Path $env:RUNNER_TEMP 'e2e'
$feed = Join-Path $work 'www'
$latest = Join-Path $feed 'releases/latest/download'
$appRoot = Join-Path $env:LOCALAPPDATA 'WingetUpdaterApp'
$dataDir = Join-Path $env:LOCALAPPDATA 'Winget-Updater'
$settings = Join-Path $dataDir 'settings-wpf.json'
$log = Join-Path $dataDir 'audit-log.jsonl'
New-Item -ItemType Directory -Force $work, $latest, $dataDir | Out-Null

function Note($text) { Write-Host "::notice::$text" }
function Check($ok, $text) { if (-not $ok) { throw "FAILED: $text" }; Note "OK: $text" }
function Run($exe) { & $exe @args; if ($LASTEXITCODE -ne 0) { throw "$exe $args -> $LASTEXITCODE" } }

try {
    # 1. Test build: throwaway trusted keys and a local HTTPS feed
    $primary = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $backup = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $foreign = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $pub = $primary, $backup | ForEach-Object { '"' + [Convert]::ToBase64String($_.ExportSubjectPublicKeyInfo()) + '"' }
    function Patch($path, $old, $new) {
        $s = [IO.File]::ReadAllText($path)
        if (-not $s.Contains($old)) { throw "pattern not found in $path" }
        [IO.File]::WriteAllText($path, $s.Replace($old, $new))
    }
    $vf = "$PWD/src/WingetUpdater/Services/ReleaseSignatureVerifier.cs"
    $vs = [IO.File]::ReadAllText($vf)
    $vn = [regex]::Replace($vs, '(?s)(TrustedPublicKeys \{ get; \} =)\s*\[.*?\];', { param($m) "$($m.Groups[1].Value) [$($pub -join ', ')];" })
    if ($vn -eq $vs) { throw 'trusted keys not replaced' }
    [IO.File]::WriteAllText($vf, $vn)
    Patch "$PWD/src/WingetUpdater/Services/SignedGitHubUpdateSource.cs" 'https://github.com/cyb3rtr4d3r/Winget-Updater' 'https://localhost:8443'

    Run dotnet tool install -g vpk --version $vpkVersion
    foreach ($v in '0.8.0', '0.8.1') {
        Run dotnet publish src/WingetUpdater/WingetUpdater.csproj -c Release -r win-x64 --self-contained true "-p:Version=$v" -o "$work/pub-$v" -v quiet
        Run vpk pack --packId WingetUpdaterApp --packVersion $v --packDir "$work/pub-$v" --mainExe WingetUpdater.exe --delta None --outputDir "$work/rel-$v"
    }

    # 2. Local HTTPS server
    $cert = New-SelfSignedCertificate -DnsName localhost -CertStoreLocation Cert:\CurrentUser\My -KeyExportPolicy Exportable
    $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
    [IO.File]::WriteAllText("$work/tls.pem", $rsa.ExportPkcs8PrivateKeyPem() + "`n" + $cert.ExportCertificatePem())
    Export-Certificate -Cert $cert -FilePath "$work/tls.cer" | Out-Null
    Import-Certificate -FilePath "$work/tls.cer" -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
    @'
import functools, http.server, ssl, sys
h = functools.partial(http.server.SimpleHTTPRequestHandler, directory=sys.argv[1])
s = http.server.ThreadingHTTPServer(("localhost", 8443), h)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(sys.argv[2])
s.socket = c.wrap_socket(s.socket, server_side=True); s.serve_forever()
'@ | Set-Content "$work/server.py"
    $server = Start-Process python -ArgumentList "$work/server.py", $feed, "$work/tls.pem" -PassThru -RedirectStandardError "$work/server.log"

    $pkgDir = Join-Path $feed 'releases/download/v0.8.1'
    New-Item -ItemType Directory -Force $pkgDir | Out-Null
    $pkg = (Get-ChildItem "$work/rel-0.8.1/*-full.nupkg").FullName
    $served = Join-Path $pkgDir (Split-Path $pkg -Leaf)
    $manifest = "$work/rel-0.8.1/releases.win.json"
    Copy-Item $manifest $latest
    Copy-Item $pkg $served
    function Sign($key) {
        $sig = $key.SignData([IO.File]::ReadAllBytes($manifest), [Security.Cryptography.HashAlgorithmName]::SHA256)
        [IO.File]::WriteAllText((Join-Path $latest 'releases.win.json.sig'), [Convert]::ToBase64String($sig))
    }

    # 3. Install and drive the real window
    function InstalledVersion { ([xml](Get-Content "$appRoot/current/sq.version" -Raw)).package.metadata.version }
    function Entries { if (Test-Path $log) { @(Get-Content $log | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object action -eq 'app-update') } else { @() } }
    function Cycle($settle) {
        $before = @(Entries).Count
        $p = Start-Process "$appRoot/current/WingetUpdater.exe" -PassThru
        $end = (Get-Date).AddSeconds(120)
        while (@(Entries).Count -le $before) {
            if ($p.HasExited) { throw "application exited early: $($p.ExitCode)" }
            if ((Get-Date) -gt $end) { throw 'no update check was logged' }
            Start-Sleep 1
        }
        Start-Sleep $settle
        $p.Refresh(); [void]$p.CloseMainWindow()
        if (-not $p.WaitForExit(30000)) { throw 'window did not close' }
        Start-Sleep 15
        $e = @(Entries)[-1]
        Write-Host "entry: $($e | ConvertTo-Json -Compress)"
        $e
    }
    '{"backupMaxAgeDays": 9}' | Set-Content $settings
    $setup = (Get-ChildItem "$work/rel-0.8.0/*Setup.exe").FullName
    $s = Start-Process $setup -ArgumentList '--silent' -PassThru
    if (-not $s.WaitForExit(120000)) { throw 'installer timed out' }
    Get-Process WingetUpdater -ErrorAction SilentlyContinue | Stop-Process -Force
    Check ((InstalledVersion) -eq '0.8.0') 'installer put 0.8.0 in place'

    Sign $foreign
    $e = Cycle 3
    Check ($e.status -eq 'failed' -and (InstalledVersion) -eq '0.8.0') 'feed signed by a foreign key rejected'

    Sign $primary
    $bytes = [IO.File]::ReadAllBytes($served); $bytes[[int]($bytes.Length / 2)] = $bytes[[int]($bytes.Length / 2)] -bxor 0xFF
    [IO.File]::WriteAllBytes($served, $bytes)
    $e = Cycle 3
    Check ($e.status -eq 'failed' -and (InstalledVersion) -eq '0.8.0') 'damaged package rejected'

    Copy-Item $pkg $served -Force
    Sign $backup
    $e = Cycle 60
    Check ($e.status -eq 'succeeded' -and $e.toVersion -eq '0.8.1') 'update signed by the backup key downloaded'
    Check ((InstalledVersion) -eq '0.8.1') 'version replaced after closing the window'
    Check ((Get-Content $settings -Raw | ConvertFrom-Json).backupMaxAgeDays -eq 9) 'settings kept'

    $e = Cycle 3
    Check ($e.status -eq 'succeeded' -and -not $e.toVersion -and (InstalledVersion) -eq '0.8.1') '0.8.1 starts and is up to date'
}
catch {
    $last = if (Test-Path $log) { Get-Content $log -Tail 1 } else { 'no log' }
    Write-Host "::error::$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber)) | $last"
    if (Test-Path "$appRoot/velopack.log") { Get-Content "$appRoot/velopack.log" -Tail 60 }
    exit 1
}
finally { if ($server) { Stop-Process -Id $server.Id -ErrorAction SilentlyContinue } }
