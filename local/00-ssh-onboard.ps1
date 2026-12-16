<#
.SYNOPSIS
    Onboards a new or recycled Linux VPS over SSH from Windows (PowerShell 5.1+).

.DESCRIPTION
    Performs an idempotent 5-step SSH onboarding sequence for any new VPS:
      1. Cleans stale known_hosts entries for the target IP (and [IP]:Port if non-22).
      2. Ensures an Ed25519 SSH keypair exists locally (generates one if missing).
      3. Deploys the public key to remote ~/.ssh/authorized_keys (chmod 700/600,
         idempotent grep -qxF, CRLF-safe) if passwordless login is not yet active.
      4. Idempotently appends or updates a clean Host <Alias> block in ~/.ssh/config.
      5. Verifies passwordless `ssh -o BatchMode=yes <Alias>` and prints remote
         OS, kernel, vCPU, RAM/swap, IPv4, and IPv6 summary.

.PARAMETER HostIp
    Target VPS IPv4 or IPv6 address (or hostname).

.PARAMETER Alias
    SSH config Host alias (e.g. tokyo-vps).

.PARAMETER User
    Remote SSH username (default: root).

.PARAMETER Port
    Remote SSH TCP port (default: 22).

.PARAMETER KeyPath
    Path to the local Ed25519 private key (default: $HOME\.ssh\id_ed25519).

.PARAMETER SkipKeyGen
    Fail instead of generating a new Ed25519 keypair when KeyPath does not exist.

.PARAMETER DryRun
    Preview planned actions without modifying known_hosts, keys, remote host, or ~/.ssh/config.

.EXAMPLE
    .\local\00-ssh-onboard.ps1 -HostIp 203.0.113.10 -Alias jp-node

.EXAMPLE
    .\local\00-ssh-onboard.ps1 -HostIp 203.0.113.10 -Alias jp-node -Port 2222 -User debian -DryRun
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$HostIp,

    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9._-]+$')]
    [string]$Alias,

    [ValidateNotNullOrEmpty()]
    [string]$User = 'root',

    [ValidateRange(1, 65535)]
    [int]$Port = 22,

    [ValidateNotNullOrEmpty()]
    [string]$KeyPath = (Join-Path $HOME '.ssh\id_ed25519'),

    [switch]$SkipKeyGen,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Step {
    param([string]$Message)
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Info {
    param([string]$Message)
    Write-Host "    [INFO] $Message" -ForegroundColor Gray
}

function Write-Ok {
    param([string]$Message)
    Write-Host "    [OK]   $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Host "    [WARN] $Message" -ForegroundColor Yellow
}

function Resolve-UserPath {
    param([string]$PathValue)
    $trimmed = $PathValue.Trim()
    if ($trimmed -eq '~') {
        return $HOME
    }
    if ($trimmed.StartsWith('~/') -or $trimmed.StartsWith('~\')) {
        return Join-Path $HOME $trimmed.Substring(2)
    }
    return $trimmed
}

function Write-Utf8NoBomLf {
    param(
        [string]$FilePath,
        [string]$Text
    )
    $normalized = $Text -replace "`r`n", "`n"
    $normalized = $normalized -replace "`r", "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($FilePath, $normalized, $utf8NoBom)
}

function Format-SshConfigPath {
    param([string]$PathValue)
    $posix = $PathValue -replace '\\', '/'
    if ($posix -match '\s') {
        return '"' + $posix + '"'
    }
    return $posix
}

function Invoke-NativeQuiet {
    param(
        [string]$FilePath,
        [string[]]$Arguments
    )
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $FilePath @Arguments 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    $textLines = @()
    if ($null -ne $output) {
        $textLines = @($output | Where-Object { $null -ne $_ } | ForEach-Object { $_.ToString() })
    }
    return [PSCustomObject]@{
        ExitCode = $code
        Output   = ($textLines -join "`n")
    }
}

function Update-SshConfigContent {
    param(
        [string]$ExistingContent,
        [string]$TargetAlias,
        [string[]]$BlockLines
    )

    if ([string]::IsNullOrWhiteSpace($ExistingContent)) {
        return [PSCustomObject]@{
            Action  = 'created'
            Content = ($BlockLines -join "`n") + "`n"
        }
    }

    $normalized = ($ExistingContent -replace "`r`n", "`n") -replace "`r", "`n"
    $lines = [System.Collections.ArrayList]@($normalized -split "`n")
    # Trim single trailing empty element produced by trailing newline
    if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') {
        $lines.RemoveAt($lines.Count - 1)
    }

    $matchStart = -1
    $matchEnd = -1

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*Host\s+(.+)$') {
            $hostSpec = ($Matches[1] -replace '#.*$', '').Trim()
            $tokens = @($hostSpec -split '\s+' | Where-Object { $_ -ne '' })
            if ($tokens.Count -eq 1 -and ($tokens[0] -ieq $TargetAlias)) {
                $matchStart = $i
                $j = $i + 1
                while ($j -lt $lines.Count) {
                    if ($lines[$j] -match '^\s*(Host|Match)\s+') {
                        break
                    }
                    $j++
                }
                # Preserve trailing blank lines and leading comments belonging to the next block
                $k = $j - 1
                while ($k -gt $matchStart -and ($lines[$k] -match '^\s*$' -or $lines[$k] -match '^\s*#')) {
                    $k--
                }
                $matchEnd = $k
                break
            }
        }
    }

    $result = New-Object System.Collections.ArrayList
    if ($matchStart -ge 0) {
        for ($i = 0; $i -lt $matchStart; $i++) {
            [void]$result.Add($lines[$i])
        }
        foreach ($bl in $BlockLines) {
            [void]$result.Add($bl)
        }
        for ($i = $matchEnd + 1; $i -lt $lines.Count; $i++) {
            [void]$result.Add($lines[$i])
        }
        return [PSCustomObject]@{
            Action  = 'updated'
            Content = ($result -join "`n") + "`n"
        }
    }

    foreach ($l in $lines) {
        [void]$result.Add($l)
    }
    if ($result.Count -gt 0 -and $result[$result.Count - 1] -ne '') {
        [void]$result.Add('')
    }
    foreach ($bl in $BlockLines) {
        [void]$result.Add($bl)
    }
    return [PSCustomObject]@{
        Action  = 'appended'
        Content = ($result -join "`n") + "`n"
    }
}

