#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="${HOME}/.claude/scripts"
INSTALLED_SCRIPT="${INSTALL_DIR}/statusline.sh"
UPDATE_MARKER="${INSTALL_DIR}/.statusline-last-update"
REPO_URL="https://raw.githubusercontent.com/gordonbeeming/claude-statusline/main/statusline.sh"
# The subagent statusline ships from the same repo and rides this script's
# once-a-day update so it never goes stale after install, without paying its own
# network cost (it runs on every agent-panel tick and must stay fast).
SUBAGENT_INSTALLED="${INSTALL_DIR}/subagent-statusline.sh"
SUBAGENT_REPO_URL="https://raw.githubusercontent.com/gordonbeeming/claude-statusline/main/subagent-statusline.sh"

# ANSI colors
RED='\033[31m'
YELLOW='\033[33m'
GREEN='\033[32m'
DIM='\033[2m'
RESET='\033[0m'

# Every Claude Code session re-renders on each update, and with a dozen or more
# sessions open the renders overlap. So the hot path avoids forking wherever
# bash can do the work itself: helpers return through REPLY instead of `$(…)`,
# files are read with `read` instead of `sed`/`cat`, and anything slow (the
# transcript scan, the FX fetch) runs in a locked background job so a render
# never waits on it. macOS still ships bash 3.2, so none of the bash 4+
# shortcuts ($EPOCHSECONDS, ${x,,}, printf '%(…)T') are available.

