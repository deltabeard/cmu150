# SPDX-License-Identifier: GPL-2.0-only
[CmdletBinding()]
param(
    [string]$Port = 'COM4',
    [int]$Baud = 115200,
    [string]$SerialUser = 'cmu',
    [string]$SerialPassword = '',
    [string]$SshUser = 'cmu',
    [string]$CmuHost = '',
    [int]$SshPort = 36000,
    [string]$KeyPath = (Join-Path $env:USERPROFILE '.ssh\id_rsa_cmu'),
    [switch]$SkipFirewall,
    [switch]$SkipKeyInstall,
    [switch]$NoSshConfig,
    [switch]$SkipSshTest,
    [switch]$NoOpenTerminal
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$remoteSh = Join-Path $scriptDir 'cmu_ssh_remote.sh'

if (-not (Test-Path $remoteSh)) { throw "Missing $remoteSh" }

function Read-SerialAvailable {
    param($Serial, [int]$MaxMs = 400, [int]$MaxBytes = 262144)
    $sb = New-Object System.Text.StringBuilder
    $deadline = [DateTime]::UtcNow.AddMilliseconds($MaxMs)
    $total = 0
    while ([DateTime]::UtcNow -lt $deadline -and $total -lt $MaxBytes -and $Serial.BytesToRead -gt 0) {
        $chunk = $Serial.ReadExisting()
        [void]$sb.Append($chunk)
        $total += $chunk.Length
        Start-Sleep -Milliseconds 10
    }
    return $sb.ToString()
}

function Send-Serial {
    param($Serial, [string]$Text, [int]$ChunkSize = 128, [int]$DelayMs = 8)
    for ($i = 0; $i -lt $Text.Length; $i += $ChunkSize) {
        $n = [Math]::Min($ChunkSize, $Text.Length - $i)
        $Serial.Write($Text.Substring($i, $n))
        Start-Sleep -Milliseconds $DelayMs
    }
}

function Invoke-SerialCommand {
    param($Serial, [string]$Command, [int]$TimeoutMs = 30000, [int]$SendDelayMs = 8)
    $tag = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $begin = "__CMU_BEGIN_${tag}__"
    $end = "__CMU_END_${tag}__"
    $cmd = $Command.Replace("`r", '').TrimEnd("`n").Replace("`n", "`r")
    $payload = "echo $begin`r$cmd`recho $end`r"
    Send-Serial -Serial $Serial -Text $payload -DelayMs $SendDelayMs

    $sb = New-Object System.Text.StringBuilder
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    $found = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($Serial.BytesToRead -gt 0) {
            [void]$sb.Append($Serial.ReadExisting())
            $s = $sb.ToString()
            $ei = $s.IndexOf($end)
            if ($ei -ge 0) {
                $bi = $s.IndexOf($begin)
                if ($bi -ge 0 -and $ei -gt $bi) {
                    $found = $true
                    break
                }
            }
        } else {
            Start-Sleep -Milliseconds 25
        }
    }
    if (-not $found) {
        throw "Serial command timed out after $TimeoutMs ms: $Command"
    }
    $text = $sb.ToString()
    $bi = $text.IndexOf($begin) + $begin.Length
    $ei = $text.IndexOf($end, $bi)
    $body = $text.Substring($bi, $ei - $bi).Replace("`r", '')
    return $body.Trim("`n")
}

function Send-RemoteFile {
    param($Serial, [string]$LocalPath, [string]$RemotePath, [int]$TimeoutMs = 30000)
    $body = [System.IO.File]::ReadAllText($LocalPath).Replace("`r", '').TrimEnd("`n")
    $eof = 'CMU_FILE_EOF'
    if ($body -match "(?m)^$eof$") { throw "File $LocalPath contains heredoc marker $eof" }
    $cmd = "cat > $RemotePath <<'$eof'`n$body`n$eof"
    [void](Invoke-SerialCommand -Serial $Serial -Command $cmd -TimeoutMs $TimeoutMs)
}

function Connect-SerialShell {
    param($Serial, [string]$User, [string]$Password)
    Start-Sleep -Milliseconds 200
    [void](Read-SerialAvailable $Serial)
    $Serial.Write("`r")
    Start-Sleep -Milliseconds 700
    $initial = Read-SerialAvailable $Serial

    if ($initial -match '(?i)login:') {
        Send-Serial -Serial $Serial -Text "$User`r" -ChunkSize 64 -DelayMs 10
        Start-Sleep -Milliseconds 500
        $pwPrompt = Read-SerialAvailable $Serial
        if ($pwPrompt -match '(?i)Password:') {
            if ([string]::IsNullOrEmpty($Password)) {
                throw "Serial console is at a login prompt; pass -SerialPassword (or log in once first)."
            }
            Send-Serial -Serial $Serial -Text "$Password`r" -ChunkSize 64 -DelayMs 10
            Start-Sleep -Milliseconds 900
            [void](Read-SerialAvailable $Serial)
        }
    }

    Send-Serial -Serial $Serial -Text "stty -echo`r" -ChunkSize 64 -DelayMs 10
    Start-Sleep -Milliseconds 300
    [void](Read-SerialAvailable $Serial)

    $probe = Invoke-SerialCommand -Serial $Serial -Command 'echo SHELL_OK' -TimeoutMs 6000
    if ($probe -notmatch 'SHELL_OK') {
        throw "Could not obtain a root shell on $Port (probe output: $probe)"
    }
}

