#!/usr/bin/env bash
# Keep-alive check for the free test server (Render + Supabase), run by .github/workflows/keepalive.yml.
#
# 1. Calls the portal's /api/health, which wakes Render and runs `select 1` on Supabase.
# 2. If that does not reach the database (Render refused to wake, or the portal is down) and the secret
#    KEEPALIVE_DATABASE_URL is set, runs `select 1` on Supabase directly, so the database stays active.
# 3. Each run that reached the database is recorded (an artifact, uploaded by the workflow). When a run
#    cannot reach it, the age of the newest record decides: under STALE_AFTER_HOURS it is a warning, over
#    it the run fails, so GitHub e-mails days before Supabase pauses the project (after 7 days idle).
#
# Exit 0 means the portal is healthy, or only Render's free-plan limit got in the way and the database is
# not at risk. Exit 1 means someone should look; the message says what failed.
#
# Run it locally:  HEALTH_URL=https://nsk-tech-portal.onrender.com/api/health bash .github/scripts/keepalive.sh
# (Needs curl and jq; psql for the direct ping; gh, signed in, for the age of the last record.)
set -uo pipefail

HEALTH_URL=${HEALTH_URL:?HEALTH_URL is required}
DATABASE_URL=${DATABASE_URL:-}
RETRY_WAITS=${RETRY_WAITS:-"20 40 60 90"} # seconds to wait before each retry of the health check
DEADLINE_SECONDS=${DEADLINE_SECONDS:-420} # no retry starts after this many seconds
REQUEST_TIMEOUT=${REQUEST_TIMEOUT:-90}    # a cold Render start takes about a minute
DB_WAIT=${DB_WAIT:-20}                    # seconds before the one retry of the direct database ping
STALE_AFTER_HOURS=${STALE_AFTER_HOURS:-72}
PAUSE_AFTER_DAYS=${PAUSE_AFTER_DAYS:-7}
ARTIFACT_NAME=${ARTIFACT_NAME:-keepalive-db-active}
REPO=${GITHUB_REPOSITORY:-}
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}
OUTPUT=${GITHUB_OUTPUT:-/dev/null}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

now=$(date -u +%s)
iso() { jq -nr --argjson s "$1" '$s | todate'; }
age() { # seconds -> "2 d 5 h", "3 h 10 min", "4 min"
  local s=$1
  if [ "$s" -ge 86400 ]; then echo "$((s / 86400)) d $((s % 86400 / 3600)) h"
  elif [ "$s" -ge 3600 ]; then echo "$((s / 3600)) h $((s % 3600 / 60)) min"
  else echo "$((s / 60)) min"; fi
}
header() { grep -i "^$1:" "$work/headers" 2>/dev/null | tail -n 1 | cut -d: -f2- | tr -d '\r' | sed 's/^ *//'; }
show() { local v; v=$(header "$1"); echo "${v:--}"; }
oneline() { tr -s '\r\n\t' '   ' | cut -c "1-${1:-200}" | sed 's/ *$//'; }

# ---- 1. The portal ---------------------------------------------------------------------------------
waits=($RETRY_WAITS)
attempts=0
status=000
seconds=0
started=$SECONDS
while :; do
  attempts=$((attempts + 1))
  : >"$work/headers"
  : >"$work/body"
  out=$(curl --silent --show-error --output "$work/body" --dump-header "$work/headers" \
             --write-out '%{http_code} %{time_total}' --max-time "$REQUEST_TIMEOUT" \
             --user-agent "keepalive-check (GitHub Actions)" "$HEALTH_URL" 2>"$work/curl_err") || true
  status=${out%% *}
  seconds=$(printf '%.1f' "${out##* }" 2>/dev/null || echo "${out##* }")
  if [ "$status" = 200 ] && jq -e '.status == "ok"' "$work/body" >/dev/null 2>&1; then
    echo "Attempt $attempts: healthy (HTTP 200 in ${seconds}s)."
    break
  fi

  retry_after=$(header retry-after)
  detail="server: $(show server), x-render-routing: $(show x-render-routing)"
  [ -n "$retry_after" ] && detail="$detail, retry-after: $retry_after"
  echo "Attempt $attempts: HTTP $status in ${seconds}s ($detail)"
  if [ -s "$work/curl_err" ]; then echo "  curl: $(oneline <"$work/curl_err")"; fi
  if [ -s "$work/body" ]; then echo "  body: $(oneline <"$work/body")"; fi

  case $status in 000 | 429 | 5??) ;; *) break ;; esac # anything else will not fix itself by waiting
  [ "$attempts" -gt "${#waits[@]}" ] && break
  delay=${waits[$((attempts - 1))]}
  case $retry_after in '' | *[!0-9]*) ;; *) [ "$retry_after" -gt "$delay" ] && delay=$((retry_after > 120 ? 120 : retry_after)) ;; esac
  [ $((SECONDS - started + delay)) -gt "$DEADLINE_SECONDS" ] && break
  sleep "$delay"