# Normalize inputs
$HostIp = $HostIp.Trim()
if ($HostIp.StartsWith('[') -and $HostIp.EndsWith(']')) {
    $HostIp = $HostIp.Substring(1, $HostIp.Length - 2)
}
$KeyPath = Resolve-UserPath -PathValue $KeyPath
$PubKeyPath = "$KeyPath.pub"
$SshDir = Join-Path $HOME '.ssh'
$KnownHostsPath = Join-Path $SshDir 'known_hosts'
$SshConfigPath = Join-Path $SshDir 'config'

# Check required OpenSSH binaries
$sshCmd = Get-Command 'ssh' -ErrorAction SilentlyContinue
$sshKeygenCmd = Get-Command 'ssh-keygen' -ErrorAction SilentlyContinue
if ($null -eq $sshCmd) {
    throw 'OpenSSH client (ssh) not found in PATH. Enable Windows Optional Feature "OpenSSH Client" first.'
}
if ($null -eq $sshKeygenCmd) {
    throw 'ssh-keygen not found in PATH. Enable Windows Optional Feature "OpenSSH Client" first.'
}

Write-Host "VPS SSH Onboarding: $Alias ($User@${HostIp}:$Port)" -ForegroundColor White
if ($DryRun) {
    Write-Warn 'Running in -DryRun mode: no local files or remote state will be modified.'
}

# Ensure ~/.ssh exists
if (-not (Test-Path -LiteralPath $SshDir)) {
    if ($DryRun) {
        Write-Info "[DRY-RUN] Would create directory: $SshDir"
    }
    else {
        New-Item -ItemType Directory -Path $SshDir -Force | Out-Null
        Write-Info "Created directory: $SshDir"
    }
}

# ---------------------------------------------------------------------------
# Step (a): Remove stale known_hosts entries for recycled VPS IPs
# ---------------------------------------------------------------------------
Write-Step 'Step 1/5: Cleaning stale known_hosts entries'

$targetsToClean = New-Object System.Collections.ArrayList
[void]$targetsToClean.Add($HostIp)
if ($Port -ne 22) {
    [void]$targetsToClean.Add("[$HostIp]:$Port")
}