# One `date` call per render supplies both the epoch and the local day.
now_and_day=$(date '+%s %Y-%m-%d')
now=${now_and_day%% *}
today_local=${now_and_day#* }

# --- Background-job lock ---
# mkdir is atomic, so the session that creates the directory owns the job and
# every other session skips it. The `since` file inside holds the start time
# and an owner token. The time lets a lock left by a killed job (or one whose
# job stalled through a long sleep) be taken over once it is older than
# max_age; the token lets a job check, before it publishes or releases, that
# nobody took the lock over in the meantime. Takeover goes through a second
# mkdir so only one session can replace a given stale lock.
lock_token=""
acquire_lock() {
  local dir=$1 max_age=$2 held_since="" held_token="" again_since="" again_token=""
  lock_token="${now}.$$.${RANDOM}"
  [[ -d "$INSTALL_DIR" ]] || mkdir -p "$INSTALL_DIR" 2>/dev/null || return 1
  if mkdir "$dir" 2>/dev/null; then
    printf '%s %s\n' "$now" "$lock_token" > "${dir}/since" 2>/dev/null || true
    return 0
  fi
  { read -r held_since held_token < "${dir}/since"; } 2>/dev/null || held_since=""
  if [[ ! "$held_since" =~ ^[0-9]+$ ]]; then
    # The holder may be between its mkdir and writing `since`. Only the
    # directory's own age can tell that apart from a holder that died there.
    [[ -n "$(find "$dir" -maxdepth 0 -mmin +$(( max_age / 60 + 1 )) 2>/dev/null)" ]] || return 1
  elif (( now - held_since <= max_age )); then
    return 1
  fi
  if ! mkdir "${dir}.takeover" 2>/dev/null; then
    # Another session is replacing the lock right now. A takeover dir that
    # outlived its few milliseconds belongs to a process that died mid-way;
    # clear it so the next render can try again.
    if [[ -n "$(find "${dir}.takeover" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
      rmdir "${dir}.takeover" 2>/dev/null || true
    fi
    return 1
  fi
  # Only replace the lock if it is still the stale one read above; if another
  # session already replaced it, that one is live.
  { read -r again_since again_token < "${dir}/since"; } 2>/dev/null || again_since=""
  if [[ "$again_since" != "$held_since" || "$again_token" != "$held_token" ]]; then
    rmdir "${dir}.takeover" 2>/dev/null || true
    return 1
  fi
  rm -rf "$dir" 2>/dev/null || true
  if ! mkdir "$dir" 2>/dev/null; then
    rmdir "${dir}.takeover" 2>/dev/null || true
    return 1
  fi
  printf '%s %s\n' "$now" "$lock_token" > "${dir}/since" 2>/dev/null || true
  rmdir "${dir}.takeover" 2>/dev/null || true
  return 0
}

# True while the lock still carries this job's token.
lock_owned() {
  local dir=$1 token=$2 held_since="" held_token=""
  { read -r held_since held_token < "${dir}/since"; } 2>/dev/null || return 1
  [[ -n "$token" && "$held_token" == "$token" ]]
}

# Release goes through the same `.takeover` guard as a takeover, so the
# ownership check and the removal happen together: a job whose lock expired
# while it ran can't delete the replacement, and a takeover that has already
# checked the lock can't have it released and re-acquired underneath it.
# Releases run in the background job, so waiting briefly for the guard costs
# no render anything; if it never frees up, the lock simply expires.
guard_enter() {
  local tries=0
  until mkdir "${1}.takeover" 2>/dev/null; do
    tries=$(( tries + 1 ))
    (( tries >= 20 )) && return 1
    sleep 0.1 2>/dev/null || sleep 1
  done
  return 0
}

guard_exit() {
  rmdir "${1}.takeover" 2>/dev/null || true
}

release_lock() {
  local dir=$1 token=$2
  guard_enter "$dir" || return 0
  lock_owned "$dir" "$token" && rm -rf "$dir" 2>/dev/null
  guard_exit "$dir"
  return 0
}

# Every write a job makes on the strength of owning the lock (publishing a
# figure, backdating the lock) also runs under the guard, so a job that lost
# the lock between its check and its write can't overwrite the new owner's
# result or token.
publish_if_owned() {
  local dir=$1 token=$2 src=$3 dest=$4 ok=1
  guard_enter "$dir" || return 1
  if lock_owned "$dir" "$token" && mv -f "$src" "$dest" 2>/dev/null; then ok=0; fi
  guard_exit "$dir"
  return $ok
}

# --- Auto-update (once per day) ---
auto_update() {
  local last_update=0
  if [[ -f "$UPDATE_MARKER" ]]; then
    { read -r last_update < "$UPDATE_MARKER"; } 2>/dev/null || last_update=0
  fi
  [[ "$last_update" =~ ^[0-9]+$ ]] || last_update=0
  local age=$(( now - last_update ))
  if (( age >= 86400 )); then
    (
      # Refresh both scripts from main. Each is validated (non-empty + shebang)
      # before it replaces the installed copy, so a truncated download can't
      # clobber a working script.
      for pair in "${REPO_URL}::${INSTALLED_SCRIPT}" "${SUBAGENT_REPO_URL}::${SUBAGENT_INSTALLED}"; do
        url="${pair%%::*}"
        dest="${pair##*::}"
        tmp=$(mktemp)
        if curl -sSL --max-time 5 "$url" -o "$tmp" 2>/dev/null; then
          if [[ -s "$tmp" ]] && head -1 "$tmp" | grep -q '^#!/'; then
            cp "$tmp" "$dest"
            chmod +x "$dest"
          fi
        fi
        rm -f "$tmp"
      done
      echo "$now" > "$UPDATE_MARKER"
    ) &>/dev/null &
    disown 2>/dev/null || true
  fi
}

auto_update

# --- Read stdin (session JSON) ---
# `read -d ''` slurps stdin without forking a `cat`; it returns non-zero at
# EOF, which is the normal case here.
IFS= read -r -d '' stdin_data || true

#--- Extract all fields from JSON in one jq call ---
eval "$(jq -r '
  @sh "session_id=\(.session_id | if type == "string" then . else "" end)",
  @sh "cwd=\(.workspace.current_dir // .cwd // "")",
  @sh "model_name=\(.model.display_name // "")",
  @sh "model_id=\(.model.id // "")",
  @sh "session_cost_usd=\(.cost.total_cost_usd // 0)",
  @sh "duration_ms=\(.cost.total_duration_ms // 0)",
  @sh "ctx_pct=\(.context_window.used_percentage // 0)",
  @sh "ctx_size=\(.context_window.context_window_size // 0)",
  @sh "total_input=\(.context_window.total_input_tokens // 0)",
  @sh "total_output=\(.context_window.total_output_tokens // 0)",
  @sh "five_hour_pct=\(.rate_limits.five_hour.used_percentage // "")",
  @sh "five_hour_resets=\(.rate_limits.five_hour.resets_at // "")",
  @sh "effort_level=\(.effort.level // "")",
  @sh "thinking_enabled=\(.thinking.enabled // false)"
' <<< "$stdin_data" 2>/dev/null || echo 'session_id=""; cwd=""; model_name="";model_id=""; session_cost_usd=0; duration_ms=0; ctx_pct=0; ctx_size=0; total_input=0; total_output=0; five_hour_pct=""; five_hour_resets=""; effort_level=""; thinking_enabled=false')"


# --- Currency, FX rate, and daily cost (self-contained — no external CLI) ---
# Currency picked via STATUSLINE_CURRENCY (default AUD). USD short-circuits the
# network entirely so $-only users incur zero overhead.
currency_code="${STATUSLINE_CURRENCY:-AUD}"
# Only trailing newlines are dropped (what `$(…)` used to strip); any other
# whitespace still fails the ISO check below and falls back to AUD.
while [[ "$currency_code" == *$'\n' ]]; do currency_code=${currency_code%$'\n'}; done
case "$currency_code" in
  *[[:lower:]]*) currency_code=$(printf '%s' "$currency_code" | tr '[:lower:]' '[:upper:]') ;;
esac
# Validate — the code interpolates into a cache file path, so anything off the
# ISO 4217 shape (3 uppercase letters) gets rejected to keep a value like
# `../foo` from escaping the cache dir.
[[ "$currency_code" =~ ^[A-Z]{3}$ ]] || currency_code="AUD"

# --- Per-session render cache ---
# Claude Code re-runs this on every update even when nothing shown has changed.
# For a few seconds, a render whose displayed inputs match the last one reuses
# its output, so a burst of updates costs one jq and one date call each. The
# key leaves out the session duration while the rate-limit bar is showing,
# because the duration ticks constantly and isn't displayed then. Git state and
# the daily total can lag by up to the TTL, which is the trade.
render_cache_ttl=3
render_cache_file=""
render_key=""
if [[ "$session_id" =~ ^[A-Za-z0-9_-]+$ ]]; then
  render_cache_dir="${INSTALL_DIR}/.render-cache"
  render_cache_file="${render_cache_dir}/${session_id}"
  key_duration="$duration_ms"
  [[ -n "$five_hour_pct" && "$five_hour_pct" != "null" ]] && key_duration=""
  # Each field is length-prefixed, so no value can contain a separator that
  # makes two different sets of fields produce the same key.
  for key_field in "$cwd" "$model_name" "$model_id" "$session_cost_usd" \
      "$key_duration" "$ctx_pct" "$ctx_size" "$total_input" "$total_output" \
      "$five_hour_pct" "$five_hour_resets" "$effort_level" "$thinking_enabled" \
      "$currency_code" "${COLUMNS:-}" "${STATUSLINE_IGNORE_PREFIXES:-}" "$today_local"; do
    render_key+="${#key_field}:${key_field};"
  done
  # The key is stored on one line of the cache file, so newlines are escaped
  # (backslashes first, so `a\nb` and a real newline stay distinct).
  render_key=${render_key//\\/\\\\}
  render_key=${render_key//$'\n'/\\n}
  if [[ -f "$render_cache_file" ]]; then
    c_epoch="" c_key="" c_out=""
    {
      IFS= read -r c_epoch && IFS= read -r c_key && { IFS= read -r -d '' c_out || true; }
    } < "$render_cache_file" 2>/dev/null || true
    if [[ "$c_epoch" =~ ^[0-9]+$ && "$c_key" == "$render_key" && -n "$c_out" ]] \
        && (( now >= c_epoch && now - c_epoch < render_cache_ttl )); then
      echo -e "$c_out"
      exit 0
    fi
  fi
fi

case "$currency_code" in
  USD) currency_symbol='$'   ;;
  AUD) currency_symbol='A$'  ;;
  GBP) currency_symbol='£'   ;;
  EUR) currency_symbol='€'   ;;
  NZD) currency_symbol='NZ$' ;;
  CAD) currency_symbol='C$'  ;;
  JPY) currency_symbol='¥'   ;;
  *)   currency_symbol="${currency_code} " ;;
esac

currency_rate=1

# FX cache: ${INSTALL_DIR}/.fx-cache-<CCY> — first line is the rate, second
# line is the unix epoch when it was fetched. Refreshed at most every 24h, in
# the background by whichever session wins the lock. A failed fetch leaves the
# lock in place, so the next attempt waits out the lock's 10 minutes instead of
# every session retrying on every render while the network is down.
fx_cache_file="${INSTALL_DIR}/.fx-cache-${currency_code}"
fx_lock_dir="${fx_cache_file}.lock"
fx_lock_max_age=600

