<#
    JayRDP 2.1 - use your other Windows laptop from anywhere, like it's your own.

    Built-in Windows Remote Desktop + a private Tailscale network.

    On the laptop you want to reach : choose "This is my OTHER laptop" -> Set up everything.
    On the laptop you are using     : choose "I'm using THIS laptop"  -> pick the laptop -> Connect.

    Start with Start-JayRDP.bat (asks for administrator rights once).
#>

$AppName    = 'JayRDP'
$AppVersion = '2.2'

# ------------------------------------------------------------------ elevate
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`""
    )
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
try {
    Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public static class JayDpi { [DllImport("user32.dll")] public static extern bool SetProcessDPIAware(); }' -ErrorAction Stop
    [void][JayDpi]::SetProcessDPIAware()
} catch {}
[System.Windows.Forms.Application]::EnableVisualStyles()

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$UserDir      = Join-Path $env:APPDATA $AppName              # per-user settings + .rdp profiles
$UserSettings = Join-Path $UserDir 'settings.json'
$DataDir      = Join-Path $env:ProgramData $AppName          # machine-wide: watchdog + config
$ConfigFile   = Join-Path $DataDir 'config.json'
$WatchdogFile = Join-Path $DataDir 'watchdog.ps1'
$WatchdogLog  = Join-Path $DataDir 'watchdog.log'
$WatchdogTask = 'JayRDP Watchdog'
$LockTask     = 'JayRDP Lock After Auto-login'
$StartupPrefix = 'JayRDP - '

# DPI scale (so everything is sharp and sized right on 125%/150% screens)
$g = [Drawing.Graphics]::FromHwnd([IntPtr]::Zero); $Scale = $g.DpiX / 96.0; $g.Dispose()
function D([double]$n) { return [int][Math]::Round($n * $Scale) }

$Theme = @{
    Bg      = [Drawing.Color]::FromArgb(243, 245, 250)
    Card    = [Drawing.Color]::White
    Border  = [Drawing.Color]::FromArgb(222, 226, 235)
    Header  = [Drawing.Color]::FromArgb(15, 23, 42)
    Accent  = [Drawing.Color]::FromArgb(37, 99, 235)
    AccentD = [Drawing.Color]::FromArgb(29, 78, 216)
    Green   = [Drawing.Color]::FromArgb(22, 163, 74)
    Red     = [Drawing.Color]::FromArgb(220, 38, 38)
    Amber   = [Drawing.Color]::FromArgb(180, 83, 9)
    AmberBg = [Drawing.Color]::FromArgb(254, 243, 199)
    Gray    = [Drawing.Color]::FromArgb(107, 114, 128)
    Text    = [Drawing.Color]::FromArgb(17, 24, 39)
    SoftBtn = [Drawing.Color]::FromArgb(231, 236, 246)
}
$Fonts = @{
    Base   = New-Object Drawing.Font('Segoe UI', 10)
    Small  = New-Object Drawing.Font('Segoe UI', 9)
    Bold   = New-Object Drawing.Font('Segoe UI Semibold', 10)
    Card   = New-Object Drawing.Font('Segoe UI Semibold', 12)
    Title  = New-Object Drawing.Font('Segoe UI Semibold', 17)
    Huge   = New-Object Drawing.Font('Segoe UI Semibold', 20)
    Big    = New-Object Drawing.Font('Segoe UI Semibold', 13)
    Ip     = New-Object Drawing.Font('Consolas', 16, [Drawing.FontStyle]::Bold)
    Glyph  = New-Object Drawing.Font('Segoe UI Symbol', 11, [Drawing.FontStyle]::Bold)
    Mono   = New-Object Drawing.Font('Consolas', 9)
}
$Ch = @{
    Ok = [string][char]0x2713; Fail = [string][char]0x2717; Dot = [string][char]0x25CF
    Ring = [string][char]0x25CB; Back = [string][char]0x2190; Arrow = [string][char]0x2192
}

# ================================================================== helpers
function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    if ($script:txtLog) { $script:txtLog.AppendText($line + [Environment]::NewLine) }
    if ($script:lblStatus) {
        $script:lblStatus.Text = $Message
        if ($Message -match '^(ERROR|Problem)') { $script:lblStatus.ForeColor = $Theme.Red }
        elseif ($Message -match '^(Done|OK|Connected|Saved)') { $script:lblStatus.ForeColor = $Theme.Green }
        else { $script:lblStatus.ForeColor = $Theme.Text }
    }
    [System.Windows.Forms.Application]::DoEvents()
}

function Wait-UI {
    param([int]$Milliseconds)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $Milliseconds) {
        Start-Sleep -Milliseconds 50
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Read-SharedFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return '' }
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $sr = New-Object IO.StreamReader($fs)
        $t = $sr.ReadToEnd(); $sr.Close(); return $t
    } catch { return '' }
}

function Invoke-Hidden {
    # Runs a console program hidden without freezing the window; returns its output.
    param([string]$Exe, [string]$Arguments, [int]$TimeoutSec = 60, [scriptblock]$OnOutput)
    $out = Join-Path $env:TEMP ('jayrdp-' + [guid]::NewGuid().ToString('N') + '.log')
    $cmdline = "/c `"`"$Exe`" $Arguments > `"$out`" 2>&1`""
    $p = Start-Process -FilePath 'cmd.exe' -ArgumentList $cmdline -WindowStyle Hidden -PassThru
    $null = $p.Handle
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $p.HasExited -and $sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        Wait-UI 250
        if ($OnOutput) { & $OnOutput (Read-SharedFile $out) }
    }
    $code = -1
    if ($p.HasExited) { $code = $p.ExitCode } else { try { $p.Kill() } catch {} }
    $text = Read-SharedFile $out
    Remove-Item $out -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = $code; Output = "$text"; TimedOut = (-not $p.HasExited) }
}

function Open-InBrowser {
    param([string]$Url)
    Start-Process -FilePath 'explorer.exe' -ArgumentList $Url   # normal (non-admin) default browser
}

function Read-Json {
    param([string]$Path)
    try { if (Test-Path $Path) { return (Get-Content $Path -Raw | ConvertFrom-Json) } } catch {}
    return $null
}

function Write-Json {
    param([string]$Path, $Object)
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $Object | ConvertTo-Json -Depth 6 | Set-Content -Path $Path -Encoding UTF8
}

function Get-UserSettings {
    $s = Read-Json $UserSettings
    if (-not $s) { $s = [pscustomobject]@{ Role = ''; Devices = @() } }
    if (-not ($s.PSObject.Properties.Name -contains 'Role'))    { $s | Add-Member Role '' }
    if (-not ($s.PSObject.Properties.Name -contains 'Devices')) { $s | Add-Member Devices @() }
    $s.Devices = @($s.Devices | Where-Object { $_ })
    return $s
}
function Save-UserSettings { param($s) try { Write-Json $UserSettings $s } catch {} }

function Get-Profile {
    param([string]$TargetHost)
    $s = Get-UserSettings
    $p = $s.Devices | Where-Object { $_.Host -eq $TargetHost } | Select-Object -First 1
    if ($p) { return $p }
    return [pscustomobject]@{ Host = $TargetHost; Name = $TargetHost; User = ''; Full = $false; Multi = $false; Sound = $true; Clip = $true; Drives = $false }
}
function Save-Profile {
    param($Profile)
    $s = Get-UserSettings
    $s.Devices = @($s.Devices | Where-Object { $_.Host -ne $Profile.Host }) + @($Profile)
    Save-UserSettings $s
}

function Get-Config {
    $c = Read-Json $ConfigFile
    if (-not $c) { $c = [pscustomobject]@{} }
    foreach ($n in 'PingUrl', 'KeepRdpOn', 'Lockout') {
        if (-not ($c.PSObject.Properties.Name -contains $n)) { $c | Add-Member $n $null }
    }
    return $c
}
function Save-Config {
    param($c)
    if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
    # Only SYSTEM and Administrators may change files here (the watchdog runs as SYSTEM).
    & icacls.exe $DataDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    Write-Json $ConfigFile $c
}

# ================================================================ tailscale
function Get-TSExe {
    $cands = @()
    if ($env:ProgramFiles) { $cands += (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe') }
    if (${env:ProgramFiles(x86)}) { $cands += (Join-Path ${env:ProgramFiles(x86)} 'Tailscale IPN\tailscale.exe') }
    foreach ($p in $cands) { if (Test-Path $p) { return $p } }
    $cmd = Get-Command 'tailscale.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Wait-TSService {
    for ($i = 0; $i -lt 40; $i++) {
        $svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') { return $true }
        if ($svc -and $svc.Status -eq 'Stopped') { try { Start-Service 'Tailscale' -ErrorAction Stop } catch {} }
        Wait-UI 1000
    }
    return $false
}

function Install-Tailscale {
    $ts = Get-TSExe
    if ($ts) { [void](Wait-TSService); return $ts }

    Write-Log 'Downloading Tailscale (free)...'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $arch = 'amd64'
        if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') { $arch = 'arm64' }
        elseif (-not [Environment]::Is64BitOperatingSystem) { $arch = 'x86' }
        $info = Invoke-RestMethod -Uri 'https://pkgs.tailscale.com/stable/?mode=json&os=windows' -UseBasicParsing
        $ver = $info.Version
        if (-not $ver) { throw 'could not read the latest version' }
        $msi = Join-Path $env:TEMP "tailscale-setup-$ver-$arch.msi"
        Invoke-WebRequest -Uri "https://pkgs.tailscale.com/stable/tailscale-setup-$ver-$arch.msi" -OutFile $msi -UseBasicParsing
        Write-Log "Installing Tailscale $ver (about a minute)..."
        $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/i `"$msi`" /quiet /norestart TS_UNATTENDEDMODE=always TS_INSTALLUPDATES=always" -PassThru
        $null = $p.Handle
        while (-not $p.HasExited) { Wait-UI 300 }
        Remove-Item $msi -ErrorAction SilentlyContinue
        if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "installer code $($p.ExitCode)" }
    } catch {
        Write-Log "Direct download failed ($($_.Exception.Message)). Trying winget..."
        $wg = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
        if (-not $wg) {
            Write-Log 'Problem: please install Tailscale from tailscale.com/download, then try again.'
            Open-InBrowser 'https://tailscale.com/download/windows'
            return $null
        }
        [void](Invoke-Hidden $wg.Source 'install --id Tailscale.Tailscale -e --silent --accept-source-agreements --accept-package-agreements' 600)
    }
    for ($i = 0; $i -lt 60; $i++) { $ts = Get-TSExe; if ($ts) { break }; Wait-UI 1000 }
    if ($ts) { [void](Wait-TSService) }
    return $ts
}

