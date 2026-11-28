#!/usr/bin/env bash
# Auto-rotate watchdog for artex-vpn.
# Two signals, use either or both:
#   health : probe connectivity through the proxy; rotate if the tunnel is dead
#            or the exit IP looks broadly blocked (canary fails).
#   logs   : tail ARTEX's container logs; rotate when 403/429/blocked/timeout
#            lines pile up within a time window.
# Protections: cooldown after each rotate + a hard cap of rotations per hour.
set -euo pipefail

# config (env-overridable) 
COMPOSE_DIR="$(cd "$(dirname "$0")" && pwd)"
ROTATE="$COMPOSE_DIR/rotate.sh"
PROXY="${PROXY:-http://127.0.0.1:8888}"
ARTEX_CONTAINER="${ARTEX_CONTAINER:-artex-artex-1}"
COUNTRY="${COUNTRY:-}"                 # passed to rotate.sh, "" = any

MODE="${MODE:-both}"                   # health | logs | both
INTERVAL="${INTERVAL:-15}"             # seconds between health checks
CANARY_URL="${CANARY_URL:-https://www.google.com/generate_204}"
IP_URL="${IP_URL:-https://api.ipify.org}"

HEALTH_THRESHOLD="${HEALTH_THRESHOLD:-3}"   # consecutive failed health checks -> rotate
LOG_WINDOW="${LOG_WINDOW:-60}"              # seconds; sliding window for log hits
LOG_THRESHOLD="${LOG_THRESHOLD:-5}"         # bad log lines within window -> rotate
LOG_PATTERN="${LOG_PATTERN:-403|429|Forbidden|forbidden|too many requests|Too Many Requests|rate.?limit|blocked|Blocked|captcha|CAPTCHA|timed? ?out}"

COOLDOWN="${COOLDOWN:-90}"             # seconds to wait after a rotate before re-arming
MAX_PER_HOUR="${MAX_PER_HOUR:-8}"      # hard cap; above this the watchdog just warns
# config end

log(){ echo "$(date '+%F %T') [watch] $*"; }

EVENTS_FILE="$(mktemp)"       # epoch secs of matching log lines
ROTATIONS_FILE="$(mktemp)"    # epoch secs of our rotations
LOG_PID=""
cleanup(){ [ -n "$LOG_PID" ] && kill "$LOG_PID" 2>/dev/null || true; rm -f "$EVENTS_FILE" "$ROTATIONS_FILE"; }
trap cleanup EXIT INT TERM

# Baseline: the real, blockable egress IP (host route is untouched by the tunnel).
VPS_IP="$(curl -s --max-time 8 "$IP_URL" || true)"
log "watchdog up. mode=$MODE  proxy=$PROXY  host-IP=${VPS_IP:-unknown}"

# ---- log monitor (background) ----
start_log_monitor(){
  if ! docker inspect "$ARTEX_CONTAINER" >/dev/null 2>&1; then
    log "WARN: container '$ARTEX_CONTAINER' not found -> log mode disabled, health only."
    return 1
  fi
  ( docker logs --tail 0 -f "$ARTEX_CONTAINER" 2>&1 \
      | grep --line-buffered -E "$LOG_PATTERN" \
      | while IFS= read -r _; do date +%s >> "$EVENTS_FILE"; done ) &
  LOG_PID=$!
  log "log monitor attached to $ARTEX_CONTAINER (pattern hits in ${LOG_WINDOW}s >= ${LOG_THRESHOLD} -> rotate)"
  return 0
}

count_recent(){ # file, window_secs -> prints count, prunes old lines
  local f="$1" win="$2" now cutoff
  now="$(date +%s)"; cutoff=$(( now - win ))
  [ -s "$f" ] || { echo 0; return; }
  awk -v c="$cutoff" '$1>=c' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  wc -l < "$f" | tr -d ' '
}

health_fail(){ # 0 = ok, 1 = failed
  # tunnel/proxy reachable at all?
  local ip
  ip="$(curl -s --max-time 8 --proxy "$PROXY" "$IP_URL" || true)"
  if [ -z "$ip" ]; then return 1; fi                # proxy/tunnel down
  if [ -n "$VPS_IP" ] && [ "$ip" = "$VPS_IP" ]; then return 1; fi  # leaking host IP
  # canary: is the exit broadly usable?
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 --proxy "$PROXY" "$CANARY_URL" || echo 000)"
  case "$code" in 2*|3*) return 0;; *) return 1;; esac
}

rotations_last_hour(){ count_recent "$ROTATIONS_FILE" 3600; }

do_rotate(){ # reason
  local n; n="$(rotations_last_hour)"
  if [ "$n" -ge "$MAX_PER_HOUR" ]; then
    log "HOLD: $n rotations in last hour >= cap ($MAX_PER_HOUR). Not rotating. ($1)"
    return 1
  fi
  log "ROTATE triggered: $1"
  if "$ROTATE" "$COUNTRY"; then
    date +%s >> "$ROTATIONS_FILE"
    log "rotate done. cooldown ${COOLDOWN}s."
  else
    log "rotate script reported no working node; will retry on next trigger."
  fi
  : > "$EVENTS_FILE"      # reset log window
  sleep "$COOLDOWN"
}

[ "$MODE" = "health" ] || start_log_monitor || true

hc_fails=0
while true; do
  trigger=""

  if [ "$MODE" != "logs" ]; then
    if health_fail; then
      hc_fails=$(( hc_fails + 1 ))
      log "health check failed ($hc_fails/$HEALTH_THRESHOLD)"
      [ "$hc_fails" -ge "$HEALTH_THRESHOLD" ] && trigger="tunnel dead / exit blocked"
    else
      [ "$hc_fails" -gt 0 ] && log "health recovered"
      hc_fails=0
    fi
  fi

  if [ -z "$trigger" ] && [ "$MODE" != "health" ]; then
    hits="$(count_recent "$EVENTS_FILE" "$LOG_WINDOW")"
    if [ "$hits" -ge "$LOG_THRESHOLD" ]; then
      trigger="$hits block-like log lines in ${LOG_WINDOW}s"
    fi
  fi

  if [ -n "$trigger" ]; then
    do_rotate "$trigger" || true
    hc_fails=0
  fi

  sleep "$INTERVAL"
done
