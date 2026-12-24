# 通过 DoH / 公开 hosts 列表自动发现 github.com 候选 IP，选出 HTTPS 校验通过且最快的一个，
# 通过 GITHUB_ENV 注入 GIT_CONFIG_*，让后续 actions/checkout 的 git 使用该 IP。
# 兼容 Windows PowerShell 5.1（无 pwsh、无 bash 的 self-hosted Windows runner）。
$ErrorActionPreference = 'Stop'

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
    $excluded = if ($env:PROBE_EXCLUDED_IPS) { $env:PROBE_EXCLUDED_IPS } else { '' }
    $newExcluded = if ($excluded) { "$excluded $Ip" } else { $Ip }
    Add-Content -Path $env:GITHUB_ENV -Value "PROBE_EXCLUDED_IPS=$newExcluded" -Encoding ASCII
  }
  if (-not $env:GITHUB_ENV) { return }
  $count = 0
  if ($env:GIT_CONFIG_COUNT -match '^\d+$') { $count = [int]$env:GIT_CONFIG_COUNT }
  $idx = $count
  if ($count -gt 0) {
    $prev = [Environment]::GetEnvironmentVariable("GIT_CONFIG_KEY_$($count - 1)")
    if ($prev -eq 'http.curloptResolve') { $idx = $count - 1 }
  }
  if ($Ip) {
    $lines = @(
      "GIT_CONFIG_COUNT=$($idx + 1)"
      "GIT_CONFIG_KEY_$idx=http.curloptResolve"
      "GIT_CONFIG_VALUE_$idx=github.com:443:$Ip"
    )
    Add-Content -Path $env:GITHUB_ENV -Value $lines -Encoding ASCII
  } elseif ($idx -lt $count) {
    Add-Content -Path $env:GITHUB_ENV -Value "GIT_CONFIG_COUNT=$idx" -Encoding ASCII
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

function Invoke-Discovery([string]$OutFile, [string[]]$CurlArgs) {
  try {
    & $curl -sS --connect-timeout 3 -m 4 --ssl-no-revoke @CurlArgs -o $OutFile 2>$null | Out-Null
  } catch { }
}

$baseTemp = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$work = Join-Path $baseTemp ('checkout-ip-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# 候选自动发现：DoH JSON（固定公共解析器 IP 引导）+ 公开 hosts 列表；失败忽略
$aliFile = Join-Path $work 'ali.json'
$dpFile = Join-Path $work 'dnspod.json'
$cfFile = Join-Path $work 'cf.json'
$hostsFile = Join-Path $work 'hosts.txt'
Invoke-Discovery $aliFile @('--resolve', 'dns.alidns.com:443:223.5.5.5', '-H', 'accept: application/dns-json', 'https://dns.alidns.com/resolve?name=github.com&type=A')
Invoke-Discovery $dpFile @('--resolve', 'doh.pub:443:1.12.12.12', '-H', 'accept: application/dns-json', 'https://doh.pub/dns-query?name=github.com&type=A')
Invoke-Discovery $cfFile @('--resolve', 'cloudflare-dns.com:443:1.1.1.1', '-H', 'accept: application/dns-json', 'https://cloudflare-dns.com/dns-query?name=github.com&type=A')
Invoke-Discovery $hostsFile @('https://raw.hellogithub.com/hosts')

foreach ($jsonFile in @($aliFile, $dpFile, $cfFile)) {
  if (Test-Path $jsonFile) {
    try {
      $json = Get-Content -Path $jsonFile -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
      foreach ($ans in @($json.Answer)) {
        if ($ans.type -eq 1 -and $ans.data) { Add-Candidate ([string]$ans.data) }
      }
    } catch { }
  }
}
if (Test-Path $hostsFile) {
  Get-Content -Path $hostsFile -ErrorAction SilentlyContinue | ForEach-Object {
    $parts = $_ -split '\s+'
    if ($parts.Count -ge 2 -and $parts[1] -eq 'github.com') { Add-Candidate $parts[0] }
  }
}
Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue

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
