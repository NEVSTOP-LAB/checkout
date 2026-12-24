#!/usr/bin/env bash
# 通过 DoH / 公开 hosts 列表自动发现 github.com 候选 IP，选出 HTTPS 校验通过且最快的一个，
# 通过 GITHUB_ENV 注入 GIT_CONFIG_*，让后续 actions/checkout 的 git 使用该 IP。
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
timeout="${PROBE_TIMEOUT:-5}"
case "$timeout" in ''|*[!0-9]*) timeout=5 ;; esac
if [ "$timeout" -lt 1 ] 2>/dev/null; then timeout=5; fi
fallback="${PROBE_FALLBACK:-unpinned}"
extra="${EXTRA_CANDIDATES:-}"
excluded="${PROBE_EXCLUDED_IPS:-}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fetch() {
  local out="$1"; shift
  curl -sS --connect-timeout 3 -m 4 "$@" -o "$out" 2>/dev/null || true
}

# 候选自动发现：DoH JSON（用固定公共解析器 IP 引导，AliDNS 用多地区 ECS 拿不同前端 IP）+ 公开 hosts 列表；失败忽略
ecs_list=(
  "8.8.8.8/24" "8.8.4.4/24" "1.1.1.1/24" "9.9.9.9/24"
  "203.104.0.1/24" "168.126.63.1/24" "202.12.27.1/24" "210.130.1.1/24"
  "185.199.108.1/24" "80.80.80.1/24" "88.198.0.1/24" "195.154.0.1/24"
  "200.160.2.1/24" "190.98.0.1/24" "49.44.0.1/24" "103.21.244.1/24"
  "41.0.0.1/24" "196.25.1.1/24" "61.8.0.1/24" "202.84.0.1/24"
)
i=0
for ecs in "${ecs_list[@]}"; do
  i=$((i + 1))
  fetch "$work/ali-$i.json" --resolve dns.alidns.com:443:223.5.5.5 -H 'accept: application/dns-json' \
    "https://dns.alidns.com/resolve?name=github.com&type=A&edns_client_subnet=$ecs" &
done
fetch "$work/dnspod.json" --resolve doh.pub:443:1.12.12.12 -H 'accept: application/dns-json' \
  'https://doh.pub/dns-query?name=github.com&type=A' &
fetch "$work/cf.json" --resolve cloudflare-dns.com:443:1.1.1.1 -H 'accept: application/dns-json' \
  'https://cloudflare-dns.com/dns-query?name=github.com&type=A' &
fetch "$work/hosts.txt" 'https://raw.hellogithub.com/hosts' &
wait

{
  for f in "$work"/ali-*.json "$work/dnspod.json" "$work/cf.json"; do
    if [ -f "$f" ]; then
      grep -oE '"data"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' "$f" \
        | grep -oE '[0-9]+(\.[0-9]+){3}' || true
    fi
  done
  if [ -f "$work/hosts.txt" ]; then
    awk '$2 == "github.com" && $1 ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ { print $1 }' "$work/hosts.txt" || true
  fi
  printf '%s' "$extra" | tr ',; \t\r\n' '\n' | sed '/^$/d' || true
  getent ahosts github.com 2>/dev/null | awk '{ print $1 }' || true
} | awk -v ex="$excluded" '
BEGIN {
  n = split(ex, a, /[ ,;\t\r\n]+/)
  for (i = 1; i <= n; i++) if (a[i] != "") bad[a[i]] = 1
}
function is_public(ip,  a, i, o1, o2) {
  split(ip, a, ".")
  if (length(a) != 4) return 0
  for (i = 1; i <= 4; i++) {
    if (a[i] !~ /^[0-9]+$/ || a[i] + 0 > 255) return 0
  }
  o1 = a[1] + 0; o2 = a[2] + 0
  if (o1 == 0 || o1 == 10 || o1 == 127 || o1 >= 224) return 0
  if (o1 == 100 && o2 >= 64 && o2 <= 127) return 0
  if (o1 == 169 && o2 == 254) return 0
  if (o1 == 172 && o2 >= 16 && o2 <= 31) return 0
  if (o1 == 192 && o2 == 168) return 0
  if (o1 == 192 && o2 == 0 && (a[3] + 0 == 0 || a[3] + 0 == 2)) return 0
  if (o1 == 198 && (o2 == 18 || o2 == 19 || (o2 == 51 && a[3] + 0 == 100))) return 0
  if (o1 == 203 && o2 == 0 && a[3] + 0 == 113) return 0
  return 1
}
{ gsub(/\r$/, "", $1); if (is_public($1) && !($1 in bad) && !seen[$1]++) print $1 }
' > "$work/candidates.txt" || true

n=0
pids=""
while IFS= read -r ip; do
  [ -n "$ip" ] || continue
  n=$((n + 1))
  printf '%s\n' "$ip" > "$work/$n.ip"
  (
    set +e
    curl -sS -I -o /dev/null -m "$timeout" --connect-timeout "$timeout" \
      --resolve "github.com:443:$ip" \
      -w '%{http_code} %{time_appconnect} %{time_total}' \
      'https://github.com/' > "$work/$n.out" 2> "$work/$n.err"
    echo $? > "$work/$n.rc"
  ) &
  pids="$pids $!"
