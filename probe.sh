#!/usr/bin/env bash
# Discover and validate a working github.com IP, then export GIT_CONFIG_* for the nested checkout.
set -euo pipefail

timeout="${PROBE_TIMEOUT:-5}"
case "$timeout" in ''|*[!0-9]*) timeout=5 ;; esac
[ "$timeout" -ge 1 ] 2>/dev/null || timeout=5
fallback="${PROBE_FALLBACK:-unpinned}"
extra="${EXTRA_CANDIDATES:-}"
excluded="${PROBE_EXCLUDED_IPS:-}"
rounds="${PROBE_ROUNDS:-2}"
case "$rounds" in ''|*[!0-9]*) rounds=2 ;; esac
[ "$rounds" -ge 1 ] 2>/dev/null || rounds=1
[ "$rounds" -gt 3 ] && rounds=3
retry_delay="${PROBE_RETRY_DELAY:-2}"
case "$retry_delay" in ''|*[!0-9]*) retry_delay=2 ;; esac
prev_attempt="${PROBE_ATTEMPT_COUNT:-0}"
case "$prev_attempt" in ''|*[!0-9]*) prev_attempt=0 ;; esac
probe_attempt=$((prev_attempt + 1))
[ "$probe_attempt" -gt 20 ] && probe_attempt=20

# Backoff before re-probing after a failed outer checkout attempt.
if [ "$probe_attempt" -gt 1 ] && [ "$retry_delay" -gt 0 ]; then
  wait=$(( retry_delay * (probe_attempt - 1) ))
  [ "$wait" -gt 10 ] && wait=10
  echo "backoff ${wait}s before probe attempt ${probe_attempt}"
  sleep "$wait"
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fetch() {
  local out="$1"; shift
  curl -sS --connect-timeout 3 -m 4 "$@" -o "$out" 2>/dev/null || true
}

discover_candidates() {
  local w="$1" ecs_list i=0
  mkdir -p "$w"
  ecs_list=(
    "8.8.8.8/24" "8.8.4.4/24" "1.1.1.1/24" "9.9.9.9/24"
    "203.104.0.1/24" "168.126.63.1/24" "202.12.27.1/24" "210.130.1.1/24"
    "185.199.108.1/24" "80.80.80.1/24" "88.198.0.1/24" "195.154.0.1/24"
    "200.160.2.1/24" "190.98.0.1/24" "49.44.0.1/24" "103.21.244.1/24"
    "41.0.0.1/24" "196.25.1.1/24" "61.8.0.1/24" "202.84.0.1/24"
  )
  for ecs in "${ecs_list[@]}"; do
    i=$((i + 1))
    fetch "$w/ali-$i.json" --resolve dns.alidns.com:443:223.5.5.5 -H 'accept: application/dns-json' \
      "https://dns.alidns.com/resolve?name=github.com&type=A&edns_client_subnet=$ecs" &
  done
  fetch "$w/dnspod.json" --resolve doh.pub:443:1.12.12.12 -H 'accept: application/dns-json' \
    'https://doh.pub/dns-query?name=github.com&type=A' &
  fetch "$w/cf.json" --resolve cloudflare-dns.com:443:1.1.1.1 -H 'accept: application/dns-json' \
    'https://cloudflare-dns.com/dns-query?name=github.com&type=A' &
  fetch "$w/hosts.txt" 'https://raw.hellogithub.com/hosts' &
  wait
  {
    for f in "$w"/ali-*.json "$w/dnspod.json" "$w/cf.json"; do
      if [ -f "$f" ]; then
        grep -oE '"data"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' "$f" \
          | grep -oE '[0-9]+(\.[0-9]+){3}' || true
      fi
    done
    if [ -f "$w/hosts.txt" ]; then
      awk '$2 == "github.com" && $1 ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ { print $1 }' "$w/hosts.txt" || true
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
'
}

# One curl HEAD measurement for an IP; results written to <base>.{out,rc}.
start_head_probe() {
  local ip="$1" base="$2"
  (
    set +e
    curl -sS -I -o /dev/null -m "$timeout" --connect-timeout "$timeout" \
      --resolve "github.com:443:$ip" \
      -w '%{http_code} %{time_appconnect} %{time_total}' \
      'https://github.com/' > "$base.out" 2> "$base.err"
    echo $? > "$base.rc"
  ) &
}

# Run one parallel HEAD pass; prints "ip ok total rc status" per input line.
run_head_pass() {
  local outdir="$1" prefix="$2" listfile="$3" pids=() ip idx=0 p
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    idx=$((idx + 1))
    start_head_probe "$ip" "$outdir/${prefix}-${idx}"
    pids+=("$!")
  done < "$listfile"
  for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
  idx=0
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    idx=$((idx + 1))
    local rc out status app total ok=0 total_out=0
    rc=$(tr -d '\r\n' < "$outdir/${prefix}-${idx}.rc" 2>/dev/null || echo 1)
    out=$(tr -d '\r\n' < "$outdir/${prefix}-${idx}.out" 2>/dev/null || true)
    status=""; app=""; total=""
    if [ -n "$out" ]; then read -r status app total <<< "$out" || true; fi
    if [ "$rc" = "0" ]; then
      case "$status" in 2??|3??) ok=1; total_out="${total:-999}" ;; esac
    fi
    printf '%s %s %s %s %s\n' "$ip" "$ok" "$total_out" "$rc" "$status"
  done < "$listfile"
}

