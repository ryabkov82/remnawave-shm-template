#!/bin/bash
#
# Remnawave ↔ SHM template (v1.8)
# Internal Squad на CREATE (один GET /api/internal-squads, без кеша):
# 1) us.service.settings.remnawave.internal_squad_name          — fixed
# 2) us.service.settings.remnawave.internal_squad_pool_names    — least info.membersCount
# 3) server.settings.remnawave.default_internal_squad_name      — fallback
# ACTIVATE / PROLONGATE / BLOCK / REMOVE / UPDATE сквад не пересчитывают.
# UUID внутреннего сквада в SHM не хранится.
#
# External Squad задаётся опционально через
# us.service.settings.remnawave.external_squad_name.
# Хранится точное имя сквада, а не UUID.
# Серверного fallback для External Squad нет.
# Отсутствие или значение null означает, что External Squad не задан.
# Имя резолвится в UUID через GET /api/external-squads только при CREATE.
#
# HWID device limit (us.service.settings.remnawave.hwid_device_limit):
#   absent/null -> inherit Remnawave panel default (CREATE and UPDATE: omit field)
#   0           -> disable HWID limit for this user (CREATE and UPDATE send 0)
#   N > 0       -> explicit per-user limit N (CREATE and UPDATE send N)
# 0 is not a fallback for a missing setting. null != 0.
# Lifecycle UPDATE never sends JSON null: it cannot reset an existing explicit
# Remnawave value back to panel default. That reset is reconciliation-only.
#
# Subscription naming: a new CREATE writes description " / <us.id>" so the
# External Squad profile title "Brand" plus that description renders "Brand / <id>".
# A repeated CREATE finds the existing panel user and does not POST, so a
# custom name or any other description is left unchanged. PROLONGATE and
# ACTIVATE send an update body without description. The original SHM service
# info string ("SHM: login=..., name=..., url=...") is stored verbatim in
# user_meta.metadata under the shm_service_info key (merged without overwriting
# existing metadata; absent shm_service_info is backfilled on re-CREATE, an
# existing one is never overwritten). An empty description or the standard
# " / <us.id>" suffix is treated as "no custom name" when building that
# metadata. REMOVE deletes the SHM storage key vpnbot_name_<us.id>
# (best-effort, absence is ok).
#
# REMOVE is idempotent. GET /api/users/by-username HTTP 404 means the panel
# user is already gone, so the event succeeds. Transport errors, HTTP 5xx,
# any other status, and HTTP 200 without a numeric response.id stay fatal.
# ACTIVATE / BLOCK / PROLONGATE keep the strict _user_id_by_username lookup.
#
# ACTIVATE and PROLONGATE of a MONTH subscription keep a paid extra-traffic
# pack for the current Remnawave month when the SHM catalog contains exactly
# one well-formed addon service whose parent_service_ids lists this service.
# The match is computed from the service catalog before SSH. Zero matches
# keep the catalog limit. More than one match, or a match that names this
# service but breaks the protocol, keeps the panel limit. Pack history is
# queried only for that single addon service id. A stored base or volume
# that disagrees with the parent catalog or the addon catalog is not applied
# and is not used to lower the panel. An addon whose expire is strictly
# before its period_ends_at was removed by an administrator. Once its panel
# limit is already the saved base, these events do not raise it again. While
# that removal is still deferred and the panel limit is the saved total, they
# leave the total in place. A missing or unreadable expire is not an early
# removal. CREATE, BLOCK, REMOVE and UPDATE keep the catalog limit. The
# addon user_service expire is not moved with the subscription. Traffic
# reset is unchanged. Non-MONTH tariffs, including NO_RESET, do not read
# pack history.
# ACTIVATE, PROLONGATE and a new-user CREATE share
# /run/lock/vff-traffic-<us.id>.lock with remnawave_traffic_addon, whose key
# is parent_user_service_id. The lock is taken before the panel read and the
# pack decision and held through the PATCH. curl inherits fd 200, so the lock
# stays until that request exits even if this shell is killed. Each Remnawave
# request uses --max-time ${REMNAWAVE_HTTP_MAX_TIME:-20}. Storage keeps
# ${REMNAWAVE_STORAGE_MAX_TIME:-15}. The file is never removed. The wait is
# at most 15s; the production SSH timeout is 60s and is not raised here.
# A missed lock exits 1 and spool retries. This process must not take the
# lock twice.
# A Remnawave write from outside these two templates is not covered. Client
# usage can grow between this read and the PATCH; the event does not re-read
# usage and does not change the limit it already chose because of that growth.
# TRAFFIC_ADDON_CLOCK_FILE is a test seam and is unset in Production.
# Unreadable pack history keeps the panel limit, including 0 (unlimited).
# If that limit cannot be read, the script exits 1 and spool retries.
#
# CREATE is safe to run again after a partial execution. SHM sends this
# whole script as one SSH command (stdin, no tty). The remote shell can
# die after Remnawave has created the user and before the storage PUT;
# an SSH timeout is one such cut (SHM #136 / #137). Spool retries FAIL
# with no retry cap, so a second POST must not keep the task failed.
# Before #137 a timeout can be reported as SUCCESS and is not retried;
# this script cannot reopen those tasks.
#
# The only identifier CREATE chooses is the username us_<us.id>. The
# panel generates uuid, shortUuid and vlessUuid; this script does not
# send them and does not keep them anywhere except inside the
# subscription JSON. That JSON is what a partial run failed to store,
# so a retry cannot compare them with an older SHM record. Ownership
# of an existing user is response.username plus a positive numeric
# response.id. Expire, squads and traffic are not compared: they may
# differ on a user created earlier, and this event does not change them.
# GET /api/users/by-username reports absence as HTTP 404 errorCode A063
# ("User with specified params not found"). A025 is a different
# not-found code and is not absence on this route. Any other 404 is
# fatal. Before the storage PUT, subscription user.username must be
# the same username, and user.shortUuid must match the panel user when
# that user response included one.
# HTTP 400 errorCode A019 with message "User username already exists"
# is not success by itself. It only runs that same lookup. A failed
# transfer, any other status, malformed JSON, or a different user is
# fatal and does not write storage.
#
# SHM storage PUT /storage/manage/<name> is Storage::add (create).
# A second PUT of an existing key returns HTTP 400 "already exists"
# and does not change the row. POST is Storage::replace. CREATE and
# UPDATE therefore read the key first: absence is PUT, an identical
# body is success, and a different body is POST. Only that already-exists
# 400 is retried by reading the key again. Any other HTTP 400 stays an
# error. A write that times out is success only when the follow-up read
# matches the payload. Storage curls use --max-time
# ${REMNAWAVE_STORAGE_MAX_TIME:-15}; the SSH command timeout has to be
# longer than that or the read alarm fires first.
#
set -euo pipefail

# ---- SHM placeholders ----
EVENT="{{ event_name }}"
SESSION_ID="{{ user.gen_session.id }}"
API_URL="{{ config.api.url }}"

# ---- server.settings.remnawave.* ----
PANEL_URL="{{ server.settings.remnawave.api }}"
REMNAWAVE_API_TOKEN="{{ server.settings.remnawave.token }}"
DEFAULT_INTERNAL_SQUAD_NAME="{{ server.settings.remnawave.default_internal_squad_name }}"

# ---- us.service.settings.remnawave.* ----
SERVICE_INTERNAL_SQUAD_NAME="{{ us.service.settings.remnawave.internal_squad_name }}"
# Literal heredoc: ', ", $, backticks and \ from toJson() are not expanded.
# __SHM_JSON__ shares the directive line so SHM PRE_CHOMP does not glue the
# JSON onto the heredoc delimiter. Absent/null stays empty or the literal null.
SERVICE_INTERNAL_SQUAD_POOL_JSON="$(cat <<'__SHM_INTERNAL_SQUAD_POOL_JSON__'
__SHM_JSON__{{ toJson(us.service.settings.remnawave.internal_squad_pool_names) }}
__SHM_INTERNAL_SQUAD_POOL_JSON__
)"
SERVICE_INTERNAL_SQUAD_POOL_JSON="${SERVICE_INTERNAL_SQUAD_POOL_JSON#__SHM_JSON__}"
# Untrusted profile fields. SHM substitutes these before bash starts, so a raw
# value in this file would be shell source. toJson() + a quoted heredoc keeps
# backticks, dollars, backslashes, quotes and newlines as one JSON string.
# jq decodes that data when the CREATE payload is built.
USER_LOGIN_JSON="$(cat <<'__SHM_USER_LOGIN_JSON__'
__SHM_JSON__{{ toJson(user.login) }}
__SHM_USER_LOGIN_JSON__
)"
USER_LOGIN_JSON="${USER_LOGIN_JSON#__SHM_JSON__}"
USER_FULL_NAME_JSON="$(cat <<'__SHM_USER_FULL_NAME_JSON__'
__SHM_JSON__{{ toJson(user.full_name) }}
__SHM_USER_FULL_NAME_JSON__
)"
USER_FULL_NAME_JSON="${USER_FULL_NAME_JSON#__SHM_JSON__}"
USER_TELEGRAM_LOGIN_JSON="$(cat <<'__SHM_USER_TELEGRAM_LOGIN_JSON__'
__SHM_JSON__{{ toJson(user.settings.telegram.login) }}
__SHM_USER_TELEGRAM_LOGIN_JSON__
)"
USER_TELEGRAM_LOGIN_JSON="${USER_TELEGRAM_LOGIN_JSON#__SHM_JSON__}"
SERVICE_EXTERNAL_SQUAD_NAME="{{ us.service.settings.remnawave.external_squad_name }}"
SERVICE_TRAFFIC_LIMIT_BYTES="{{ us.service.settings.remnawave.traffic_limit_bytes }}"
SERVICE_TRAFFIC_LIMIT_STRATEGY="{{ us.service.settings.remnawave.traffic_limit_strategy }}"
SERVICE_HWID_DEVICE_LIMIT="{{ us.service.settings.remnawave.hwid_device_limit }}"
PARENT_CATEGORY="{{ us.service.category }}"
PARENT_SERVICE_ID="{{ us.service_id }}"
PARENT_US_ID="{{ us.id }}"
PARENT_USER_ID="{{ us.user_id }}"
# Pack history is queried for ACTIVATE/PROLONGATE of a MONTH parent.
# services.items is the whole services table: SHM adds LIMIT only when the
# object has one, and this template does not set one. Deleted rows stay in
# that list. Exactly one live well-formed addon reads that service. A deleted
# or malformed reference is ambiguous and keeps the panel limit. No live
# reference still reads purchases of this parent, so a missing catalog link
# cannot be treated as proof that no paid pack exists. Other events leave the
# sentinels below.
ADDON_HISTORY_MODE="skip"
ADDON_SERVICES_JSON="null"
ADDON_WITHDRAWS_JSON="null"
ADDON_MATCH_MODE="none"
ADDON_SERVICE_ID=""
ADDON_CATALOG_BYTES=""
# BEGIN_TESTABLE addon_match
# {{ IF event_name == 'ACTIVATE' OR event_name == 'PROLONGATE' }}
# {{ IF us.service.settings.remnawave.traffic_limit_strategy.upper == 'MONTH' }}
# {{ SET addon_well = 0 }}
# {{ SET addon_bad = 0 }}
# {{ SET addon_id = 0 }}
# {{ SET addon_bytes = 0 }}
# {{ SET addon_seen = 0 }}
# {{ FOREACH svc IN services.items }}
# {{ SET addon_seen = addon_seen + 1 }}
# {{ SET listed = 0 }}
# {{ IF svc.settings.traffic_addon }}
# {{ FOREACH pid IN svc.settings.traffic_addon.parent_service_ids }}
# {{ IF pid == us.service_id }}
# {{ SET listed = 1 }}
# {{ END }}
# {{ END }}
# {{ END }}
# {{ IF listed AND svc.deleted }}
# {{ SET addon_bad = addon_bad + 1 }}
# {{ END }}
# {{ IF listed AND ! svc.deleted }}
# {{ SET well = 1 }}
# {{ IF svc.service_id < 1 OR svc.service_id == us.service_id }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.category }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.settings.traffic_addon.brand }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.settings.traffic_addon.parent_category == us.service.category }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.settings.traffic_addon.bytes > 0 }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.settings.traffic_addon.strategy.upper == 'MONTH' }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.settings.traffic_addon.period == 'remnawave_monthly_reset' }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.settings.traffic_addon.reset_cron == '20 0 1 * *' }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.settings.traffic_addon.reset_timezone == 'UTC' }}
# {{ SET well = 0 }}
# {{ END }}
# {{ UNLESS svc.settings.traffic_addon.max_purchases_per_period == 1 }}
# {{ SET well = 0 }}
# {{ END }}
# {{ IF well }}
# {{ SET addon_well = addon_well + 1 }}
# {{ SET addon_id = svc.service_id }}
# {{ SET addon_bytes = svc.settings.traffic_addon.bytes }}
# {{ ELSE }}
# {{ SET addon_bad = addon_bad + 1 }}
# {{ END }}
# {{ END }}
# {{ END }}
# {{ IF addon_bad > 0 OR addon_well > 1 }}
ADDON_MATCH_MODE="ambiguous"
# {{ ELSIF addon_well == 1 }}
ADDON_MATCH_MODE="one"
ADDON_SERVICE_ID="{{ addon_id }}"
ADDON_CATALOG_BYTES="{{ addon_bytes }}"
ADDON_HISTORY_MODE="read"
ADDON_SERVICES_JSON="$(cat <<'__SHM_ADDON_SERVICES_JSON__'
__SHM_JSON__{{ toJson(user.services.items(where = { service_id = addon_id, status = 'ANY' }).pluck('pairs')) }}
__SHM_ADDON_SERVICES_JSON__
)"
ADDON_SERVICES_JSON="${ADDON_SERVICES_JSON#__SHM_JSON__}"
ADDON_WITHDRAWS_JSON="$(cat <<'__SHM_ADDON_WITHDRAWS_JSON__'
__SHM_JSON__{{ toJson(user.wd.items(where = { service_id = addon_id }).pluck('pairs')) }}
__SHM_ADDON_WITHDRAWS_JSON__
)"
ADDON_WITHDRAWS_JSON="${ADDON_WITHDRAWS_JSON#__SHM_JSON__}"
# {{ ELSE }}
ADDON_MATCH_MODE="unlinked"
ADDON_CATALOG_ROWS="{{ addon_seen }}"
ADDON_HISTORY_MODE="read"
ADDON_SERVICES_JSON="$(cat <<'__SHM_UNLINKED_SERVICES_JSON__'
__SHM_JSON__{{ SET unlinked_services = []; FOREACH row IN user.services.items(where = { status = 'ANY' }); IF row.settings.parent_user_service_id; unlinked_services.push(row.pairs); END; END; toJson(unlinked_services) }}
__SHM_UNLINKED_SERVICES_JSON__
)"
ADDON_SERVICES_JSON="${ADDON_SERVICES_JSON#__SHM_JSON__}"
ADDON_WITHDRAWS_JSON="$(cat <<'__SHM_UNLINKED_WITHDRAWS_JSON__'
__SHM_JSON__{{ SET unlinked_withdraws = []; FOREACH row IN user.wd.items; IF row.user_service_id; unlinked_withdraws.push(row.pairs); END; END; toJson(unlinked_withdraws) }}
__SHM_UNLINKED_WITHDRAWS_JSON__
)"
ADDON_WITHDRAWS_JSON="${ADDON_WITHDRAWS_JSON#__SHM_JSON__}"
# {{ END }}
# {{ END }}
# {{ END }}
# END_TESTABLE addon_match