done < "$work/candidates.txt"

for pid in $pids; do wait "$pid" 2>/dev/null || true; done

best_ip=""
best_time=""
: > "$work/responsive"
i=1
while [ "$i" -le "$n" ]; do
  out=""
  [ -f "$work/$i.out" ] && out="$(tr -d '\r\n' < "$work/$i.out")"
  ip="$(tr -d '\r\n' < "$work/$i.ip")"
  rc="$(tr -d '\r\n' < "$work/$i.rc" 2>/dev/null || echo 1)"
  status=""; app=""; total=""
  if [ -n "$out" ]; then read -r status app total <<< "$out" || true; fi
  ok=0
  if [ "$rc" = "0" ]; then
    case "$status" in 2??|3??) ok=1 ;; esac
  fi
  echo "probe $ip rc=$rc status=${status:-n/a} tls=${app:-n/a}s total=${total:-n/a}s"
  if [ "$ok" -eq 1 ] && [ -n "$total" ]; then
    printf '%s %s\n' "$total" "$ip" >> "$work/responsive"
  fi
  i=$((i + 1))
done

# 用真实 git 协议验证候选（分批并发；curl 通不代表 git 通道稳定）
git_verified_ip=""
git_verified_ms=""
mapfile -t responsive < <(sort -n "$work/responsive" | awk '{ print $2 }')
if [ "${#responsive[@]}" -gt 0 ]; then
  for ((s = 0; s < ${#responsive[@]}; s += 4)); do
    e=$((s + 4))
    [ "$e" -gt "${#responsive[@]}" ] && e=${#responsive[@]}
    pids=()
    for ((k = s; k < e; k++)); do
      ip="${responsive[$k]}"
      (
        set +e
        t0=$(date +%s%N)
        GIT_TERMINAL_PROMPT=0 timeout 8 git \
          -c "http.curloptResolve=github.com:443:$ip" \
          -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=6 \
          ls-remote https://github.com/NEVSTOP-LAB/checkout.git HEAD \
          > "$work/git-$k.out" 2>&1
        grc=$?
        t1=$(date +%s%N)
        echo "$grc $(( (t1 - t0) / 1000000 ))" > "$work/git-$k.meta"
      ) &
      pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    for ((k = s; k < e; k++)); do
      ip="${responsive[$k]}"
      meta=""
      [ -f "$work/git-$k.meta" ] && meta="$(tr -d '\r\n' < "$work/git-$k.meta")"
      grc=1; gms=0
      if [ -n "$meta" ]; then read -r grc gms <<< "$meta" || true; fi
      gerr=""
      [ -f "$work/git-$k.out" ] && gerr="$(tr '\r\n' '  ' < "$work/git-$k.out" | cut -c 1-160)"
      echo "gitcheck ip=$ip rc=${grc:-1} ms=${gms:-0} err=${gerr}"
      if [ "${grc:-1}" = "0" ] && [ -n "${gms:-}" ]; then
        if [ -z "$git_verified_ms" ] || [ "$gms" -lt "$git_verified_ms" ]; then
          git_verified_ip="$ip"
          git_verified_ms="$gms"
        fi
      fi
    done
    if [ -n "$git_verified_ip" ]; then break; fi
  done
fi
best_ip="$git_verified_ip"

write_selected() {
  local ip="$1"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "selected-ip=$ip" >> "$GITHUB_OUTPUT"
  fi
  if [ -n "$ip" ] && [ -n "${GITHUB_ENV:-}" ]; then
    echo "PROBE_EXCLUDED_IPS=${excluded:+$excluded }$ip" >> "$GITHUB_ENV"
  fi
  [ -n "${GITHUB_ENV:-}" ] || return 0
  local base="${PROBE_GIT_CONFIG_BASE:-}"
  case "$base" in ''|*[!0-9]*) base="" ;; esac
  if [ -z "$base" ]; then
    base="${GIT_CONFIG_COUNT:-0}"
    case "$base" in ''|*[!0-9]*) base=0 ;; esac
    echo "PROBE_GIT_CONFIG_BASE=$base" >> "$GITHUB_ENV"
  fi
  if [ -n "$ip" ]; then
    {
      echo "GIT_CONFIG_COUNT=$((base + 1))"
      echo "GIT_CONFIG_KEY_${base}=http.curloptResolve"
      echo "GIT_CONFIG_VALUE_${base}=github.com:443:${ip}"
    } >> "$GITHUB_ENV"
  else
    {
      echo "GIT_CONFIG_COUNT=${base}"
      echo "GIT_CONFIG_KEY_${base}="
      echo "GIT_CONFIG_VALUE_${base}="
    } >> "$GITHUB_ENV"
  fi
}

if [ -n "$best_ip" ]; then
  write_selected "$best_ip"
  echo "::notice::Selected github.com IP $best_ip (git-verified, ${git_verified_ms}ms)"
else
  write_selected ""
  echo "::warning::No candidate IP passed the HTTPS probe and git ls-remote check; leaving git DNS resolution unchanged."
  if [ "$fallback" = "fail" ]; then
    echo "::error::No reachable github.com IP found."
    exit 1
  fi
fi
