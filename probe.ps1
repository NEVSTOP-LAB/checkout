# Discover and validate a working github.com IP, then export GIT_CONFIG_* for the nested checkout.
# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as ANSI.
$ErrorActionPreference = 'Stop'

function Get-EnvInt([string]$Name, [int]$Default, [int]$Min, [int]$Max) {
  $v = $Default
  $raw = [Environment]::GetEnvironmentVariable($Name)
  if ($raw -match '^\d+$') { $v = [int]$raw }
  if ($v -lt $Min) { $v = $Min }
  if ($Max -gt 0 -and $v -gt $Max) { $v = $Max }
  return $v
}

$timeout = Get-EnvInt 'PROBE_TIMEOUT' 5 1 60
$fallback = if ($env:PROBE_FALLBACK) { $env:PROBE_FALLBACK } else { 'unpinned' }
$rounds = Get-EnvInt 'PROBE_ROUNDS' 2 1 3
$retryDelay = Get-EnvInt 'PROBE_RETRY_DELAY' 2 0 30
$prevAttempt = 0
if ($env:PROBE_ATTEMPT_COUNT -match '^\d+$') { $prevAttempt = [int]$env:PROBE_ATTEMPT_COUNT }
$probeAttempt = $prevAttempt + 1
if ($probeAttempt -gt 20) { $probeAttempt = 20 }

if ($probeAttempt -gt 1 -and $retryDelay -gt 0) {
  $wait = $retryDelay * ($probeAttempt - 1)
  if ($wait -gt 10) { $wait = 10 }
  Write-Host "backoff ${wait}s before probe attempt $probeAttempt"
  Start-Sleep -Seconds $wait
}

function Set-SelectedIp([string]$Ip) {
  if ($env:GITHUB_OUTPUT) {
    Add-Content -Path $env:GITHUB_OUTPUT -Value "selected-ip=$Ip" -Encoding ASCII
  }
  if ($Ip -and $env:GITHUB_ENV) {
    $excluded = if ($env:PROBE_EXCLUDED_IPS) { $env:PROBE_EXCLUDED_IPS } else { '' }
    $newExcluded = if ($excluded) { "$excluded $Ip" } else { $Ip }
    Add-Content -Path $env:GITHUB_ENV -Value "PROBE_EXCLUDED_IPS=$newExcluded" -Encoding ASCII
  }
  if (-not $env:GITHUB_ENV) { return }
  Add-Content -Path $env:GITHUB_ENV -Value "PROBE_ATTEMPT_COUNT=$probeAttempt" -Encoding ASCII
  # Capture the caller-provided GIT_CONFIG_* count once; our entries live after it.
  if ($env:PROBE_GIT_CONFIG_BASE -match '^\d+$') {
    $base = [int]$env:PROBE_GIT_CONFIG_BASE
  } else {
    $base = 0
    if ($env:GIT_CONFIG_COUNT -match '^\d+$') { $base = [int]$env:GIT_CONFIG_COUNT }
    Add-Content -Path $env:GITHUB_ENV -Value "PROBE_GIT_CONFIG_BASE=$base" -Encoding ASCII
  }
  if ($Ip) {
    $lines = @(
      "GIT_CONFIG_COUNT=$($base + 2)"
      "GIT_CONFIG_KEY_$base=http.curloptResolve"
      "GIT_CONFIG_VALUE_$base=github.com:443:$Ip"
      "GIT_CONFIG_KEY_$($base + 1)=http.sslBackend"
      "GIT_CONFIG_VALUE_$($base + 1)=schannel"
    )
    Add-Content -Path $env:GITHUB_ENV -Value $lines -Encoding ASCII
  } else {
    # Keep the schannel override even without a pinned IP (old runner gitconfig may still say openssl).
    $lines = @(
      "GIT_CONFIG_COUNT=$($base + 1)"
      "GIT_CONFIG_KEY_$base=http.sslBackend"
      "GIT_CONFIG_VALUE_$base=schannel"
    )
    Add-Content -Path $env:GITHUB_ENV -Value $lines -Encoding ASCII
  }
}

