# Real RustDesk session over WebRTC on one runner: the host is the runner's own account running
# `--server`, the controller a second local account running `--connect`. Both use the build with
# webrtc at rustdesk-org/webrtc#2. The controller has UDP/TCP/IPv6 punch off, so a session either
# goes over WebRTC or falls back to the relay; its log names which.
param([int] $Rounds = 3)
$ErrorActionPreference = 'Stop'
function Step($n) { Write-Output "`n===== $n  $(Get-Date -Format o)" }

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
public static class Lw {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessWithLogonW(string user, string domain, string pw, int logonFlags,
        string app, StringBuilder cmd, int flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    // LOGON_WITH_PROFILE, CREATE_UNICODE_ENVIRONMENT.
    public static int Start(string user, string pw, string cmd, string cwd, bool wait) {
        var si = new STARTUPINFO(); si.cb = Marshal.SizeOf(si);
        PROCESS_INFORMATION pi;
        if (!CreateProcessWithLogonW(user, ".", pw, 1, null, new StringBuilder(cmd), 0x400, IntPtr.Zero, cwd, ref si, out pi))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        if (wait) WaitForSingleObject(pi.hProcess, 60000);
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        return pi.dwProcessId;
    }
}
'@

$ip = $env:RD_SERVER_IP
$key = $env:RD_SERVER_KEY
if (-not $ip -or -not $key) { throw 'server address or key missing' }
$utf8 = New-Object System.Text.UTF8Encoding($false)
$serverOptions = "[options]`ncustom-rendezvous-server = '${ip}:41116'`nrelay-server = '${ip}:41117'`nkey = '$key'`nenable-lan-discovery = 'N'`n"

$results = @()
$ctlRoot = 'C:\Users\e2ectl\AppData\Roaming\RustDesk'
try {
Step 'install the build where both accounts can run it'
$dir = 'C:\rd-e2e'
New-Item -ItemType Directory -Force $dir | Out-Null
Copy-Item build\* $dir -Recurse -Force
icacls $dir /grant '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
$exe = "$dir\rustdesk.exe"
Get-Item $exe, "$dir\librustdesk.dll" | Select-Object Name, Length, LastWriteTime | Format-Table | Out-String | Write-Output

Step 'host: runner account, permanent password'
$hostPw = 'Rd' + [guid]::NewGuid().ToString('N').Substring(0, 14)
Write-Output "::add-mask::$hostPw"
$hostCfg = "$env:APPDATA\RustDesk\config"
New-Item -ItemType Directory -Force $hostCfg | Out-Null
[IO.File]::WriteAllText("$hostCfg\RustDesk.toml", "password = '$hostPw'`n", $utf8)
[IO.File]::WriteAllText("$hostCfg\RustDesk2.toml", $serverOptions + "verification-method = 'use-permanent-password'`napprove-mode = 'password'`n", $utf8)
Start-Process $exe -ArgumentList '--server' -WorkingDirectory $dir | Out-Null
$hostId = $null
$deadline = (Get-Date).AddSeconds(120)
while ((Get-Date) -lt $deadline) {
    if (Select-String -Path "$hostCfg\RustDesk.toml" -Pattern '^key_confirmed = true' -Quiet -ErrorAction SilentlyContinue) {
        Start-Process $exe -ArgumentList '--get-id' -RedirectStandardOutput "$env:RUNNER_TEMP\id.txt" -NoNewWindow -Wait
        $hostId = (Get-Content "$env:RUNNER_TEMP\id.txt" -Raw).Trim()
        if ($hostId -match '^\d+$') { break }
    }
    Start-Sleep 2
}
if ($hostId -notmatch '^\d+$') { throw "host did not register with the rendezvous server (id '$hostId')" }
Write-Output "host id $hostId registered"

Step 'controller: second local account, punch off, WebRTC on'
$ctlUser = 'e2ectl'
$ctlPw = 'Aa1!' + [guid]::NewGuid().ToString('N')
Write-Output "::add-mask::$ctlPw"
New-LocalUser -Name $ctlUser -Password (ConvertTo-SecureString $ctlPw -AsPlainText -Force) -PasswordNeverExpires | Out-Null
[Lw]::Start($ctlUser, $ctlPw, 'cmd.exe /c exit', 'C:\Windows', $true) | Out-Null
New-Item -ItemType Directory -Force "$ctlRoot\config" | Out-Null
[IO.File]::WriteAllText("$ctlRoot\config\RustDesk2.toml", $serverOptions, $utf8)
[IO.File]::WriteAllText("$ctlRoot\config\RustDesk_local.toml", "[options]`nenable-webrtc = 'Y'`nenable-udp-punch = 'N'`nenable-ipv6-punch = 'N'`nenable-tcp-punch = 'N'`n", $utf8)

function Get-ControllerLog {
    Get-ChildItem "$ctlRoot\log" -Recurse -File -Filter *.log -ErrorAction SilentlyContinue |
        Select-String -Pattern 'used to establish (\w+) connection' -ErrorAction SilentlyContinue
}
function Stop-Controller {
    Get-CimInstance Win32_Process -Filter "Name = 'rustdesk.exe'" | Where-Object {
        (Invoke-CimMethod -InputObject $_ -MethodName GetOwner).User -eq $ctlUser
    } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

for ($r = 1; $r -le $Rounds; $r++) {
    Step "round ${r}: controller connects to $hostId"
    $before = @(Get-ControllerLog).Count
    [Lw]::Start($ctlUser, $ctlPw, "`"$exe`" --connect $hostId --password $hostPw", $dir, $false) | Out-Null
    $line = $null
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        $all = @(Get-ControllerLog)
        if ($all.Count -gt $before) { $line = $all[-1]; break }
        Start-Sleep 2
    }
    if ($line) {
        $typ = $line.Matches[0].Groups[1].Value
        Write-Output "round ${r}: $($line.Line)"
        Start-Sleep 20
        $results += "round ${r}: $typ"
    } else {
        $results += "round ${r}: no connection within 90 s"
    }
    Stop-Controller
    Start-Sleep 8
}

} finally {
Step 'results'
$results | ForEach-Object { Write-Output "RESULT $_" }
$results | ForEach-Object { "- $_" } | Out-File -Append -Encoding utf8 $env:GITHUB_STEP_SUMMARY

Step 'logs (redacted copy for the artifact)'
$out = "$env:RUNNER_TEMP\logs-out"
New-Item -ItemType Directory -Force "$out\host", "$out\controller" | Out-Null
Copy-Item "$env:APPDATA\RustDesk\log\*" "$out\host" -Recurse -Force -ErrorAction SilentlyContinue
Copy-Item "$ctlRoot\log\*" "$out\controller" -Recurse -Force -ErrorAction SilentlyContinue
$secrets = @($ip, $key, $hostPw, $ctlPw) | Where-Object { $_ }
Get-ChildItem $out -Recurse -File | ForEach-Object {
    $t = [IO.File]::ReadAllText($_.FullName)
    foreach ($s in $secrets) { $t = $t.Replace($s, '<redacted>') }
    [IO.File]::WriteAllText($_.FullName, $t, $utf8)
}
foreach ($s in $secrets) {
    if (Get-ChildItem $out -Recurse -File | Select-String -SimpleMatch -Pattern $s -Quiet) {
        Remove-Item $out -Recurse -Force
        throw 'a secret survived redaction; logs dropped'
    }
}
Get-ChildItem $out -Recurse -File | Select-String -Pattern 'used to establish|Connection opened from|webrtc|WebRTC|ICE' |
    Select-Object -Last 60 | ForEach-Object { "$($_.Filename): $($_.Line)" }
}
if ($results.Count -eq 0 -or ($results -match 'no connection|Relay')) { throw 'a round did not use WebRTC' }