# ---- server.settings.remnawave optional ----
REMNAWAVE_SHM_TZ="{{ server.settings.remnawave.shm_tz }}"
REMNAWAVE_EXPIRE_SAFETY_MINUTES="{{ server.settings.remnawave.expire_safety_minutes }}"

USERNAME="us_{{ us.id }}"
USER_SERVICE_ID="{{ us.id }}"
SANITIZE_USERNAME="{{ server.settings.remnawave.sanitize_username }}"
SANITIZE_USERNAME="${SANITIZE_USERNAME:-false}"
STATUS_ACTIVE="ACTIVE"
STATUS_DISABLED="DISABLED"

# Filled by _select_internal_squad_for_create before _build_create_payload.
SELECTED_INTERNAL_SQUAD_MODE=""
SELECTED_INTERNAL_SQUAD_NAME=""
SELECTED_INTERNAL_SQUAD_UUID=""
SELECTED_INTERNAL_SQUAD_MEMBERS=""
SELECTED_INTERNAL_SQUAD_LOAD=""

log() { echo "[$(date +'%F %T')] $*"; }
fail() { echo "ERROR: $*" >&2; exit 1; }

# fd 200 stays open until the process exits. Closing it, or removing the
# file, would let a second process lock a different inode under the same name.
TRAFFIC_LOCK_HELD=0
_traffic_lock_acquire() {
  local id="$1" dir wait path
  [[ "${TRAFFIC_LOCK_HELD}" == "0" ]] || fail "lock_nested"
  [[ "${id}" =~ ^[1-9][0-9]*$ ]] || fail "bad_lock_id"
  command -v flock >/dev/null 2>&1 || fail "lock_unavailable"
  dir="${TRAFFIC_LOCK_DIR:-/run/lock}"
  [[ "${dir}" =~ ^/[A-Za-z0-9_./+-]+$ && "${dir}" != *..* ]] || fail "lock_unavailable"
  wait="${TRAFFIC_LOCK_WAIT:-15}"
  [[ "${wait}" =~ ^[0-9]+$ ]] || fail "lock_unavailable"
  (( wait <= 20 )) || fail "lock_unavailable"
  path="${dir}/vff-traffic-${id}.lock"
  : >>"${path}" || fail "lock_unavailable"
  exec 200>>"${path}" || fail "lock_unavailable"
  flock -w "${wait}" 200 || fail "lock_timeout"
  TRAFFIC_LOCK_HELD=1
  log "traffic lock held parent_user_service_id=${id}"
}

_auth_header() {
  [[ -n "${REMNAWAVE_API_TOKEN:-}" ]] || fail "server.settings.remnawave.token is empty"
  echo "Authorization: Bearer ${REMNAWAVE_API_TOKEN}"
}

# curl inherits fd 200. A killed shell therefore keeps the traffic lock until
# the request ends. The cap is the same order as the addon template.
_panel_max_time() {
  local limit="${REMNAWAVE_HTTP_MAX_TIME:-20}"
  [[ "${limit}" =~ ^[1-9][0-9]*$ ]] || fail "bad_http_timeout"
  echo "${limit}"
}

_http_get()    { local p="$1"; shift; curl -skS --max-time "$(_panel_max_time)" -H "$(_auth_header)" "$@" "${PANEL_URL}${p}"; }
_http_post()   { local p="$1"; shift; curl -skS --max-time "$(_panel_max_time)" --fail-with-body -X POST -H "$(_auth_header)" -H 'Content-Type: application/json' "$@" "${PANEL_URL}${p}"; }
_http_patch()  { local p="$1"; shift; curl -skS --max-time "$(_panel_max_time)" --fail-with-body -X PATCH -H "$(_auth_header)" -H 'Content-Type: application/json' "$@" "${PANEL_URL}${p}"; }
_http_put()    { local p="$1"; shift; curl -skS --max-time "$(_panel_max_time)" --fail-with-body -X PUT -H "$(_auth_header)" -H 'Content-Type: application/json' "$@" "${PANEL_URL}${p}"; }
_http_delete() { local p="$1"; shift; curl -skS --max-time "$(_panel_max_time)" --fail-with-body -X DELETE -H "$(_auth_header)" "$@" "${PANEL_URL}${p}"; }

# Helpers