$curl = $null
$curlCmd = Get-Command curl.exe -ErrorAction SilentlyContinue
if ($curlCmd) { $curl = $curlCmd.Source }
if (-not $curl) {
  $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
  if ($gitCmd) {
    $gitRoot = Split-Path (Split-Path $gitCmd.Source -Parent) -Parent
    foreach ($rel in @('mingw64\bin\curl.exe', 'usr\bin\curl.exe', 'mingw32\bin\curl.exe')) {
      $candidate = Join-Path $gitRoot $rel
      if (Test-Path $candidate) { $curl = $candidate; break }
    }
  }
}
if (-not $curl) {
  $candidate = Join-Path $env:ProgramFiles 'Git\mingw64\bin\curl.exe'
  if (Test-Path $candidate) { $curl = $candidate }
}
if (-not $curl) {
  Set-SelectedIp ''
  Write-Host '::warning::curl.exe not found; leaving git DNS resolution unchanged.'
  if ($fallback -eq 'fail') {
    Write-Host '::error::curl.exe is required for IP probing.'
    exit 1
  }
  exit 0
}

$excludedSet = @{}
if ($env:PROBE_EXCLUDED_IPS) {
  foreach ($token in ($env:PROBE_EXCLUDED_IPS -split '[,\s;]+')) {
    if ($token) { $excludedSet[$token] = $true }
  }
}

$seen = @{}
$list = New-Object System.Collections.ArrayList
function Test-PublicIPv4([string]$Ip) {
  if ($Ip -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') { return $false }
  $a = [int]$Matches[1]; $b = [int]$Matches[2]; $c = [int]$Matches[3]; $d = [int]$Matches[4]
  foreach ($x in @($a, $b, $c, $d)) { if ($x -lt 0 -or $x -gt 255) { return $false } }
  if ($a -eq 0 -or $a -eq 10 -or $a -eq 127 -or $a -ge 224) { return $false }
  if ($a -eq 100 -and $b -ge 64 -and $b -le 127) { return $false }
  if ($a -eq 169 -and $b -eq 254) { return $false }
  if ($a -eq 172 -and $b -ge 16 -and $b -le 31) { return $false }
  if ($a -eq 192 -and $b -eq 168) { return $false }
  if ($a -eq 192 -and $b -eq 0 -and ($c -eq 0 -or $c -eq 2)) { return $false }
  if ($a -eq 198 -and ($b -eq 18 -or $b -eq 19 -or ($b -eq 51 -and $c -eq 100))) { return $false }
  if ($a -eq 203 -and $b -eq 0 -and $c -eq 113) { return $false }
  return $true
}
function Add-Candidate([string]$Ip) {
  $trimmed = $Ip.Trim()
  if ((Test-PublicIPv4 $trimmed) -and -not $excludedSet.ContainsKey($trimmed) -and -not $seen.ContainsKey($trimmed)) {
    $seen[$trimmed] = $true
    [void]$list.Add($trimmed)
  }
}

function Start-CurlCapture([string]$Arguments) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $curl
  $psi.Arguments = $Arguments
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  [void]$proc.Start()
  $outTask = $proc.StandardOutput.ReadToEndAsync()
  $errTask = $proc.StandardError.ReadToEndAsync()
  return [pscustomobject]@{ Process = $proc; OutTask = $outTask; ErrTask = $errTask }
}

