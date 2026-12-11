# connect.ps1 - one-time setup on your Windows PC.
#
#   irm https://sshsetup.infowebs.in/connect.ps1 | iex
#
# Installs cloudflared, makes a key on THIS PC, saves an "ssh <server>" shortcut, puts the key
# on the server (asks the password once), checks that key login works, then locks the server down
# with ssh-secure-setup.sh (asks the sudo password once). If key login does not work it stops and
# the server is not changed. Saved as a file it also takes: -Server x -User y -NoLockdown -NoTunnel
# (an IP address as the server always connects directly, without the tunnel)

function Connect-SecureSsh {
  param([string]$Server, [string]$User, [switch]$NoLockdown, [switch]$NoTunnel)
  $ErrorActionPreference = 'Continue'
  $Base = if ($env:SSS_BASE) { $env:SSS_BASE } else { 'https://sshsetup.infowebs.in' }
  function Say($m) { Write-Host "==> $m" -ForegroundColor Cyan }
  function Ok($m)  { Write-Host " ok $m" -ForegroundColor Green }
  function Fail($m) { Write-Host "ERROR: $m" -ForegroundColor Red; throw 'stopped' }

  try {
    if (-not $Server) { $Server = (Read-Host 'Server address (e.g. ssh.example.com)').Trim() }
    if (-not $User)   { $User   = (Read-Host 'Username on the server').Trim() }
    if ($Server -notmatch '^[A-Za-z0-9.-]+$') { Fail "invalid server address: $Server" }
    if ($User -notmatch '^[a-z_][a-z0-9_-]*$') { Fail "invalid username: $User" }
    # an IP address (e.g. 10.10.10.23) is reached directly on the LAN, not through Cloudflare
    if (-not $NoTunnel -and $Server -match '^\d{1,3}(\.\d{1,3}){3}$') {
      $NoTunnel = $true; Ok "$Server is an IP address: connecting directly (no Cloudflare tunnel)"
    }
    if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
      Fail 'OpenSSH client missing: Settings > System > Optional features > Add > OpenSSH Client, then run this again'
    }

    # 1. cloudflared
    $proxy = $null
    if (-not $NoTunnel) {
      $find = {
        $c = Get-Command cloudflared -ErrorAction SilentlyContinue
        if ($c) { return 'cloudflared' }
        foreach ($p in "${env:ProgramFiles(x86)}\cloudflared\cloudflared.exe", "$env:ProgramFiles\cloudflared\cloudflared.exe") {
          if ($p -and (Test-Path $p)) { return "`"$p`"" }
        }
        return $null
      }
      $cf = & $find
      if (-not $cf) {
        Say 'installing cloudflared'
        winget install --id Cloudflare.cloudflared -e --accept-source-agreements --accept-package-agreements | Out-Host
        $cf = & $find
        if (-not $cf) { Fail 'cloudflared did not install. Install it from Cloudflare''s site, open a new window, and run this again' }
      }
      Ok "cloudflared found"
      $proxy = "$cf access ssh --hostname %h"
    }

    # 2. key on this PC
    $sshDir = Join-Path $env:USERPROFILE '.ssh'
    New-Item -ItemType Directory -Force $sshDir | Out-Null
    $key = Join-Path $sshDir ("{0}_{1}_ed25519" -f ($Server -replace '\.', '_'), $User)
    if (Test-Path $key) { Ok "using existing key $key" } else {
      $comment = "$User@$Server from $env:COMPUTERNAME"
      # Start-Process passes the line verbatim, so the empty passphrase survives on PowerShell 5.1 and 7
      $p = Start-Process ssh-keygen -ArgumentList "-q -t ed25519 -N `"`" -C `"$comment`" -f `"$key`"" -NoNewWindow -Wait -PassThru
      if ($p.ExitCode -ne 0 -or -not (Test-Path $key)) { Fail 'ssh-keygen failed' }
      Ok "created key $key"
    }
    icacls $key /inheritance:r | Out-Null
    icacls $key /grant:r "$($env:USERNAME):(R)" | Out-Null

    # 3. shortcut: replace any old block for this host
    $cfg = Join-Path $sshDir 'config'
    $lines = @(); if (Test-Path $cfg) { $lines = @(Get-Content $cfg) }
    $out = New-Object System.Collections.Generic.List[string]; $skip = $false; $had = $false
    foreach ($l in $lines) {
      if ($l -match '^\s*(Host|Match)\s') { $skip = ($l -match ('^\s*Host\s+' + [regex]::Escape($Server) + '\s*$')); if ($skip) { $had = $true } }
      if (-not $skip) { $out.Add($l) }
    }
    if ($had) { Copy-Item $cfg "$cfg.bak-$(Get-Date -Format yyyyMMdd-HHmmss)" }
    $out.Add(''); $out.Add("Host $Server"); $out.Add("    User $User"); $out.Add("    IdentityFile ~/.ssh/$(Split-Path $key -Leaf)"); $out.Add('    IdentitiesOnly yes')
    if ($proxy) { $out.Add("    ProxyCommand $proxy") }
    Set-Content -Encoding ascii -Path $cfg -Value $out
    Ok "shortcut saved: ssh $Server"

    # 4. key on the server
    ssh -o BatchMode=yes -o ConnectTimeout=20 $Server true 2>$null
    if ($LASTEXITCODE -eq 0) { Ok 'key login already works' } else {
      Say "putting the key on $Server (type $User's password; the first time also type yes for the server fingerprint)"
      Get-Content "$key.pub" | ssh -o PreferredAuthentications=password,keyboard-interactive -o ConnectTimeout=20 $Server 'umask 077; mkdir -p ~/.ssh; cat >> ~/.ssh/authorized_keys'
      if ($LASTEXITCODE -ne 0) { Fail "could not log in to $Server with a password (see the message above); the server was NOT changed" }
      ssh -o BatchMode=yes -o ConnectTimeout=20 $Server true 2>$null
      if ($LASTEXITCODE -ne 0) { Fail 'the key was sent but key login still fails; the server was NOT changed' }
      Ok 'key login works'
    }

    # 5. lock the server down
    if (-not $NoLockdown) {
      Say "locking $Server down (type $User's password for sudo)"
      $u = "$Base/ssh-secure-setup.sh"
      $remote = 'f=$(mktemp) && (curl -fsSL ' + $u + ' -o $f || wget -qO $f ' + $u + ') && sudo bash $f -u ' + $User + ' --no-key --fix-conflicts; rc=$?; rm -f $f; exit $rc'
      ssh -t $Server $remote
      if ($LASTEXITCODE -ne 0) { Fail "the server script stopped (see above). Your key login still works: ssh $Server" }
      # 6. check
      ssh -o BatchMode=yes -o ConnectTimeout=20 $Server true 2>$null
      if ($LASTEXITCODE -ne 0) { Fail 'key login failed after lockdown; use your open session or the office LAN to check' }
      $v = (cmd /c "ssh -v -o BatchMode=yes -o PubkeyAuthentication=no -o ConnectTimeout=20 $Server true 2>&1") | Select-String 'Authentications that can continue' | Select-Object -First 1
      $m = if ($v) { ($v.Line -split 'continue: ')[1].Trim() } else { 'unknown' }
      if ($NoTunnel -and $m -match 'publickey' -and $m -match 'password') { Ok 'locked down: keys only from the internet; passwords still allowed on the office LAN (by design)' }
      elseif ($m -eq 'publickey') { Ok 'server now accepts keys only from here (password refused)' } else { Write-Host "  ! server offers: $m (expected publickey only)" -ForegroundColor Yellow }
    }

    Write-Host ''
    Say "Done. Connect with:  ssh $Server"
    Write-Host "   Back up $key somewhere safe (password manager or encrypted USB)."
  } catch {
    if ("$_" -ne 'stopped') { Write-Host "ERROR: $_" -ForegroundColor Red }
  }
}

Connect-SecureSsh @args