done

if [ "$status" = 200 ] && jq -e '.status == "ok"' "$work/body" >/dev/null 2>&1; then portal=healthy
elif [ "$status" = 429 ]; then portal=rate_limited # /api/health never answers 429 itself: this is Render
elif [ "$status" = 503 ] && jq -e '.status == "database unavailable"' "$work/body" >/dev/null 2>&1; then portal=db_down
else portal=down; fi

# ---- 2. The database, directly, when the portal did not reach it -----------------------------------
direct=not_needed
direct_error=""
if [ "$portal" != healthy ]; then
  if [ -z "$DATABASE_URL" ]; then
    direct=not_configured
  else
    for try in 1 2; do
      if PGCONNECT_TIMEOUT=20 psql "$DATABASE_URL" -XAtq -c 'select 1' >/dev/null 2>"$work/psql_err"; then
        direct=ok
        break
      fi
      direct=failed
      direct_error=$(oneline 300 <"$work/psql_err")
      echo "Direct database ping $try failed: $direct_error"
      [ "$try" = 1 ] && sleep "$DB_WAIT"
    done
    [ "$direct" = ok ] && echo "Direct database ping: ok."
  fi
fi

# ---- 3. When the database was last reached ----------------------------------------------------------
db_active=false
if [ "$portal" = healthy ] || [ "$direct" = ok ]; then db_active=true; fi
echo "db_active=$db_active" >>"$OUTPUT"
if [ "$db_active" = true ] && [ -n "${RUNNER_TEMP:-}" ]; then iso "$now" >"$RUNNER_TEMP/$ARTIFACT_NAME.txt"; fi

last_epoch=""
lookup=ok
if [ "$db_active" = true ]; then
  last_epoch=$now
elif [ -n "$REPO" ] && command -v gh >/dev/null; then
  if last_iso=$(gh api --paginate "repos/$REPO/actions/artifacts?name=$ARTIFACT_NAME&per_page=100" \
                  -q '.artifacts[] | select(.expired | not) | .created_at' 2>"$work/gh_err" | sort | tail -n 1); then
    [ -n "$last_iso" ] && last_epoch=$(jq -nr --arg t "$last_iso" '$t | fromdateiso8601')
  else
    lookup=failed
    echo "Could not look up the last database activity: $(oneline <"$work/gh_err")"
  fi
else
  lookup=failed
fi

stale=false
if [ "$lookup" = ok ]; then
  if [ -z "$last_epoch" ]; then
    stale=true
    last_text="none recorded in the last 14 days"
  else
    idle=$((now - last_epoch))
    [ "$idle" -ge $((STALE_AFTER_HOURS * 3600)) ] && stale=true
    left=$((last_epoch + PAUSE_AFTER_DAYS * 86400 - now))
    if [ "$idle" -lt 60 ]; then last_text="now"; else last_text="$(age "$idle") ago ($(iso "$last_epoch"))"; fi
    if [ "$left" -gt 0 ]; then pause_text="in about $(age "$left") if nothing reaches it"
    else pause_text="probably already paused"; fi
  fi
else
  last_text="unknown (lookup failed)"
fi