function Get-Candidates {
  $script:seen = @{}
  $script:list = New-Object System.Collections.ArrayList
  $ecsList = @('8.8.8.8/24','8.8.4.4/24','1.1.1.1/24','9.9.9.9/24','203.104.0.1/24','168.126.63.1/24','202.12.27.1/24','210.130.1.1/24','185.199.108.1/24','80.80.80.1/24','88.198.0.1/24','195.154.0.1/24','200.160.2.1/24','190.98.0.1/24','49.44.0.1/24','103.21.244.1/24','41.0.0.1/24','196.25.1.1/24','61.8.0.1/24','202.84.0.1/24')
  $discJobs = New-Object System.Collections.ArrayList
  foreach ($ecs in $ecsList) {
    $curlArgs = "-sS --connect-timeout 3 -m 4 --ssl-no-revoke --resolve dns.alidns.com:443:223.5.5.5 -H `"accept: application/dns-json`" `"https://dns.alidns.com/resolve?name=github.com&type=A&edns_client_subnet=$ecs`""
    $job = Start-CurlCapture $curlArgs
    [void]$discJobs.Add([pscustomobject]@{ Kind = 'json'; Process = $job.Process; OutTask = $job.OutTask; ErrTask = $job.ErrTask })
  }
  foreach ($spec in @(
    @{ ResolveHost = 'doh.pub:443:1.12.12.12'; Url = 'https://doh.pub/dns-query?name=github.com&type=A' },
    @{ ResolveHost = 'cloudflare-dns.com:443:1.1.1.1'; Url = 'https://cloudflare-dns.com/dns-query?name=github.com&type=A' }
  )) {
    $curlArgs = "-sS --connect-timeout 3 -m 4 --ssl-no-revoke --resolve $($spec.ResolveHost) -H `"accept: application/dns-json`" `"$($spec.Url)`""
    $job = Start-CurlCapture $curlArgs
    [void]$discJobs.Add([pscustomobject]@{ Kind = 'json'; Process = $job.Process; OutTask = $job.OutTask; ErrTask = $job.ErrTask })
  }
  $job = Start-CurlCapture "-sS --connect-timeout 3 -m 4 --ssl-no-revoke `"https://raw.hellogithub.com/hosts`""
  [void]$discJobs.Add([pscustomobject]@{ Kind = 'hosts'; Process = $job.Process; OutTask = $job.OutTask; ErrTask = $job.ErrTask })

  foreach ($j in $discJobs) {
    if (-not $j.Process.WaitForExit(6000)) {
      try { $j.Process.Kill() } catch { }
    }
    try { $j.Process.WaitForExit() } catch { }
  }
  foreach ($j in $discJobs) {
    $text = ''
    try { $text = $j.OutTask.Result } catch { }
    if (-not $text) { continue }
    if ($j.Kind -eq 'json') {
      try {
        $json = $text | ConvertFrom-Json
        foreach ($ans in @($json.Answer)) {
          if ($ans.type -eq 1 -and $ans.data) { Add-Candidate ([string]$ans.data) }
        }
      } catch { }
    } else {
      foreach ($line in ($text -split "`n")) {
        $parts = $line.Trim() -split '\s+'
        if ($parts.Count -ge 2 -and $parts[1] -eq 'github.com') { Add-Candidate $parts[0] }
      }
    }
  }
  if ($env:EXTRA_CANDIDATES) {
    foreach ($token in ($env:EXTRA_CANDIDATES -split '[,\s;]+')) {
      if ($token) { Add-Candidate $token }
    }
  }
  try {
    foreach ($addr in [System.Net.Dns]::GetHostAddresses('github.com')) {
      if ($addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        Add-Candidate $addr.IPAddressToString
      }
    }
  } catch { }
  return @($list)
}

function Invoke-HeadProbes([string[]]$Ips) {
  $results = New-Object System.Collections.ArrayList
  if ($null -eq $Ips -or $Ips.Count -eq 0) { return $results }
  $jobs = New-Object System.Collections.ArrayList
  foreach ($ip in $Ips) {
    $curlArgs = "-sS -I -o NUL -m $timeout --connect-timeout $timeout --resolve github.com:443:$ip --ssl-no-revoke -w `"%{http_code} %{time_appconnect} %{time_total}`" `"https://github.com/`""
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $curl
    $psi.Arguments = $curlArgs
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    [void]$jobs.Add([pscustomobject]@{ Ip = $ip; Process = $proc; OutTask = $outTask; ErrTask = $errTask })
  }
  foreach ($j in $jobs) {
    if (-not $j.Process.WaitForExit(($timeout + 5) * 1000)) {
      try { $j.Process.Kill() } catch { }
    }
    try { $j.Process.WaitForExit() } catch { }
  }
  foreach ($j in $jobs) {
    $status = ''; $total = ''; $rc = -1; $text = ''
    try {
      $rc = $j.Process.ExitCode
      $text = $j.OutTask.Result
    } catch { }
    if ($text) {
      $line = $text.Trim()
      if ($line -match '^(\d{3})\s+([0-9.]+)\s+([0-9.]+)$') {
        $status = $Matches[1]; $total = $Matches[3]
      }
    }
    $ok = $false
    if ($rc -eq 0 -and $status -match '^[23]\d\d$' -and $total) {
      $t = [double]$total
      if ($t -gt 0) { $ok = $true }
    }
    [void]$results.Add([pscustomobject]@{ Ip = $j.Ip; Ok = $ok; Total = $total; Status = $status; Rc = $rc })
  }
  return $results
}

$gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
$gitExe = if ($gitCmd) { $gitCmd.Source } else { 'git.exe' }
function Start-GitCheck([string]$Ip) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $gitExe
  $psi.Arguments = "-c `"http.curloptResolve=github.com:443:$Ip`" -c http.sslBackend=schannel -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=6 ls-remote https://github.com/NEVSTOP-LAB/checkout.git HEAD"
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  [void]$proc.Start()
  $outTask = $proc.StandardOutput.ReadToEndAsync()
  $errTask = $proc.StandardError.ReadToEndAsync()
  return [pscustomobject]@{ Ip = $Ip; Process = $proc; OutTask = $outTask; ErrTask = $errTask; Watch = $sw }
}

$bestIp = ''
$bestMs = 0
for ($round = 1; $round -le $rounds; $round++) {
  Write-Host "probe round $round/$rounds"
  $candidates = @(Get-Candidates)
  if ($candidates.Count -eq 0) {
    Write-Host "probe round $round found no candidate IPs"
    if ($round -lt $rounds -and $retryDelay -gt 0) { Start-Sleep -Seconds $retryDelay }
    continue
  }
  $pass1 = @(Invoke-HeadProbes $candidates)
  $p1time = @{}
  $pass1Ips = New-Object System.Collections.ArrayList
  foreach ($p in $pass1) {
    $okFlag = if ($p.Ok) { 1 } else { 0 }
    Write-Host ("probe {0,-16} pass1 ok={1} rc={2} status={3,-3} total={4}s" -f $p.Ip, $okFlag, $p.Rc, $p.Status, $p.Total)
    if ($p.Ok) {
      $p1time[$p.Ip] = [double]$p.Total
      [void]$pass1Ips.Add($p.Ip)
    }
  }
  $responsive = New-Object System.Collections.ArrayList
  if ($pass1Ips.Count -gt 0) {
    $pass2 = @(Invoke-HeadProbes @($pass1Ips))
    foreach ($p in $pass2) {
      $okFlag = if ($p.Ok) { 1 } else { 0 }
      Write-Host ("probe {0,-16} pass2 ok={1} rc={2} status={3,-3} total={4}s" -f $p.Ip, $okFlag, $p.Rc, $p.Status, $p.Total)
      if ($p.Ok) {
        $t1 = [double]$p1time[$p.Ip]
        $t2 = [double]$p.Total
        $score = if ($t1 -gt $t2) { $t1 } else { $t2 }
        [void]$responsive.Add([pscustomobject]@{ Ip = $p.Ip; Score = $score })
      }
    }
  }
  $gitIp = ''
  $gitMs = 0
  if ($responsive.Count -gt 0) {
    $ordered = @($responsive | Sort-Object Score)
    for ($s = 0; $s -lt $ordered.Count; $s += 4) {
      $e = [Math]::Min($s + 4, $ordered.Count)
      $checkJobs = New-Object System.Collections.ArrayList
      for ($k = $s; $k -lt $e; $k++) {
        [void]$checkJobs.Add((Start-GitCheck $ordered[$k].Ip))
      }
      foreach ($cj in $checkJobs) {
        if (-not $cj.Process.WaitForExit(8000)) {
          try { $cj.Process.Kill() } catch { }
        }
        try { $cj.Process.WaitForExit() } catch { }
      }
      $batchBest = $null
      foreach ($cj in $checkJobs) {
        $cj.Watch.Stop()
        $ms = [int]$cj.Watch.ElapsedMilliseconds
        $grc = -1
        try { $grc = $cj.Process.ExitCode } catch { }
        $gerr = ''
        try { $gerr = (($cj.ErrTask.Result + ' ' + $cj.OutTask.Result) -replace '\s+', ' ').Trim() } catch { }
        if ($gerr.Length -gt 160) { $gerr = $gerr.Substring(0, 160) }
        Write-Host ("gitcheck ip={0,-16} rc={1} ms={2} err={3}" -f $cj.Ip, $grc, $ms, $gerr)
        if ($grc -eq 0) {
          if (-not $batchBest -or $ms -lt $batchBest.Ms) {
            $batchBest = [pscustomobject]@{ Ip = $cj.Ip; Ms = $ms }
          }
        }
      }
      if ($batchBest) { $gitIp = $batchBest.Ip; $gitMs = $batchBest.Ms; break }
    }
  }
  if ($gitIp) {
    $bestIp = $gitIp
    $bestMs = $gitMs
    break
  }
  Write-Host "probe round $round found no usable IP"
  if ($round -lt $rounds -and $retryDelay -gt 0) { Start-Sleep -Seconds $retryDelay }
}

if ($bestIp) {
  Set-SelectedIp $bestIp
  Write-Host "::notice::Selected github.com IP $bestIp (git-verified, ${bestMs}ms)"
} else {
  Set-SelectedIp ''
  Write-Host '::warning::No candidate IP passed the HTTPS probe and git ls-remote check; leaving git DNS resolution unchanged.'
  if ($fallback -eq 'fail') {
    Write-Host '::error::No reachable github.com IP found.'
    exit 1
  }
}