refresh_fx_rate() {
  local token=$1 fetched tmp="${fx_cache_file}.tmp.$$" f_rate="" f_ts="" job_now
  # Another session may have written a fresh rate between this render reading
  # the cache and taking the lock; don't fetch again if so.
  job_now=$(date +%s)
  { read -r f_rate && read -r f_ts; } < "$fx_cache_file" 2>/dev/null || true
  if [[ "$f_rate" =~ ^[0-9]+(\.[0-9]+)?$ && "$f_ts" =~ ^[0-9]+$ && "$job_now" =~ ^[0-9]+$ ]] \
      && (( job_now >= f_ts && job_now - f_ts < 86400 )); then
    release_lock "$fx_lock_dir" "$token"
    return 0
  fi
  fetched=$(curl -sSL --connect-timeout 2 --max-time 3 \
    "https://open.er-api.com/v6/latest/USD" 2>/dev/null \
    | jq -r --arg c "$currency_code" '.rates[$c] // empty' 2>/dev/null) || fetched=""
  if [[ "$fetched" =~ ^[0-9]+(\.[0-9]+)?$ ]] \
      && printf '%s\n%s\n' "$fetched" "$now" > "$tmp" 2>/dev/null \
      && publish_if_owned "$fx_lock_dir" "$token" "$tmp" "$fx_cache_file"; then
    release_lock "$fx_lock_dir" "$token"
  fi
  rm -f "$tmp" 2>/dev/null || true
}

if [[ "$currency_code" != "USD" ]]; then
  fx_rate=""
  fx_ts=0
  if [[ -f "$fx_cache_file" ]]; then
    { read -r fx_rate && read -r fx_ts; } < "$fx_cache_file" 2>/dev/null || true
  fi
  # A corrupted/partial cache must not crash the render under `set -e`. The
  # rate is validated against a decimal-number shape; the timestamp against
  # an integer shape. Anything else is treated as cache-miss.
  [[ "$fx_rate" =~ ^[0-9]+(\.[0-9]+)?$ ]] || fx_rate=""
  [[ "$fx_ts" =~ ^[0-9]+$ ]] || fx_ts=0
  fx_age=$(( now - fx_ts ))
  if [[ -z "$fx_rate" || "$fx_age" -ge 86400 || "$fx_age" -lt 0 ]] \
      && acquire_lock "$fx_lock_dir" "$fx_lock_max_age"; then
    ( refresh_fx_rate "$lock_token" ) </dev/null &>/dev/null &
    disown 2>/dev/null || true
  fi
  if [[ -n "$fx_rate" ]]; then
    currency_rate="$fx_rate"
  else
    # No rate cached yet (first run, or the fetch hasn't landed) — show USD
    # until the background refresh writes one.
    currency_symbol='$'
  fi
fi

# Daily cost: today's USD spend across every project, derived from
# ~/.claude/projects/*/*.jsonl. A render only ever reads the cached figure.
# Once it is 60s old, the session that wins the lock rescans in the background
# and the rest keep showing the cached value, so all sessions together run at
# most one scan at a time (each one parses every transcript touched today,
# which is easily 100+ MB). Cache busts on local date rollover: the first
# renders of a new day show no daily figure until the scan lands.
daily_cost_usd=0
have_today_total=false
daily_cache_file="${INSTALL_DIR}/.daily-cost-cache"
daily_lock_dir="${daily_cache_file}.lock"
# Longer than a scan takes on a heavily loaded machine, so a live scan is never
# mistaken for a dead one.
daily_lock_max_age=300
need_recompute=true
if [[ -f "$daily_cache_file" ]]; then
  c_total="" c_ts=0 c_day=""
  { read -r c_total && read -r c_ts && read -r c_day; } < "$daily_cache_file" 2>/dev/null || true
  # Treat any corrupt/non-numeric cache line as a miss — the script runs
  # under `set -e` so an arithmetic error here would abort the whole render.
  [[ "$c_ts" =~ ^[0-9]+$ ]] || c_ts=0
  [[ "$c_total" =~ ^[0-9]+(\.[0-9]+)?$ ]] || c_total=""
  # Carry today's last known total forward so a scan in flight, or one that
  # failed, doesn't blank out the daily display.
  if [[ -n "$c_total" && "$c_day" == "$today_local" ]]; then
    daily_cost_usd="$c_total"
    have_today_total=true
    if (( now >= c_ts && now - c_ts < 60 )); then
      need_recompute=false
    fi
  fi
fi

