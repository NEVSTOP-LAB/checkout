# 探测 github.com 候选 IP，选出 HTTPS 校验通过且耗时最短的一个，
# 通过 GITHUB_ENV 注入 GIT_CONFIG_*，让后续 actions/checkout 的 git 使用该 IP。
# 兼容 Windows PowerShell 5.1（无 pwsh、无 bash 的 self-hosted Windows runner）。
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$timeout = 5
if ($env:PROBE_TIMEOUT -match '^\d+$') {
  $t = [int]$env:PROBE_TIMEOUT
  if ($t -ge 1) { $timeout = $t }
}
$fallback = if ($env:PROBE_FALLBACK) { $env:PROBE_FALLBACK } else { 'unpinned' }

function Set-SelectedIp([string]$Ip) {
  if ($env:GITHUB_OUTPUT) {
    Add-Content -Path $env:GITHUB_OUTPUT -Value "selected-ip=$Ip" -Encoding ASCII
  }
  if ($Ip -and $env:GITHUB_ENV) {
    $count = 0
    if ($env:GIT_CONFIG_COUNT -match '^\d+$') { $count = [int]$env:GIT_CONFIG_COUNT }
    $lines = @(
      "GIT_CONFIG_COUNT=$($count + 1)"
      "GIT_CONFIG_KEY_$count=http.curloptResolve"
      "GIT_CONFIG_VALUE_$count=github.com:443:$Ip"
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
  if ((Test-PublicIPv4 $trimmed) -and -not $seen.ContainsKey($trimmed)) {
    $seen[$trimmed] = $true
    [void]$list.Add($trimmed)
  }
}

$seedFile = Join-Path $scriptDir 'candidates.txt'
if (Test-Path $seedFile) {
  Get-Content -Path $seedFile | ForEach-Object {
    $line = ($_ -replace '#.*$', '').Trim()
    if ($line) { foreach ($token in ($line -split '\s+')) { Add-Candidate $token } }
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

if ($list.Count -eq 0) {
  Set-SelectedIp ''
  Write-Host '::warning::No candidate IPs to probe; leaving git DNS resolution unchanged.'
  if ($fallback -eq 'fail') {
    Write-Host '::error::No candidate IPs to probe.'
    exit 1
  }
  exit 0
}

$jobs = New-Object System.Collections.ArrayList
$i = 0
foreach ($ip in $list) {
  $i++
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

$bestIp = ''
$bestTime = [double]::MaxValue
foreach ($j in $jobs) {
  $status = ''; $app = ''; $total = ''
  $rc = -1
  $text = ''
  try {
    $rc = $j.Process.ExitCode
    $text = $j.OutTask.Result
  } catch { }
  if ($text) {
    $line = $text.Trim()
    if ($line -match '^(\d{3})\s+([0-9.]+)\s+([0-9.]+)$') {
      $status = $Matches[1]; $app = $Matches[2]; $total = $Matches[3]
    }
  }
  Write-Host ("probe {0,-16} rc={1} status={2,-3} tls={3,8}s total={4,8}s" -f $j.Ip, $rc, $status, $app, $total)
  if ($rc -eq 0 -and $status -match '^[23]\d\d$' -and $total) {
    $t = [double]$total
    if ($t -gt 0 -and $t -lt $bestTime) { $bestTime = $t; $bestIp = $j.Ip }
  }
}

if ($bestIp) {
  Set-SelectedIp $bestIp
  Write-Host "::notice::Selected github.com IP $bestIp (total=${bestTime}s)"
} else {
  Set-SelectedIp ''
  Write-Host '::warning::No candidate IP passed the HTTPS probe; leaving git DNS resolution unchanged.'
  if ($fallback -eq 'fail') {
    Write-Host '::error::No reachable github.com IP found.'
    exit 1
  }
}