function Get-TSStatus {
    param([string]$Ts)
    if (-not $Ts) { return $null }
    try {
        $raw = (& $Ts status --json 2>$null) | Out-String
        if ($raw.Trim()) { return ($raw | ConvertFrom-Json) }
    } catch {}
    return $null
}

function Get-TSLogin {
    param($St)
    try {
        $uid = "$($St.Self.UserID)"
        $u = $St.User.$uid
        if ($u -and $u.LoginName) { return "$($u.LoginName)" }
    } catch {}
    return ''
}

function Get-TSIPv4 {
    param([string]$Ts)
    if (-not $Ts) { return $null }
    try {
        $ip = @(& $Ts ip -4 2>$null) | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
        if ($ip) { return $ip.Trim() }
    } catch {}
    return $null
}

function Connect-Tailscale {
    param([string]$Ts, [string]$AuthKey, [switch]$Unattended)
    if ($AuthKey -and $AuthKey -notmatch '^tskey-[A-Za-z0-9\-]+$') { $AuthKey = '' }

    $st = Get-TSStatus $Ts
    if (-not ($st -and $st.BackendState -eq 'Running')) {
        $a = 'up --timeout=300s'
        if ($AuthKey) { $a += " --authkey=$AuthKey" }
        $script:LoginOpened = $false
        $watch = {
            param($text)
            if (-not $script:LoginOpened -and $text -match '(https://login\.tailscale\.com/a/[A-Za-z0-9]+)') {
                $script:LoginOpened = $true
                Write-Log 'A browser page opened - sign in to Tailscale there (same account on both laptops). Waiting...'
                Open-InBrowser $Matches[1]
            }
        }
        $r = Invoke-Hidden $Ts $a 320 $watch
        if ($r.Output -match 'non-default') { $r = Invoke-Hidden $Ts ($a + ' --reset') 320 $watch }
        if ($r.ExitCode -ne 0 -and $r.Output.Trim()) { Write-Log ('Tailscale: ' + $r.Output.Trim()) }
    }
    if ($Unattended) { & $Ts set --unattended=true 2>&1 | Out-Null }
    $st = Get-TSStatus $Ts
    return ($st -and $st.BackendState -eq 'Running')
}

# ============================================================= remote setup
$TSKey   = 'HKLM:\System\CurrentControlSet\Control\Terminal Server'
$TSPol   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
$WUPol   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
$WinLogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$PwLess  = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device'