# ---- Verdict ------------------------------------------------------------------------------------------
fix_render="Render's free plan sometimes refuses to wake the sleeping service (HTTP 429)."
fix_secret="Add the KEEPALIVE_DATABASE_URL secret (see README, Keep-alive) so runs reach Supabase even when Render refuses."
case "$portal/$direct" in
  healthy/*)
    level=ok; message="Portal and database are healthy." ;;
  rate_limited/ok)
    level=warning; message="$fix_render The database was kept active directly; nothing to do." ;;
  rate_limited/failed)
    level=error; message="$fix_render The direct database ping failed too ($direct_error). Check the Supabase dashboard: the project may be paused, or the secret is out of date." ;;
  rate_limited/not_configured)
    if [ "$stale" = true ]; then
      level=error; message="$fix_render No run has reached the database for over ${STALE_AFTER_HOURS} hours (last activity: $last_text). Supabase pauses a free project after $PAUSE_AFTER_DAYS idle days. Open the portal in a browser or re-run this workflow now. $fix_secret"
    elif [ "$lookup" = failed ]; then
      level=warning; message="$fix_render The time of the last database activity could not be checked, so this run cannot tell whether Supabase is at risk; the next run will check again. $fix_secret"
    else
      level=warning; message="$fix_render Last database activity: $last_text, so Supabase is not at risk yet (runs start failing after ${STALE_AFTER_HOURS} h without it). $fix_secret"
    fi ;;
  db_down/ok)
    level=error; message="The portal is up but cannot reach its database (HTTP 503), while Supabase itself answers. Check DATABASE_URL on Render and the Render logs." ;;
  db_down/failed)
    level=error; message="The portal is up but its database is unavailable (HTTP 503), and Supabase does not answer directly either ($direct_error). Check the Supabase dashboard (paused project or outage)." ;;
  db_down/*)
    level=error; message="The portal is up but its database is unavailable (HTTP 503). Check the Supabase dashboard (paused project or outage) and the Render logs." ;;
  *)
    if [ "$status" = 000 ]; then
      level=error; message="The portal could not be reached after $attempts attempt(s) ($(oneline 150 <"$work/curl_err")). Check the Render dashboard and logs."
    else
      level=error; message="The portal answered HTTP $status after $attempts attempt(s). Check the Render dashboard and logs."
      [ -s "$work/body" ] && message="$message Reply: \"$(oneline 150 <"$work/body")\"."
    fi
    [ "$direct" = ok ] && message="$message The database itself is fine (direct ping ok)." ;;
esac

case $level in
  warning) echo "::warning title=Keep-alive::$message" ;;
  error) echo "::error title=Keep-alive::$message" ;;
  *) echo "$message" ;;
esac

case $portal in
  healthy) portal_text="✅ healthy (HTTP 200, ${seconds}s, attempt $attempts)" ;;
  rate_limited) portal_text="⚠️ Render refused to wake it (HTTP 429, $attempts attempts)" ;;
  db_down) portal_text="❌ up, database unavailable (HTTP 503)" ;;
  *) if [ "$status" = 000 ]; then portal_text="❌ unreachable ($attempts attempts)"; else portal_text="❌ HTTP $status after $attempts attempt(s)"; fi ;;
esac
case $direct in
  not_needed) direct_text="not needed (reached through the portal)" ;;
  not_configured) direct_text="not set up (no KEEPALIVE_DATABASE_URL secret)" ;;
  ok) direct_text="✅ ok" ;;
  failed) direct_text="❌ failed" ;;
esac
case $level in ok) icon="✅" ;; warning) icon="⚠️" ;; *) icon="❌" ;; esac
{
  echo "### $icon Keep-alive"
  echo
  echo "$message"
  echo
  echo "| | |"
  echo "|---|---|"
  echo "| Portal | $portal_text |"
  echo "| Direct database ping | $direct_text |"
  echo "| Last database activity | $last_text |"
  [ -n "${pause_text:-}" ] && [ "$db_active" = false ] && echo "| Supabase pauses | $pause_text |"
} >>"$SUMMARY"

[ "$level" = error ] && exit 1
exit 0