if (-not (Test-Path -LiteralPath $KnownHostsPath)) {
    Write-Info "No existing $KnownHostsPath file yet; nothing to remove."
}
else {
    foreach ($target in $targetsToClean) {
        if ($DryRun) {
            Write-Info "[DRY-RUN] Would run: ssh-keygen -f `"$KnownHostsPath`" -R `"$target`""
        }
        else {
            $res = Invoke-NativeQuiet -FilePath $sshKeygenCmd.Source -Arguments @('-f', $KnownHostsPath, '-R', $target)
            if ($res.Output -match 'updated') {
                Write-Ok "Removed stale host key for $target"
            }
            else {
                Write-Info "No existing host key entry for $target"
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Step (b): Ensure Ed25519 SSH keypair exists
# ---------------------------------------------------------------------------
Write-Step 'Step 2/5: Ensuring local Ed25519 SSH keypair'

$privExists = Test-Path -LiteralPath $KeyPath
$pubExists = Test-Path -LiteralPath $PubKeyPath

if ($privExists -and $pubExists) {
    Write-Ok "Using existing keypair: $KeyPath"
}
elseif (-not $privExists) {
    if ($SkipKeyGen) {
        if ($DryRun) {
            Write-Warn "[DRY-RUN] Private key '$KeyPath' is missing and -SkipKeyGen is set; a real run would fail."
        }
        else {
            throw "Private key not found at '$KeyPath' and -SkipKeyGen was specified."
        }
    }
    else {
        $keyParent = Split-Path -Parent $KeyPath
        $comment = "$env:USERNAME@$env:COMPUTERNAME"
        if ($DryRun) {
            Write-Info "[DRY-RUN] Would generate Ed25519 keypair at: $KeyPath (comment: $comment)"
        }
        else {
            if (-not [string]::IsNullOrEmpty($keyParent) -and -not (Test-Path -LiteralPath $keyParent)) {
                New-Item -ItemType Directory -Path $keyParent -Force | Out-Null
            }
            Write-Info "Generating new Ed25519 keypair at $KeyPath ..."
            $proc = Start-Process -FilePath $sshKeygenCmd.Source `
                -ArgumentList @('-t', 'ed25519', '-f', "`"$KeyPath`"", '-N', '""', '-C', "`"$comment`"") `
                -NoNewWindow -Wait -PassThru
            if ($proc.ExitCode -ne 0) {
                throw "ssh-keygen failed with exit code $($proc.ExitCode)."
            }
            if (-not (Test-Path -LiteralPath $KeyPath) -or -not (Test-Path -LiteralPath $PubKeyPath)) {
                throw "Expected key files were not created at '$KeyPath' / '$PubKeyPath'."
            }
            Write-Ok "Generated Ed25519 keypair: $KeyPath"
        }
    }
}
else {
    # Private key exists, derive .pub
    if ($DryRun) {
        Write-Info "[DRY-RUN] Private key exists without .pub; would derive $PubKeyPath via ssh-keygen -y"
    }
    else {
        $derive = Invoke-NativeQuiet -FilePath $sshKeygenCmd.Source -Arguments @('-y', '-f', $KeyPath)
        if ($derive.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($derive.Output)) {
            throw "Failed to derive public key from '$KeyPath': $($derive.Output)"
        }
        $derivedLine = ($derive.Output -replace "`r`n?", '').Trim()
        Write-Utf8NoBomLf -FilePath $PubKeyPath -Text ($derivedLine + "`n")
        Write-Ok "Derived missing public key: $PubKeyPath"
    }
}

# ---------------------------------------------------------------------------
# Step (c): Deploy public key to remote ~/.ssh/authorized_keys
# ---------------------------------------------------------------------------
Write-Step 'Step 3/5: Deploying public key to remote authorized_keys'

$remoteTarget = "$User@$HostIp"
if ($DryRun) {
    Write-Info "[DRY-RUN] Would test passwordless auth: ssh -i `"$KeyPath`" -p $Port -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new $remoteTarget true"
    Write-Info "[DRY-RUN] If passwordless auth fails, would prompt for password once and idempotently append $PubKeyPath (CRLF-stripped, chmod 700/600, grep -qxF) to remote ~/.ssh/authorized_keys."
}
else {
    $probeAuth = Invoke-NativeQuiet -FilePath $sshCmd.Source -Arguments @(
        '-i', $KeyPath,
        '-p', "$Port",
        '-o', 'BatchMode=yes',
        '-o', 'ConnectTimeout=8',
        '-o', 'StrictHostKeyChecking=accept-new',
        $remoteTarget,
        'true'
    )

    if ($probeAuth.ExitCode -eq 0) {
        Write-Ok 'Passwordless key login is already active; skipping key deployment.'
    }
    else {
        $pubKeyText = ([System.IO.File]::ReadAllText($PubKeyPath) -replace "`r`n?", '').Trim()
        if ([string]::IsNullOrWhiteSpace($pubKeyText) -or ($pubKeyText -notmatch '^(ssh-|ecdsa-|sk-)')) {
            throw "Public key file '$PubKeyPath' does not contain a valid OpenSSH public key."
        }

        $pubKeyB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pubKeyText))
        $installLines = @(
            'set -e',
            'umask 077',
            'mkdir -p "$HOME/.ssh"',
            'chmod 700 "$HOME/.ssh"',
            'touch "$HOME/.ssh/authorized_keys"',
            'chmod 600 "$HOME/.ssh/authorized_keys"',
            "PUBKEY=`$(printf '%s' '$pubKeyB64' | base64 -d | tr -d '\r\n')",
            'if grep -qxF -- "$PUBKEY" "$HOME/.ssh/authorized_keys"; then',
            '  echo "KEY_ALREADY_PRESENT"',
            'else',
            '  if [ -s "$HOME/.ssh/authorized_keys" ]; then',
            '    nl_count=$(tail -c 1 "$HOME/.ssh/authorized_keys" | wc -l)',
            '    if [ "$nl_count" -eq 0 ]; then',
            '      printf "\n" >> "$HOME/.ssh/authorized_keys"',
            '    fi',
            '  fi',
            '  printf "%s\n" "$PUBKEY" >> "$HOME/.ssh/authorized_keys"',
            '  echo "KEY_ADDED"',
            'fi'
        )
        $installScript = ($installLines -join "`n") + "`n"
        $installScriptB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($installScript))
        $remoteCmd = "echo $installScriptB64 | base64 -d | sh"

        Write-Info "Passwordless login not yet active. Connecting to $remoteTarget (enter VPS password if prompted)..."
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & $sshCmd.Source `
                '-p' "$Port" `
                '-o' 'PubkeyAuthentication=no' `
                '-o' 'ConnectTimeout=15' `
                '-o' 'StrictHostKeyChecking=accept-new' `
                $remoteTarget `
                $remoteCmd
            $deployExit = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $prevEap
        }

        if ($deployExit -ne 0) {
            throw "Remote key deployment failed with exit code $deployExit."
        }
        Write-Ok 'Public key verified/installed in remote ~/.ssh/authorized_keys.'
    }
}