function Set-Reg {
    param([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord')
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    Set-ItemProperty -Path $Path -Name $Name -Value $Value -Type $Type
}
function Get-Reg {
    param([string]$Path, [string]$Name)
    try { return (Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop).$Name } catch { return $null }
}
function Remove-Reg {
    param([string]$Path, [string[]]$Names)
    foreach ($n in $Names) { Remove-ItemProperty -Path $Path -Name $n -ErrorAction SilentlyContinue }
}

function Test-IsHomeEdition { return ((Get-CimInstance Win32_OperatingSystem).Caption -match 'Home') }

function Enable-RDP {
    Set-Reg $TSKey 'fDenyTSConnections' 0
    Set-Reg "$TSKey\WinStations\RDP-Tcp" 'UserAuthentication' 1
    $ok = $false
    try { Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop; $ok = $true } catch {}
    if (-not $ok) { try { Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction Stop; $ok = $true } catch {} }
    if (-not $ok) { & netsh.exe advfirewall firewall set rule group="remote desktop" new enable=Yes | Out-Null }
    try { Set-Service 'TermService' -StartupType Automatic -ErrorAction Stop; Start-Service 'TermService' -ErrorAction SilentlyContinue } catch {}
}
function Disable-RDP {
    Set-Reg $TSKey 'fDenyTSConnections' 1
    try { Disable-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop } catch {
        try { Disable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction Stop } catch {}
    }
}
function Test-RdpListening {
    try { return [bool](Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction Stop) } catch { return $false }
}

function Allow-PasswordSignIn { Set-Reg $PwLess 'DevicePasswordLessBuildVersion' 0 }

function Set-AlwaysOn {
    & powercfg.exe /change standby-timeout-ac 0   | Out-Null
    & powercfg.exe /change hibernate-timeout-ac 0 | Out-Null
    & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0 | Out-Null
    & powercfg.exe /setactive SCHEME_CURRENT | Out-Null
}
function Test-AlwaysOn {
    $o = (& powercfg.exe /q SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 2>$null) | Out-String
    if ($o -match 'AC[^\r\n]*:\s*0x([0-9a-fA-F]+)') { return ([Convert]::ToInt32($Matches[1], 16) -eq 0) }
    return $false
}

function Set-SessionKeepAlive {
    Set-Reg $TSPol 'MaxDisconnectionTime' 0   # never end a disconnected session
    Set-Reg $TSPol 'MaxIdleTime' 0            # never end an idle session
    Set-Reg $TSPol 'fResetBroken' 0           # broken connection = disconnect, not sign out
    Set-Reg $TSPol 'KeepAliveEnable' 1
    Set-Reg $TSPol 'KeepAliveInterval' 1
    Set-Reg $TSPol 'fDisableAutoReconnect' 0
}
function Remove-SessionKeepAlive { Remove-Reg $TSPol @('MaxDisconnectionTime', 'MaxIdleTime', 'fResetBroken', 'KeepAliveEnable', 'KeepAliveInterval', 'fDisableAutoReconnect') }
function Test-SessionKeepAlive { return ((Get-Reg $TSPol 'MaxDisconnectionTime') -eq 0 -and (Get-Reg $TSPol 'MaxIdleTime') -eq 0) }

function Set-UpdateHours {
    param([int]$Start, [int]$End)
    Set-Reg $WUPol 'SetActiveHours' 1
    Set-Reg $WUPol 'ActiveHoursStart' $Start
    Set-Reg $WUPol 'ActiveHoursEnd' $End
    Set-Reg "$WUPol\AU" 'NoAutoRebootWithLoggedOnUsers' 1
}
function Remove-UpdateHours {
    Remove-Reg $WUPol @('SetActiveHours', 'ActiveHoursStart', 'ActiveHoursEnd')
    Remove-Reg "$WUPol\AU" @('NoAutoRebootWithLoggedOnUsers')
}
function Test-UpdateHours { return ((Get-Reg $WUPol 'SetActiveHours') -eq 1) }

function Set-Lockout {
    & net.exe accounts /lockoutthreshold:10 /lockoutwindow:15 /lockoutduration:15 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'net accounts failed' }
}
function Remove-Lockout { & net.exe accounts /lockoutthreshold:0 | Out-Null }

# ---------------------------------------------------------------- watchdog
$WatchdogScript = @'
# JayRDP watchdog - runs every 5 minutes as SYSTEM and repairs remote access.
$dir = Join-Path $env:ProgramData 'JayRDP'
$log = Join-Path $dir 'watchdog.log'
function L($m) { try { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $m" | Add-Content -Path $log } catch {} }
try { if ((Test-Path $log) -and (Get-Item $log).Length -gt 1MB) { Remove-Item $log -Force } } catch {}
$cfg = $null
try { $cfg = Get-Content (Join-Path $dir 'config.json') -Raw | ConvertFrom-Json } catch {}

$healthy = $true

# 1. Tailscale
$svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
if ($svc) {
    if ($svc.StartType -ne 'Automatic') { Set-Service 'Tailscale' -StartupType Automatic; L 'Tailscale service set to Automatic' }
    if ($svc.Status -ne 'Running') { Start-Service 'Tailscale' -ErrorAction SilentlyContinue; Start-Sleep 10; L 'Started Tailscale service' }
    $ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path $ts) {
        $st = $null
        try { $st = ((& $ts status --json 2>$null) | Out-String) | ConvertFrom-Json } catch {}
        if ($st -and $st.BackendState -eq 'Stopped') { & $ts up 2>&1 | Out-Null; L 'Tailscale was stopped - reconnected' }
        if ($st -and $st.BackendState -eq 'NeedsLogin') { L 'Tailscale needs sign-in (key expired?)'; $healthy = $false }
        if (-not $st) { $healthy = $false }
    }
} else { $healthy = $false }

# 2. Remote Desktop (only if the user wants it on)
if ($cfg -and $cfg.KeepRdpOn) {
    $k = 'HKLM:\System\CurrentControlSet\Control\Terminal Server'
    if ((Get-ItemProperty $k).fDenyTSConnections -ne 0) { Set-ItemProperty $k fDenyTSConnections 0; L 'Re-enabled Remote Desktop' }
    $t = Get-Service 'TermService' -ErrorAction SilentlyContinue
    if ($t -and $t.Status -ne 'Running') { Start-Service 'TermService' -ErrorAction SilentlyContinue; L 'Started Remote Desktop service' }
    try {
        $r = Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop | Where-Object { "$($_.Enabled)" -eq 'False' }
        if ($r) { $r | Enable-NetFirewallRule; L 'Re-enabled Remote Desktop firewall rule' }
    } catch {}
}

# 3. Never sleep on AC
& powercfg.exe /change standby-timeout-ac 0 | Out-Null

# 4. Offline alert heartbeat (healthchecks.io etc.)
if ($cfg -and $cfg.PingUrl) {
    $u = "$($cfg.PingUrl)".TrimEnd('/')
    if (-not $healthy) { $u = "$u/fail" }
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 15 | Out-Null } catch { L "Heartbeat failed: $($_.Exception.Message)" }
}
'@

function Install-Watchdog {
    $cfg = Get-Config; Save-Config $cfg   # creates folder with locked-down permissions
    Set-Content -Path $WatchdogFile -Value $WatchdogScript -Encoding UTF8
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$WatchdogFile`""
    $t1 = New-ScheduledTaskTrigger -AtStartup
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $pr = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $se = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 4)
    Register-ScheduledTask -TaskName $WatchdogTask -Action $action -Trigger @($t1, $t2) -Principal $pr -Settings $se -Force | Out-Null
}
function Remove-Watchdog { Unregister-ScheduledTask -TaskName $WatchdogTask -Confirm:$false -ErrorAction SilentlyContinue }
function Test-Watchdog { return [bool](Get-ScheduledTask -TaskName $WatchdogTask -ErrorAction SilentlyContinue) }

# --------------------------------------------------------------- accounts
function Get-RdpAccount {
    $u = $env:USERNAME
    try {
        $lu = Get-LocalUser -Name $u -ErrorAction Stop
        if ("$($lu.PrincipalSource)" -eq 'MicrosoftAccount') {
            $email = $null
            $k = 'HKCU:\Software\Microsoft\IdentityCRL\UserExtendedProperties'
            if (Test-Path $k) { $email = Get-ChildItem $k -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty PSChildName }
            return [pscustomobject]@{ Kind = 'Microsoft'; User = "$email"; Domain = 'MicrosoftAccount'; PasswordHint = 'Your Microsoft account password (not the PIN)' }
        }
        return [pscustomobject]@{ Kind = 'Local'; User = $u; Domain = $env:COMPUTERNAME; PasswordHint = 'Your Windows password (not the PIN)' }
    } catch {
        return [pscustomobject]@{ Kind = 'Domain'; User = "$env:USERDOMAIN\$u"; Domain = $env:USERDOMAIN; PasswordHint = 'Your Windows password' }
    }
}

function Test-LocalPassword {
    param([string]$User, [string]$Password)
    try {
        Add-Type -AssemblyName System.DirectoryServices.AccountManagement
        $pc = New-Object DirectoryServices.AccountManagement.PrincipalContext([DirectoryServices.AccountManagement.ContextType]::Machine)
        return $pc.ValidateCredentials($User, $Password)
    } catch { return $true }   # cannot check - let it through
}

function Enable-AutoLogin {
    param([string]$Password, [bool]$LockAfter)
    $acct = Get-RdpAccount
    if (-not $acct.User) { throw 'Could not find your account name.' }
    if ($Password -match '"') { throw 'Passwords with a " character are not supported here.' }
    if ($acct.Kind -eq 'Local' -and -not (Test-LocalPassword $acct.User $Password)) { throw 'That Windows password is not correct.' }

    $dir = Join-Path $env:TEMP ('jayrdp-autologon-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $zip = Join-Path $dir 'AutoLogon.zip'
        Invoke-WebRequest -Uri 'https://download.sysinternals.com/files/AutoLogon.zip' -OutFile $zip -UseBasicParsing
        Expand-Archive -Path $zip -DestinationPath $dir -Force
        $exe = 'Autologon64.exe'
        if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { $exe = 'Autologon64a.exe' }
        elseif (-not [Environment]::Is64BitOperatingSystem) { $exe = 'Autologon.exe' }
        $exePath = Join-Path $dir $exe
        if (-not (Test-Path $exePath)) { $exePath = (Get-ChildItem $dir -Filter 'Autologon*.exe' | Select-Object -First 1).FullName }

        Set-Reg 'HKCU:\Software\Sysinternals\Autologon' 'EulaAccepted' 1
        $p = Start-Process -FilePath $exePath -ArgumentList @('/accepteula', "`"$($acct.User)`"", "`"$($acct.Domain)`"", "`"$Password`"") -PassThru -WindowStyle Hidden
        $null = $p.Handle
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $p.HasExited -and $sw.Elapsed.TotalSeconds -lt 30) { Wait-UI 250 }
        if (-not $p.HasExited) { try { $p.Kill() } catch {} }
    } finally {
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ("$(Get-Reg $WinLogon 'AutoAdminLogon')" -ne '1') { throw 'Windows did not accept the auto sign-in setting.' }

    Unregister-ScheduledTask -TaskName $LockTask -Confirm:$false -ErrorAction SilentlyContinue
    if ($LockAfter) {
        $cmd = 'Start-Sleep 20; Add-Type -AssemblyName System.Windows.Forms; if (-not [System.Windows.Forms.SystemInformation]::TerminalServerSession) { rundll32.exe user32.dll,LockWorkStation }'
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        $who = "$env:USERDOMAIN\$env:USERNAME"
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -EncodedCommand $enc"
        $trig = New-ScheduledTaskTrigger -AtLogOn -User $who
        $pr = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive
        $se = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $LockTask -Action $action -Trigger $trig -Principal $pr -Settings $se -Force | Out-Null
    }
}
function Disable-AutoLogin {
    Set-Reg $WinLogon 'AutoAdminLogon' '0' 'String'
    Remove-Reg $WinLogon @('DefaultPassword')
    Unregister-ScheduledTask -TaskName $LockTask -Confirm:$false -ErrorAction SilentlyContinue
}
function Test-AutoLogin { return ("$(Get-Reg $WinLogon 'AutoAdminLogon')" -eq '1') }

# ------------------------------------------------------------ startup apps
function Get-StartupFolder { return [Environment]::GetFolderPath('Startup') }
function Get-StartupApps {
    $dir = Get-StartupFolder
    return @(Get-ChildItem -Path $dir -Filter "$StartupPrefix*.lnk" -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName.Substring($StartupPrefix.Length) })
}
function Add-StartupApp {
    param([string]$Path)
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    $lnk = Join-Path (Get-StartupFolder) "$StartupPrefix$name.lnk"
    if ($Path -like '*.lnk') { Copy-Item -Path $Path -Destination $lnk -Force; return $name }
    $sh = New-Object -ComObject WScript.Shell
    $sc = $sh.CreateShortcut($lnk)
    $sc.TargetPath = $Path
    $sc.WorkingDirectory = Split-Path $Path -Parent
    $sc.Save()
    return $name
}
function Remove-StartupApp {
    param([string]$Name)
    Remove-Item -Path (Join-Path (Get-StartupFolder) "$StartupPrefix$Name.lnk") -Force -ErrorAction SilentlyContinue
}

# ----------------------------------------------------------- login history
function Get-LoginHistory {
    $names = @{ 21 = 'Signed in'; 23 = 'Signed out'; 24 = 'Disconnected'; 25 = 'Reconnected' }
    try {
        $ev = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational'; Id = 21, 23, 24, 25 } -MaxEvents 60 -ErrorAction Stop
    } catch { return @() }
    foreach ($e in $ev) {
        $from = ''
        if ($e.Id -ne 23 -and $e.Properties.Count -ge 3) { $from = "$($e.Properties[2].Value)" }
        if ($from -eq 'LOCAL') { $from = 'At the laptop itself' }
        [pscustomobject]@{
            Time  = $e.TimeCreated.ToString('ddd dd MMM  HH:mm')
            What  = $names[[int]$e.Id]
            User  = "$($e.Properties[0].Value)"
            From  = $from
        }
    }
}

function Get-BackupTools {
    return [ordered]@{
        'RustDesk'              = [bool](Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue)
        'Chrome Remote Desktop' = [bool](Get-Service -Name 'chromoting' -ErrorAction SilentlyContinue)
        'AnyDesk'               = [bool](Get-Service -Name 'AnyDesk' -ErrorAction SilentlyContinue)
    }
}

# =========================================================== my-laptop side
function Test-RdpPort {
    param([string]$Target, [int]$TimeoutMs = 4000)
    $client = New-Object Net.Sockets.TcpClient
    try {
        $ar = $client.BeginConnect($Target, 3389, $null, $null)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $ar.IsCompleted -and $sw.ElapsedMilliseconds -lt $TimeoutMs) { Wait-UI 100 }
        if ($ar.IsCompleted -and $client.Connected) { $client.EndConnect($ar); return $true }
        return $false
    } catch { return $false } finally { $client.Close() }
}

function Get-ConnectionKind {
    param([string]$Ts, [string]$Ip)
    $r = Invoke-Hidden $Ts "ping --c=1 --timeout=3s $Ip" 8
    if ($r.Output -match 'via DERP') { return 'Relayed (slower)' }
    if ($r.Output -match 'pong from') { return 'Direct (fast)' }
    return 'No reply'
}

function Test-SavedPassword {
    param([string]$TargetHost)
    $o = (& cmdkey.exe "/list:TERMSRV/$TargetHost" 2>$null) | Out-String
    return ($o -match [regex]::Escape("TERMSRV/$TargetHost"))
}

function Get-RdpSettingLines {
    param($Prof)
    $full = 1; if ($Prof.Full) { $full = 2 }
    $audio = 2; if ($Prof.Sound) { $audio = 0 }
    $drives = ''; if ($Prof.Drives) { $drives = '*' }
    return @(
        "full address:s:$($Prof.Host)",
        "username:s:$($Prof.User)",
        "screen mode id:i:$full",
        "use multimon:i:$([int][bool]$Prof.Multi)",
        'smart sizing:i:1',
        'dynamic resolution:i:1',
        "audiomode:i:$audio",
        "redirectclipboard:i:$([int][bool]$Prof.Clip)",
        "drivestoredirect:s:$drives",
        'redirectprinters:i:0',
        'autoreconnection enabled:i:1',
        'authentication level:i:2',
        'prompt for credentials:i:0',
        'negotiate security layer:i:1',
        'networkautodetect:i:1',
        'bandwidthautodetect:i:1',
        'connection type:i:7',
        'compression:i:1',
        'displayconnectionbar:i:1',
        'session bpp:i:32'
    )
}

function Set-RdpDefaults {
    # Remote Desktop reads Documents\Default.rdp when you connect by address (mstsc /v:...).
    # Connecting by address avoids Windows' "Opening Remote Desktop file" warning,
    # so JayRDP puts the options there instead of in a separate .rdp file.
    param($Prof)
    $path = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Default.rdp'
    $ordered = New-Object System.Collections.Specialized.OrderedDictionary
    if (Test-Path -LiteralPath $path) {
        try {
            (Get-Item -LiteralPath $path -Force).Attributes = 'Normal'
            foreach ($l in (Get-Content -LiteralPath $path -Encoding Unicode)) {
                if ($l -match '^([^:]+):') { $ordered[$Matches[1]] = $l }
            }
        } catch {}
    }
    foreach ($l in (Get-RdpSettingLines $Prof)) {
        if ($l -match '^([^:]+):') { $ordered[$Matches[1]] = $l }
    }
    Set-Content -LiteralPath $path -Value @($ordered.Values) -Encoding Unicode
    try { (Get-Item -LiteralPath $path -Force).Attributes = 'Hidden' } catch {}
}

function Get-MstscArgs {
    param($Prof)
    $a = @("/v:$($Prof.Host)")
    if ($Prof.Full) { $a += '/f' }
    if ($Prof.Multi) { $a += '/multimon' }
    return $a
}

function Get-SafeName { param([string]$n) return (($n -replace '[\\/:*?"<>|]', '-').Trim()) }

# ======================================================================= UI
function P([int]$l, [int]$t, [int]$r, [int]$b) { return New-Object Windows.Forms.Padding((D $l), (D $t), (D $r), (D $b)) }
function Sz([int]$w, [int]$h) { return New-Object Drawing.Size((D $w), (D $h)) }

function New-Card {
    param($Parent, [int]$Width, [string]$Title, $Back = $null)
    $card = New-Object Windows.Forms.FlowLayoutPanel
    $card.FlowDirection = 'TopDown'; $card.WrapContents = $false
    $card.AutoSize = $true; $card.AutoSizeMode = 'GrowAndShrink'
    $card.MinimumSize = Sz $Width 0; $card.MaximumSize = Sz $Width 0
    $card.Padding = P 18 14 18 16; $card.Margin = P 0 0 0 14
    if ($Back) { $card.BackColor = $Back } else { $card.BackColor = $Theme.Card }
    $card.Add_Paint({
        param($s, $e)
        $pen = New-Object Drawing.Pen($Theme.Border)
        $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1)
        $pen.Dispose()
    })
    if ($Title) {
        $t = New-Label $card $Title $Fonts.Card ($Width - 36)
        $t.Margin = P 0 0 0 8
    }
    $Parent.Controls.Add($card)
    return $card
}

function New-Label {
    param($Parent, [string]$Text, $Font = $null, [int]$MaxWidth = 0, $Color = $null)
    $l = New-Object Windows.Forms.Label
    $l.Text = $Text; $l.AutoSize = $true
    if ($Font) { $l.Font = $Font }
    if ($MaxWidth -gt 0) { $l.MaximumSize = Sz $MaxWidth 0 }
    if ($Color) { $l.ForeColor = $Color } else { $l.ForeColor = $Theme.Text }
    $l.Margin = P 0 2 0 2
    $Parent.Controls.Add($l)
    return $l
}

function New-Btn {
    param($Parent, [string]$Text, [string]$Kind = 'primary', [int]$Width = 0, [int]$Height = 38)
    $b = New-Object Windows.Forms.Button
    $b.Text = $Text; $b.FlatStyle = 'Flat'; $b.Cursor = [Windows.Forms.Cursors]::Hand
    $b.FlatAppearance.BorderSize = 0
    $b.Height = D $Height
    if ($Width -gt 0) { $b.Width = D $Width } else { $b.AutoSize = $true; $b.Padding = P 12 0 12 0 }
    $b.Margin = P 0 4 8 4
    switch ($Kind) {
        'primary' { $b.BackColor = $Theme.Accent; $b.ForeColor = [Drawing.Color]::White; $b.Font = $Fonts.Bold; $b.FlatAppearance.MouseOverBackColor = $Theme.AccentD }
        'green'   { $b.BackColor = $Theme.Green;  $b.ForeColor = [Drawing.Color]::White; $b.Font = $Fonts.Bold }
        'danger'  { $b.BackColor = [Drawing.Color]::FromArgb(254, 226, 226); $b.ForeColor = $Theme.Red; $b.Font = $Fonts.Base }
        default   { $b.BackColor = $Theme.SoftBtn; $b.ForeColor = $Theme.Text; $b.Font = $Fonts.Base }
    }
    $Parent.Controls.Add($b)
    $script:AllButtons += $b
    return $b
}

function New-Row {
    param($Parent)
    $r = New-Object Windows.Forms.FlowLayoutPanel
    $r.FlowDirection = 'LeftToRight'; $r.WrapContents = $false
    $r.AutoSize = $true; $r.AutoSizeMode = 'GrowAndShrink'
    $r.Margin = P 0 2 0 2; $r.Padding = P 0 0 0 0
    $Parent.Controls.Add($r)
    return $r
}

function New-Check {
    param($Parent, [string]$Text, [bool]$Checked = $true)
    $c = New-Object Windows.Forms.CheckBox
    $c.Text = $Text; $c.Checked = $Checked; $c.AutoSize = $true; $c.Font = $Fonts.Base
    $c.Margin = P 0 4 0 4; $c.Cursor = [Windows.Forms.Cursors]::Hand
    $Parent.Controls.Add($c)
    return $c
}

function New-Input {
    param($Parent, [int]$Width, [switch]$Password)
    $t = New-Object Windows.Forms.TextBox
    $t.Width = D $Width; $t.Font = $Fonts.Base; $t.Margin = P 0 2 0 8
    if ($Password) { $t.UseSystemPasswordChar = $true }
    $Parent.Controls.Add($t)
    return $t
}

function New-Link {
    param($Parent, [string]$Text, $Color = $null)
    $l = New-Object Windows.Forms.LinkLabel
    $l.Text = $Text; $l.AutoSize = $true; $l.Font = $Fonts.Base; $l.Margin = P 0 6 14 2
    $l.LinkBehavior = 'HoverUnderline'
    if ($Color) { $l.LinkColor = $Color } else { $l.LinkColor = $Theme.Accent }
    $Parent.Controls.Add($l)
    return $l
}

$script:AllButtons = @()
$script:Busy = $false
function Set-Busy([bool]$busy) {
    $script:Busy = $busy
    foreach ($b in $script:AllButtons) { $b.Enabled = -not $busy }
    if ($busy) { $form.Cursor = [Windows.Forms.Cursors]::WaitCursor; $lblStatus.Text = 'Working... please wait' }
    else { $form.Cursor = [Windows.Forms.Cursors]::Default }
    [Windows.Forms.Application]::DoEvents()
}

# ------------------------------------------------------------------- form
$form = New-Object Windows.Forms.Form
$form.Text = "$AppName $AppVersion"
$form.Font = $Fonts.Base
$form.BackColor = $Theme.Bg
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.ClientSize = New-Object Drawing.Size((D 1040), [Math]::Min((D 760), $wa.Height - (D 40)))

# header
$header = New-Object Windows.Forms.Panel
$header.Dock = 'Top'; $header.Height = D 64; $header.BackColor = $Theme.Header
$hTitle = New-Object Windows.Forms.Label
$hTitle.Text = 'JayRDP'; $hTitle.Font = $Fonts.Huge; $hTitle.ForeColor = [Drawing.Color]::White
$hTitle.AutoSize = $true; $hTitle.Location = New-Object Drawing.Point((D 20), (D 12))
$hSub = New-Object Windows.Forms.Label
$hSub.Text = 'Use your other laptop from anywhere - like it is right in front of you'
$hSub.Font = $Fonts.Base; $hSub.ForeColor = [Drawing.Color]::FromArgb(160, 174, 200)
$hSub.AutoSize = $true; $hSub.Location = New-Object Drawing.Point((D 140), (D 24))
$lnkHome = New-Object Windows.Forms.LinkLabel
$lnkHome.Text = "$($Ch.Back) Home"; $lnkHome.Font = $Fonts.Bold; $lnkHome.LinkColor = [Drawing.Color]::White
$lnkHome.ActiveLinkColor = [Drawing.Color]::White; $lnkHome.LinkBehavior = 'HoverUnderline'
$lnkHome.AutoSize = $true; $lnkHome.Location = New-Object Drawing.Point((D 950), (D 24))
$lnkHome.Visible = $false
$header.Controls.AddRange(@($hTitle, $hSub, $lnkHome))

# footer + log
$footer = New-Object Windows.Forms.Panel
$footer.Dock = 'Bottom'; $footer.Height = D 34; $footer.BackColor = [Drawing.Color]::White
$footer.Add_Paint({ param($s, $e) $e.Graphics.DrawLine((New-Object Drawing.Pen($Theme.Border)), 0, 0, $s.Width, 0) })
$script:lblStatus = New-Object Windows.Forms.Label
$lblStatus.AutoSize = $false; $lblStatus.Location = New-Object Drawing.Point((D 16), (D 8))
$lblStatus.Size = New-Object Drawing.Size((D 860), (D 20)); $lblStatus.Font = $Fonts.Small; $lblStatus.Text = 'Ready.'
$lnkLog = New-Object Windows.Forms.LinkLabel
$lnkLog.Text = 'Show details'; $lnkLog.Font = $Fonts.Small; $lnkLog.AutoSize = $true
$lnkLog.Location = New-Object Drawing.Point((D 940), (D 8)); $lnkLog.LinkColor = $Theme.Gray
$footer.Controls.AddRange(@($lblStatus, $lnkLog))

$script:txtLog = New-Object Windows.Forms.TextBox
$txtLog.Multiline = $true; $txtLog.ReadOnly = $true; $txtLog.ScrollBars = 'Vertical'
$txtLog.Dock = 'Bottom'; $txtLog.Height = D 150; $txtLog.Visible = $false
$txtLog.BackColor = [Drawing.Color]::FromArgb(24, 24, 27); $txtLog.ForeColor = [Drawing.Color]::FromArgb(220, 220, 220)
$txtLog.Font = $Fonts.Mono
$lnkLog.Add_LinkClicked({
    $txtLog.Visible = -not $txtLog.Visible
    if ($txtLog.Visible) { $lnkLog.Text = 'Hide details' } else { $lnkLog.Text = 'Show details' }
})

$pages = New-Object Windows.Forms.Panel
$pages.Dock = 'Fill'; $pages.BackColor = $Theme.Bg

$form.Controls.Add($pages)
$form.Controls.Add($txtLog)
$form.Controls.Add($footer)
$form.Controls.Add($header)
$pages.BringToFront()

function New-Page {
    $p = New-Object Windows.Forms.Panel
    $p.Dock = 'Fill'; $p.AutoScroll = $true; $p.BackColor = $Theme.Bg; $p.Visible = $false
    $pages.Controls.Add($p)
    return $p
}
function New-Column {
    param($Page, [int]$X)
    $c = New-Object Windows.Forms.FlowLayoutPanel
    $c.FlowDirection = 'TopDown'; $c.WrapContents = $false
    $c.AutoSize = $true; $c.AutoSizeMode = 'GrowAndShrink'
    $c.Location = New-Object Drawing.Point((D $X), (D 18))
    $c.BackColor = $Theme.Bg
    $Page.Controls.Add($c)
    return $c
}

# =================================================================== HOME
$pgHome = New-Page
$homeCol = New-Column $pgHome 60
New-Label $homeCol 'Which laptop is this?' $Fonts.Title | Out-Null
New-Label $homeCol 'Run JayRDP on both laptops. Pick the answer that fits the laptop you are sitting at right now.' $Fonts.Base 900 $Theme.Gray | Out-Null
$choiceRow = New-Row $homeCol
$choiceRow.Margin = P 0 22 0 0

function New-ChoiceCard {
    param($Parent, [string]$Tag, [string]$Title, [string]$Desc, [string]$Cta)
    $card = New-Card $Parent 440 $null
    $card.Margin = P 0 0 24 0
    $card.Padding = P 24 22 24 22
    $card.Cursor = [Windows.Forms.Cursors]::Hand
    $t = New-Label $card $Title $Fonts.Big 390
    $d = New-Label $card $Desc $Fonts.Base 390 $Theme.Gray
    $d.Margin = P 0 8 0 18
    $b = New-Btn $card $Cta 'primary' 390 44
    $b.Tag = $Tag
    $b.Add_Click({ Show-Page $this.Tag })
    foreach ($ctl in @($card, $t, $d)) { $ctl.Tag = $Tag; $ctl.Add_Click({ Show-Page $this.Tag }) }
    return $card
}
New-ChoiceCard $choiceRow 'remote' 'This is my OTHER laptop' ("The laptop you want to use from far away (for example the one in Dubai).`r`n`r`nSet it up once. After that it stays reachable 24/7 - even after restarts, power cuts and Windows updates.") "Set up this laptop  $($Ch.Arrow)" | Out-Null
New-ChoiceCard $choiceRow 'mine' "I'm using THIS laptop" ("The laptop you are working on now (for example in Pakistan).`r`n`r`nSee your other laptops, check they're online, and connect with one click.") "Connect to my laptop  $($Ch.Arrow)" | Out-Null

$homeTip = New-Card $homeCol 904 'How it works' $null
$homeTip.Margin = P 0 24 0 0
New-Label $homeTip ("1.  On the other laptop: choose 'This is my OTHER laptop' and press 'Set up everything'.`r`n2.  On this laptop: choose 'I'm using THIS laptop', pick the other laptop and press 'Connect'.`r`n3.  Both laptops must sign in to the SAME Tailscale account (free) - JayRDP opens the sign-in page for you.") $Fonts.Base 860 | Out-Null

# ================================================================= REMOTE
$pgRemote = New-Page
$rL = New-Column $pgRemote 20
$rR = New-Column $pgRemote 600

New-Label $rL 'Make this laptop reachable 24/7' $Fonts.Title | Out-Null
New-Label $rL 'Tick what you want and press the green button. You can run it again any time - it is safe.' $Fonts.Base 560 $Theme.Gray | Out-Null
(New-Label $rL '' $null 10).Height = D 6

$cardSteps = New-Card $rL 560 'Setup checklist'
$Glyph = @{}; $Chk = @{}
function New-StepRow {
    param($Parent, [string]$Key, [string]$Text, [bool]$Checked = $true)
    $row = New-Row $Parent
    $g = New-Object Windows.Forms.Label
    $g.Text = $Ch.Ring; $g.Font = $Fonts.Glyph; $g.ForeColor = $Theme.Gray
    $g.AutoSize = $false; $g.Size = Sz 26 26; $g.TextAlign = 'MiddleCenter'; $g.Margin = P 0 2 4 0
    $row.Controls.Add($g)
    $c = New-Check $row $Text $Checked
    $Glyph[$Key] = $g; $Chk[$Key] = $c
    return $row
}
function Set-Step {
    param([string]$Key, [string]$State)
    $g = $Glyph[$Key]; if (-not $g) { return }
    switch ($State) {
        'ok'   { $g.Text = $Ch.Ok;   $g.ForeColor = $Theme.Green }
        'fail' { $g.Text = $Ch.Fail; $g.ForeColor = $Theme.Red }
        'run'  { $g.Text = $Ch.Dot;  $g.ForeColor = $Theme.Accent }
        'skip' { $g.Text = '-';      $g.ForeColor = $Theme.Gray }
        default { $g.Text = $Ch.Ring; $g.ForeColor = $Theme.Gray }
    }
    [Windows.Forms.Application]::DoEvents()
}

New-StepRow $cardSteps 'rdp'     'Turn on Windows Remote Desktop' | Out-Null
New-StepRow $cardSteps 'pwd'     'Allow password sign-in (Remote Desktop needs it)' | Out-Null
New-StepRow $cardSteps 'power'   'Never sleep when plugged in  (closing the lid does nothing)' | Out-Null
New-StepRow $cardSteps 'session' 'Keep my apps running when I disconnect (never sign out)' | Out-Null
New-StepRow $cardSteps 'ts'      'Private network (Tailscale) - stays on, even when signed out' | Out-Null
New-StepRow $cardSteps 'watch'   'Auto-repair every 5 minutes (watchdog)' | Out-Null

$updRow = New-StepRow $cardSteps 'upd' 'No update restarts from' $true
$nudStart = New-Object Windows.Forms.NumericUpDown
$nudStart.Minimum = 0; $nudStart.Maximum = 23; $nudStart.Value = 9; $nudStart.Width = D 50; $nudStart.Margin = P 0 2 4 0
$updRow.Controls.Add($nudStart)
$lblTo = New-Object Windows.Forms.Label; $lblTo.Text = ':00  to'; $lblTo.AutoSize = $true; $lblTo.Margin = P 0 6 4 0
$updRow.Controls.Add($lblTo)
$nudEnd = New-Object Windows.Forms.NumericUpDown
$nudEnd.Minimum = 0; $nudEnd.Maximum = 23; $nudEnd.Value = 3; $nudEnd.Width = D 50; $nudEnd.Margin = P 0 2 4 0
$updRow.Controls.Add($nudEnd)
$lbl00 = New-Object Windows.Forms.Label; $lbl00.Text = ':00'; $lbl00.AutoSize = $true; $lbl00.Margin = P 0 6 0 0
$updRow.Controls.Add($lbl00)
$lblClock = New-Label $cardSteps '' $Fonts.Small 520 $Theme.Gray
$lblClock.Margin = P 30 0 0 4

New-StepRow $cardSteps 'lock'    'Stop password guessing (10 wrong tries = locked 15 min)' | Out-Null
New-StepRow $cardSteps 'auto'    'Sign in automatically after a restart (apps come back)' $false | Out-Null

$autoPanel = New-Object Windows.Forms.FlowLayoutPanel
$autoPanel.FlowDirection = 'TopDown'; $autoPanel.WrapContents = $false
$autoPanel.AutoSize = $true; $autoPanel.AutoSizeMode = 'GrowAndShrink'
$autoPanel.Margin = P 30 0 0 4; $autoPanel.BackColor = [Drawing.Color]::FromArgb(248, 250, 252)
$autoPanel.Padding = P 10 8 10 8; $autoPanel.Visible = $false
$cardSteps.Controls.Add($autoPanel)
$lblAutoPw = New-Label $autoPanel 'Windows password for this account (asked once, saved encrypted by Windows):' $Fonts.Small 480
$txtAutoPw = New-Input $autoPanel 260 -Password
$chkAutoLock = New-Check $autoPanel 'Lock the screen right after (so nobody at the laptop can use it)' $true
$chkAutoLock.Font = $Fonts.Small
$Chk['auto'].Add_CheckedChanged({ $autoPanel.Visible = $Chk['auto'].Checked })

$btnRow = New-Row $rL
$btnRow.Margin = P 0 0 0 14
$btnSetup = New-Btn $btnRow 'Set up everything' 'green' 300 48
$btnSetup.Font = $Fonts.Big
$btnCheck = New-Btn $btnRow 'Check status' 'soft' 150 48

$cardApps = New-Card $rL 560 'Apps that open by themselves after a restart'
New-Label $cardApps 'Works together with "Sign in automatically". Example: Chrome, VS Code, AnyDesk.' $Fonts.Small 520 $Theme.Gray | Out-Null
$lbApps = New-Object Windows.Forms.ListBox
$lbApps.Width = D 520; $lbApps.Height = D 96; $lbApps.Font = $Fonts.Base; $lbApps.Margin = P 0 6 0 6
$lbApps.BorderStyle = 'FixedSingle'
$cardApps.Controls.Add($lbApps)
$appBtns = New-Row $cardApps
$btnAddApp = New-Btn $appBtns '+ Add an app' 'soft' 0 34
$btnRemoveApp = New-Btn $appBtns 'Remove selected' 'soft' 0 34

# right column
$cardDetails = New-Card $rR 420 'Your connection details'
New-Label $cardDetails 'Use these on your other laptop (JayRDP fills most of it in for you).' $Fonts.Small 380 $Theme.Gray | Out-Null
function New-ValueRow {
    param($Parent, [string]$Name, $Font)
    $row = New-Row $Parent
    $n = New-Object Windows.Forms.Label
    $n.Text = $Name; $n.AutoSize = $false; $n.Size = Sz 90 26; $n.ForeColor = $Theme.Gray; $n.TextAlign = 'MiddleLeft'
    $row.Controls.Add($n)
    $v = New-Object Windows.Forms.Label
    $v.Text = '-'; $v.AutoSize = $true; $v.MaximumSize = Sz 230 0; $v.Font = $Font; $v.Margin = P 0 4 6 0
    $row.Controls.Add($v)
    $c = New-Link $row 'Copy'
    $c.Font = $Fonts.Small
    $c.Tag = $v
    $c.Add_LinkClicked({
        $val = $this.Tag.Text
        if ($val -and $val -ne '-') { [Windows.Forms.Clipboard]::SetText($val); Write-Log "Copied: $val" }
    })
    return $v
}
$valName = New-ValueRow $cardDetails 'Laptop' $Fonts.Bold
$valIp   = New-ValueRow $cardDetails 'IP address' $Fonts.Ip
$valUser = New-ValueRow $cardDetails 'Username' $Fonts.Bold
$valPass = New-ValueRow $cardDetails 'Password' $Fonts.Small
$valAcct = New-ValueRow $cardDetails 'Tailscale' $Fonts.Small
$lblHomeWarn = New-Label $cardDetails '' $Fonts.Small 380 $Theme.Red
$lblHomeWarn.Visible = $false

$cardKey = New-Card $rR 420 'Important - do this once' $Theme.AmberBg
New-Label $cardKey 'Tailscale signs a laptop out after a few months unless you switch this off. Click below, then "..." next to this laptop > Disable key expiry.' $Fonts.Small 380 $Theme.Amber | Out-Null
$btnKeyExpiry = New-Btn $cardKey 'Open Tailscale - disable key expiry' 'soft' 380 36

$cardAlert = New-Card $rR 420 'Email me if this laptop goes offline (free)'
New-Label $cardAlert '1. Click "Get a free link" and sign up at healthchecks.io.   2. Create a check with period 5 min, grace 15 min.   3. Paste its ping link here and Save.' $Fonts.Small 380 $Theme.Gray | Out-Null
$txtPing = New-Input $cardAlert 380
$alertBtns = New-Row $cardAlert
$btnGetLink = New-Btn $alertBtns 'Get a free link' 'soft' 0 34
$btnSavePing = New-Btn $alertBtns 'Save + send test' 'primary' 0 34

$cardBackup = New-Card $rR 420 'Backup ways in'
New-Label $cardBackup 'If Remote Desktop ever fails, these let you get in and fix it.' $Fonts.Small 380 $Theme.Gray | Out-Null
$lblBackup = New-Label $cardBackup '' $Fonts.Base 380
$backupBtns = New-Row $cardBackup
$btnGetRustDesk = New-Btn $backupBtns 'Get RustDesk' 'soft' 0 32
$btnGetCRD = New-Btn $backupBtns 'Get Chrome Remote Desktop' 'soft' 0 32

$cardMore = New-Card $rR 420 'More'
$moreBtns = New-Row $cardMore
$btnHistory = New-Btn $moreBtns 'Who connected? (history)' 'soft' 0 34
$btnAuthKey = New-Btn $moreBtns 'Use auth key' 'soft' 0 34
$btnOff = New-Btn $cardMore 'Turn everything off' 'danger' 380 34

# =================================================================== MINE
$pgMine = New-Page
$mL = New-Column $pgMine 20
$mR = New-Column $pgMine 600

New-Label $mL 'Connect to my other laptop' $Fonts.Title | Out-Null
New-Label $mL 'Pick a laptop from the list, then press Connect on the right.' $Fonts.Base 560 $Theme.Gray | Out-Null
(New-Label $mL '' $null 10).Height = D 6

$cardThis = New-Card $mL 560 'This laptop'
$thisRow = New-Row $cardThis
$lblMyDot = New-Object Windows.Forms.Label
$lblMyDot.Text = $Ch.Dot; $lblMyDot.Font = $Fonts.Glyph; $lblMyDot.ForeColor = $Theme.Gray; $lblMyDot.AutoSize = $true; $lblMyDot.Margin = P 0 6 4 0
$thisRow.Controls.Add($lblMyDot)
$lblMyState = New-Label $thisRow 'Checking...' $Fonts.Bold 300
$lblMyState.Margin = P 0 8 12 0
$btnMySetup = New-Btn $thisRow 'Set up / sign in' 'primary' 0 36

$cardList = New-Card $mL 560 'My laptops'
$lv = New-Object Windows.Forms.ListView
$lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false
$lv.Width = D 520; $lv.Height = D 230; $lv.Font = $Fonts.Base; $lv.BorderStyle = 'FixedSingle'
$lv.Margin = P 0 0 0 8
[void]$lv.Columns.Add('Laptop', (D 170))
[void]$lv.Columns.Add('Status', (D 110))
[void]$lv.Columns.Add('Connection', (D 130))
[void]$lv.Columns.Add('IP', (D 105))
$cardList.Controls.Add($lv)
$listBtns = New-Row $cardList
$btnRefresh = New-Btn $listBtns 'Refresh' 'soft' 0 34
$lblListHint = New-Label $listBtns 'Direct = fastest. Relayed still works, just slower.' $Fonts.Small 330 $Theme.Gray
$lblListHint.Margin = P 4 10 0 0

$cardConn = New-Card $mR 420 $null
$lblTarget = New-Label $cardConn 'No laptop selected' $Fonts.Big 380
New-Label $cardConn 'Laptop IP or name' $Fonts.Small 380 $Theme.Gray | Out-Null
$txtHost = New-Input $cardConn 380
New-Label $cardConn 'Username' $Fonts.Small 380 $Theme.Gray | Out-Null
$txtUser = New-Input $cardConn 380
New-Label $cardConn 'Password' $Fonts.Small 380 $Theme.Gray | Out-Null
$txtPass = New-Input $cardConn 380 -Password
$lblSaved = New-Label $cardConn '' $Fonts.Small 380 $Theme.Green
$pwRow = New-Row $cardConn
$chkShowPw = New-Check $pwRow 'Show' $false
$chkShowPw.Margin = P 0 0 16 0
$chkRemember = New-Check $pwRow 'Remember password' $true
$chkShowPw.Add_CheckedChanged({ $txtPass.UseSystemPasswordChar = -not $chkShowPw.Checked })

$lblOpt = New-Label $cardConn 'Options' $Fonts.Bold 380
$lblOpt.Margin = P 0 10 0 2
$chkFull   = New-Check $cardConn 'Full screen' $false
$chkMulti  = New-Check $cardConn 'Use all my monitors' $false
$chkSound  = New-Check $cardConn 'Play the other laptop''s sound here' $true
$chkClip   = New-Check $cardConn 'Copy and paste between the laptops' $true
$chkDrives = New-Check $cardConn 'Share my drives (move files easily)' $false

$btnConnect = New-Btn $cardConn 'Connect' 'green' 380 50
$btnConnect.Font = $Fonts.Big
$btnConnect.Margin = P 0 12 0 6
$connBtns = New-Row $cardConn
$btnShortcut = New-Btn $connBtns 'Make desktop shortcut' 'soft' 0 34
$btnTest = New-Btn $connBtns 'Test connection' 'soft' 0 34

$cardTips = New-Card $mR 420 'Good to know'
New-Label $cardTips ("- Close the Remote Desktop window to disconnect: your apps keep running.`r`n- Do NOT use Start > Sign out unless you really want to close everything.`r`n- While you are connected, the other laptop shows its lock screen. That is normal.") $Fonts.Small 380 | Out-Null

# ================================================================ navigation
function Show-Page {
    param([string]$Name)
    $pgHome.Visible = ($Name -eq 'home')
    $pgRemote.Visible = ($Name -eq 'remote')
    $pgMine.Visible = ($Name -eq 'mine')
    $lnkHome.Visible = ($Name -ne 'home')
    if ($Name -ne 'home') {
        $s = Get-UserSettings; $s.Role = $Name; Save-UserSettings $s
    }
    if ($Name -eq 'remote') { Refresh-RemotePage }
    if ($Name -eq 'mine') { Refresh-MinePage }
}
$lnkHome.Add_LinkClicked({ Show-Page 'home' })

# ============================================================= remote logic
function Update-ClockHint {
    $lblClock.Text = "Use this laptop's own clock (it shows $(Get-Date -Format 'HH:mm') right now). Max 18 hours."
}

function Update-Details {
    param([bool]$IsHome)
    $ts = Get-TSExe
    $ip = Get-TSIPv4 $ts
    $acct = Get-RdpAccount
    $valName.Text = $env:COMPUTERNAME
    if ($ip) { $valIp.Text = $ip } else { $valIp.Text = '-' }
    if ($acct.User) { $valUser.Text = $acct.User } else { $valUser.Text = '(your Microsoft email)' }
    $valPass.Text = $acct.PasswordHint
    $login = Get-TSLogin (Get-TSStatus $ts)
    if ($login) { $valAcct.Text = $login } else { $valAcct.Text = 'not signed in' }
    if ($IsHome) {
        $lblHomeWarn.Text = 'This is Windows HOME - it cannot accept Remote Desktop. Use RustDesk with "Enable direct IP access" and connect to the IP above (fast, private).'
        $lblHomeWarn.Visible = $true
    } else { $lblHomeWarn.Visible = $false }
}

function Update-Backup {
    $t = Get-BackupTools
    $lines = @()
    foreach ($k in $t.Keys) {
        if ($t[$k]) { $lines += "$($Ch.Ok)  $k - installed" } else { $lines += "$($Ch.Ring)  $k - not installed" }
    }
    $lblBackup.Text = $lines -join "`r`n"
}

function Update-Apps {
    $lbApps.Items.Clear()
    foreach ($a in Get-StartupApps) { [void]$lbApps.Items.Add($a) }
}

function Refresh-RemotePage {
    if ($script:Busy) { return }
    Update-ClockHint
    $isHome = Test-IsHomeEdition
    $ts = Get-TSExe
    $st = Get-TSStatus $ts
    $state = @{
        rdp     = ((Get-Reg $TSKey 'fDenyTSConnections') -eq 0)
        pwd     = ($null -eq (Get-Reg $PwLess 'DevicePasswordLessBuildVersion') -or (Get-Reg $PwLess 'DevicePasswordLessBuildVersion') -eq 0)
        power   = (Test-AlwaysOn)
        session = (Test-SessionKeepAlive)
        ts      = ($st -and $st.BackendState -eq 'Running')
        watch   = (Test-Watchdog)
        upd     = (Test-UpdateHours)
        lock    = [bool]((Get-Config).Lockout)
        auto    = (Test-AutoLogin)
    }
    foreach ($k in $state.Keys) { if ($state[$k]) { Set-Step $k 'ok' } else { Set-Step $k 'pending' } }
    if ($isHome) { Set-Step 'rdp' 'skip' }
    if ($state.upd) {
        $s1 = Get-Reg $WUPol 'ActiveHoursStart'; $e1 = Get-Reg $WUPol 'ActiveHoursEnd'
        if ($null -ne $s1) { $nudStart.Value = [int]$s1 }
        if ($null -ne $e1) { $nudEnd.Value = [int]$e1 }
    }
    $Chk['auto'].Checked = $state.auto
    $cfg = Get-Config
    if ($cfg.PingUrl) { $txtPing.Text = $cfg.PingUrl }
    Update-Details $isHome
    Update-Backup
    Update-Apps
    return $state
}

function Invoke-Step {
    param([string]$Key, [scriptblock]$Action)
    if (-not $Chk[$Key].Checked) { Set-Step $Key 'skip'; return }
    Set-Step $Key 'run'
    try {
        & $Action
        Set-Step $Key 'ok'
    } catch {
        Set-Step $Key 'fail'
        Write-Log "Problem with '$($Chk[$Key].Text)': $($_.Exception.Message)"
        $script:StepFailed = $true
    }
}

$btnSetup.Add_Click({
    $span = (([int]$nudEnd.Value - [int]$nudStart.Value) + 24) % 24
    if ($Chk['upd'].Checked -and ($span -eq 0 -or $span -gt 18)) {
        [Windows.Forms.MessageBox]::Show('The "no update restarts" window can be at most 18 hours. Example: from 9 to 3.', $AppName) | Out-Null
        return
    }
    if ($Chk['auto'].Checked -and -not (Test-AutoLogin) -and -not $txtAutoPw.Text) {
        [Windows.Forms.MessageBox]::Show('To sign in automatically, type this account''s Windows password in the box under that option.', $AppName) | Out-Null
        return
    }
    Set-Busy $true
    $script:StepFailed = $false
    try {
        $isHome = Test-IsHomeEdition
        Write-Log 'Setting up this laptop...'

        if ($isHome) { Set-Step 'rdp' 'skip'; Write-Log 'Windows Home: Remote Desktop cannot be turned on here. Setting up everything else.' }
        else { Invoke-Step 'rdp' { Enable-RDP } }
        Invoke-Step 'pwd'     { Allow-PasswordSignIn }
        Invoke-Step 'power'   { Set-AlwaysOn }
        Invoke-Step 'session' { Set-SessionKeepAlive }
        Invoke-Step 'ts' {
            $ts = Install-Tailscale
            if (-not $ts) { throw 'Tailscale could not be installed.' }
            Write-Log 'Connecting the private network (a browser page may open - sign in there)...'
            if (-not (Connect-Tailscale -Ts $ts -AuthKey $script:AuthKey -Unattended)) { throw 'Not signed in yet. Finish the browser sign-in and press the button again.' }
        }
        Invoke-Step 'watch' {
            $cfg = Get-Config
            $cfg.KeepRdpOn = (-not $isHome) -and $Chk['rdp'].Checked
            Save-Config $cfg
            Install-Watchdog
        }
        Invoke-Step 'upd'  { Set-UpdateHours ([int]$nudStart.Value) ([int]$nudEnd.Value) }
        Invoke-Step 'lock' {
            Set-Lockout
            $cfg = Get-Config; $cfg.Lockout = $true; Save-Config $cfg
        }
        if ($Chk['auto'].Checked) {
            if ($txtAutoPw.Text) {
                Invoke-Step 'auto' {
                    Write-Log 'Setting up automatic sign-in (downloads Microsoft Autologon)...'
                    Enable-AutoLogin -Password $txtAutoPw.Text -LockAfter $chkAutoLock.Checked
                    $txtAutoPw.Text = ''
                }
            } else { Set-Step 'auto' 'ok' }
        } elseif (Test-AutoLogin) {
            Disable-AutoLogin; Set-Step 'auto' 'skip'; Write-Log 'Automatic sign-in turned off.'
        }

        if (-not $isHome -and $Chk['rdp'].Checked) {
            Wait-UI 1500
            if (-not (Test-RdpListening)) { Write-Log 'Note: Remote Desktop is not listening yet - restarting this laptop usually fixes it.' }
        }
        Update-Details $isHome
        if ($script:StepFailed) { Write-Log 'Problem: some steps failed (red X). Click "Show details" to see why, fix it and press the button again.' }
        else { Write-Log 'Done! This laptop is ready. Next: disable key expiry (yellow box), then open JayRDP on your other laptop.' }
    } catch {
        Write-Log "ERROR: $($_.Exception.Message)"
    } finally { Set-Busy $false }
})

$btnCheck.Add_Click({
    Write-Log 'Checking...'
    $st = Refresh-RemotePage
    if (-not $st) { return }
    $isHome = Test-IsHomeEdition
    $bad = @($st.Keys | Where-Object { -not $st[$_] -and $Chk[$_].Checked -and -not ($isHome -and $_ -eq 'rdp') } | ForEach-Object { $Chk[$_].Text })
    if ($bad.Count -eq 0) {
        $listen = 'yes'; if (-not $isHome -and -not (Test-RdpListening)) { $listen = 'not yet (restart the laptop)' }
        Write-Log "OK - everything you ticked is on. Remote Desktop listening: $listen"
    } else { Write-Log "Problem: not set up yet: $($bad -join ' | '). Press 'Set up everything'." }
})

$btnAddApp.Add_Click({
    $dlg = New-Object Windows.Forms.OpenFileDialog
    $dlg.Title = 'Pick an app to open after a restart'
    $dlg.Filter = 'Apps and shortcuts (*.exe;*.lnk)|*.exe;*.lnk|All files (*.*)|*.*'
    $dlg.InitialDirectory = [Environment]::GetFolderPath('CommonStartMenu')
    if ($dlg.ShowDialog() -eq 'OK') {
        try { $n = Add-StartupApp $dlg.FileName; Update-Apps; Write-Log "Saved: '$n' will open after every sign-in." }
        catch { Write-Log "ERROR: $($_.Exception.Message)" }
    }
})
$btnRemoveApp.Add_Click({
    if ($lbApps.SelectedItem) { $n = "$($lbApps.SelectedItem)"; Remove-StartupApp $n; Update-Apps; Write-Log "Removed '$n' from startup." }
})

$btnKeyExpiry.Add_Click({
    Open-InBrowser 'https://login.tailscale.com/admin/machines'
    Write-Log "In the list, click '...' next to $($env:COMPUTERNAME.ToLower()) > Disable key expiry."
})

$btnGetLink.Add_Click({ Open-InBrowser 'https://healthchecks.io/' })
$btnSavePing.Add_Click({
    $u = $txtPing.Text.Trim()
    if ($u -and $u -notmatch '^https://') { Write-Log 'Problem: the link should start with https://'; return }
    Set-Busy $true
    try {
        $cfg = Get-Config; $cfg.PingUrl = $u; Save-Config $cfg
        if (-not $u) { Write-Log 'Saved: offline alerts turned off.'; return }
        if (-not (Test-Watchdog)) { Write-Log 'Note: the watchdog sends these pings - make sure "Auto-repair" is set up too.' }
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 15 | Out-Null
            Write-Log 'Saved. Test ping sent - healthchecks.io should now show the check as "up".'
        } catch { Write-Log "Problem: saved, but the test ping failed: $($_.Exception.Message)" }
    } finally { Set-Busy $false }
})

$btnGetRustDesk.Add_Click({ Open-InBrowser 'https://rustdesk.com/' })
$btnGetCRD.Add_Click({ Open-InBrowser 'https://remotedesktop.google.com/access' })

$btnHistory.Add_Click({
    Set-Busy $true
    try { $rows = @(Get-LoginHistory) } finally { Set-Busy $false }
    $dlg = New-Object Windows.Forms.Form
    $dlg.Text = 'Who connected to this laptop'; $dlg.StartPosition = 'CenterParent'
    $dlg.ClientSize = New-Object Drawing.Size((D 680), (D 420)); $dlg.Font = $Fonts.Base
    $h = New-Object Windows.Forms.ListView
    $h.View = 'Details'; $h.FullRowSelect = $true; $h.Dock = 'Fill'
    [void]$h.Columns.Add('When', (D 170)); [void]$h.Columns.Add('What', (D 120))
    [void]$h.Columns.Add('User', (D 170)); [void]$h.Columns.Add('From', (D 190))
    foreach ($r in $rows) {
        $it = New-Object Windows.Forms.ListViewItem($r.Time)
        [void]$it.SubItems.Add($r.What); [void]$it.SubItems.Add($r.User); [void]$it.SubItems.Add($r.From)
        [void]$h.Items.Add($it)
    }
    if ($rows.Count -eq 0) { [void]$h.Items.Add((New-Object Windows.Forms.ListViewItem('No sign-ins recorded yet.'))) }
    $dlg.Controls.Add($h)
    [void]$dlg.ShowDialog($form)
})

$btnAuthKey.Add_Click({
    $k = [Microsoft.VisualBasic.Interaction]::InputBox("Optional. Paste a Tailscale auth key (starts with tskey-) to skip the browser sign-in.`r`nCreate one at login.tailscale.com > Settings > Keys.", $AppName, "$script:AuthKey")
    if ($k -match '^tskey-') { $script:AuthKey = $k.Trim(); Write-Log 'Saved: auth key will be used for sign-in (this session only).' }
    elseif ($k) { Write-Log 'Problem: that does not look like an auth key (it should start with tskey-).' }
})

$btnOff.Add_Click({
    $msg = "Turn OFF remote access on this laptop?`r`n`r`nThis turns off Remote Desktop, the watchdog, session keep-alive, update hours, password-guessing protection and automatic sign-in.`r`nTailscale stays installed."
    if ([Windows.Forms.MessageBox]::Show($msg, $AppName, 'YesNo', 'Warning') -ne 'Yes') { return }
    Set-Busy $true
    try {
        Remove-Watchdog
        $cfg = Get-Config; $cfg.KeepRdpOn = $false; $cfg.Lockout = $false; Save-Config $cfg
        Disable-RDP; Remove-SessionKeepAlive; Remove-UpdateHours; Remove-Lockout; Disable-AutoLogin
        Write-Log 'Done. Remote access is turned off on this laptop.'
    } catch { Write-Log "ERROR: $($_.Exception.Message)" }
    finally { Set-Busy $false; [void](Refresh-RemotePage) }
})

# =============================================================== mine logic
function Update-MyState {
    $ts = Get-TSExe
    $st = Get-TSStatus $ts
    if (-not $ts) {
        $lblMyDot.ForeColor = $Theme.Gray; $lblMyState.Text = 'Private network not installed yet'; $btnMySetup.Text = 'Install + sign in'
    } elseif ($st -and $st.BackendState -eq 'Running') {
        $lblMyDot.ForeColor = $Theme.Green; $lblMyState.Text = "Connected   ($(Get-TSIPv4 $ts))`r`nTailscale account: $(Get-TSLogin $st)"; $btnMySetup.Text = 'Reconnect'
    } else {
        $lblMyDot.ForeColor = $Theme.Amber; $lblMyState.Text = 'Not signed in'; $btnMySetup.Text = 'Sign in'
    }
    return $st
}

function Refresh-Devices {
    $lv.Items.Clear()
    $ts = Get-TSExe
    $st = Get-TSStatus $ts
    if (-not ($st -and $st.BackendState -eq 'Running')) { Write-Log 'Set up this laptop first (blue button at the top).'; return }
    $peers = @()
    if ($st.Peer) { foreach ($pp in $st.Peer.PSObject.Properties) { $peers += $pp.Value } }
    $peers = $peers | Sort-Object @{ Expression = { -not $_.Online } }, HostName
    foreach ($p in $peers) {
        $ip = @($p.TailscaleIPs | Where-Object { $_ -notmatch ':' }) | Select-Object -First 1
        $it = New-Object Windows.Forms.ListViewItem("$($p.HostName)")
        $it.UseItemStyleForSubItems = $false
        $it.Tag = "$ip"
        if ($p.Online) {
            $s1 = $it.SubItems.Add("$($Ch.Dot) Online"); $s1.ForeColor = $Theme.Green
            $s2 = $it.SubItems.Add('checking...')
        } else {
            $seen = ''
            try {
                $last = [datetime]$p.LastSeen
                if ($last.Year -lt 2000) { throw 'never' }
                $ago = (Get-Date) - $last
                if ($ago.TotalDays -ge 1) { $seen = "$([int]$ago.TotalDays) d ago" } elseif ($ago.TotalHours -ge 1) { $seen = "$([int]$ago.TotalHours) h ago" } else { $seen = "$([int]$ago.TotalMinutes) min ago" }
            } catch {}
            $s1 = $it.SubItems.Add("$($Ch.Dot) Offline"); $s1.ForeColor = $Theme.Red
            $s2 = $it.SubItems.Add($(if ($seen) { "last seen $seen" } else { '-' })); $s2.ForeColor = $Theme.Gray
            $it.ForeColor = $Theme.Gray
        }
        [void]$it.SubItems.Add("$ip")
        [void]$lv.Items.Add($it)
    }
    if (@($peers).Count -eq 0) {
        Write-Log "Problem: no other laptops on this Tailscale account ($(Get-TSLogin $st)). Sign in to the SAME account on the other laptop, then press Refresh."
        return
    }
    Write-Log "Found $(@($peers).Count) other laptop(s). Checking connection quality..."
    foreach ($it in $lv.Items) {
        if ($it.SubItems[2].Text -eq 'checking...') {
            $kind = Get-ConnectionKind $ts $it.Tag
            $it.SubItems[2].Text = $kind
            if ($kind -like 'Direct*') { $it.SubItems[2].ForeColor = $Theme.Green } elseif ($kind -like 'Relayed*') { $it.SubItems[2].ForeColor = $Theme.Amber } else { $it.SubItems[2].ForeColor = $Theme.Red }
        }
    }
    Write-Log "OK - $($peers.Count) laptop(s) listed. Pick one."
}

function Load-ProfileToUI {
    param([string]$TargetHost, [string]$Name)
    $p = Get-Profile $TargetHost
    $txtHost.Text = $TargetHost
    if ($Name) { $lblTarget.Text = $Name } elseif ($p.Name) { $lblTarget.Text = $p.Name } else { $lblTarget.Text = $TargetHost }
    $txtUser.Text = "$($p.User)"
    $txtPass.Text = ''
    $chkFull.Checked = [bool]$p.Full; $chkMulti.Checked = [bool]$p.Multi; $chkSound.Checked = [bool]$p.Sound
    $chkClip.Checked = [bool]$p.Clip; $chkDrives.Checked = [bool]$p.Drives
    if ($TargetHost -and (Test-SavedPassword $TargetHost)) { $lblSaved.Text = "$($Ch.Ok) Password saved on this laptop - leave the box empty" } else { $lblSaved.Text = '' }
}

function Get-ProfileFromUI {
    $name = $lblTarget.Text
    if ($name -eq 'No laptop selected' -or -not $name) { $name = $txtHost.Text.Trim() }
    return [pscustomobject]@{
        Host = $txtHost.Text.Trim(); Name = $name; User = $txtUser.Text.Trim()
        Full = $chkFull.Checked; Multi = $chkMulti.Checked; Sound = $chkSound.Checked; Clip = $chkClip.Checked; Drives = $chkDrives.Checked
    }
}

function Prepare-Connection {
    $prof = Get-ProfileFromUI
    if (-not $prof.Host) { Write-Log 'Problem: pick a laptop from the list first (or type its IP).'; return $null }
    if (-not $prof.User) { Write-Log 'Problem: type the username for that laptop (shown on the other laptop in JayRDP).'; return $null }
    $pass = $txtPass.Text
    if ($pass) {
        & cmdkey.exe "/generic:TERMSRV/$($prof.Host)" "/user:$($prof.User)" "/pass:$pass" | Out-Null
        if (-not $chkRemember.Checked) {
            Start-Process -FilePath 'cmd.exe' -ArgumentList "/c timeout /t 30 /nobreak >nul & cmdkey /delete:TERMSRV/$($prof.Host)" -WindowStyle Hidden
        }
    }
    Save-Profile $prof
    Set-RdpDefaults $prof
    return $prof
}

function Refresh-MinePage {
    if ($script:Busy) { return }
    Set-Busy $true
    try {
        $st = Update-MyState
        if ($st -and $st.BackendState -eq 'Running') { Refresh-Devices }
        else { Write-Log 'Press the blue button to set up this laptop (installs Tailscale and opens the sign-in page).' }
    } finally { Set-Busy $false }
    $s = Get-UserSettings
    if ($s.Devices.Count -gt 0 -and -not $txtHost.Text) {
        $last = $s.Devices[-1]
        Load-ProfileToUI $last.Host $last.Name
    }
}

$btnMySetup.Add_Click({
    Set-Busy $true
    try {
        $ts = Install-Tailscale
        if (-not $ts) { throw 'Tailscale could not be installed.' }
        Write-Log 'Signing in (a browser page may open - use the SAME account as your other laptop)...'
        if (Connect-Tailscale -Ts $ts -AuthKey $script:AuthKey) { Write-Log 'Connected. Loading your laptops...' }
        else { Write-Log 'Problem: not signed in yet. Finish the browser sign-in, then press the button again.' }
        [void](Update-MyState)
        Refresh-Devices
    } catch { Write-Log "ERROR: $($_.Exception.Message)" }
    finally { Set-Busy $false }
})

$btnRefresh.Add_Click({ Set-Busy $true; try { [void](Update-MyState); Refresh-Devices } finally { Set-Busy $false } })

$lv.Add_SelectedIndexChanged({
    if ($lv.SelectedItems.Count -gt 0) {
        $it = $lv.SelectedItems[0]
        Load-ProfileToUI "$($it.Tag)" $it.Text
    }
})
$lv.Add_DoubleClick({ $btnConnect.PerformClick() })

$btnTest.Add_Click({
    $h = $txtHost.Text.Trim()
    if (-not $h) { Write-Log 'Problem: pick a laptop first.'; return }
    Set-Busy $true
    try {
        Write-Log "Testing $h ..."
        if (Test-RdpPort $h) { Write-Log 'OK - the laptop is reachable. Press Connect.' }
        else { Write-Log 'Problem: not reachable. Is the laptop on and online? Was "Set up everything" done on it? (Windows Home cannot accept Remote Desktop.)' }
    } finally { Set-Busy $false }
})

$btnConnect.Add_Click({
    $conn = Prepare-Connection
    if (-not $conn) { return }
    Start-Process -FilePath 'mstsc.exe' -ArgumentList (Get-MstscArgs $conn)
    Write-Log "Connecting to $($conn.Name)... (first time only: tick 'Don't ask me again' on the certificate warning and press Yes)"
    $txtPass.Text = ''
    if (Test-SavedPassword $conn.Host) { $lblSaved.Text = "$($Ch.Ok) Password saved on this laptop - leave the box empty" }
})

$btnShortcut.Add_Click({
    $conn = Prepare-Connection
    if (-not $conn) { return }
    $desk = [Environment]::GetFolderPath('Desktop')
    $dest = Join-Path $desk ((Get-SafeName $conn.Name) + ' (Remote).lnk')
    $mstsc = Join-Path $env:SystemRoot 'System32\mstsc.exe'
    $sh = New-Object -ComObject WScript.Shell
    $lnk = $sh.CreateShortcut($dest)
    $lnk.TargetPath = $mstsc
    $lnk.Arguments = ((Get-MstscArgs $conn) -join ' ')
    $lnk.IconLocation = "$mstsc,0"
    $lnk.Description = "Connect to $($conn.Name) with Remote Desktop"
    $lnk.Save()
    Write-Log "Saved: desktop shortcut '$([IO.Path]::GetFileName($dest))' - double-click it to connect."
})

# ================================================================== start
$form.Add_Shown({
    Write-Log "$AppName $AppVersion ready."
    $s = Get-UserSettings
    if ($s.Role -eq 'remote' -or $s.Role -eq 'mine') { Show-Page $s.Role } else { Show-Page 'home' }
})

try {
    [void]$form.ShowDialog()
} catch {
    [Windows.Forms.MessageBox]::Show("JayRDP error: $($_.Exception.Message)", $AppName) | Out-Null
}
