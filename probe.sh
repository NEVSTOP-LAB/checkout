#!/usr/bin/env bash
# 探测 github.com 候选 IP，选出 HTTPS 校验通过且耗时最短的一个，
# 通过 GITHUB_ENV 注入 GIT_CONFIG_*，让后续 actions/checkout 的 git 使用该 IP。
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
timeout="${PROBE_TIMEOUT:-5}"
case "$timeout" in ''|*[!0-9]*) timeout=5 ;; esac
if [ "$timeout" -lt 1 ] 2>/dev/null; then timeout=5; fi
fallback="${PROBE_FALLBACK:-unpinned}"
extra="${EXTRA_CANDIDATES:-}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# 候选来源：种子文件 + 额外输入 + 系统解析结果
{
  if [ -f "$script_dir/candidates.txt" ]; then
    awk '!/^[[:space:]]*#/ && NF { gsub(/\r$/, "", $1); print $1 }' "$script_dir/candidates.txt" || true
  fi
  printf '%s' "$extra" | tr ',; \t\r\n' '\n' | sed '/^$/d' || true
  getent ahosts github.com 2>/dev/null | awk '{ print $1 }' || true
} | awk '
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
{ gsub(/\r$/, "", $1); if (is_public($1) && !seen[$1]++) print $1 }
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
    if [ -z "$best_time" ] || awk -v a="$total" -v b="$best_time" 'BEGIN { exit !(a < b) }'; then
      best_ip="$ip"
      best_time="$total"
    fi
  fi
  i=$((i + 1))
done

write_selected() {
  local ip="$1"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "selected-ip=$ip" >> "$GITHUB_OUTPUT"
  fi
  if [ -n "$ip" ] && [ -n "${GITHUB_ENV:-}" ]; then
    local count="${GIT_CONFIG_COUNT:-0}"
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    {
      echo "GIT_CONFIG_COUNT=$((count + 1))"
      echo "GIT_CONFIG_KEY_${count}=http.curloptResolve"
      echo "GIT_CONFIG_VALUE_${count}=github.com:443:${ip}"
    } >> "$GITHUB_ENV"
  fi
}

if [ -n "$best_ip" ]; then
  write_selected "$best_ip"
  echo "::notice::Selected github.com IP $best_ip (total=${best_time}s)"
else
  write_selected ""
  echo "::warning::No candidate IP passed the HTTPS probe; leaving git DNS resolution unchanged."
  if [ "$fallback" = "fail" ]; then
    echo "::error::No reachable github.com IP found."
    exit 1
  fi
fi