_sanitize_username() {
  local input="$1"
  local out=""
  local c
  for ((i=0; i<${#input}; i++)); do
    c="${input:$i:1}"
    if [[ "$c" =~ [a-zA-Z0-9_-] ]]; then
      out+="$c"
    else
      out+="_"
    fi
  done
  if (( ${#out} < 6 )); then
    out="${out}$(printf '%0.s_' $(seq $((6 - ${#out}))))"
  fi
  echo "$out"
}

if [[ "${SANITIZE_USERNAME}" == "true" ]]; then
  USERNAME_SANITIZED="$(_sanitize_username "${USERNAME}")"
else
  USERNAME_SANITIZED="${USERNAME}"
fi

# Expire: interpret {{ us.expire }} as LOCAL time in SHM TZ (or system TZ), then output UTC (Z)
_expire_iso() {
  local base="{{ us.expire }}"
  local mins="${REMNAWAVE_EXPIRE_SAFETY_MINUTES:-0}"

  [[ -n "${mins}" && "${mins}" != "null" ]] || mins=0

  local base_epoch
  if [[ -n "${REMNAWAVE_SHM_TZ:-}" && "${REMNAWAVE_SHM_TZ}" != "null" ]]; then
    base_epoch="$(TZ="${REMNAWAVE_SHM_TZ}" date -d "${base}" +%s)" || fail "cannot parse us.expire in ${REMNAWAVE_SHM_TZ}"
  else
    base_epoch="$(date -d "${base}" +%s)" || fail "cannot parse us.expire (system TZ)"
  fi

  local final_epoch=$(( base_epoch + mins*60 ))
  date -u -d "@${final_epoch}" +"%Y-%m-%dT%H:%M:%SZ"
}

_user_id_by_username() {
  local username="$1"
  local user_id
  user_id="$(_http_get "/api/users/by-username/${username}" | jq -r '.response.id // empty')"
  [[ "${user_id}" =~ ^[1-9][0-9]*$ ]] || fail "User not found: ${username}"
  echo "${user_id}"
}

# REMOVE-only lookup. Does not weaken _user_id_by_username.
# Returns 0 and sets REMNAWAVE_REMOVE_USER_ID when response.id is a numeric id.
# Returns 2 only for an exact HTTP 404 from a completed curl transfer.
# curl/network failure is fatal even if the write-out status looks like 404.
# HTTP 5xx, other statuses, malformed JSON, and HTTP 200 without response.id
# are fatal. The response body is not used to decide that a user is absent.
_lookup_user_id_for_remove() {
  local username="$1"
  local body_file http_code curl_rc user_id jq_rc
  REMNAWAVE_REMOVE_USER_ID=""
  body_file="$(mktemp)" || fail "User lookup failed for ${username}: mktemp failed"

  http_code="$(
    curl -skS --max-time "$(_panel_max_time)" -o "${body_file}" -w "%{http_code}" \
      -H "$(_auth_header)" \
      "${PANEL_URL}/api/users/by-username/${username}"
  )" && curl_rc=0 || curl_rc=$?

  if [[ "${curl_rc}" -ne 0 ]]; then
    rm -f "${body_file}"
    fail "User lookup failed for ${username}: curl exit ${curl_rc}"
  fi

  if [[ "${http_code}" == "404" ]]; then
    rm -f "${body_file}"
    return 2
  fi

  if [[ "${http_code}" != "200" ]]; then
    rm -f "${body_file}"
    fail "User lookup failed for ${username}: HTTP ${http_code}"
  fi

  user_id="$(jq -r '.response.id // empty' "${body_file}")" && jq_rc=0 || jq_rc=$?
  rm -f "${body_file}"
  if [[ "${jq_rc}" -ne 0 ]]; then
    fail "User lookup for ${username} returned HTTP 200 with malformed JSON"
  fi
  [[ "${user_id}" =~ ^[1-9][0-9]*$ ]] || fail "User lookup for ${username} returned HTTP 200 without a valid user id"
  REMNAWAVE_REMOVE_USER_ID="${user_id}"
  return 0
}

_subscription_json_by_username() {
  local username="$1"
  _http_get "/api/subscriptions/by-username/${username}"
}

_normalize_subscription_json() {
  jq '.response |= (if has("subscriptionUrl") then . + {subscription_url: .subscriptionUrl} else . end)'
}

_effective_internal_squad_name() {
  if [[ -n "${SERVICE_INTERNAL_SQUAD_NAME:-}" && "${SERVICE_INTERNAL_SQUAD_NAME}" != "null" ]]; then
    echo "${SERVICE_INTERNAL_SQUAD_NAME}"
  elif [[ -n "${DEFAULT_INTERNAL_SQUAD_NAME:-}" && "${DEFAULT_INTERNAL_SQUAD_NAME}" != "null" ]]; then
    echo "${DEFAULT_INTERNAL_SQUAD_NAME}"
  else
    fail "No internal squad configured: neither us.service.settings.remnawave.internal_squad_name nor us.service.settings.remnawave.internal_squad_pool_names nor server.settings.remnawave.default_internal_squad_name is set"
  fi
}

# Prints trimmed pool JSON and returns 0 when a pool value is present.
# Empty and JSON null mean the dynamic pool is not configured (not an error).
_internal_squad_pool_raw() {
  local raw="${SERVICE_INTERNAL_SQUAD_POOL_JSON:-}"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  if [[ -z "${raw}" || "${raw}" == "null" ]]; then
    return 1
  fi
  printf '%s' "${raw}"
}

_log_selected_internal_squad() {
  log "Internal squad selection mode: ${SELECTED_INTERNAL_SQUAD_MODE}"
  if [[ "${SELECTED_INTERNAL_SQUAD_MODE}" == "least_members" ]]; then
    log "Internal squad pool load: ${SELECTED_INTERNAL_SQUAD_LOAD}"
  fi
  if [[ -n "${SELECTED_INTERNAL_SQUAD_MEMBERS}" ]]; then
    log "Selected internal squad: ${SELECTED_INTERNAL_SQUAD_NAME} (members=${SELECTED_INTERNAL_SQUAD_MEMBERS})"
  else
    log "Selected internal squad: ${SELECTED_INTERNAL_SQUAD_NAME}"
  fi
}

_require_internal_squads_snapshot() {
  local squads_json="$1"
  [[ -n "${squads_json}" ]] || fail "Empty response from /api/internal-squads"
  jq -e '.response.internalSquads | type == "array"' >/dev/null 2>&1 <<<"${squads_json}" \
    || fail "Unexpected /api/internal-squads response"
}

_assign_named_internal_squad() {
  local squads_json="$1"
  local name="$2"
  local result ok
  result="$(jq -c --arg NAME "${name}" '
    [ .response.internalSquads[] | select(.name == $NAME) ] as $hits
    | if ($hits | length) == 0 then
        {ok: false, missing: true}
      elif ($hits[0].uuid | type) != "string" or $hits[0].uuid == "" then
        {ok: false, missing: false, error: ("Internal Squad has no uuid: " + $NAME)}
      else
        {
          ok: true,
          name: $NAME,
          uuid: $hits[0].uuid,
          members: (
            if ($hits[0].info.membersCount | type) == "number" then
              $hits[0].info.membersCount
            else
              null
            end
          )
        }
      end
  ' <<<"${squads_json}")" || fail "Failed to parse /api/internal-squads response"
  ok="$(jq -r '.ok' <<<"${result}")"
  if [[ "${ok}" != "true" ]]; then
    if [[ "$(jq -r '.missing // false' <<<"${result}")" == "true" ]]; then
      fail "Internal Squad '${name}' not found on panel ${PANEL_URL}"
    fi
    fail "$(jq -r '.error' <<<"${result}")"
  fi
  SELECTED_INTERNAL_SQUAD_NAME="$(jq -r '.name' <<<"${result}")"
  SELECTED_INTERNAL_SQUAD_UUID="$(jq -r '.uuid' <<<"${result}")"
  SELECTED_INTERNAL_SQUAD_MEMBERS="$(jq -r 'if .members == null then "" else (.members | tostring) end' <<<"${result}")"
  SELECTED_INTERNAL_SQUAD_LOAD=""
}

_assign_least_members_internal_squad() {
  local squads_json="$1"
  local pool_json="$2"
  local result ok
  jq -e 'type' >/dev/null 2>&1 <<<"${pool_json}" \
    || fail "Invalid internal_squad_pool_names: not valid JSON"
  result="$(jq -c --argjson POOL "${pool_json}" '
    def bad($msg): {ok: false, error: $msg};
    if ($POOL | type) != "array" then
      bad("Invalid internal_squad_pool_names: must be a JSON array of squad names")
    elif ($POOL | length) == 0 then
      bad("Invalid internal_squad_pool_names: empty array")
    elif any($POOL[]; type != "string") then
      bad("Invalid internal_squad_pool_names: every item must be a non-empty string")
    elif any($POOL[]; length == 0) then
      bad("Invalid internal_squad_pool_names: contains an empty string")
    elif any($POOL[]; . != gsub("^[[:space:]]+|[[:space:]]+$"; "")) then
      bad("Invalid internal_squad_pool_names: name has leading or trailing whitespace")
    elif ($POOL | length) != ($POOL | unique | length) then
      bad("Invalid internal_squad_pool_names: duplicate names")
    else
      .response.internalSquads as $squads
      | [ $POOL[] as $name
          | [ $squads[] | select(.name == $name) ] as $hits
          | if ($hits | length) == 0 then
              {missing: $name}
            elif ($hits[0].uuid | type) != "string" or $hits[0].uuid == "" then
              {bad_uuid: $name}
            elif ($hits[0].info.membersCount | type) != "number" then
              {bad_members: $name}
            else
              {name: $name, uuid: $hits[0].uuid, members: $hits[0].info.membersCount}
            end
        ] as $rows
      | if any($rows[]; has("missing")) then
          bad("Configured internal squad not found on panel: " + ([$rows[] | select(has("missing")) | .missing] | join(", ")))
        elif any($rows[]; has("bad_uuid")) then
          bad("Internal squad has no uuid: " + ([$rows[] | select(has("bad_uuid")) | .bad_uuid] | join(", ")))
        elif any($rows[]; has("bad_members")) then
          bad("Internal squad membersCount is not a number: " + ([$rows[] | select(has("bad_members")) | .bad_members] | join(", ")))
        else
          ($rows | sort_by(.members, .name) | .[0]) as $best
          | {
              ok: true,
              name: $best.name,
              uuid: $best.uuid,
              members: $best.members,
              load: ($rows | map("\(.name)=\(.members)") | join(", "))
            }
        end
    end
  ' <<<"${squads_json}")" || fail "Failed to evaluate internal squad pool"
  ok="$(jq -r '.ok' <<<"${result}")"
  if [[ "${ok}" != "true" ]]; then
    local err
    err="$(jq -r '.error // "internal squad pool selection failed"' <<<"${result}")"
    case "${err}" in
      "Configured internal squad not found on panel:"*)
        fail "${err} (${PANEL_URL})"
        ;;
    esac
    fail "${err}"
  fi
  SELECTED_INTERNAL_SQUAD_NAME="$(jq -r '.name' <<<"${result}")"
  SELECTED_INTERNAL_SQUAD_UUID="$(jq -r '.uuid' <<<"${result}")"
  SELECTED_INTERNAL_SQUAD_MEMBERS="$(jq -r '.members | tostring' <<<"${result}")"
  SELECTED_INTERNAL_SQUAD_LOAD="$(jq -r '.load' <<<"${result}")"
}

# One snapshot per CREATE. Sets SELECTED_INTERNAL_SQUAD_* for _build_create_payload.
_select_internal_squad_for_create() {
  local squads_json pool_json fallback_name
  squads_json="$(_http_get "/api/internal-squads")"
  _require_internal_squads_snapshot "${squads_json}"

  if [[ -n "${SERVICE_INTERNAL_SQUAD_NAME:-}" && "${SERVICE_INTERNAL_SQUAD_NAME}" != "null" ]]; then
    SELECTED_INTERNAL_SQUAD_MODE="fixed"
    _assign_named_internal_squad "${squads_json}" "${SERVICE_INTERNAL_SQUAD_NAME}"
  elif pool_json="$(_internal_squad_pool_raw)"; then
    SELECTED_INTERNAL_SQUAD_MODE="least_members"
    _assign_least_members_internal_squad "${squads_json}" "${pool_json}"
  else
    fallback_name="$(_effective_internal_squad_name)"
    SELECTED_INTERNAL_SQUAD_MODE="fallback"
    _assign_named_internal_squad "${squads_json}" "${fallback_name}"
  fi
  _log_selected_internal_squad
}

_effective_external_squad_name() {
  if [[ -n "${SERVICE_EXTERNAL_SQUAD_NAME:-}" && "${SERVICE_EXTERNAL_SQUAD_NAME}" != "null" ]]; then
    echo "${SERVICE_EXTERNAL_SQUAD_NAME}"
  else
    echo ""
  fi
}

_effective_traffic_limit_bytes() {
  local v="${SERVICE_TRAFFIC_LIMIT_BYTES:-}"
  [[ -n "${v}" && "${v}" != "null" ]] || { echo "0"; return; }

  [[ "${v}" =~ ^[0-9]+$ ]] || fail "Invalid traffic_limit_bytes: '${v}' (must be non-negative integer)"
  echo "${v}"
}

# One GET for ACTIVATE/PROLONGATE. BLOCK still uses _user_id_by_username.
_load_panel_user() {
  local username="$1"
  local body
  body="$(_http_get "/api/users/by-username/${username}")" || fail "User lookup failed for ${username}"
  PANEL_USER_ID="$(jq -r '.response.id // empty' <<<"${body}")" || fail "User lookup failed for ${username}"
  [[ "${PANEL_USER_ID}" =~ ^[1-9][0-9]*$ ]] || fail "User not found: ${username}"
  PANEL_TRAFFIC_LIMIT="$(jq -r 'if (.response.trafficLimitBytes | type) == "number" then (.response.trafficLimitBytes | tostring) else "" end' <<<"${body}")" || fail "User lookup failed for ${username}"
  PANEL_RESET_AT="$(jq -r 'if (.response.lastTrafficResetAt | type) == "string" then .response.lastTrafficResetAt else "" end' <<<"${body}")" || fail "User lookup failed for ${username}"
}

_now_epoch() {
  if [[ -n "${TRAFFIC_ADDON_CLOCK_FILE:-}" ]]; then
    date -u -d "$(<"${TRAFFIC_ADDON_CLOCK_FILE}")" +%s
  else
    date -u +%s
  fi
}

# Epoch of a SHM civil timestamp in REMNAWAVE_SHM_TZ. Fails closed: a bad
# zone, a shifted calendar date, or a non-canonical time is not an epoch.
_shm_civil_epoch() {
  local raw="$1" tz="$2" epoch back pattern
  pattern='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$'
  [[ "${raw}" =~ ${pattern} ]] || return 1
  [[ "${tz}" =~ ^[A-Za-z0-9_+/-]+$ ]] || return 1
  [[ "${tz}" != *..* && -e "/usr/share/zoneinfo/${tz}" ]] || return 1
  epoch="$(TZ="${tz}" date -d "${raw}" +%s 2>/dev/null)" || return 1
  [[ "${epoch}" =~ ^[0-9]+$ ]] || return 1
  back="$(TZ="${tz}" date -d "@${epoch}" +'%Y-%m-%d %H:%M:%S' 2>/dev/null)" || return 1
  [[ "${back}" == "${raw}" ]] || return 1
  printf '%s\n' "${epoch}"
}

# 0 when expire is valid SHM local time strictly before the pack's UTC end.
_expire_before_period_end() {
  local raw="$1" end="$2" epoch end_epoch
  [[ -n "${REMNAWAVE_SHM_TZ:-}" && "${REMNAWAVE_SHM_TZ}" != "null" ]] || return 1
  epoch="$(_shm_civil_epoch "${raw}" "${REMNAWAVE_SHM_TZ}")" || return 1
  end_epoch="$(date -u -d "${end}" +%s 2>/dev/null)" || return 1
  (( epoch < end_epoch ))
}

# 0: the pack still belongs to the open Remnawave month.
# 1: the pack is outside that month and its reset is already confirmed.
# 2: the clock or the bounds cannot be read.
_pack_applies_now() {
  local start="$1"
  local end="$2"
  local now start_epoch end_epoch reset_epoch
  now="$(_now_epoch)" || return 2
  start_epoch="$(date -u -d "${start}" +%s)" || return 2
  end_epoch="$(date -u -d "${end}" +%s)" || return 2
  if (( now < start_epoch )); then
    return 1
  fi
  if (( now < end_epoch )); then
    return 0
  fi
  if [[ -z "${PANEL_RESET_AT}" ]]; then
    return 0
  fi
  reset_epoch="$(date -u -d "${PANEL_RESET_AT}" +%s)" || return 0
  if (( reset_epoch < end_epoch )); then
    return 0
  fi
  return 1
}

# Purchase settings are rendered by Template Toolkit. Spool parses the
# template again on every attempt, inside SSH send, so a retry sees a new
# snapshot. After the shared lock, expire, status and withdrawals come from
# the user API. Settings stay from the rendering: the user API does not
# return them. One user_service_id is one purchase. An unknown paid pack, a
# missing row, or a response we cannot read is a temporary failure. The
# stale snapshot is not used as a fallback. A parent with no catalog link
# still refreshes every rendered purchase by that row's own service id, so a
# payment that landed after the render is visible. An empty unlinked render
# cannot prove that a pack is absent. Non-MONTH tariffs never reach the query.
_history_page_limit() {
  local limit="${SHM_LIST_LIMIT:-100}"
  [[ "${limit}" =~ ^[1-9][0-9]*$ ]] || fail "bad_history_limit"
  (( limit <= 1000 )) || fail "bad_history_limit"
  printf '%s\n' "${limit}"
}

_refresh_addon_history() {
  local rows_json kind id dest code encoded page items count offset pages limit
  local expected page_items row_service bound filter_service merge_addon
  local live='[]' paid='[]' merged unlinked=0 filters=()
  if [[ "${ADDON_MATCH_MODE}" == "unlinked" ]]; then
    unlinked=1
  elif [[ ! "${ADDON_SERVICE_ID}" =~ ^[1-9][0-9]*$ ]]; then
    return 2
  fi
  rows_json="${ADDON_SERVICES_JSON#__SHM_JSON__}"
  if [[ -z "${rows_json//[[:space:]]/}" ]]; then
    rows_json='[]'
  fi
  kind="$(jq -r '
    if type == "array" then
      if any(.[]; (type != "object")
        or ((.user_service_id | tostring) | test("^[1-9][0-9]*$") | not)
        or (.settings | type) != "object") then "bad"
      elif (map(.user_service_id | tostring) | unique | length) != length then "bad"
      else "ok" end
    elif type == "object"
      and ((.user_service_id | tostring) | test("^[1-9][0-9]*$"))
      and (.settings | type) == "object" then "one"
    else "bad" end
  ' <<<"${rows_json}" 2>/dev/null)" || kind="bad"
  if [[ "${kind}" == "bad" ]]; then
    return 2
  fi
  if [[ "${kind}" == "one" ]]; then
    rows_json="$(jq -c '[.]' <<<"${rows_json}")" || fail "addon history refresh failed"
  fi
  if [[ "${unlinked}" -eq 1 ]]; then
    if ! jq -e 'type == "array" and length > 0 and all(.[]; (.service_id | tostring) | test("^[1-9][0-9]*$"))' <<<"${rows_json}" >/dev/null; then
      return 2
    fi
  fi
  limit="$(_history_page_limit)"
  while IFS=$'\t' read -r id row_service; do
    [[ -n "${id}" ]] || continue
    bound="${ADDON_SERVICE_ID}"
    if [[ "${unlinked}" -eq 1 ]]; then
      bound="${row_service}"
    fi
    dest="$(mktemp)" || fail "addon history refresh failed"
    encoded="$(jq -rn --arg id "${id}" '{user_service_id: ($id | tonumber)} | @uri')" || {
      rm -f "${dest}"
      fail "addon history refresh failed"
    }
    code="$(curl -skS --max-time "$(_panel_max_time)" -o "${dest}" -w "%{http_code}" \
      -H "session-id: ${SESSION_ID}" \
      "${API_URL}/shm/v1/user/service?filter=${encoded}")" || code="000"
    code="${code//$'\r'/}"
    if [[ "${code}" != "200" ]]; then
      rm -f "${dest}"
      fail "addon history refresh failed"
    fi
    if ! jq -e --arg id "${id}" --arg addon "${bound}" '
      (.data | type) == "array" and (.data | length) == 1
      and (.data[0].user_service_id | tostring) == $id
      and ((.data[0].service_id | tostring) == $addon)
      and ((.data[0].status) as $status
        | ["INIT","NOT PAID","PROGRESS","ACTIVE","BLOCK","REMOVED","ERROR"] | index($status) != null)
      and (.data[0] | has("expire"))
      and ((.data[0].expire == null) or ((.data[0].expire | type) == "string"))
    ' "${dest}" >/dev/null; then
      rm -f "${dest}"
      fail "addon history refresh failed"
    fi
    live="$(jq -c --argjson row "$(jq -c '.data[0] | {user_service_id, status, expire}' "${dest}")" '. + [$row]' <<<"${live}")" || {
      rm -f "${dest}"
      fail "addon history refresh failed"
    }
    rm -f "${dest}"
  done < <(jq -r '.[] | [(.user_service_id | tostring), (.service_id | tostring)] | @tsv' <<<"${rows_json}")

  if [[ "${unlinked}" -eq 1 ]]; then
    mapfile -t filters < <(jq -r '[.[].service_id | tostring] | unique | .[]' <<<"${rows_json}")
  else
    filters=("${ADDON_SERVICE_ID}")
  fi
  for filter_service in "${filters[@]}"; do
  encoded="$(jq -rn --arg addon "${filter_service}" '{service_id: ($addon | tonumber)} | @uri')" || fail "addon history refresh failed"
  offset=0
  pages=0
  expected=""
  while (( pages < 20 )); do
    dest="$(mktemp)" || fail "addon history refresh failed"
    code="$(curl -skS --max-time "$(_panel_max_time)" -o "${dest}" -w "%{http_code}" \
      -H "session-id: ${SESSION_ID}" \
      "${API_URL}/shm/v1/user/withdraw?limit=${limit}&offset=${offset}&filter=${encoded}")" || code="000"
    code="${code//$'\r'/}"
    if [[ "${code}" != "200" ]]; then
      rm -f "${dest}"
      fail "addon history refresh failed"
    fi
    if ! jq -e --arg addon "${filter_service}" '
      def money:
        (if type == "number" then tostring elif type == "string" then . else "" end)
        | test("^[0-9]+(\\.[0-9]{1,2})?$");
      (.data | type) == "array"
      and (.items | type) == "number" and (.items | floor) == .items and .items >= 0
      and all(.data[];
        type == "object"
        and ((.user_service_id | tostring) | test("^[1-9][0-9]*$"))
        and ((.service_id | tostring) == $addon)
        and (.withdraw_id | type) == "number" and (.withdraw_id | floor) == .withdraw_id and .withdraw_id > 0
        and (.user_id | type) == "number" and (.user_id | floor) == .user_id and .user_id > 0
        and (.withdraw_date | type) == "string" and (.withdraw_date | length) > 0
        and (.total | money))
      and (([.data[].withdraw_id] | unique | length) == (.data | length))
    ' "${dest}" >/dev/null; then
      rm -f "${dest}"
      fail "addon history refresh failed"
    fi
    page="$(jq -c '.data' "${dest}")" || { rm -f "${dest}"; fail "addon history refresh failed"; }
    page_items="$(jq -r '.items | tostring' "${dest}")" || { rm -f "${dest}"; fail "addon history refresh failed"; }
    count="$(jq -r 'length' <<<"${page}")" || { rm -f "${dest}"; fail "addon history refresh failed"; }
    rm -f "${dest}"
    if [[ -z "${expected}" ]]; then
      expected="${page_items}"
    elif [[ "${expected}" != "${page_items}" ]]; then
      fail "addon history refresh failed"
    fi
    if (( count > limit || offset + count > expected )); then
      fail "addon history refresh failed"
    fi
    if (( count < limit && offset + count != expected )); then
      fail "addon history refresh failed"
    fi
    if ! jq -e -n --argjson page "${page}" --argjson paid "${paid}" '
      all($page[]; . as $row | all($paid[]; .withdraw_id != $row.withdraw_id))
    ' >/dev/null; then
      fail "addon history refresh failed"
    fi
    paid="$(jq -c --argjson page "${page}" '. + $page' <<<"${paid}")" || fail "addon history refresh failed"
    pages=$((pages + 1))
    offset=$((offset + count))
    if (( offset == expected )); then
      break
    fi
    if (( count == 0 )); then
      fail "addon history refresh failed"
    fi
  done
  if [[ -z "${expected}" ]] || (( offset != expected )); then
    fail "addon history refresh failed"
  fi
  done
  merge_addon="${ADDON_SERVICE_ID}"
  if [[ "${unlinked}" -eq 1 ]]; then
    merge_addon=""
  fi
  merged="$(jq -c -n --argjson rows "${rows_json}" --argjson live "${live}" --argjson paid "${paid}" --arg self "${ADDON_US_ID:-}" --arg addon "${merge_addon}" '
    def cents:
      (if type == "number" then tostring elif type == "string" then . else "" end) as $t
      | if ($t | test("^[0-9]+(\\.[0-9]{1,2})?$")) then
          $t | capture("^(?<w>[0-9]+)(?:\\.(?<f>[0-9]{1,2}))?$") as $p
          | ($p.w | tonumber) * 100 + ((($p.f // "") + "00")[0:2] | tonumber)
        else -1 end;
    def dated: (.withdraw_date | type) == "string" and (.withdraw_date | length) > 0;
    ($rows | map(.user_service_id | tostring)) as $ids
    | (reduce $live[] as $row ({}; .[$row.user_service_id | tostring] = $row)) as $by
    | if any($paid[];
        (if $addon == "" then false else ((.service_id | tostring) != $addon) end)
        or ((.withdraw_id | type) != "number")
        or ((.user_id | type) != "number")
        or ((.withdraw_date | type) != "string")
        or ((.withdraw_date | length) == 0)
        or ((.total | cents) < 0)
      ) then error("withdraw") else . end
    | [ $paid[] | select(
        ((.user_service_id | tostring) as $id | ($ids | index($id)) == null)
        and ($self == "" or (.user_service_id | tostring) != $self)
        and dated
        and ($addon == "" or ((.service_id | tostring) == $addon))
        and ((.total | cents) > 0)
      ) ] as $unknown
    | if ($unknown | length) > 0 then error("unknown") else . end
    | [ $rows[] | . as $row
        | ($by[$row.user_service_id | tostring]) as $cur
        | if $cur == null then error("missing")
          else .status = $cur.status
            | .expire = (if ($cur.expire | type) == "string" then $cur.expire else "" end)
          end
      ]
    | {services: ., withdraws: $paid}
  ')" || fail "addon history refresh failed"
  ADDON_SERVICES_JSON="$(jq -c '.services' <<<"${merged}")" || fail "addon history refresh failed"
  ADDON_WITHDRAWS_JSON="$(jq -c '.withdraws' <<<"${merged}")" || fail "addon history refresh failed"
}

# Prints "use <bytes>" or "preserve". A non-MONTH tariff gets the catalog
# value and does not read pack history. An ambiguous catalog keeps the panel
# limit. No live addon still consults purchases of this parent: a paid pack
# is kept, and only a history re-read after the lock with no current pack
# applies the catalog base. That is what lets an ordinary subscription and a
# previously unlimited Friends Connect promotion receive the base limit. A
# refresh that did not run is not proof that a paid pack is absent, so an
# elevated panel is kept. Unreadable history prints preserve.
# BEGIN_TESTABLE addon_limit_decision
_addon_limit_decision() {
  local base="$1"
  if [[ "$(_effective_traffic_limit_strategy)" != "MONTH" ]]; then
    echo "use ${base}"
    return 0
  fi
  if [[ "${ADDON_MATCH_MODE}" == "ambiguous" ]]; then
    echo "preserve"
    return 0
  fi
  if [[ "${ADDON_MATCH_MODE}" == "one" ]]; then
    if [[ "${ADDON_HISTORY_MODE}" != "read" || ! "${ADDON_SERVICE_ID}" =~ ^[1-9][0-9]*$ || ! "${ADDON_CATALOG_BYTES}" =~ ^[1-9][0-9]*$ ]]; then
      echo "preserve"
      return 0
    fi
  elif [[ "${ADDON_MATCH_MODE}" == "unlinked" ]]; then
    if [[ "${ADDON_HISTORY_MODE}" != "read" ]]; then
      echo "preserve"
      return 0
    fi
  else
    echo "use ${base}"
    return 0
  fi
  local refresh_rc=0
  set +e
  _refresh_addon_history
  refresh_rc=$?
  set -e
  if [[ "${refresh_rc}" -ne 0 && "${refresh_rc}" -ne 2 ]]; then
    fail "addon history refresh failed"
  fi
  if [[ "${refresh_rc}" -eq 2 && "${ADDON_MATCH_MODE}" == "unlinked" ]]; then
    # The rendering is from before the shared lock. It does not prove that
    # the unpaid purchase stayed unpaid. Keep a panel that is already above
    # the catalog base. Zero and any limit that is not above the base still
    # become the base, including a Friends Connect promotion.
    if [[ "${PANEL_TRAFFIC_LIMIT}" =~ ^[1-9][0-9]*$ && "${base}" =~ ^[0-9]+$ ]] && (( PANEL_TRAFFIC_LIMIT > base )); then
      echo "preserve"
      return 0
    fi
  fi
  # toJson returns nothing for an empty list, so a blank value is a successful
  # empty history. JSON null and any other non-JSON value stay unreadable.
  local rows_json="${ADDON_SERVICES_JSON}"
  local withdraws_json="${ADDON_WITHDRAWS_JSON}"
  if [[ -z "${rows_json//[[:space:]]/}" ]]; then
    rows_json="[]"
  fi
  if [[ -z "${withdraws_json//[[:space:]]/}" ]]; then
    withdraws_json="[]"
  fi
  local classified
  if ! classified="$(jq -n -er --arg parent "${PARENT_US_ID}" --arg user "${PARENT_USER_ID}" --arg addon "${ADDON_SERVICE_ID}" --arg mode "${ADDON_MATCH_MODE}" --argjson rows "${rows_json}" --argjson withdraws "${withdraws_json}" '
    def as_rows:
      if type == "array" then .
      elif type == "object" and .user_service_id != null then [.]
      elif type == "object" then [ .[] ]
      else error("shape") end;
    def as_withdraws:
      if type == "array" then .
      elif type == "object" and .withdraw_id != null then [.]
      elif type == "object" then [ .[] ]
      else error("shape") end;
    def cents:
      (if type == "number" then tostring elif type == "string" then . else "" end) as $t
      | if ($t | test("^[0-9]+(\\.[0-9]{1,2})?$")) then
          $t | capture("^(?<w>[0-9]+)(?:\\.(?<f>[0-9]{1,2}))?$") as $p
          | ($p.w | tonumber) * 100 + ((($p.f // "") + "00")[0:2] | tonumber)
        else -1 end;
    def month_end($period):
      ($period[0:4] | tonumber) as $y
      | ($period[5:7] | tonumber) as $m
      | if $m == 12 then "\($y + 1)-01-01T00:20:00Z"
        else "\($y)-\(((($m + 1) | if . < 10 then "0\(.)" else "\(.)" end)))-01T00:20:00Z"
        end;
    def safeint: type == "number" and (floor == .) and . > 0 and . <= 9007199254740991;
    def settings_ok:
      type == "object"
      and (.parent_user_service_id | tostring) == $parent
      and (.period | type == "string" and test("^[0-9]{4}-[0-9]{2}$"))
      and .period_starts_at == (.period + "-01T00:20:00Z")
      and .period_ends_at == month_end(.period)
      and (.base_limit_bytes | safeint)
      and (.addon_bytes | safeint)
      and (.applied_limit_bytes | safeint)
      and .applied_limit_bytes == (.base_limit_bytes + .addon_bytes)
      and ((.expected_amount | cents) > 0);
    ($rows | as_rows) as $services
    | ($withdraws | as_withdraws) as $paid
    | reduce $services[] as $row ({items:[]};
          if ($row | type) != "object" or ($mode != "unlinked" and ($row.service_id | tostring) != $addon) then error("row")
          elif ($row.settings | type) != "object" then error("settings")
          elif ($row.settings.parent_user_service_id | tostring) != $parent then .
          elif ($row.settings | settings_ok | not) then error("settings")
          else
            [ $paid[] | select((.user_service_id | tostring) == ($row.user_service_id | tostring)) ] as $mine
            | if any($mine[]; (.withdraw_date | type) == "string" and (.withdraw_date | length) > 0 and ((.total | cents) <= 0)) then error("withdraw")
            else
              ( [ $mine[] | select(
                  (.withdraw_date | type) == "string" and (.withdraw_date | length) > 0
                  and (.withdraw_id | type) == "number" and .withdraw_id > 0
                  and (.user_id | tostring) == $user
                  and (.service_id | tostring) == ($row.service_id | tostring)
                  and (.total | cents) == ($row.settings.expected_amount | cents)
                ) ] | length ) as $matches
              | ( [ $mine[] | select((.withdraw_date | type) == "string" and (.withdraw_date | length) > 0) ] | length ) as $dated
              | if $matches > 0 and (( $row.status | ascii_upcase ) == "ACTIVE" or ($row.status | ascii_upcase) == "REMOVED" or ($row.status | ascii_upcase) == "PROGRESS") then
                  .items += [{kind:"grant", applied: ($row.settings.applied_limit_bytes | tostring), base: ($row.settings.base_limit_bytes | tostring), addon: ($row.settings.addon_bytes | tostring), start:$row.settings.period_starts_at, end:$row.settings.period_ends_at, expire:(if ($row.expire | type) == "string" then $row.expire else "" end)}]
                elif $dated > 0 then
                  .items += [{kind:"bad", start:$row.settings.period_starts_at, end:$row.settings.period_ends_at}]
                else . end
              end
          end
        )
  ' )"; then
    echo "preserve"
    return 0
  fi
  local action
  action="$(jq -r '.action // "candidates"' <<<"${classified}")" || { echo "preserve"; return 0; }
  if [[ "${action}" == "use" ]]; then
    echo "use ${base}"
    return 0
  fi
  local bad=0
  local grants=()
  local early=()
  local line kind start end raw_expire item rc
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    kind="$(jq -r '.kind' <<<"${line}")" || { echo "preserve"; return 0; }
    start="$(jq -r '.start' <<<"${line}")" || { echo "preserve"; return 0; }
    end="$(jq -r '.end' <<<"${line}")" || { echo "preserve"; return 0; }
    set +e
    _pack_applies_now "${start}" "${end}"
    rc=$?
    set -e
    if [[ "${rc}" -eq 1 ]]; then
      continue
    fi
    if [[ "${rc}" -ne 0 ]]; then
      echo "preserve"
      return 0
    fi
    if [[ "${kind}" == "bad" ]]; then
      bad=1
    elif [[ "${kind}" == "grant" ]]; then
      item="$(jq -r '.applied + ":" + .base + ":" + .addon' <<<"${line}")" || { echo "preserve"; return 0; }
      raw_expire="$(jq -r '.expire // ""' <<<"${line}")" || { echo "preserve"; return 0; }
      if _expire_before_period_end "${raw_expire}" "${end}"; then
        early+=("${item}")
      else
        grants+=("${item}")
      fi
    else
      echo "preserve"
      return 0
    fi
  done < <(jq -c '.items[]?' <<<"${classified}")
  if [[ "${bad}" -ne 0 || $(( ${#grants[@]} + ${#early[@]} )) -gt 1 ]]; then
    echo "preserve"
    return 0
  fi
  if [[ "${#grants[@]}" -eq 0 && "${#early[@]}" -eq 0 ]]; then
    echo "use ${base}"
    return 0
  fi
  local applied settings_base addon_bytes rest
  if [[ "${#early[@]}" -eq 1 ]]; then
    applied="${early[0]%%:*}"
    rest="${early[0]#*:}"
    settings_base="${rest%%:*}"
    addon_bytes="${rest#*:}"
    if [[ "${settings_base}" != "${base}" ]]; then
      echo "preserve"
      return 0
    fi
    if [[ ! "${PANEL_TRAFFIC_LIMIT}" =~ ^[0-9]+$ ]]; then
      fail "panel traffic limit is unreadable; refusing to replace it"
    fi
    # Deferred early removal still shows the paid total. Completed early
    # removal already shows the saved base and must not be raised again.
    if [[ "${PANEL_TRAFFIC_LIMIT}" == "${applied}" ]]; then
      echo "use ${applied}"
      return 0
    fi
    if [[ "${PANEL_TRAFFIC_LIMIT}" == "${settings_base}" ]]; then
      echo "use ${settings_base}"
      return 0
    fi
    echo "preserve"
    return 0
  fi
  applied="${grants[0]%%:*}"
  rest="${grants[0]#*:}"
  settings_base="${rest%%:*}"
  addon_bytes="${rest#*:}"
  if [[ "${settings_base}" != "${base}" ]]; then
    echo "preserve"
    return 0
  fi
  if [[ ! "${PANEL_TRAFFIC_LIMIT}" =~ ^[0-9]+$ ]]; then
    fail "panel traffic limit is unreadable; refusing to replace it"
  fi
  if [[ "${PANEL_TRAFFIC_LIMIT}" == "${settings_base}" || "${PANEL_TRAFFIC_LIMIT}" == "${applied}" ]]; then
    echo "use ${applied}"
    return 0
  fi
  echo "preserve"
}
# END_TESTABLE addon_limit_decision

_prepare_update_limit() {
  local base decision
  base="$(_effective_traffic_limit_bytes)"
  decision="$(_addon_limit_decision "${base}")" || fail "addon limit decision failed"
  case "${decision}" in
    use\ [0-9]*)
      UPDATE_TRAFFIC_LIMIT="${decision#use }"
      ;;
    preserve)
      [[ "${PANEL_TRAFFIC_LIMIT}" =~ ^[0-9]+$ ]] || fail "panel traffic limit is unreadable; refusing to replace it"
      UPDATE_TRAFFIC_LIMIT="${PANEL_TRAFFIC_LIMIT}"
      ;;
    *)
      fail "addon limit decision is unreadable"
      ;;
  esac
  log "Update traffic limit bytes: ${UPDATE_TRAFFIC_LIMIT}"
}

_effective_traffic_limit_strategy() {
  local v="${SERVICE_TRAFFIC_LIMIT_STRATEGY:-}"
  [[ -n "${v}" && "${v}" != "null" ]] || { echo "NO_RESET"; return; }

  v="$(echo "${v}" | tr '[:lower:]' '[:upper:]')"
  case "${v}" in
    NO_RESET|DAY|WEEK|MONTH)
      echo "${v}"
      ;;
    *)
      fail "Invalid traffic_limit_strategy: '${v}' (allowed: NO_RESET, DAY, WEEK, MONTH)"
      ;;
  esac
}

# Validate in the current shell (not in $(...)): `local x="$(fail)"` would swallow exit.
_validate_hwid_device_limit() {
  local v="${SERVICE_HWID_DEVICE_LIMIT:-}"
  if [[ -z "${v}" || "${v}" == "null" ]]; then
    return 0
  fi
  [[ "${v}" =~ ^[0-9]+$ ]] || fail "Invalid hwid_device_limit: '${v}' (must be non-negative integer or null)"
}

# Prints empty string for absent/null (panel default), otherwise a non-negative integer.
# Does not use 0 as a fallback for a missing setting.
_effective_hwid_device_limit() {
  _validate_hwid_device_limit
  local v="${SERVICE_HWID_DEVICE_LIMIT:-}"
  if [[ -z "${v}" || "${v}" == "null" ]]; then
    echo ""
    return
  fi
  echo "${v}"
}

_hwid_device_limit_log_label() {
  _validate_hwid_device_limit
  local v="${SERVICE_HWID_DEVICE_LIMIT:-}"
  if [[ -z "${v}" || "${v}" == "null" ]]; then
    echo "panel default"
  elif [[ "${v}" == "0" ]]; then
    echo "disabled (0)"
  else
    echo "${v}"
  fi
}

_log_effective_limits() {
  log "Effective traffic limit bytes: $(_effective_traffic_limit_bytes)"
  log "Effective traffic reset strategy: $(_effective_traffic_limit_strategy)"
  log "Effective HWID device limit: $(_hwid_device_limit_log_label)"
}

# Резолв UUID по имени отдельным GET. CREATE его не вызывает:
# UUID уже выбран из snapshot в _select_internal_squad_for_create.
_resolve_internal_squad_uuid_by_name() {
  local squad_name="$1"
  [[ -n "${squad_name:-}" ]] || fail "internal squad name is empty"

  local uuid
  uuid="$(_http_get "/api/internal-squads" \
    | jq -r --arg NAME "${squad_name}" '.response.internalSquads[] | select(.name==$NAME) | .uuid' \
    | head -n1)"

  [[ -n "${uuid}" ]] || fail "Internal Squad '${squad_name}' not found on panel ${PANEL_URL}"
  echo "${uuid}"
}

# Резолвим UUID внешнего сквада по точному ИМЕНИ (без кеша, без серверного fallback)
_resolve_external_squad_uuid_by_name() {
  local squad_name="$1"
  [[ -n "${squad_name:-}" ]] || fail "external squad name is empty"

  local uuid
  uuid="$(_http_get "/api/external-squads" \
    | jq -r --arg NAME "${squad_name}" '.response.externalSquads[] | select(.name==$NAME) | .uuid' \
    | head -n1)"

  [[ -n "${uuid}" ]] || fail "External Squad '${squad_name}' not found on panel ${PANEL_URL}"
  echo "${uuid}"
}

# Actions (Remnawave 3.x numeric userId)
_require_user_id() {
  local user_id="$1"
  [[ "${user_id}" =~ ^[1-9][0-9]*$ ]] || fail "Invalid Remnawave user id: '${user_id}'"
}

_revoke_user_subscription() { local user_id="$1"; _require_user_id "${user_id}"; _http_post "/api/users/${user_id}/actions/revoke" --data '{}' >/dev/null; }
_delete_user()              { local user_id="$1"; _require_user_id "${user_id}"; _http_delete "/api/users/${user_id}" >/dev/null; }
_reset_user_traffic()       { local user_id="$1"; _require_user_id "${user_id}"; _http_post "/api/users/${user_id}/actions/reset-traffic" --data '{}' >/dev/null; }
_disable_user()             { local user_id="$1"; _require_user_id "${user_id}"; _http_post "/api/users/${user_id}/actions/disable" --data '{}' >/dev/null; }
_enable_user()              { local user_id="$1"; _require_user_id "${user_id}"; _http_post "/api/users/${user_id}/actions/enable" --data '{}' >/dev/null; }

# Manual reset on PROLONGATE only when Remnawave will not schedule one.
# DAY/WEEK/MONTH are reset by Remnawave; NO_RESET is not.
_should_reset_traffic_on_prolongate() {
  local strategy
  strategy="$(_effective_traffic_limit_strategy)"
  [[ "${strategy}" == "NO_RESET" ]]
}

_reset_traffic_on_prolongate_if_needed() {
  local user_id="$1"
  local strategy
  strategy="$(_effective_traffic_limit_strategy)"
  if _should_reset_traffic_on_prolongate; then
    log "Traffic reset on PROLONGATE: enabled (strategy=${strategy})"
    _reset_user_traffic "${user_id}"
  else
    log "Traffic reset on PROLONGATE: skipped (strategy=${strategy}; managed by Remnawave)"
  fi
}

# Empty text and JSON null become "". A JSON string is returned unchanged.
# Call as: value="$(_json_string_or_empty "$raw")" || fail "..."
# so a rejected value exits the current shell (fail inside $(...) would not).
_json_string_or_empty() {
  local raw="$1"
  local trimmed
  trimmed="${raw#"${raw%%[![:space:]]*}"}"
  trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
  if [[ -z "${trimmed}" || "${trimmed}" == "null" ]]; then
    printf '%s' '""'
    return 0
  fi
  jq -e -n --argjson value "${trimmed}" '$value | type == "string"' >/dev/null || return 1
  printf '%s' "${trimmed}"
}

# Payloads
_build_create_payload() {
  _validate_hwid_device_limit
  local expire_iso="$(_expire_iso)"
  local squad_uuid="${SELECTED_INTERNAL_SQUAD_UUID:-}"
  [[ -n "${squad_uuid}" ]] || fail "Internal squad UUID is not selected"
  local traffic_limit_bytes="$(_effective_traffic_limit_bytes)"
  local traffic_limit_strategy="$(_effective_traffic_limit_strategy)"
  local hwid_device_limit
  hwid_device_limit="$(_effective_hwid_device_limit)"
  local external_squad_name="$(_effective_external_squad_name)"
  local external_squad_uuid=""
  [[ "${USER_SERVICE_ID}" =~ ^[1-9][0-9]*$ ]] || fail "bad user_service_id"

  if [[ -n "${external_squad_name}" ]]; then
    external_squad_uuid="$(_resolve_external_squad_uuid_by_name "${external_squad_name}")"
  fi

  jq -n \
    --arg username "${USERNAME}" \
    --arg status "${STATUS_ACTIVE}" \
    --argjson trafficLimitBytes "${traffic_limit_bytes}" \
    --arg trafficLimitStrategy "${traffic_limit_strategy}" \
    --arg expireAt "${expire_iso}" \
    --arg squadUuid "${squad_uuid}" \
    --arg externalSquadUuid "${external_squad_uuid}" \
    --arg hwidDeviceLimit "${hwid_device_limit}" \
    --arg description " / ${USER_SERVICE_ID}" \
    '{
      username: $username,
      status: $status,
      trafficLimitBytes: $trafficLimitBytes,
      trafficLimitStrategy: $trafficLimitStrategy,
      expireAt: $expireAt,
      description: $description,
      tag: null,
      telegramId: null,
      email: null
    }
    + (if $hwidDeviceLimit == "" then {} else {hwidDeviceLimit: ($hwidDeviceLimit | tonumber)} end)
    + {
        activeInternalSquads: [$squadUuid],
        externalSquadUuid: (if $externalSquadUuid == "" then null else $externalSquadUuid end)
      }'
}

_build_update_payload() {
  local user_id="$1"
  _require_user_id "${user_id}"
  _validate_hwid_device_limit
  local expire_iso="$(_expire_iso)"
  local traffic_limit_bytes="${UPDATE_TRAFFIC_LIMIT:-$(_effective_traffic_limit_bytes)}"
  local traffic_limit_strategy="$(_effective_traffic_limit_strategy)"
  local hwid_device_limit
  hwid_device_limit="$(_effective_hwid_device_limit)"
  local hwid_update_comma=""
  local hwid_update_line=""

  if [[ -n "${hwid_device_limit}" ]]; then
    hwid_update_comma=","
    hwid_update_line="  \"hwidDeviceLimit\": ${hwid_device_limit}"
  fi

  cat <<JSON
{
  "id": ${user_id},
  "status": "${STATUS_ACTIVE}",
  "trafficLimitBytes": ${traffic_limit_bytes},
  "trafficLimitStrategy": "${traffic_limit_strategy}",
  "expireAt": "${expire_iso}"${hwid_update_comma}
${hwid_update_line}
}
JSON
}

# Prints "ok <id>" or "bad <reason>". Non-zero means the file is not JSON.
# strict: response.username must be the CREATE username.
# created: a missing username is allowed; a present one must still match.
# Does not treat a 404 body or an A019 body as a user.
_classify_user_body() {
  local body_file="$1"
  local mode="$2"
  jq -e -r --arg username "${USERNAME}" --arg mode "${mode}" '
    if (.response | type) != "object" then
      "bad not_object"
    elif (.response.id | type) != "number" then
      "bad invalid_id"
    elif .response.id < 1 or (.response.id | floor) != .response.id then
      "bad invalid_id"
    elif ($mode == "strict") and ((.response.username | type) != "string") then
      "bad username_missing"
    elif ($mode == "strict") and (.response.username != $username) then
      "bad username_mismatch"
    elif ($mode == "created") and ((.response | has("username")) and ((.response.username | type) != "string" or .response.username != $username)) then
      "bad username_mismatch"
    else
      "ok \(.response.id)"
    end
  ' "${body_file}" 2>/dev/null
}

# Absence on GET /api/users/by-username. A025 is not this response:
# the route uses getUserByUniqueFields and returns A063.
_body_is_user_absent() {
  local body_file="$1"
  jq -e '
    (.errorCode | type) == "string"
    and .errorCode == "A063"
    and (.message | type) == "string"
    and .message == "User with specified params not found"
  ' "${body_file}" >/dev/null 2>&1
}

_user_short_uuid_from_body() {
  local body_file="$1"
  jq -r 'if (.response.shortUuid | type) == "string" then .response.shortUuid else "" end' "${body_file}" 2>/dev/null
}

# CREATE lookup. Returns 0 and sets REMNAWAVE_CREATE_USER_ID when the panel
# user is this service. Returns 2 only for a completed HTTP 404 whose body
# is exactly A063. Does not create or modify a user. HTTP 200 is never
# treated as absence. A shortUuid is remembered when the body has one;
# an older row that omits it is still accepted.
_lookup_user_for_create() {
  local body_file http_code curl_rc classified jq_rc kind user_id
  [[ -n "${USERNAME}" ]] || fail "CREATE username is empty"
  REMNAWAVE_CREATE_USER_ID=""
  body_file="$(mktemp)" || fail "User lookup failed for ${USERNAME}: mktemp failed"

  http_code="$(
    curl -skS --max-time "$(_panel_max_time)" -o "${body_file}" -w "%{http_code}" \
      -H "$(_auth_header)" \
      "${PANEL_URL}/api/users/by-username/${USERNAME}"
  )" && curl_rc=0 || curl_rc=$?
  http_code="${http_code//$'\r'/}"

  if [[ "${curl_rc}" -ne 0 ]]; then
    rm -f "${body_file}"
    fail "User lookup failed for ${USERNAME}: curl exit ${curl_rc}"
  fi
  if [[ "${http_code}" == "404" ]]; then
    if _body_is_user_absent "${body_file}"; then
      rm -f "${body_file}"
      return 2
    fi
    rm -f "${body_file}"
    fail "User lookup failed for ${USERNAME}: HTTP 404 is not A063 user-not-found"
  fi
  if [[ "${http_code}" != "200" ]]; then
    rm -f "${body_file}"
    fail "User lookup failed for ${USERNAME}: HTTP ${http_code}"
  fi

  classified="$(_classify_user_body "${body_file}" strict)" && jq_rc=0 || jq_rc=$?
  if [[ "${jq_rc}" -ne 0 || -z "${classified}" || "${classified}" == *$'\n'* ]]; then
    rm -f "${body_file}"
    fail "User lookup for ${USERNAME} returned HTTP 200 with malformed JSON"
  fi
  kind="${classified%% *}"
  if [[ "${kind}" == "ok" ]]; then
    user_id="${classified#ok }"
    REMNAWAVE_CREATE_SHORT_UUID="$(_user_short_uuid_from_body "${body_file}")" || REMNAWAVE_CREATE_SHORT_UUID=""
    rm -f "${body_file}"
    [[ "${user_id}" =~ ^[1-9][0-9]*$ ]] || fail "User lookup for ${USERNAME} returned HTTP 200 without a valid user id"
    REMNAWAVE_CREATE_USER_ID="${user_id}"
    return 0
  fi
  rm -f "${body_file}"
  if [[ "${classified}" == "bad username_mismatch" ]]; then
    fail "User lookup for ${USERNAME} returned HTTP 200 for a different username"
  fi
  fail "User lookup for ${USERNAME} returned HTTP 200 without a valid user id"
}

_body_is_username_conflict() {
  local body_file="$1"
  jq -e '
    (.errorCode | type) == "string"
    and .errorCode == "A019"
    and (.message | type) == "string"
    and .message == "User username already exists"
  ' "${body_file}" >/dev/null 2>&1
}

_adopt_after_username_conflict() {
  local lookup_rc
  set +e
  _lookup_user_for_create
  lookup_rc=$?
  set -e
  if [[ "${lookup_rc}" -eq 0 ]]; then
    log "User ${USERNAME} already exists (id=${REMNAWAVE_CREATE_USER_ID}); leaving UUID, subscription and access unchanged"
    return 0
  fi
  if [[ "${lookup_rc}" -eq 2 ]]; then
    fail "User ${USERNAME} was reported as already existing, but lookup did not find that user"
  fi
  fail "User lookup failed for ${USERNAME}"
}

_accept_created_user_body() {
  local body_file="$1"
  local classified jq_rc kind user_id
  classified="$(_classify_user_body "${body_file}" created)" && jq_rc=0 || jq_rc=$?
  if [[ "${jq_rc}" -ne 0 || -z "${classified}" || "${classified}" == *$'\n'* ]]; then
    fail "Create user for ${USERNAME} returned malformed JSON"
  fi
  kind="${classified%% *}"
  if [[ "${kind}" == "ok" ]]; then
    user_id="${classified#ok }"
    [[ "${user_id}" =~ ^[1-9][0-9]*$ ]] || fail "Create user failed for ${USERNAME}: response has no valid user id"
    REMNAWAVE_CREATE_SHORT_UUID="$(_user_short_uuid_from_body "${body_file}")" || REMNAWAVE_CREATE_SHORT_UUID=""
    REMNAWAVE_CREATE_USER_ID="${user_id}"
    log "Created user ${USERNAME} (id=${user_id})"
    return 0
  fi
  if [[ "${classified}" == "bad username_mismatch" ]]; then
    fail "Create user for ${USERNAME} returned a different username"
  fi
  fail "Create user failed for ${USERNAME}: response has no valid user id"
}

_fail_create_response() {
  local http_code="$1"
  local body_file="$2"
  local error_code error_message
  if ! jq -e . "${body_file}" >/dev/null 2>&1; then
    rm -f "${body_file}"
    fail "Create user failed for ${USERNAME}: HTTP ${http_code} with malformed JSON"
  fi
  error_code="$(jq -r 'if (.errorCode | type) == "string" then .errorCode else "unknown" end' "${body_file}")"
  error_message="$(jq -r 'if (.message | type) == "string" then .message else "" end' "${body_file}")"
  rm -f "${body_file}"
  fail "Create user failed for ${USERNAME}: HTTP ${http_code} ${error_code} ${error_message}"
}

# POST /api/users only after a completed HTTP 404 lookup.
# A019 is adopted only when a following lookup proves the same username.
_post_new_user() {
  local payload="$1"
  local body_file http_code curl_rc
  body_file="$(mktemp)" || fail "Create user failed for ${USERNAME}: mktemp failed"

  http_code="$(
    curl -skS --max-time "$(_panel_max_time)" -o "${body_file}" -w "%{http_code}" \
      -X POST \
      -H "$(_auth_header)" \
      -H 'Content-Type: application/json' \
      --data "${payload}" \
      "${PANEL_URL}/api/users"
  )" && curl_rc=0 || curl_rc=$?
  http_code="${http_code//$'\r'/}"

  if [[ "${curl_rc}" -ne 0 ]]; then
    rm -f "${body_file}"
    fail "Create user failed for ${USERNAME}: curl exit ${curl_rc}"
  fi

  if [[ "${http_code}" == "200" || "${http_code}" == "201" ]]; then
    _accept_created_user_body "${body_file}"
    rm -f "${body_file}"
    return 0
  fi

  if [[ "${http_code}" == "400" ]] && _body_is_username_conflict "${body_file}"; then
    rm -f "${body_file}"
    _adopt_after_username_conflict
    return 0
  fi

  _fail_create_response "${http_code}" "${body_file}"
}

# Читает user_meta.metadata пользователя. Возвращает "{}" ТОЛЬКО при отсутствии,
# определяемом исключительно как HTTP 404 с подтверждённым errorCode A226.
# Пустое тело, неожиданный статус, иной 404, некорректный JSON и неожиданная
# структура ответа — фатальная ошибка (без PUT).
_user_metadata_read() {
  local user_id="$1" body_file http_code curl_rc metadata
  _require_user_id "${user_id}"
  body_file="$(mktemp)" || fail "Metadata read failed: mktemp failed"
  http_code="$(
    curl -skS --max-time "$(_panel_max_time)" -o "${body_file}" -w "%{http_code}" \
      -H "$(_auth_header)" \
      "${PANEL_URL}/api/metadata/user/${user_id}"
  )" && curl_rc=0 || curl_rc=$?
  http_code="${http_code//$'\r'/}"
  if [[ "${curl_rc}" -ne 0 || -z "${http_code}" || "${http_code}" == "000" ]]; then
    rm -f "${body_file}"
    fail "Metadata read failed for ${USERNAME}: curl exit ${curl_rc:-0}"
  fi
  if [[ "${http_code}" == "404" ]]; then
    if jq -e '.errorCode == "A226"' "${body_file}" >/dev/null 2>&1; then
      rm -f "${body_file}"
      printf '%s' "{}"
      return 0
    fi
    rm -f "${body_file}"
    fail "Metadata read failed for ${USERNAME}: HTTP 404 without A226"
  fi
  if [[ "${http_code}" != "200" ]]; then
    rm -f "${body_file}"
    fail "Metadata read failed for ${USERNAME}: HTTP ${http_code}"
  fi
  metadata="$(jq -e -c 'if (.response.metadata | type) == "object" then .response.metadata else error("metadata is not an object") end' "${body_file}")" || {
    rm -f "${body_file}"
    fail "Metadata read failed for ${USERNAME}: malformed response"
  }
  rm -f "${body_file}"
  printf '%s' "${metadata}"
}

# Читает description пользователя (GET /api/users/{id}) и записывает его как
# JSON-строку (jq -c, без -r) в файл, чтобы сохранить исходную строку без потерь
# (включая завершающие переводы строк). Печатает путь к файлу. Fail-closed:
# проверяет id, username, присутствие поля description и допустимый тип его
# значения. Отсутствующее поле не считается null — это ошибка.
_user_description_read() {
  local user_id="$1" body_file desc_file http_code curl_rc
  _require_user_id "${user_id}"
  body_file="$(mktemp)" || fail "User read failed: mktemp failed"
  desc_file="$(mktemp)" || fail "User read failed: mktemp failed"
  http_code="$(
    curl -skS --max-time "$(_panel_max_time)" -o "${body_file}" -w "%{http_code}" \
      -H "$(_auth_header)" \
      "${PANEL_URL}/api/users/${user_id}"
  )" && curl_rc=0 || curl_rc=$?
  http_code="${http_code//$'\r'/}"
  if [[ "${curl_rc}" -ne 0 || -z "${http_code}" || "${http_code}" == "000" ]]; then
    rm -f "${body_file}" "${desc_file}"
    fail "User read failed for ${USERNAME}: curl exit ${curl_rc:-0}"
  fi
  if [[ "${http_code}" != "200" ]]; then
    rm -f "${body_file}" "${desc_file}"
    fail "User read failed for ${USERNAME}: HTTP ${http_code}"
  fi
  jq -e -c --argjson id "${user_id}" --arg uname "${USERNAME}" '
    if (.response.id != $id) then error("id mismatch")
    elif (.response.username != $uname) then error("username mismatch")
    elif (.response | has("description") | not) then error("description field missing")
    elif ((.response.description | type) != "string" and .response.description != null) then error("description invalid type")
    else (.response.description // "")
    end
  ' "${body_file}" > "${desc_file}" 2>/dev/null || {
    rm -f "${body_file}" "${desc_file}"
    fail "User read failed for ${USERNAME}: malformed response"
  }
  rm -f "${body_file}"
  printf '%s' "${desc_file}"
}

# Сохраняет служебную информацию SHM в user_meta.metadata.shm_service_info.
# Значение — исходная строка "SHM: login=..., name=..., url=...". Для
# существующего пользователя со служебным SHM-description сохраняется исходная
# строка (не формируется заново из потенциально изменившихся переменных);
# для нового пользователя (пустое description или стандартный суффикс « / <id>»)
# строка формируется из переменных.
# Идемпотентно: существующий shm_service_info не перезаписывается. После записи
# проверяется ПОЛНЫЙ объект metadata (readback).
_save_user_metadata() {
  local user_id="$1" login_json name_json telegram_json shm_info_json desc_file existing merged verify
  _require_user_id "${user_id}"

  desc_file="$(_user_description_read "${user_id}")"
  [[ "${USER_SERVICE_ID}" =~ ^[1-9][0-9]*$ ]] || fail "bad user_service_id"

  # Пустое описание или стандартный суффикс « / <id>» — своего имени нет.
  # Служебная строка формируется из переменных. Чужой номер не считается стандартным.
  if jq -e --arg expected " / ${USER_SERVICE_ID}" '. == "" or . == $expected' "${desc_file}" >/dev/null 2>&1; then
    login_json="$(_json_string_or_empty "${USER_LOGIN_JSON}")" || fail "user.login must be a JSON string"
    name_json="$(_json_string_or_empty "${USER_FULL_NAME_JSON}")" || fail "user.full_name must be a JSON string"
    telegram_json="$(_json_string_or_empty "${USER_TELEGRAM_LOGIN_JSON}")" || fail "user.settings.telegram.login must be a JSON string"
    shm_info_json="$(jq -nc --argjson login "${login_json}" --argjson name "${name_json}" --argjson telegram "${telegram_json}" '"SHM: login=" + $login + ", name=" + $name + ", url=https://t.me/" + $telegram')"
  elif jq -e 'startswith("SHM:")' "${desc_file}" >/dev/null 2>&1; then
    # Существующее SHM-description: сохраняем исходную строку без потерь
    # (INF-03, включая завершающие переводы строк).
    shm_info_json="$(jq -c . "${desc_file}")"
  else
    # Пользовательское (custom) описание — не трогаем.
    rm -f "${desc_file}"
    log "Skip metadata for ${USERNAME}: non-SHM description present"
    return 0
  fi
  rm -f "${desc_file}"

  existing="$(_user_metadata_read "${user_id}")"

  # Уже существует — не перезаписываем.
  if jq -e 'has("shm_service_info")' <<<"${existing}" >/dev/null 2>&1; then
    return 0
  fi

  merged="$(jq -c --argjson info "${shm_info_json}" '. + {shm_service_info: $info}' <<<"${existing}")"
  _http_put "/api/metadata/user/${user_id}" --data "{\"metadata\": ${merged}}" >/dev/null

  # INF-02: проверяем ПОЛНЫЙ объект metadata после записи (структурно, независимо
  # от порядка ключей).
  verify="$(_user_metadata_read "${user_id}")"
  if ! jq -n -e --argjson a "${merged}" --argjson b "${verify}" '$a == $b' >/dev/null 2>&1; then
    fail "Metadata save failed for ${USERNAME}: metadata mismatch after write"
  fi
  log "Saved SHM service info to user_meta for ${USERNAME} (id=${user_id})"
}

# Read one storage key. Prints an HTTP code, or "transport N" when curl
# itself fails. The body is left in the destination file.
_storage_time_limit() {
  local limit="${REMNAWAVE_STORAGE_MAX_TIME:-15}"
  [[ "${limit}" =~ ^[1-9][0-9]*$ ]] || fail "REMNAWAVE_STORAGE_MAX_TIME must be a positive integer"
  echo "${limit}"
}

_storage_url() {
  echo "${API_URL}/shm/v1/storage/manage/vpn_mrzb_{{ us.id }}"
}

_storage_short_error() {
  local file="$1" text
  if [[ ! -s "${file}" ]]; then
    echo "empty response"
    return 0
  fi
  text="$(jq -r 'if type == "object" then (.error // .msg // .message // "unknown") | tostring else "unknown" end' "${file}" 2>/dev/null || echo "unknown")"
  text="${text//$'\n'/ }"
  echo "${text:0:180}"
}

_storage_read_to() {
  local dest="$1" code curl_rc
  code="$(
    curl -skS --max-time "$(_storage_time_limit)" -o "${dest}" -w "%{http_code}" \
      -H "session-id: ${SESSION_ID}" \
      "$(_storage_url)"
  )" && curl_rc=0 || curl_rc=$?
  code="${code//$'\r'/}"
  if [[ "${curl_rc}" -ne 0 || -z "${code}" || "${code}" == "000" ]]; then
    echo "transport ${curl_rc:-0}"
    return 0
  fi
  echo "${code}"
}

_storage_write() {
  local method="$1" payload="$2" dest="$3" code curl_rc
  code="$(
    curl -skS --max-time "$(_storage_time_limit)" -o "${dest}" -w "%{http_code}" \
      -X "${method}" \
      -H "session-id: ${SESSION_ID}" \
      -H "Content-Type: application/json; charset=utf-8" \
      --data-binary @"${payload}" \
      "$(_storage_url)"
  )" && curl_rc=0 || curl_rc=$?
  code="${code//$'\r'/}"
  if [[ "${curl_rc}" -ne 0 || -z "${code}" || "${code}" == "000" ]]; then
    echo "transport ${curl_rc:-0}"
    return 0
  fi
  echo "${code}"
}

# absent | present | error
_storage_state() {
  local code="$1" file="$2" err
  if [[ "${code}" == transport* ]]; then
    echo "error"
    return 0
  fi
  if [[ "${code}" == "404" ]]; then
    echo "absent"
    return 0
  fi
  if [[ "${code}" == "400" ]]; then
    err="$(_storage_short_error "${file}")"
    if [[ "${err}" == *"not found"* || "${err}" == *"Not found"* ]]; then
      echo "absent"
    else
      echo "error"
    fi
    return 0
  fi
  if [[ "${code}" == "200" || "${code}" == "204" ]]; then
    if [[ ! -s "${file}" ]]; then
      echo "absent"
      return 0
    fi
    if jq -e '. == null' "${file}" >/dev/null 2>&1; then
      echo "absent"
      return 0
    fi
    if jq -e 'type == "object"' "${file}" >/dev/null 2>&1; then
      echo "present"
      return 0
    fi
  fi
  echo "error"
}

_storage_same() {
  local left="$1" right="$2" a b
  a="$(jq -c -S '.' "${left}")" || return 1
  b="$(jq -c -S '.' "${right}")" || return 1
  [[ -n "${a}" && "${a}" != "null" && "${a}" == "${b}" ]]
}

# Create or refresh vpn_mrzb_<us.id>. Does not change the panel user.
# A matching stored body is success. A different body is POST replace.
# HTTP 400 is success only when its text says the key already exists and
# a follow-up read then matches this payload.
_storage_save() {
  local payload="$1"
  local key="vpn_mrzb_{{ us.id }}"
  local current reply read_code state err method write_code confirm
  current="$(mktemp)" || fail "Upload to SHM storage ${key} failed: mktemp failed"
  reply="$(mktemp)" || { rm -f "${current}"; fail "Upload to SHM storage ${key} failed: mktemp failed"; }

  read_code="$(_storage_read_to "${current}")"
  state="$(_storage_state "${read_code}" "${current}")"
  if [[ "${state}" == "error" ]]; then
    if [[ "${read_code}" == transport* ]]; then
      err="curl exit ${read_code#transport }"
    else
      err="HTTP ${read_code}: $(_storage_short_error "${current}")"
    fi
    rm -f "${current}" "${reply}"
    fail "Read SHM storage ${key} failed: ${err}"
  fi

  if [[ "${state}" == "present" ]] && _storage_same "${current}" "${payload}"; then
    rm -f "${current}" "${reply}"
    return 0
  fi

  method="PUT"
  if [[ "${state}" == "present" ]]; then
    method="POST"
  fi
  write_code="$(_storage_write "${method}" "${payload}" "${reply}")"

  if [[ "${write_code}" == "400" && "${method}" == "PUT" ]]; then
    err="$(_storage_short_error "${reply}")"
    if [[ "${err}" != *"already exists"* ]]; then
      rm -f "${current}" "${reply}"
      fail "Upload to SHM storage ${key} failed: HTTP 400: ${err}"
    fi
  elif [[ "${write_code}" != transport* && "${write_code}" != 2* ]]; then
    err="$(_storage_short_error "${reply}")"
    rm -f "${current}" "${reply}"
    fail "Upload to SHM storage ${key} failed: HTTP ${write_code}: ${err}"
  fi

  confirm="$(_storage_read_to "${current}")"
  state="$(_storage_state "${confirm}" "${current}")"
  if [[ "${state}" == "present" ]] && _storage_same "${current}" "${payload}"; then
    rm -f "${current}" "${reply}"
    return 0
  fi

  # GET said the key was absent, but PUT reported that it already exists
  # and the stored body is different. One POST replace is the update API.
  if [[ "${method}" == "PUT" && "${write_code}" == "400" && "${state}" == "present" ]]; then
    method="POST"
    write_code="$(_storage_write "${method}" "${payload}" "${reply}")"
    if [[ "${write_code}" != transport* && "${write_code}" != 2* ]]; then
      err="$(_storage_short_error "${reply}")"
      rm -f "${current}" "${reply}"
      fail "Upload to SHM storage ${key} failed: HTTP ${write_code}: ${err}"
    fi
    confirm="$(_storage_read_to "${current}")"
    state="$(_storage_state "${confirm}" "${current}")"
    if [[ "${state}" == "present" ]] && _storage_same "${current}" "${payload}"; then
      rm -f "${current}" "${reply}"
      return 0
    fi
  fi

  if [[ "${write_code}" == "400" ]]; then
    err="$(_storage_short_error "${reply}")"
    rm -f "${current}" "${reply}"
    fail "Upload to SHM storage ${key} failed: HTTP 400: ${err}"
  fi
  if [[ "${write_code}" == transport* ]]; then
    rm -f "${current}" "${reply}"
    fail "Upload to SHM storage ${key} failed: curl exit ${write_code#transport }"
  fi
  if [[ "${confirm}" == transport* ]]; then
    rm -f "${current}" "${reply}"
    fail "Read SHM storage ${key} failed: curl exit ${confirm#transport }"
  fi
  rm -f "${current}" "${reply}"
  fail "Upload to SHM storage ${key} failed: stored JSON does not match"
}

# Fetch subscription JSON and store it in SHM. Does not change the panel user.
# A non-200 subscription or a failed storage write leaves the script failed,
# so a later CREATE can retry this step.
_save_create_subscription() {
  local body_file http_code curl_rc sub_json_body payload_file jq_rc
  log "Fetch subscription JSON"
  body_file="$(mktemp)" || fail "Subscription fetch failed for ${USERNAME_SANITIZED}: mktemp failed"

  http_code="$(
    curl -skS --max-time "$(_panel_max_time)" -o "${body_file}" -w "%{http_code}" \
      -H "$(_auth_header)" \
      "${PANEL_URL}/api/subscriptions/by-username/${USERNAME_SANITIZED}"
  )" && curl_rc=0 || curl_rc=$?
  http_code="${http_code//$'\r'/}"

  if [[ "${curl_rc}" -ne 0 ]]; then
    rm -f "${body_file}"
    fail "Subscription fetch failed for ${USERNAME_SANITIZED}: curl exit ${curl_rc}"
  fi
  if [[ "${http_code}" != "200" ]]; then
    rm -f "${body_file}"
    fail "Subscription fetch failed for ${USERNAME_SANITIZED}: HTTP ${http_code}"
  fi

  # user.username is the panel username (us_<us.id>). shortUuid is compared
  # only when the user response included one, so a body that omits it does
  # not reject a previously created user. A mismatch does not reach PUT.
  sub_verdict="$(
    jq -e -r --arg username "${USERNAME}" --arg short "${REMNAWAVE_CREATE_SHORT_UUID}" '
      .response as $r
      | if ($r | type) != "object" then "bad not_object"
        elif ($r.user.username | type) != "string" or $r.user.username != $username then "bad username"
        elif ($short != "" and (($r.user.shortUuid | type) != "string" or $r.user.shortUuid != $short)) then "bad short_uuid"
        else "ok"
        end
    ' "${body_file}"
  )" && jq_rc=0 || jq_rc=$?
  if [[ "${jq_rc}" -ne 0 || -z "${sub_verdict}" || "${sub_verdict}" == *$'\n'* ]]; then
    rm -f "${body_file}"
    fail "Subscription JSON for ${USERNAME_SANITIZED} is malformed or missing"
  fi
  if [[ "${sub_verdict}" == "bad username" ]]; then
    rm -f "${body_file}"
    fail "Subscription JSON for ${USERNAME} does not belong to this user"
  fi
  if [[ "${sub_verdict}" != "ok" ]]; then
    rm -f "${body_file}"
    fail "Subscription JSON for ${USERNAME} does not match the panel user shortUuid"
  fi

  sub_json_body="$(
    jq -e -c 'if (.response | type) != "object" then error("subscription response is not an object") else . end' "${body_file}" \
      | _normalize_subscription_json \
      | jq -e -c '.response'
  )" && jq_rc=0 || jq_rc=$?
  rm -f "${body_file}"
  if [[ "${jq_rc}" -ne 0 || -z "${sub_json_body}" || "${sub_json_body}" == "null" ]]; then
    fail "Subscription JSON for ${USERNAME_SANITIZED} is malformed or missing"
  fi

  log "Upload JSON to SHM key vpn_mrzb_{{ us.id }}"
  payload_file="$(mktemp)" || fail "Subscription upload failed for ${USERNAME_SANITIZED}: mktemp failed"
  printf '%s\n' "${sub_json_body}" > "${payload_file}"
  _storage_save "${payload_file}"
  rm -f "${payload_file}"
}