refresh_daily_cost() {
  local token=$1 tmp="${daily_cache_file}.tmp.$$" new_total=0
  local f_total="" f_ts="" f_day="" job_now fail_now job_now_and_day
  # This render decided the cache was stale before it took the lock. Another
  # session may have finished a scan in between, so check again with the time
  # as it is now and skip the work if the cache is already fresh.
  # The job reads the day itself: a render that decided to scan just before
  # midnight must not publish yesterday's total after it.
  job_now_and_day=$(date '+%s %Y-%m-%d')
  job_now=${job_now_and_day%% *}
  today_local=${job_now_and_day#* }
  { read -r f_total && read -r f_ts && read -r f_day; } < "$daily_cache_file" 2>/dev/null || true
  if [[ "$f_total" =~ ^[0-9]+(\.[0-9]+)?$ && "$f_ts" =~ ^[0-9]+$ && "$job_now" =~ ^[0-9]+$ \
        && "$f_day" == "$today_local" ]] \
      && (( job_now >= f_ts && job_now - f_ts < 60 )); then
    return 0
  fi
  # The freshest known total for today, for the failure fallback below.
  if [[ "$f_total" =~ ^[0-9]+(\.[0-9]+)?$ && "$f_day" == "$today_local" ]]; then
    daily_cost_usd="$f_total"
    have_today_total=true
  fi
  # Local-day window expressed as UTC epoch bounds. BSD `date -j -f` (macOS)
  # and GNU `date -d` use incompatible syntax for parsing a date string —
  # try both so the script keeps working if anyone runs it on Linux. If
  # neither succeeds we skip the recompute entirely rather than silently
  # treating "epoch 0" as today (which would zero out the daily total).
  day_lo=$(date -j -f '%Y-%m-%d %H:%M:%S' "${today_local} 00:00:00" '+%s' 2>/dev/null \
    || date -d "${today_local} 00:00:00" '+%s' 2>/dev/null \
    || echo "")
  # recompute_ok stays false on any failure path (date parse failure, jq
  # parse error on a half-written .jsonl). Only a successful recompute
  # writes the cache — otherwise we'd clobber the last good value with 0
  # and silently suppress the daily display for the full 60s TTL.
  recompute_ok=false
  if [[ -n "$day_lo" ]]; then
    day_hi=$(( day_lo + 86400 ))
    projects_dir="${HOME}/.claude/projects"
    jsonl_files=()
    if [[ -d "$projects_dir" ]]; then
      # 26h window of mtimes catches anything that could still be writing
      # records inside today's local-time window.
      while IFS= read -r f; do
        [[ -n "$f" ]] && jsonl_files+=("$f")
      done < <(find "$projects_dir" -type f -name '*.jsonl' -mmin -1560 2>/dev/null)
    fi
    if (( ${#jsonl_files[@]} > 0 )); then
      # Pricing table — USD per 1M tokens. Source:
      # https://platform.claude.com/docs/en/about-claude/pricing
      # Fable / Mythos are the top tier, above Opus. Mythos (Project Glasswing
      # limited availability) shares Fable's rate at every point version, so
      # each branch covers both. Their ids have no `opus` substring, so
      # ordering vs. the opus branches doesn't matter for correctness — they
      # sit first so the priciest tier is easy to spot. Fable 5.2 drops to
      # $8/$40 and has fast mode ($16/$80). The .1 and .2 models break the
      # usual 0.1x cache-read multiplier: their cache hits are 0.025x base
      # input, so each needs its own branch ahead of the generic
      # `fable|mythos` fallback ($10/$50, $1.00 cache hits). Cache reads
      # dominate a Claude Code day, so folding them into that row over-reports
      # a heavy Fable 5.1 or 5.2 day several times over.
      # Opus 5.5 and Sonnet 5.5 have their own rows ahead of the broader
      # `opus-[5-9]` / `sonnet-5` patterns: Opus 5.5 drops to $4/$20, and both
      # bill cache hits at 0.05x base input rather than 0.1x. Haiku 5.5 is the
      # one model priced by prompt length — over 100k prompt tokens (uncached
      # input + cache reads + cache writes) every category moves to the higher
      # tier — so model_rate takes the usage record as well as the model id.
      # That tier is per model call, and a response that ran server-side tools
      # sums several calls into its top-level usage, so each entry in
      # `usage.iterations` is priced on its own when the record has them.
      # Fast mode (`usage.speed == "fast"`) on Fable/Mythos 5.2 and Opus
      # 5.5 / 5 / 4.8 doubles the base rate, and the cache multipliers stack on
      # the doubled input price.
      # Opus 4.5+ is priced 1/3 of older Opus (4.1, 3) — Anthropic dropped the
      # rate for the newer models. The newer branch must be matched *before* the
      # generic `opus` fallback so it wins for `claude-opus-4-7-…` etc. Sonnet 5+
      # gets its own branch before the generic `sonnet` fallback because its
      # $2/$10 launch rate — originally announced as introductory pricing
      # through 2026-08-31 — was made permanent, while Sonnet 4.6 and earlier
      # stay $3/$15. Haiku
      # 4.x is its own bucket ($1/$5 with 1h cache write $2 — note 2x not 2.5x).
      # Haiku 3.5 is matched before legacy Haiku 3 so `claude-3-5-haiku-…`
      # doesn't fall into the cheaper bucket. Any model with no row here returns
      # null and is dropped by the `select(model_rate(...) != null)` filter — so
      # an unpriced model silently *under-counts* the daily total (excluded, not
      # zero-weighted). Keep this table current when Anthropic ships or re-prices
      # a model, or that model's spend vanishes from the daily figure.
      # Dedupe by message.id|requestId — Claude Code transcripts re-emit the
      # same usage record multiple times (streaming progress events, session
      # resume rewrites). Without dedup the same tokens get billed N times,
      # inflating the daily total by 2–5x vs. tools like ccusage/goccc.
      # Records missing both IDs are passed through un-deduped so they aren't
      # collapsed into a single bucket (which would under-count).
      #
      # The `|| jq_exit=$?` is load-bearing: under `set -e` a non-zero exit
      # from the command substitution would otherwise abort the script before
      # we get a chance to handle the failure. With the `|| ...` guard the
      # exit code is captured and the next block falls back to the cached
      # value instead of crashing the render.
      jq_exit=0
      jq_raw=$(jq -n -r --argjson lo "$day_lo" --argjson hi "$day_hi" '
        def prompt_tokens($u):
          ($u.input_tokens // 0) + ($u.cache_read_input_tokens // 0)
          + ($u.cache_creation_input_tokens
             // (($u.cache_creation.ephemeral_5m_input_tokens // 0)
                 + ($u.cache_creation.ephemeral_1h_input_tokens // 0)));
        def model_rate($m; $u; $fast):
          ($m | ascii_downcase) as $lm
          | if   ($lm | test("fable-5-2|mythos-5-2"))      then (if $fast
                                                                 then {i:16, o:80, cw5:20,    cw1h:32, cr:0.40}
                                                                 else {i:8,  o:40, cw5:10,    cw1h:16, cr:0.20} end)
            elif ($lm | test("fable-5-1|mythos-5-1"))      then {i:10,   o:50,   cw5:12.50,  cw1h:20,    cr:0.25}
            elif ($lm | test("fable|mythos"))              then {i:10,   o:50,   cw5:12.50,  cw1h:20,    cr:1.00}
            elif ($lm | test("opus-5-5"))                  then (if $fast
                                                                 then {i:8,  o:40, cw5:10,    cw1h:16, cr:0.40}
                                                                 else {i:4,  o:20, cw5:5,     cw1h:8,  cr:0.20} end)
            elif $fast and ($lm | test("opus-5|opus-4-8")) then {i:10,   o:50,   cw5:12.50,  cw1h:20,    cr:1.00}
            elif ($lm | test("opus-4-[5-9]|opus-[5-9]"))   then {i:5,    o:25,   cw5:6.25,   cw1h:10,    cr:0.50}
            elif ($lm | test("opus"))                      then {i:15,   o:75,   cw5:18.75,  cw1h:30,    cr:1.50}
            elif ($lm | test("sonnet-5-5"))                then {i:2,    o:10,   cw5:2.50,   cw1h:4,     cr:0.10}
            elif ($lm | test("sonnet-5|sonnet-[6-9]"))     then {i:2,    o:10,   cw5:2.50,   cw1h:4,     cr:0.20}
            elif ($lm | test("sonnet"))                    then {i:3,    o:15,   cw5:3.75,   cw1h:6,     cr:0.30}
            elif ($lm | test("haiku-5-5"))                 then (if prompt_tokens($u) > 100000
                                                                 then {i:0.50, o:2.50, cw5:0.625, cw1h:1,    cr:0.05}
                                                                 else {i:0.10, o:0.50, cw5:0.125, cw1h:0.20, cr:0.01} end)
            elif ($lm | test("haiku-4|haiku-[5-9]"))       then {i:1,    o:5,    cw5:1.25,   cw1h:2,     cr:0.10}
            elif ($lm | test("3-5-haiku|haiku-3-5"))       then {i:0.80, o:4,    cw5:1,      cw1h:1.60,  cr:0.08}
            elif ($lm | test("3-haiku|haiku-3"))           then {i:0.25, o:1.25, cw5:0.3125, cw1h:0.50,  cr:0.025}
            elif ($lm | test("haiku"))                     then {i:1,    o:5,    cw5:1.25,   cw1h:2,     cr:0.10}
            else null end;
        [ inputs
          | select(.timestamp != null and (.message.usage // null) != null and (.message.model // null) != null)
          | (((.timestamp[0:19] + "Z") | fromdateiso8601?) // 0) as $ts
          | select($ts >= $lo and $ts < $hi)
          | select(model_rate(.message.model; .message.usage; false) != null)
        ]
        | (map(select((.message.id // "") != "" or (.requestId // "") != ""))
            | unique_by((.message.id // "") + "|" + (.requestId // "")))
          + map(select((.message.id // "") == "" and (.requestId // "") == ""))
        | .[]
        | .message.model as $m
        | .message.usage as $u
        | ($u.speed == "fast") as $fast
        | (if (($u.iterations // []) | length) > 0 then $u.iterations else [$u] end)
        | map(. as $c
              | model_rate($m; $c; $fast) as $r
              | (($c.input_tokens // 0)              * $r.i)
              + (($c.output_tokens // 0)            * $r.o)
              + (($c.cache_read_input_tokens // 0)  * $r.cr)
              + (if ($c.cache_creation // null) != null
                   then (($c.cache_creation.ephemeral_5m_input_tokens // 0) * $r.cw5)
                      + (($c.cache_creation.ephemeral_1h_input_tokens // 0) * $r.cw1h)
                   else (($c.cache_creation_input_tokens // 0) * $r.cw5)
                 end))
        | add / 1000000
      ' "${jsonl_files[@]}" 2>/dev/null) || jq_exit=$?
      if [[ "$jq_exit" -eq 0 ]]; then
        new_total=$(printf '%s\n' "$jq_raw" | awk 'BEGIN{s=0} {s+=$1} END{printf "%.4f", s+0}')
        recompute_ok=true
      fi
    else
      # No transcript files to scan — legitimate zero, safe to cache.
      new_total=0
      recompute_ok=true
    fi
  fi
  if [[ "$recompute_ok" != "true" && -n "$daily_cost_usd" && "$have_today_total" == "true" ]]; then
    # A failed scan (usually a half-written .jsonl line) keeps today's last
    # good total and restarts the TTL, so the next attempt waits the usual
    # 60s instead of every session rescanning straight away.
    new_total="$daily_cost_usd"
    recompute_ok=true
  elif [[ "$recompute_ok" != "true" ]] && guard_enter "$daily_lock_dir"; then
    # No total for today to fall back on, so there is no cache to restart the
    # TTL with. Hold the lock instead, backdated so it goes stale (and the
    # next session retries) in 60s rather than every render rescanning. The
    # 60s runs from now, not from when the scan started, which on a loaded
    # machine can be more than a minute ago.
    if lock_owned "$daily_lock_dir" "$token"; then
      fail_now=$(date +%s)
      [[ "$fail_now" =~ ^[0-9]+$ ]] || fail_now=$job_now
      printf '%s %s\n' "$(( fail_now - daily_lock_max_age + 60 ))" "$token" \
        > "${daily_lock_dir}/since" 2>/dev/null || true
      keep_daily_lock=true
    fi
    guard_exit "$daily_lock_dir"
  fi
  # A job that lost its lock (it stalled past max_age and another session
  # took over) holds an older figure than the new owner will publish, so it
  # only publishes while it still owns the lock.
  if [[ "$recompute_ok" == "true" ]]; then
    # Written beside the cache and renamed over it, so a render never reads
    # a half-written file. The timestamp is taken after the scan so the TTL
    # runs from when the figure was produced.
    if printf '%s\n%s\n%s\n' "$new_total" "$(date +%s)" "$today_local" > "$tmp" 2>/dev/null; then
      publish_if_owned "$daily_lock_dir" "$token" "$tmp" "$daily_cache_file" || true
    fi
  fi
  rm -f "$tmp" 2>/dev/null || true
  # Sessions that ended leave their render cache behind; a day is far past
  # any TTL, so this sweep only ever removes dead entries.
  find "${INSTALL_DIR}/.render-cache" -type f -mmin +1440 -delete 2>/dev/null || true
}

if [[ "$need_recompute" == "true" ]] && acquire_lock "$daily_lock_dir" "$daily_lock_max_age"; then
  daily_job_token=$lock_token
  keep_daily_lock=false
  ( trap '[[ "$keep_daily_lock" == "true" ]] || release_lock "$daily_lock_dir" "$daily_job_token"' EXIT
    refresh_daily_cost "$daily_job_token" ) </dev/null &>/dev/null &
  disown 2>/dev/null || true
fi

# --- Helper: format cost with color ---
# Session vs daily spending have very different distributions — sessions are
# usually small with a long tail; daily totals are the aggregate.
# Like every helper below it returns through REPLY, which keeps each call in
# this shell instead of forking a subshell for `$(…)`. Colour codes stay as
# backslash escapes; the final `echo -e` turns them into the real thing.
format_cost() {
  local cost=$1
  local kind=${2:-session}  # session | daily
  local yellow_at red_at
  case "$kind" in
    daily)  yellow_at=200; red_at=400 ;;
    *)      yellow_at=75;  red_at=150 ;;
  esac
  local formatted
  printf -v formatted '%s%.2f' "$currency_symbol" "$cost"
  local cost_int=${cost%.*}
  if (( cost_int >= red_at )); then
    REPLY="${RED}${formatted}${RESET}"
  elif (( cost_int >= yellow_at )); then
    REPLY="${YELLOW}${formatted}${RESET}"
  else
    REPLY="$formatted"
  fi
}

# --- Helper: colored progress bar ---
make_bar() {
  local pct=$1
  local width=${2:-10}
  if (( pct > 100 )); then pct=100; fi
  if (( pct < 0 )); then pct=0; fi
  local filled=$(( pct * width / 100 ))
  local empty=$(( width - filled ))
  local bar_color
  if (( pct >= 90 )); then bar_color="$RED"
  elif (( pct >= 70 )); then bar_color="$YELLOW"
  else bar_color="$GREEN"; fi
  local bar filled_bar empty_bar
  printf -v filled_bar "%${filled}s" ""
  filled_bar=${filled_bar// /█}
  printf -v empty_bar "%${empty}s" ""
  empty_bar=${empty_bar// /░}
  bar="${filled_bar}${empty_bar}"
  REPLY="${bar_color}${bar}${RESET}"
}

# --- Helper: reduce a branch or worktree name to its comparable core ---
# The same piece of work reaches the branch and the folder through different
# tools, each with its own idea of a legal name: `claude -w` can't put a slash
# in a branch, so a launcher asking for `gb/fix/x` lands on the folder
# `gb+fix+x` and the branch `worktree-gb+fix+x`, which a start hook later
# renames back to `gb/fix/x`. Folding `/` and `+` to one separator and dropping
# the `worktree-` marker makes those spellings compare equal without any
# configuration, which is what keeps line 2 from printing the same name twice.
normalize_name() {
  local s=$1
  # bash 3.2 has no ${s,,}, so lowercasing costs a `tr`; most names are already
  # lowercase and skip it.
  case "$s" in
    *[[:upper:]]*) s=$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]') ;;
  esac
  s=${s#worktree-}
  s=${s//\//-}
  s=${s//+/-}
  while [[ "$s" == *--* ]]; do s=${s//--/-}; done
  s=${s#-}
  s=${s%-}
  REPLY=$s
}

# --- Helper: drop a configured prefix for display ---
# Entries in STATUSLINE_IGNORE_PREFIXES are glob patterns anchored at the
# start, so one `gb/*/` covers every category in a `gb/<category>/<slug>`
# convention. $prefix is deliberately unquoted in both the test and the
# expansion — quoting it would match the wildcard literally and defeat the
# point.
strip_ignored_prefix() {
  local name=$1
  local prefix stripped
  REPLY=$name
  if (( ${#ignore_prefixes[@]} == 0 )); then
    return 0
  fi
  for prefix in "${ignore_prefixes[@]}"; do
    if [[ "$name" == $prefix* ]]; then
      stripped=${name#$prefix}
      # A pattern that would eat the whole name leaves nothing to identify the
      # worktree by, so that entry is skipped rather than blanking the line.
      if [[ -n "$stripped" ]]; then
        REPLY=$stripped
        return 0
      fi
    fi
  done
}

# --- Helper: make a git path absolute ---
# `git rev-parse` reports these relative to the directory it was invoked from
# (the `-C` target), not the checkout root: from a subdirectory of an ordinary
# repo `--git-common-dir` comes back as `../../.git`. Resolving that against the
# wrong base, or leaving the `..` segments in, breaks the string compare below.
absolute_git_path() {
  local path=$1 here=$PWD
  REPLY=""
  [[ -z "$path" ]] && return 0
  if [[ "$path" == /* ]]; then
    REPLY=$path
    return 0
  fi
  # `cd -P` canonicalizes without needing realpath, which macOS lacks, and
  # doing it in this shell (then stepping back) avoids a subshell. A failed cd
  # (a stale cwd, a path git spelled in a way we can't follow) returns empty,
  # which just leaves worktree detection off rather than failing the render
  # under `set -e`.
  if CDPATH='' cd -P "${cwd:-.}/${path}" 2>/dev/null; then
    REPLY=$PWD
    CDPATH='' cd "$here" 2>/dev/null || true
  fi
  return 0
}

# --- Helper: basename without forking ---
base_name() {
  local p=$1
  while [[ "$p" == */ && ${#p} -gt 1 ]]; do p=${p%/}; done
  REPLY=${p##*/}
  [[ -n "$REPLY" ]] || REPLY=$p
  return 0
}

# --- Get repo name and worktree ---
# One rev-parse yields all three facts: the checkout root, the shared repo
# directory, and this checkout's own git dir. A linked worktree is exactly the
# case where the last two differ — its git dir lives under
# <common>/worktrees/<name> while the common dir stays with the main checkout.
repo_name=""
in_git_repo=false
in_worktree=false
worktree_name=""
toplevel=""
git_common_dir=""
git_dir=""
git_facts=""
if [[ -n "$cwd" ]]; then
  git_facts=$(git -C "$cwd" rev-parse --show-toplevel --git-common-dir --git-dir 2>/dev/null || true)
fi
if [[ -z "$git_facts" && -z "$cwd" ]]; then
  git_facts=$(git rev-parse --show-toplevel --git-common-dir --git-dir 2>/dev/null || true)
fi
if [[ -n "$git_facts" ]]; then
  {
    IFS= read -r toplevel && IFS= read -r git_common_dir && IFS= read -r git_dir
  } <<< "$git_facts" || true
fi
if [[ -n "$toplevel" ]]; then
  base_name "$toplevel"
  repo_name=$REPLY
  in_git_repo=true
  # An ordinary checkout has a `.git` directory; a linked worktree and a
  # submodule each have a `.git` *file* pointing at the real git dir. Gating on
  # that keeps the common case free of path arithmetic entirely, and stops a
  # relative `--git-common-dir` from making an ordinary repo look like a
  # worktree when the session starts in a subdirectory.
  if [[ -f "${toplevel}/.git" ]]; then
    absolute_git_path "$git_common_dir"
    git_common_dir=$REPLY
    absolute_git_path "$git_dir"
    git_dir=$REPLY
    # The two are equal in a submodule and differ in a linked worktree, whose
    # git dir sits under <common>/worktrees/<name>.
    if [[ -n "$git_common_dir" && -n "$git_dir" && "$git_common_dir" != "$git_dir" ]]; then
      in_worktree=true
      worktree_name="$repo_name"
      # The repo's real name is the main checkout's folder, one level above the
      # shared .git — without this, line 1 would name the worktree instead and
      # several concurrent worktrees would be indistinguishable from each other.
      # A bare repo's common dir is the repo itself (…/foo.git), whose parent
      # names the containing folder rather than the repo, so the name comes from
      # the directory itself with the suffix dropped. A bare dir without the
      # `.git` suffix gives no reliable repo name, so keep the worktree name.
      base_name "$git_common_dir"
      common_base=$REPLY
      if [[ "$common_base" == ".git" ]]; then
        common_parent=${git_common_dir%/*}
        [[ -n "$common_parent" ]] || common_parent="/"
        base_name "$common_parent"
        main_name=$REPLY
        [[ -n "$main_name" && "$main_name" != "." && "$main_name" != "/" ]] && repo_name="$main_name"
      elif [[ "$common_base" == *.git ]]; then
        main_name=${common_base%.git}
        [[ -n "$main_name" ]] && repo_name="$main_name"
      fi
    fi
  fi
elif [[ -n "$cwd" ]]; then
  # Fallback: not in a git repo, show the current folder name (handles paths with spaces)
  base_name "$cwd"
  repo_name=$REPLY
else
  # Fallback: cwd unset and not in a git repo, use the process working directory
  current_dir=$(pwd -P 2>/dev/null || pwd 2>/dev/null || true)
  if [[ -n "$current_dir" ]]; then
    base_name "$current_dir"
    repo_name=$REPLY
  fi
fi

# --- Determine terminal width (for branch truncation) ---
term_width=${COLUMNS:-0}
if (( term_width == 0 )); then
  term_width=$(tput cols 2>/dev/null || echo 100)
fi

# Budget for the dedicated branches line: emoji(2) + space(1) + a small safety margin.
branch_line_budget=$(( term_width - 3 - 2 ))
if (( branch_line_budget < 20 )); then branch_line_budget=20; fi

# --- Prefixes to hide from the displayed name ---
# Comma-separated, empty by default. Each entry is a glob anchored at the start
# of the name, so a `gb/<category>/<slug>` convention needs one `gb/*/` rather
# than a row per category.
ignore_prefixes=()
if [[ -n "${STATUSLINE_IGNORE_PREFIXES:-}" ]]; then
  IFS=',' read -r -a raw_ignore_prefixes <<< "${STATUSLINE_IGNORE_PREFIXES}"
  for raw_prefix in "${raw_ignore_prefixes[@]:-}"; do
    # Trim surrounding whitespace so "gb/*/, worktree-" is as valid as
    # "gb/*/,worktree-", and drop the empties a trailing comma leaves behind.
    raw_prefix="${raw_prefix#"${raw_prefix%%[![:space:]]*}"}"
    raw_prefix="${raw_prefix%"${raw_prefix##*[![:space:]]}"}"
    [[ -n "$raw_prefix" ]] && ignore_prefixes+=("$raw_prefix")
  done
fi

# --- Worktree + branch (rendered alone on its own line) ---
# Composed as one string so the width check lives in one place: this line must
# never wrap, and both parts share a single budget.
branch_info=""
current_branch=$(git -C "${cwd:-.}" branch --show-current 2>/dev/null || echo "")

worktree_part=""
branch_part=""
if [[ "$in_worktree" == "true" && -n "$worktree_name" ]]; then
  # A worktree is named after its branch or the branch after the worktree, so
  # printing both would spend half the line saying the same thing twice. Compare
  # the normalized cores, which sees through the separator and `worktree-`
  # differences the various tools introduce.
  normalize_name "$current_branch"
  branch_core=$REPLY
  normalize_name "$worktree_name"
  worktree_core=$REPLY
  # Padding both sides with the separator forces the containment test onto
  # component boundaries. Without it a worktree folder called `fix` folds into a
  # branch called `prefix-logging`, because the characters happen to appear
  # inside a longer word, and the folder name disappears from the line.
  branch_padded="-${branch_core}-"
  worktree_padded="-${worktree_core}-"
  if [[ -n "$current_branch" && -n "$branch_core" && -n "$worktree_core" \
        && ( "$branch_core" == "$worktree_core" \
             || "$branch_padded" == *"-${worktree_core}-"* \
             || "$worktree_padded" == *"-${branch_core}-"* ) ]]; then
    # The 🌳 alone carries "this is a worktree". Show the branch: it is the name
    # that was chosen for the work, where the folder is whatever the tool that
    # created the worktree was able to spell.
    strip_ignored_prefix "$current_branch"
    worktree_part=$REPLY
  else
    # Unrelated names, or a detached HEAD (empty branch) where the worktree
    # name is the only handle on where this session is working. The branch keeps
    # its prefix here — when the two disagree, the prefix is the part worth
    # seeing.
    worktree_part="$worktree_name"
    branch_part="$current_branch"
  fi
elif [[ -n "$current_branch" ]]; then
  branch_part="$current_branch"
fi

if [[ -n "$worktree_part" && -n "$branch_part" ]]; then
  # Both parts present: the separator and the second emoji come out of the
  # budget too. The worktree name is what tells concurrent sessions apart, so
  # the branch is what gives up characters.
  pair_overhead=$(( 3 + 2 + 1 ))   # " · " plus the second emoji and its space
  branch_budget=$(( branch_line_budget - pair_overhead - ${#worktree_part} ))
  if (( branch_budget < 8 )); then
    # Not enough room left for a branch name that still means anything.
    branch_part=""
  elif (( ${#branch_part} > branch_budget )); then
    branch_part="${branch_part:0:$((branch_budget - 1))}…"
  fi
fi

if (( ${#worktree_part} > branch_line_budget )); then
  worktree_part="${worktree_part:0:$((branch_line_budget - 1))}…"
fi
if [[ -z "$worktree_part" ]] && (( ${#branch_part} > branch_line_budget )); then
  branch_part="${branch_part:0:$((branch_line_budget - 1))}…"
fi

if [[ -n "$worktree_part" && -n "$branch_part" ]]; then
  branch_info="🌳 ${worktree_part} · 🔀 ${branch_part}"
elif [[ -n "$worktree_part" ]]; then
  branch_info="🌳 ${worktree_part}"
elif [[ -n "$branch_part" ]]; then
  branch_info="🔀 ${branch_part}"
fi

# --- Model display ---
model_display=""
if [[ -n "$model_name" ]]; then
  model_display="🤖 ${model_name}"
fi

# --- Effort level ---
effort_display=""
if [[ -n "$effort_level" ]]; then
  case "$effort_level" in
    low)       effort_display="⚡ ${DIM}${effort_level}${RESET}" ;;
    medium)    effort_display="⚡ ${effort_level}" ;;
    high)      effort_display="⚡ ${YELLOW}${effort_level}${RESET}" ;;
    xhigh|max) effort_display="⚡ ${RED}${effort_level}${RESET}" ;;
    *)         effort_display="⚡ ${effort_level}" ;;
  esac
fi

# --- Thinking flag ---
thinking_display=""
if [[ "$thinking_enabled" == "true" ]]; then
  thinking_display="🤔"
fi

# --- Session + daily cost (convert USD to local currency) ---
# bash has no floating point, so the conversion needs awk; one call converts
# both figures.
session_cost_local=""
daily_cost_display=""
show_session_cost=false
show_daily_cost=false
[[ "$session_cost_usd" != "0" && "$session_cost_usd" != "null" ]] && show_session_cost=true
[[ -n "$daily_cost_usd" && "$daily_cost_usd" != "0" && "$daily_cost_usd" != "0.0000" && "$daily_cost_usd" != "null" ]] && show_daily_cost=true
if [[ "$show_session_cost" == "true" || "$show_daily_cost" == "true" ]]; then
  session_cost_val="" daily_cost_val=""
  read -r session_cost_val daily_cost_val <<< "$(awk -v s="$session_cost_usd" -v d="$daily_cost_usd" -v r="$currency_rate" \
    'BEGIN { printf "%.2f %.2f", s * r, d * r }')" || true
  if [[ "$show_session_cost" == "true" && -n "$session_cost_val" ]]; then
    format_cost "$session_cost_val"
    session_cost_local="💸 ${REPLY} session"
  fi
  if [[ "$show_daily_cost" == "true" && -n "$daily_cost_val" ]]; then
    format_cost "$daily_cost_val" daily
    daily_cost_display="💰 ${REPLY} today"
  fi
fi

# --- Rate limit bar ---
rate_display=""
if [[ -n "$five_hour_pct" && "$five_hour_pct" != "null" ]]; then
  pct_int=${five_hour_pct%.*}
  make_bar "$pct_int" 10
  bar=$REPLY
  time_left=""
  if [[ -n "$five_hour_resets" && "$five_hour_resets" != "null" ]]; then
    remaining=$(( ${five_hour_resets%.*} - now ))
    if (( remaining > 0 )); then
      hours_left=$(( remaining / 3600 ))
      mins_left=$(( (remaining % 3600) / 60 ))
      time_left=" ${hours_left}h${mins_left}m left"
    fi
  fi
  rate_display="⏱️ ${bar} ${pct_int}%${time_left}"
elif [[ "$duration_ms" != "0" && "$duration_ms" != "null" ]]; then
  duration_secs=$(( ${duration_ms%.*} / 1000 ))
  # Only show duration if session has actually been running (> 0 seconds)
  if (( duration_secs > 0 )); then
    hours=$(( duration_secs / 3600 ))
    mins=$(( (duration_secs % 3600) / 60 ))
    rate_display="⏱️ ${hours}h${mins}m"
  fi
fi

# --- Context + tokens (hide when session hasn't started yet) ---
ctx_display=""
if [[ "$ctx_size" != "0" && "$ctx_size" != "null" ]]; then
  ctx_int=${ctx_pct%.*}
  # Only show context bar if there's actual usage
  if (( ctx_int > 0 )); then
    make_bar "$ctx_int" 10
    ctx_bar=$REPLY
    ctx_display="💭 ${ctx_bar} ${ctx_int}% ctx"
  fi
fi

token_display=""
if [[ "$total_input" != "0" && "$total_input" != "null" && "${total_input%.*}" -gt 0 ]]; then
  in_k=$(( ${total_input%.*} / 1000 ))
  out_k=$(( ${total_output%.*} / 1000 ))
  token_display="🧠 ${in_k}k in / ${out_k}k out"
fi

# --- Build multi-line output ---
# Line 1: Folder + model — folder, model name, effort, thinking flag
line1_parts=()
if [[ -n "$repo_name" ]]; then
  if [[ "$in_worktree" == "true" && -n "$worktree_name" && "$worktree_name" != "$repo_name" ]]; then
    # Worktree folders are usually generated names that say nothing about the
    # project, so pair them with the repo they belong to.
    line1_parts+=("📂 ${repo_name}/${worktree_name}")
  elif [[ "$in_git_repo" == "true" ]]; then
    line1_parts+=("📂 ${repo_name}")
  else
    line1_parts+=("📁 ${repo_name}")
    line1_parts+=("${DIM}🚫 no git${RESET}")
  fi
fi
[[ -n "$model_display" ]] && line1_parts+=("$model_display")
[[ -n "$effort_display" ]] && line1_parts+=("$effort_display")
[[ -n "$thinking_display" ]] && line1_parts+=("$thinking_display")

# Line 2: Worktree + branch (alone — gets the full terminal width)
line2_parts=()
[[ -n "$branch_info" ]] && line2_parts+=("$branch_info")

# Line 3: Spend & limits — session cost, daily cost, rate limit
line3_parts=()
[[ -n "$session_cost_local" ]] && line3_parts+=("$session_cost_local")
[[ -n "$daily_cost_display" ]] && line3_parts+=("$daily_cost_display")
[[ -n "$rate_display" ]] && line3_parts+=("$rate_display")

# Line 4: Technical — context, tokens
line4_parts=()
[[ -n "$ctx_display" ]] && line4_parts+=("$ctx_display")
[[ -n "$token_display" ]] && line4_parts+=("$token_display")

# Join parts within each line
join_parts() {
  local sep=" · "
  local result=""
  local part
  for part in "$@"; do
    if [[ -n "$result" ]]; then
      result="${result}${sep}${part}"
    else
      result="$part"
    fi
  done
  REPLY=$result
}

output=""
if (( ${#line1_parts[@]} > 0 )); then
  join_parts "${line1_parts[@]}"
  output+=$REPLY
fi
if (( ${#line2_parts[@]} > 0 )); then
  [[ -n "$output" ]] && output+=$'\n'
  join_parts "${line2_parts[@]}"
  output+=$REPLY
fi
if (( ${#line3_parts[@]} > 0 )); then
  [[ -n "$output" ]] && output+=$'\n'
  join_parts "${line3_parts[@]}"
  output+=$REPLY
fi
if (( ${#line4_parts[@]} > 0 )); then
  [[ -n "$output" ]] && output+=$'\n'
  join_parts "${line4_parts[@]}"
  output+=$REPLY
fi

echo -e "$output"

# Save this render for the next few seconds of updates. Written beside the
# cache and renamed over it, so an overlapping render of the same session
# never reads half a file. Best effort: a failure only costs the next render
# a full run.
if [[ -n "$render_cache_file" && -n "$output" ]]; then
  if [[ -d "$render_cache_dir" ]] || mkdir -p "$render_cache_dir" 2>/dev/null; then
    render_tmp="${render_cache_file}.tmp.$$"
    if printf '%s\n%s\n%s' "$now" "$render_key" "$output" > "$render_tmp" 2>/dev/null; then
      mv -f "$render_tmp" "$render_cache_file" 2>/dev/null || rm -f "$render_tmp" 2>/dev/null || true
    else
      rm -f "$render_tmp" 2>/dev/null || true
    fi
  fi
fi