write_selected() {
  local ip="$1"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "selected-ip=$ip" >> "$GITHUB_OUTPUT"
  fi
  if [ -n "$ip" ] && [ -n "${GITHUB_ENV:-}" ]; then
    echo "PROBE_EXCLUDED_IPS=${excluded:+$excluded }$ip" >> "$GITHUB_ENV"
  fi
  [ -n "${GITHUB_ENV:-}" ] || return 0
  echo "PROBE_ATTEMPT_COUNT=${probe_attempt}" >> "$GITHUB_ENV"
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

best_ip=""
best_ms=0
for ((round = 1; round <= rounds; round++)); do
  rd="$work/round-$round"
  mkdir -p "$rd"
  echo "probe round ${round}/${rounds}"
  discover_candidates "$rd" > "$rd/candidates.txt" || true
  mapfile -t candidates < "$rd/candidates.txt"
  if [ "${#candidates[@]}" -eq 0 ]; then
    echo "probe round $round found no candidate IPs"
    if [ "$round" -lt "$rounds" ] && [ "$retry_delay" -gt 0 ]; then sleep "$retry_delay"; fi
    continue
  fi
  printf '%s\n' "${candidates[@]}" > "$rd/candidates.list"

  # Pass 1: HEAD all candidates.
  run_head_pass "$rd" "p1" "$rd/candidates.list" > "$rd/pass1.results" || true
  declare -A p1time=()
  : > "$rd/pass1.list"
  while IFS= read -r line; do
    read -r ip ok total rc status <<< "$line" || true
    echo "probe $ip pass1 ok=$ok rc=$rc status=${status:-n/a} total=${total}s"
    if [ "$ok" = "1" ]; then
      printf '%s\n' "$ip" >> "$rd/pass1.list"
      p1time["$ip"]="$total"
    fi
  done < "$rd/pass1.results"

  : > "$rd/responsive"
  if [ -s "$rd/pass1.list" ]; then
    # Pass 2: only candidates that passed pass 1; both must succeed (stability).
    run_head_pass "$rd" "p2" "$rd/pass1.list" > "$rd/pass2.results" || true
    while IFS= read -r line; do
      read -r ip ok total rc status <<< "$line" || true
      echo "probe $ip pass2 ok=$ok rc=$rc status=${status:-n/a} total=${total}s"
      if [ "$ok" = "1" ]; then
        t1="${p1time[$ip]:-999}"
        score=$(awk -v a="$t1" -v b="$total" 'BEGIN { print (a > b ? a : b) }')
        printf '%s %s\n' "$score" "$ip" >> "$rd/responsive"
      fi
    done < "$rd/pass2.results"
  fi

  git_verified_ip=""
  git_verified_ms=""
  if [ -s "$rd/responsive" ]; then
    sort -n "$rd/responsive" | awk '{ print $2 }' > "$rd/gitorder"
    mapfile -t responsive < "$rd/gitorder"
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
            > "$rd/git-$k.out" 2>&1
          grc=$?
          t1=$(date +%s%N)
          echo "$grc $(( (t1 - t0) / 1000000 ))" > "$rd/git-$k.meta"
        ) &
        pids+=("$!")
      done
      for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
      for ((k = s; k < e; k++)); do
        ip="${responsive[$k]}"
        meta=""
        [ -f "$rd/git-$k.meta" ] && meta="$(tr -d '\r\n' < "$rd/git-$k.meta")"
        grc=1; gms=0
        if [ -n "$meta" ]; then read -r grc gms <<< "$meta" || true; fi
        echo "gitcheck ip=$ip rc=${grc:-1} ms=${gms:-0}"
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
  if [ -n "$git_verified_ip" ]; then
    best_ip="$git_verified_ip"
    best_ms="$git_verified_ms"
    break
  fi
  echo "probe round $round found no usable IP"
  if [ "$round" -lt "$rounds" ] && [ "$retry_delay" -gt 0 ]; then sleep "$retry_delay"; fi
done

if [ -n "$best_ip" ]; then
  write_selected "$best_ip"
  echo "::notice::Selected github.com IP $best_ip (git-verified, ${best_ms}ms)"
else
  write_selected ""
  echo "::warning::No candidate IP passed the HTTPS probe and git ls-remote check; leaving git DNS resolution unchanged."
  if [ "$fallback" = "fail" ]; then
    echo "::error::No reachable github.com IP found."
    exit 1
  fi
fi