log "Remnawave Template v1.8"
log "EVENT=${EVENT}"

case "${EVENT}" in
  INIT)
    log "Check SHM API: ${API_URL}"
    code="$(curl -sk -o /dev/null -w "%{http_code}" "${API_URL}/shm/v1/test")" || true
    [[ "${code}" == "200" ]] || fail "Incorrect SHM API URL: ${API_URL} (status ${code})"
    log "OK"
    ;;

  CREATE)
    log "Create user ${USERNAME}"
    REMNAWAVE_CREATE_USER_ID=""
    REMNAWAVE_CREATE_SHORT_UUID=""
    # Direct call, not $(...): return 2 (HTTP 404) must not abort the script.
    set +e
    _lookup_user_for_create
    lookup_rc=$?
    set -e
    if [[ "${lookup_rc}" -eq 0 ]]; then
      log "User ${USERNAME} already exists (id=${REMNAWAVE_CREATE_USER_ID}); leaving UUID, subscription and access unchanged"
      _save_user_metadata "${REMNAWAVE_CREATE_USER_ID}"
    elif [[ "${lookup_rc}" -eq 2 ]]; then
      _select_internal_squad_for_create
      log "Effective external squad: $(_effective_external_squad_name)"
      _log_effective_limits
      _traffic_lock_acquire "${PARENT_US_ID}"
      payload="$(_build_create_payload)"
      _post_new_user "${payload}"
      _save_user_metadata "${REMNAWAVE_CREATE_USER_ID}"
    else
      fail "User lookup failed for ${USERNAME}"
    fi

    _save_create_subscription
    log "done"
    ;;

  ACTIVATE)
    log "Activate ${USERNAME_SANITIZED}"
    _traffic_lock_acquire "${PARENT_US_ID}"
    _load_panel_user "${USERNAME_SANITIZED}"
    _prepare_update_limit
    user_id="${PANEL_USER_ID}"

    _enable_user "${user_id}"
    _log_effective_limits
    payload="$(_build_update_payload "${user_id}")"
    _http_patch "/api/users" --data "${payload}" >/dev/null
    log "done"
    ;;

  BLOCK)
    log "Block ${USERNAME_SANITIZED}"
    user_id="$(_user_id_by_username "${USERNAME_SANITIZED}")"
    _disable_user "${user_id}"
    log "done"
    ;;

  REMOVE)
    log "Remove ${USERNAME_SANITIZED}"
    # Direct call, not $(...): fail/exit must abort this script, not a subshell.
    # set +e only around the call so return 2 (HTTP 404) can be classified.
    # curl_rc is checked before http_code, so a failed transfer cannot be 404.
    set +e
    _lookup_user_id_for_remove "${USERNAME_SANITIZED}"
    lookup_rc=$?
    set -e
    if [[ "${lookup_rc}" -eq 0 ]]; then
      _revoke_user_subscription "${REMNAWAVE_REMOVE_USER_ID}"
      _delete_user "${REMNAWAVE_REMOVE_USER_ID}"
    elif [[ "${lookup_rc}" -eq 2 ]]; then
      log "User ${USERNAME_SANITIZED} already absent; REMOVE is already satisfied"
    else
      fail "User lookup failed for ${USERNAME_SANITIZED}"
    fi

    log "Delete SHM key vpn_mrzb_{{ us.id }}"
    curl -skS -X DELETE -H "session-id: ${SESSION_ID}" "${API_URL}/shm/v1/storage/manage/vpn_mrzb_{{ us.id }}" >/dev/null || true
    log "Delete SHM key vpnbot_name_{{ us.id }}"
    curl -skS -X DELETE -H "session-id: ${SESSION_ID}" "${API_URL}/shm/v1/storage/manage/vpnbot_name_{{ us.id }}" >/dev/null || true
    log "done"
    ;;

  PROLONGATE)
    log "Prolongate ${USERNAME_SANITIZED}"
    _traffic_lock_acquire "${PARENT_US_ID}"
    _load_panel_user "${USERNAME_SANITIZED}"
    _prepare_update_limit
    user_id="${PANEL_USER_ID}"

    _reset_traffic_on_prolongate_if_needed "${user_id}"
    _log_effective_limits
    payload="$(_build_update_payload "${user_id}")"
    _http_patch "/api/users" --data "${payload}" >/dev/null
    log "done"
    ;;

  UPDATE)
    log "Update SHM JSON for ${USERNAME_SANITIZED}"
    sub_json="$(_subscription_json_by_username "${USERNAME_SANITIZED}")"
    sub_json_body="$(echo "${sub_json}" | _normalize_subscription_json | jq -c '.response')"
    payload_file="$(mktemp)" || fail "Upload to SHM storage vpn_mrzb_{{ us.id }} failed: mktemp failed"
    printf '%s\n' "${sub_json_body}" > "${payload_file}"
    _storage_save "${payload_file}"
    rm -f "${payload_file}"
    log "done"
    ;;

  *)
    log "Unknown event: ${EVENT}"
    ;;
esac