function Update-SshConfig {
    param([string]$TargetHost, [string]$User, [int]$PortNum, [string]$IdentityFile)
    $sshDir = Join-Path $env:USERPROFILE '.ssh'
    if (-not (Test-Path $sshDir)) {
        New-Item -ItemType Directory -Path $sshDir | Out-Null
    }
    $cfgPath = Join-Path $sshDir 'config'
    $text = ''
    if (Test-Path $cfgPath) {
        $text = [System.IO.File]::ReadAllText($cfgPath)
    }
    $start = '# >>> cmu-ssh-setup >>>'
    $end = '# <<< cmu-ssh-setup <<<'
    $pattern = '(?s)' + [regex]::Escape($start) + '.*?' + [regex]::Escape($end) + '\r?\n?'
    $text = [regex]::Replace($text, $pattern, '')

    $keyFwd = $IdentityFile.Replace('\', '/')
    $block = @"
# >>> cmu-ssh-setup >>>
Host cmu cmu-bench
    HostName $TargetHost
    User $User
    Port $PortNum
    IdentityFile $keyFwd
    IdentitiesOnly yes
    PubkeyAcceptedAlgorithms +ssh-rsa
    HostKeyAlgorithms +ssh-rsa
    UserKnownHostsFile ~/.ssh/known_hosts_cmu
    StrictHostKeyChecking accept-new
    ServerAliveInterval 30
    ServerAliveCountMax 4
# <<< cmu-ssh-setup <<<
"@
    if ($text.Length -gt 0 -and -not $text.EndsWith("`n")) { $text += "`n" }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($cfgPath, $text + $block + "`n", $utf8)
}

function Open-CmuTerminal {
    param([string]$TargetHost, [string]$User, [int]$PortNum, [string]$IdentityFile, [bool]$UseAlias)
    if ($UseAlias) {
        Start-Process -FilePath 'cmd.exe' -ArgumentList @('/k', 'ssh cmu')
        Write-Host "Opened terminal: ssh cmu"
        return
    }
    $sshArgs = @(
        '-o', 'HostKeyAlgorithms=+ssh-rsa',
        '-o', 'PubkeyAcceptedAlgorithms=+ssh-rsa',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', "UserKnownHostsFile=$env:USERPROFILE\.ssh\known_hosts_cmu",
        '-i', $IdentityFile,
        '-p', "$PortNum",
        "$User@$TargetHost"
    )
    $quoted = $sshArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
    $sshCmd = 'ssh ' + ($quoted -join ' ')
    Start-Process -FilePath 'cmd.exe' -ArgumentList @('/k', $sshCmd)
    Write-Host "Opened terminal: $sshCmd"
}

function Test-TcpPort {
    param([string]$TargetHost, [int]$TcpPort, [int]$TimeoutMs = 3000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($TargetHost, $TcpPort, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

# 1. Ensure local RSA key exists (the stock sshd requires RSA).
if (-not $SkipKeyInstall) {
    if (-not (Test-Path $KeyPath)) {
        $keyDir = Split-Path -Parent $KeyPath
        if (-not (Test-Path $keyDir)) { New-Item -ItemType Directory -Path $keyDir | Out-Null }
        & ssh-keygen -t rsa -b 3072 -f $KeyPath -N '""' -C 'cmu@bench'
        if ($LASTEXITCODE -ne 0) { throw "ssh-keygen failed" }
    }
    $pubKey = (Get-Content -Raw -LiteralPath "$KeyPath.pub").Trim()
} else {
    $pubKey = ''
}

# 2. Open the serial console and obtain a root shell.
$availablePorts = @([System.IO.Ports.SerialPort]::GetPortNames())
if ($availablePorts -notcontains $Port) {
    $ports = ($availablePorts -join ', ')
    throw "Serial port $Port not found (available: $ports). Reconnect the USB-UART adapter and retry."
}

$serial = New-Object System.IO.Ports.SerialPort
$serial.PortName = $Port
$serial.BaudRate = $Baud
$serial.Parity = [System.IO.Ports.Parity]::None
$serial.DataBits = 8
$serial.StopBits = [System.IO.Ports.StopBits]::One
$serial.ReadTimeout = 200
$serial.WriteTimeout = 1000
$serial.Handshake = [System.IO.Ports.Handshake]::None
$serial.Open()
# DTR is used as a CDC-connection gate by some USB-UART bridges. RTS stays low.
$serial.DtrEnable = $true
$serial.RtsEnable = $false
try {
    Connect-SerialShell -Serial $serial -User $SerialUser -Password $SerialPassword

    # 3. Upload the on-device helper and public key.
    Send-RemoteFile -Serial $serial -LocalPath $remoteSh -RemotePath '/tmp/cmu_ssh_remote.sh'
    if (-not $SkipKeyInstall) {
        $pubTmp = Join-Path $env:TEMP 'cmu_ssh_key.pub'
        [System.IO.File]::WriteAllText($pubTmp, $pubKey + "`n", (New-Object System.Text.UTF8Encoding($false)))
        Send-RemoteFile -Serial $serial -LocalPath $pubTmp -RemotePath '/tmp/cmu_ssh_key.pub'
        Remove-Item -LiteralPath $pubTmp -ErrorAction SilentlyContinue
    }

    # 4. Apply runtime firewall change and install the key.
    $doFw = if ($SkipFirewall) { '0' } else { '1' }
    $doKey = if ($SkipKeyInstall) { '0' } else { '1' }
    $out = Invoke-SerialCommand -Serial $serial -Command "sh /tmp/cmu_ssh_remote.sh $doFw $doKey" -TimeoutMs 150000

    $statusLines = @()
    foreach ($line in ($out -split "`n")) {
        $clean = $line.Replace("`r", '').Trim()
        if ($clean -match '^\[CMU_SSH\]|^(FW_|KEY_|CMU_)') {
            $statusLines += $clean
        }
    }
    $statusLines | ForEach-Object { Write-Host $_ }

    if ($doFw -eq '1' -and ($out -notmatch 'FW_RC=0')) {
        throw "Firewall stop did not report FW_RC=0"
    }
    if ($doKey -eq '1') {
        $keyActive = ($out -match 'KEY_STATUS=already_present') -or ($out -match 'KEY_ACTIVE=(bind_mount|remount)')
        if (-not $keyActive) {
            throw "SSH key was not activated (see output above)"
        }
    }

    # 5. Determine the target host.
    $detectedIp = ''
    foreach ($line in ($out -split "`n")) {
        if ($line -match 'CMU_IFACE=wlan0\s+CMU_IP=([0-9.]+)') { $detectedIp = $Matches[1]; break }
    }
    if (-not $detectedIp) {
        foreach ($line in ($out -split "`n")) {
            if ($line -match 'CMU_IFACE=\S+\s+CMU_IP=([0-9.]+)') { $detectedIp = $Matches[1]; break }
        }
    }
    $targetHost = if ($CmuHost) { $CmuHost } elseif ($detectedIp) { $detectedIp } else { '' }
    if (-not $targetHost) {
        throw "Could not determine CMU IP address; pass -CmuHost explicitly"
    }
    Write-Host "Target: ${targetHost}:$SshPort (user $SshUser)"
} finally {
    $serial.Close()
}

# 6. Update local ssh config.
if (-not $NoSshConfig) {
    Update-SshConfig -TargetHost $targetHost -User $SshUser -PortNum $SshPort -IdentityFile $KeyPath
    Write-Host "Updated $env:USERPROFILE\.ssh\config (Host cmu cmu-bench)"
}

# 7. Test reachability and SSH login.
if (-not $SkipSshTest) {
    $tcpOk = $false
    for ($i = 0; $i -lt 10; $i++) {
        if (Test-TcpPort -TargetHost $targetHost -TcpPort $SshPort -TimeoutMs 2000) {
            $tcpOk = $true
            break
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not $tcpOk) {
        throw "TCP ${targetHost}:$SshPort is not reachable from this host"
    }
    if ($SkipKeyInstall) {
        Write-Host "TCP ${targetHost}:$SshPort reachable (SSH key install skipped)"
    } else {
        $knownHosts = Join-Path $env:USERPROFILE '.ssh\known_hosts_cmu'
        $sshArgs = @(
            '-o', 'BatchMode=yes',
            '-o', 'IdentitiesOnly=yes',
            '-o', 'ConnectTimeout=5',
            '-o', 'HostKeyAlgorithms=+ssh-rsa',
            '-o', 'PubkeyAcceptedAlgorithms=+ssh-rsa',
            '-o', 'StrictHostKeyChecking=accept-new',
            '-o', "UserKnownHostsFile=$knownHosts",
            '-i', $KeyPath,
            '-p', "$SshPort",
            "$SshUser@$targetHost",
            'echo SSH_OK'
        )
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $sshOut = (& ssh @sshArgs 2>&1 | Out-String)
            $sshExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $oldEap
        }
        if ($sshExit -ne 0 -or $sshOut -notmatch 'SSH_OK') {
            throw "SSH login test failed:`n$sshOut"
        }
        Write-Host "SSH login OK."
    }
}

if (-not $NoOpenTerminal) {
    Open-CmuTerminal -TargetHost $targetHost -User $SshUser -PortNum $SshPort -IdentityFile $KeyPath -UseAlias (-not $NoSshConfig)
}
Write-Host "You can also run: ssh cmu"
