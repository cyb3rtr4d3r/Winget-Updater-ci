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
    foreach ($v in '0.8.0', '0.8.1', '0.8.2') {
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
    '{"backupMaxAgeDays": 9, "trayHintShown": true}' | Set-Content $settings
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

    # 4. Background run
    Add-Type @"
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class Win {
  delegate bool Cb(IntPtr h, IntPtr p);
  [DllImport("user32.dll")] static extern bool EnumWindows(Cb cb, IntPtr p);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h, System.Text.StringBuilder b, int n);
  [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint t, out IntPtr r);
  static List<IntPtr> Of(int pid) { var l = new List<IntPtr>(); EnumWindows((h, p) => { uint q; GetWindowThreadProcessId(h, out q); if (q == pid) l.Add(h); return true; }, IntPtr.Zero); return l; }
  public static int Visible(int pid) { int n = 0; foreach (var h in Of(pid)) { var b = new System.Text.StringBuilder(200); GetWindowText(h, b, 200); if (IsWindowVisible(h) && b.ToString().EndsWith("Winget-Updater")) n++; } return n; }
  public static bool EndSession(int pid) { bool ok = true; foreach (var h in Of(pid)) { IntPtr r; if (SendMessageTimeout(h, 0x11, IntPtr.Zero, IntPtr.Zero, 2, 5000, out r) != IntPtr.Zero && r == IntPtr.Zero) ok = false; } return ok; }
}
"@
    $exe = "$appRoot/current/WingetUpdater.exe"
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    function RunValue { (Get-ItemProperty $runKey -ErrorAction SilentlyContinue).'Winget-Updater' }
    function App { @(Get-Process WingetUpdater -ErrorAction SilentlyContinue) }
    function WaitFor($seconds, $test) { $end = (Get-Date).AddSeconds($seconds); while (-not (& $test)) { if ((Get-Date) -gt $end) { return $false }; Start-Sleep 1 }; $true }
    function SetBackground($on) {
        $o = Get-Content $settings -Raw | ConvertFrom-Json -AsHashtable
        $o['runInBackground'] = $on; $o | ConvertTo-Json | Set-Content $settings
    }

    $p = Start-Process $exe '--background' -PassThru
    Check ($p.WaitForExit(30000)) 'background start without the setting ends'

    New-Item $runKey -Force -ErrorAction SilentlyContinue | Out-Null
    Set-ItemProperty $runKey 'Winget-Updater' 'old value'
    SetBackground $true
    $p = Start-Process $exe '--background' -PassThru
    Start-Sleep 15; $p.Refresh()
    Check (-not $p.HasExited -and [Win]::Visible($p.Id) -eq 0) 'background start shows no window'
    Check ((RunValue) -eq "`"$((Get-Item $exe).FullName)`" --background") "run entry repaired: $(RunValue)"

    $second = Start-Process $exe -PassThru
    Check ($second.WaitForExit(20000)) 'second start ends'
    Check (WaitFor 20 { [Win]::Visible($p.Id) -eq 1 }) 'second start shows the window of the first'
    $quiet = Start-Process $exe '--background' -PassThru
    Check ($quiet.WaitForExit(30000) -and @(App).Count -eq 1) 'second background start ends'

    Start-Sleep 5; $p.Refresh(); [void]$p.CloseMainWindow()
    Check ((WaitFor 20 { [Win]::Visible($p.Id) -eq 0 }) -and -not $p.HasExited) 'closing only hides the window'
    $cpu = $p.TotalProcessorTime; Start-Sleep 60; $p.Refresh()
    Note "processor time in 60 s hidden: $([int]($p.TotalProcessorTime - $cpu).TotalMilliseconds) ms, memory $([int]($p.WorkingSet64 / 1MB)) MB"

    $second = Start-Process $exe -PassThru; [void]$second.WaitForExit(20000)
    Check (WaitFor 20 { [Win]::Visible($p.Id) -eq 1 }) 'hidden window comes back'
    $p.Refresh(); [void]$p.CloseMainWindow(); Start-Sleep 5

    [void][Win]::EndSession($p.Id)
    Check ($p.WaitForExit(20000)) 'end of the Windows session ends the app'

    # 5. New version while hidden
    $pkg2 = (Get-ChildItem "$work/rel-0.8.2/*-full.nupkg").FullName
    New-Item -ItemType Directory -Force "$feed/releases/download/v0.8.2" | Out-Null
    Copy-Item $pkg2 "$feed/releases/download/v0.8.2/"
    $manifest = "$work/rel-0.8.2/releases.win.json"
    Copy-Item $manifest $latest -Force
    Sign $primary
    $old = Start-Process $exe '--background' -PassThru
    Check (WaitFor 480 { (InstalledVersion) -eq '0.8.2' }) 'version replaced with the window hidden'
    Check (WaitFor 60 { @(App | Where-Object Id -ne $old.Id).Count -eq 1 }) 'app started again'
    Start-Sleep 15
    $now = @(App)
    $line = (Get-CimInstance Win32_Process -Filter "Name='WingetUpdater.exe'").CommandLine
    Check ($now.Count -eq 1 -and [Win]::Visible($now[0].Id) -eq 0 -and $line -like '*--background*') "it stays hidden: $line"
    Check ((Get-Content $settings -Raw | ConvertFrom-Json).backupMaxAgeDays -eq 9) 'settings kept again'

    # 6. Uninstall while running in the notification area
    $u = Start-Process "$appRoot/Update.exe" '--uninstall --silent' -PassThru
    [void]$u.WaitForExit(120000); Start-Sleep 5
    Check ($null -eq (RunValue)) 'uninstall removed the run entry'
    Check (@(App).Count -eq 0 -and -not (Test-Path $exe)) 'uninstall ended and removed the app'
}
catch {
    $last = if (Test-Path $log) { Get-Content $log -Tail 1 } else { 'no log' }
    Write-Host "::error::$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber)) | $last"
    if (Test-Path "$appRoot/velopack.log") { Get-Content "$appRoot/velopack.log" -Tail 60 }
    exit 1
}
finally { if ($server) { Stop-Process -Id $server.Id -ErrorAction SilentlyContinue } }