# ---------------------------------------------------------------------------
# Step (d): Idempotently append/update Host block in ~/.ssh/config
# ---------------------------------------------------------------------------
Write-Step "Step 4/5: Updating $SshConfigPath for Host $Alias"

$identityForConfig = Format-SshConfigPath -PathValue $KeyPath
$hostBlock = @(
    "Host $Alias",
    "    HostName $HostIp",
    "    User $User",
    "    Port $Port",
    "    IdentityFile $identityForConfig",
    '    ServerAliveInterval 15',
    '    ServerAliveCountMax 3'
)

$existingConfig = ''
if (Test-Path -LiteralPath $SshConfigPath) {
    $existingConfig = [System.IO.File]::ReadAllText($SshConfigPath)
}

$configUpdate = Update-SshConfigContent -ExistingContent $existingConfig -TargetAlias $Alias -BlockLines $hostBlock

if ($DryRun) {
    $verbMap = @{ created = 'create'; updated = 'update'; appended = 'append' }
    $dryVerb = $verbMap[$configUpdate.Action]
    Write-Info "[DRY-RUN] Would $dryVerb block in ${SshConfigPath}:"
    foreach ($line in $hostBlock) {
        Write-Host "      $line" -ForegroundColor DarkGray
    }
}
else {
    Write-Utf8NoBomLf -FilePath $SshConfigPath -Text $configUpdate.Content
    Write-Ok "SSH config $($configUpdate.Action): Host $Alias -> $User@${HostIp}:$Port"
}

# ---------------------------------------------------------------------------
# Step (e): Verify BatchMode SSH via Alias and print remote host summary
# ---------------------------------------------------------------------------
Write-Step "Step 5/5: Verifying passwordless SSH via alias '$Alias' and gathering system info"

