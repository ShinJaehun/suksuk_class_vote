#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/school_election_precheck.sh"

http_log_snapshot() {
  local from=$1 to=$2
  record "http_log_since_epoch=$from http_log_until_epoch=$to"
  if [[ -z $APP_CONTAINER ]]; then
    record 'http_log_sample=unavailable'
    return 1
  fi

  # Rails' request summary may have request ID tags. Retain only aggregate numbers.
  if ! timeout 8s docker logs --since "$from" --until "$to" --tail 5000 "$APP_CONTAINER" 2>&1 \
    | LC_ALL=C awk -v limit=5000 '
      /^(\[[^]]*\][[:space:]]*)*Completed [1-5][0-9][0-9] [^[:cntrl:]]* in [0-9]+([.][0-9]+)?ms([[:space:]]|$)/ {
        line = $0
        sub(/^(\[[^]]*\][[:space:]]*)*Completed /, "", line)
        status = substr(line, 1, 3) + 0
        sub(/^.* in /, "", line)
        latency = line + 0
        count[status]++
        requests++
        total_ms += latency
        if (latency > max_ms) max_ms = latency
        if (status >= 500) errors_5xx++
        else if (status >= 400) errors_4xx++
      }
      END {
        printf "http_requests=%d http_4xx=%d http_422=%d http_5xx=%d log_lines=%d\n", requests, errors_4xx, count[422], errors_5xx, NR
        if (requests) printf "http_mean_ms=%.2f http_max_ms=%.2f\n", total_ms / requests, max_ms
        for (status = 100; status < 600; status++) {
          if (count[status]) printf "http_status=%d count=%d\n", status, count[status]
        }
        if (NR >= limit) {
          print "http_log_sample=possibly_truncated"
          exit 1
        }
      }
    ' >> "$REPORT_FILE"; then
    record 'http_log_sample=incomplete'
    return 1
  fi
}

DURATION_SEC=${DURATION_SEC:-7200}
INTERVAL_SEC=${INTERVAL_SEC:-10}
DB_INTERVAL_SEC=${DB_INTERVAL_SEC:-120}
for value in "$DURATION_SEC" "$INTERVAL_SEC" "$DB_INTERVAL_SEC"; do
  [[ $value =~ ^[1-9][0-9]{0,8}$ ]] || fail 'Monitor intervals and duration must be positive integers in seconds.'
done
(( DB_INTERVAL_SEC >= INTERVAL_SEC )) || fail 'DB_INTERVAL_SEC must be at least INTERVAL_SEC.'

start_report monitor
record "duration_sec=$DURATION_SEC interval_sec=$INTERVAL_SEC db_interval_sec=$DB_INTERVAL_SEC"
SECONDS=0
last_log_epoch=$(date +%s)
record "db_sample_at=$(date -Is)"
poll_report monitor_start || fail "Initial monitor check failed. See $REPORT_FILE."
next_db_sample=$DB_INTERVAL_SEC

result=0
while :; do
  host_snapshot || result=1
  container_snapshot || result=1
  http_probe || result=1

  now_epoch=$(date +%s)
  if (( now_epoch > last_log_epoch )); then
    http_log_snapshot "$last_log_epoch" "$now_epoch" || result=1
    last_log_epoch=$now_epoch
  fi

  if (( SECONDS >= next_db_sample )); then
    next_db_sample=$((SECONDS + DB_INTERVAL_SEC))
    record "db_sample_at=$(date -Is)"
    poll_report monitor || result=1
  fi

  remaining=$((DURATION_SEC - SECONDS))
  (( remaining > 0 )) || break
  sleep "$((remaining < INTERVAL_SEC ? remaining : INTERVAL_SEC))"
done
exit "$result"