$probeLines = @(
    'HOST_NAME=$(hostname 2>/dev/null)',
    'if [ -z "$HOST_NAME" ]; then HOST_NAME=$(uname -n); fi',
    'OS_NAME="unknown"',
    'if [ -r /etc/os-release ]; then',
    '  OS_NAME=$(awk -F= ''/^PRETTY_NAME=/{gsub(/^"|"$/, "", $2); print $2; exit}'' /etc/os-release)',
    'fi',
    'if [ -z "$OS_NAME" ]; then OS_NAME=$(uname -s); fi',
    'KERNEL="$(uname -r) ($(uname -m))"',
    'if command -v nproc >/dev/null 2>&1; then',
    '  VCPU=$(nproc)',
    'else',
    '  VCPU=$(grep -c ^processor /proc/cpuinfo 2>/dev/null)',
    'fi',
    'RAM_INFO="unknown"',
    'SWAP_INFO="unknown"',
    'if command -v free >/dev/null 2>&1; then',
    '  RAM_INFO=$(free -m | awk ''/^Mem:/{if (NF >= 7) avail=$7; else avail=$4; printf "%s MiB total (%s MiB used, %s MiB avail)", $2, $3, avail}'')',
    '  SWAP_INFO=$(free -m | awk ''/^Swap:/{printf "%s MiB total (%s MiB used)", $2, $3}'')',
    'fi',
    'IPV4="none"',
    'IPV6="none"',
    'if command -v ip >/dev/null 2>&1; then',
    '  IPV4=$(ip -4 -o addr show scope global 2>/dev/null | awk ''{sub(/\/.*/, "", $4); printf "%s%s", sep, $4; sep=", "}'')',
    '  IPV6=$(ip -6 -o addr show scope global 2>/dev/null | awk ''$4 !~ /^fe80:/ {sub(/\/.*/, "", $4); printf "%s%s", sep, $4; sep=", "}'')',
    'fi',
    'if [ -z "$IPV4" ]; then IPV4="none"; fi',
    'if [ -z "$IPV6" ]; then IPV6="none"; fi',
    'printf "HOSTNAME=%s\nOS=%s\nKERNEL=%s\nVCPU=%s\nRAM=%s\nSWAP=%s\nIPV4=%s\nIPV6=%s\n" "$HOST_NAME" "$OS_NAME" "$KERNEL" "$VCPU" "$RAM_INFO" "$SWAP_INFO" "$IPV4" "$IPV6"'
)
$probeScript = ($probeLines -join "`n") + "`n"
$probeScriptB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($probeScript))
$probeCmd = "echo $probeScriptB64 | base64 -d | sh"

if ($DryRun) {
    Write-Info "[DRY-RUN] Would run: ssh -o BatchMode=yes -o ConnectTimeout=10 $Alias <remote-summary-probe>"
    Write-Host ''
    Write-Ok "Dry-run complete. Re-run without -DryRun to execute onboarding for '$Alias'."
    exit 0
}

$verifyRes = Invoke-NativeQuiet -FilePath $sshCmd.Source -Arguments @(
    '-o', 'BatchMode=yes',
    '-o', 'ConnectTimeout=10',
    $Alias,
    $probeCmd
)

if ($verifyRes.ExitCode -ne 0) {
    throw "Verification failed: 'ssh -o BatchMode=yes $Alias' exited with code $($verifyRes.ExitCode).`n$($verifyRes.Output)"
}

Write-Ok "BatchMode SSH login to '$Alias' succeeded!"

$info = @{
    HOSTNAME = 'unknown'
    OS       = 'unknown'
    KERNEL   = 'unknown'
    VCPU     = 'unknown'
    RAM      = 'unknown'
    SWAP     = 'unknown'
    IPV4     = 'none'
    IPV6     = 'none'
}
foreach ($line in ($verifyRes.Output -split "`r?`n")) {
    if ($line -match '^([A-Z0-9_]+)=(.*)$') {
        $info[$Matches[1]] = $Matches[2]
    }
}

Write-Host ''
Write-Host "================ Remote VPS Summary ($Alias) ================" -ForegroundColor Green
Write-Host ("  Hostname : {0}" -f $info['HOSTNAME'])
Write-Host ("  OS       : {0}" -f $info['OS'])
Write-Host ("  Kernel   : {0}" -f $info['KERNEL'])
Write-Host ("  vCPU     : {0}" -f $info['VCPU'])
Write-Host ("  RAM      : {0}" -f $info['RAM'])
Write-Host ("  Swap     : {0}" -f $info['SWAP'])
Write-Host ("  IPv4     : {0}" -f $info['IPV4'])
Write-Host ("  IPv6     : {0}" -f $info['IPV6'])
Write-Host '=============================================================' -ForegroundColor Green
Write-Host ''
Write-Host "Next step: ssh $Alias" -ForegroundColor Cyan
