#!/bin/bash
#
# remnawave_traffic_addon
#
# CREATE для услуги «Дополнительный трафик 300 ГБ» повышает лимит уже
# существующего пользователя Remnawave us_<parent_user_service_id> до
# абсолютного итога из user_services.settings этой покупки.
# REMOVE возвращает сохранённую базу после конца периода и подтверждённого
# сброса. Досрочное административное удаление — это expire услуги строго
# раньше period_ends_at. Пока период открыт, такая отмена возвращает базу
# только если расход не выше базы. Иначе лимит сохраняется до штатного
# сброса. Неразборчивый срок не считается досрочной отменой.
# Срок, статус, расход и параметры подключения не меняются.
#
# Оплата читается из списания текущего экземпляра. Собственного состояния,
# storage и подписи у шаблона нет: результат — код выхода spool.
#
# CREATE и REMOVE берут /run/lock/vff-traffic-<parent_user_service_id>.lock
# вместе с основным шаблоном remnawave (для него ключ — us.id). Захват стоит
# до проверки оплаты, чтения панели и решения по лимиту. curl наследует fd 200,
# поэтому блокировка держится до конца HTTP-запроса, даже если shell уже
# завершён. Каждый запрос ограничен --max-time ${TRAFFIC_ADDON_HTTP_MAX_TIME:-20}.
# Файл блокировки не удаляется. Ожидание не дольше 15 с; если flock не получен,
# код 1 и level=temporary, spool повторяет задачу. Повторный захват в том же
# процессе запрещён. Запись лимита через API Remnawave мимо этих двух шаблонов
# блокировкой не покрыта. Рост usedTrafficBytes между чтением и PATCH
# подтверждение принимает; уменьшение счётчика отклоняется.
#
# Успех — только код 0 после повторного чтения панели. Если во время PATCH
# период уже закрылся, код 0 не возвращается: в stderr остаётся диагностика.
#
# TRAFFIC_ADDON_CLOCK_FILE предназначен для тестов. В Production его нет.
# Основной шаблон remnawave этот файл не изменяет.
#
set -euo pipefail
umask 077

_RAW_EVENT="$(cat <<'__SHM_EVENT__'
__SHM_JSON__{{ toJson(event_name) }}
__SHM_EVENT__
)"
_RAW_SESSION="$(cat <<'__SHM_SESSION__'
__SHM_JSON__{{ toJson(user.gen_session.id) }}
__SHM_SESSION__
)"
_RAW_API="$(cat <<'__SHM_API__'
__SHM_JSON__{{ toJson(config.api.url) }}
__SHM_API__
)"
_RAW_PANEL="$(cat <<'__SHM_PANEL__'
__SHM_JSON__{{ toJson(server.settings.remnawave.api) }}
__SHM_PANEL__
)"
_RAW_TOKEN="$(cat <<'__SHM_TOKEN__'
__SHM_JSON__{{ toJson(server.settings.remnawave.token) }}
__SHM_TOKEN__
)"
_RAW_US="$(cat <<'__SHM_US__'
__SHM_JSON__{{ toJson(us.id) }}
__SHM_US__
)"
_RAW_USER="$(cat <<'__SHM_USER__'
__SHM_JSON__{{ toJson(us.user_id) }}
__SHM_USER__
)"
_RAW_SERVICE="$(cat <<'__SHM_SERVICE__'
__SHM_JSON__{{ toJson(us.service_id) }}
__SHM_SERVICE__
)"
_RAW_CATEGORY="$(cat <<'__SHM_CATEGORY__'
__SHM_JSON__{{ toJson(us.service.category) }}
__SHM_CATEGORY__
)"
_RAW_COST="$(cat <<'__SHM_COST__'
__SHM_JSON__{{ toJson(us.service.cost) }}
__SHM_COST__
)"
_RAW_EXPIRE="$(cat <<'__SHM_EXPIRE__'
__SHM_JSON__{{ toJson(us.expire) }}
__SHM_EXPIRE__
)"
_RAW_SHM_TZ="$(cat <<'__SHM_TZ__'
__SHM_JSON__{{ toJson(server.settings.remnawave.shm_tz) }}
__SHM_TZ__
)"

SETTINGS_JSON="$(cat <<'__SHM_SETTINGS_JSON__'
__SHM_JSON__{{ toJson(us.settings) }}
__SHM_SETTINGS_JSON__
)"
SETTINGS_JSON="${SETTINGS_JSON#__SHM_JSON__}"
CATALOG_JSON="$(cat <<'__SHM_CATALOG_JSON__'
__SHM_JSON__{{ toJson(us.service.settings) }}
__SHM_CATALOG_JSON__
)"
CATALOG_JSON="${CATALOG_JSON#__SHM_JSON__}"
# Only the parent service id, category and traffic fields. The parent config
# can contain a bot key and is never copied into this script.
PARENT_CATALOG_JSON="$(cat <<'__SHM_PARENT_CATALOG__'
__SHM_JSON__{{ SET parent_catalog = []; FOREACH svc IN services.items; SET listed = 0; IF us.service.settings.traffic_addon; FOREACH pid IN us.service.settings.traffic_addon.parent_service_ids; IF pid == svc.service_id; SET listed = 1; END; END; END; IF listed; parent_catalog.push({ service_id => svc.service_id, category => svc.category, traffic_limit_bytes => svc.settings.remnawave.traffic_limit_bytes, traffic_limit_strategy => svc.settings.remnawave.traffic_limit_strategy }); END; END; toJson(parent_catalog) }}
__SHM_PARENT_CATALOG__
)"
PARENT_CATALOG_JSON="${PARENT_CATALOG_JSON#__SHM_JSON__}"
# pairs — скалярный get. Template Toolkit вызывает get списком, и toJson
# превращает одну запись списания в плоский массив. CREATE и REMOVE читают
# одно и то же выражение.
WITHDRAW_JSON="$(cat <<'__SHM_WITHDRAW_JSON__'
__SHM_JSON__{{ toJson(us.withdraw.pairs) }}
__SHM_WITHDRAW_JSON__
)"
WITHDRAW_JSON="${WITHDRAW_JSON#__SHM_JSON__}"
ADDON_SERVICES_JSON="null"
ADDON_WITHDRAWS_JSON="null"
# {{ IF event_name == 'REMOVE' }}
# items() распаковывает хеш Template Toolkit и не ставит LIMIT.
# status=ANY снимает исключение REMOVED. pluck('pairs') — скалярный get,
# поэтому toJson получает массив записей, а не объекты или первый элемент.
ADDON_SERVICES_JSON="$(cat <<'__SHM_ADDON_SERVICES__'
__SHM_JSON__{{ toJson(user.services.items(where = { service_id = us.service_id, status = 'ANY' }).pluck('pairs')) }}
__SHM_ADDON_SERVICES__
)"
ADDON_WITHDRAWS_JSON="$(cat <<'__SHM_ADDON_WITHDRAWS__'
__SHM_JSON__{{ toJson(user.wd.items(where = { service_id = us.service_id }).pluck('pairs')) }}
__SHM_ADDON_WITHDRAWS__
)"
# {{ END }}

MAX_BYTES="9007199254740991"

PURCHASE_ID=""
PARENT_US_ID=""
PERIOD=""
START_AT=""
END_AT=""
STAGE="start"
WORK_DIR=""
PANEL_FILE=""
BASE_LIMIT=""
ADDON_LIMIT=""
APPLIED_LIMIT=""
PANEL_ID=""
PATCH_ID=""

log() {
  echo "[$(date -u +'%F %T')] purchase_id=${PURCHASE_ID:-} parent_user_service_id=${PARENT_US_ID:-} addon_user_service_id=${ADDON_US_ID:-} period=${PERIOD:-} stage=${STAGE} $*" >&2
}

_result() {
  local level="$1" reason="$2"
  log "RESULT level=${level} reason=${reason}"
  echo "RESULT level=${level} reason=${reason}" >&2
  echo "ERROR: ${reason}" >&2
}
stop_temporary() { _result temporary "$1"; exit 1; }
stop_permanent() { _result permanent "$1"; exit 1; }

# fd 200 закрывается только вместе с процессом. Удаление файла выпустило бы
# второй, независимый flock под тем же именем.
TRAFFIC_LOCK_HELD=0
_traffic_lock_acquire() {
  local id="$1" dir wait path
  [[ "${TRAFFIC_LOCK_HELD}" == "0" ]] || stop_permanent "lock_nested"
  [[ "${id}" =~ ^[1-9][0-9]*$ ]] || stop_permanent "bad_lock_id"
  command -v flock >/dev/null 2>&1 || stop_temporary "lock_unavailable"
  dir="${TRAFFIC_LOCK_DIR:-/run/lock}"
  [[ "${dir}" =~ ^/[A-Za-z0-9_./+-]+$ && "${dir}" != *..* ]] || stop_temporary "lock_unavailable"
  wait="${TRAFFIC_LOCK_WAIT:-15}"
  [[ "${wait}" =~ ^[0-9]+$ ]] || stop_temporary "lock_unavailable"
  (( wait <= 20 )) || stop_temporary "lock_unavailable"
  path="${dir}/vff-traffic-${id}.lock"
  : >>"${path}" || stop_temporary "lock_unavailable"
  exec 200>>"${path}" || stop_temporary "lock_unavailable"
  if ! flock -w "${wait}" 200; then
    stop_temporary "lock_timeout"
  fi
  TRAFFIC_LOCK_HELD=1
  log "traffic lock held parent_user_service_id=${id}"
}

_scalar() {
  local raw="$1"
  raw="${raw#__SHM_JSON__}"
  jq -er . <<<"${raw}"
}

_auth_header() {
  [[ -n "${REMNAWAVE_API_TOKEN:-}" ]] || stop_permanent "panel_token_missing"
  echo "Authorization: Bearer ${REMNAWAVE_API_TOKEN}"
}

_max_time() {
  local limit="${TRAFFIC_ADDON_HTTP_MAX_TIME:-20}"
  [[ "${limit}" =~ ^[1-9][0-9]*$ ]] || stop_permanent "bad_http_timeout"
  echo "${limit}"
}

_tmp() {
  [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]] || stop_temporary "workdir_missing"
  mktemp "${WORK_DIR}/item.XXXXXX"
}

# TLS проверяется системным хранилищем CA. Оба используемых API
# отдают цепочку, которая с хоста шаблона проходит без -k.
_curl_code() {
  local dest="$1"
  shift
  local code curl_rc
  # curl inherits fd 200, so the traffic lock lasts until this request exits.
  code="$(curl -sS --max-time "$(_max_time)" -o "${dest}" -w "%{http_code}" "$@")" && curl_rc=0 || curl_rc=$?
  code="${code//$'\r'/}"
  if [[ "${curl_rc}" -ne 0 || -z "${code}" || "${code}" == "000" ]]; then
    echo "transport"
    return 0
  fi
  echo "${code}"
}

_now_epoch() {
  local value
  if [[ -n "${TRAFFIC_ADDON_CLOCK_FILE:-}" ]]; then
    value="$(tr -d '[:space:]' < "${TRAFFIC_ADDON_CLOCK_FILE}")" || stop_temporary "clock_unreadable"
    [[ "${value}" =~ ^[0-9]+$ ]] || stop_temporary "clock_unreadable"
    echo "${value}"
    return 0
  fi
  date -u +%s
}

_epoch() { date -u -d "$1" +%s 2>/dev/null || return 1; }

_json_or_null() {
  local raw="$1"
  if [[ -z "${raw}" || "${raw}" == "null" ]]; then
    echo "null"
    return 0
  fi
  jq -e -c . >/dev/null <<<"${raw}" || return 1
  jq -c . <<<"${raw}"
}

# shellcheck disable=SC2317
_on_exit() {
  if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
    rm -rf "${WORK_DIR}"
  fi
}
trap _on_exit EXIT
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/traffic-addon.XXXXXX")"

# SHM 3.7.0 принимает и прямой user_service_id, и filter={"user_service_id":N}:
# оба возвращают одну услугу. Здесь выбран filter. Пользовательский ответ
# не содержит user_id: список уже ограничен сессией. Чужой идентификатор,
# если он всё же есть в ответе, по-прежнему отклоняется.
_parent_service_url() {
  local encoded
  encoded="$(jq -rn --arg id "${PARENT_US_ID}" '{user_service_id: ($id | tonumber)} | @uri')" \
    || stop_temporary "parent_filter"
  [[ -n "${encoded}" ]] || stop_temporary "parent_filter"
  printf '%s/shm/v1/user/service?filter=%s' "${API_URL}" "${encoded}"
}

_require_parent() {
  local dest code reason
  dest="$(_tmp)" || stop_temporary "shm_io"
  code="$(_curl_code "${dest}" -H "session-id: ${SESSION_ID}" \
    "$(_parent_service_url)")"
  if [[ "${code}" == "transport" || "${code}" =~ ^5 ]]; then
    stop_temporary "shm_unavailable"
  fi
  if [[ "${code}" != "200" ]]; then
    stop_temporary "shm_parent_${code}"
  fi
  reason="$(jq -r --arg parent_id "${PARENT_US_ID}" --arg user "${ADDON_USER_ID}" --slurpfile cat <(printf '%s' "${CATALOG_JSON}") '
    if (.data | type != "array") or (.data | length != 1) then "parent_not_owned"
    elif (.data[0].user_service_id | tostring) != $parent_id then "parent_not_owned"
    elif ((.data[0] | has("user_id")) and ((.data[0].user_id | tostring) != $user)) then "parent_not_owned"
    elif .data[0].status == "PROGRESS" then "parent_in_progress"
    elif .data[0].status != "ACTIVE" then "parent_not_active"
    elif .data[0].service.category != $cat[0].traffic_addon.parent_category then "parent_category_mismatch"
    elif ((.data[0].service_id | tonumber) as $id | $cat[0].traffic_addon.parent_service_ids | index($id) == null) then "tariff_not_allowed"
    else "ok" end
  ' "${dest}")" || stop_temporary "parent_unreadable"
  case "${reason}" in
    ok) ;;
    parent_in_progress) stop_temporary "parent_in_progress" ;;
    *) stop_permanent "${reason}" ;;
  esac
  _assert_parent_catalog "${dest}"
}

# Brand and category identify the purchase. They are not its price or volume.
# When settings contain either field, it must match the catalog of this event
# whether or not the payment is already confirmed. A missing field stays
# valid: the order client does not send them.
_assert_settings_identity() {
  jq -e -n --argjson settings "${SETTINGS_JSON}" --argjson catalog "${CATALOG_JSON}" --arg category "${ADDON_CATEGORY}" '
    ($catalog.traffic_addon) as $addon
    | (($settings.brand // null) == null or $settings.brand == $addon.brand)
    and (($settings.category // null) == null or $settings.category == $category)
  ' >/dev/null || stop_permanent "bad_settings"
}

# Price and volume are checked only while the purchase is still unpaid.
# A confirmed payment keeps the numbers stored on the user service.
_assert_settings_match_addon_catalog() {
  jq -e -n --argjson settings "${SETTINGS_JSON}" --argjson catalog "${CATALOG_JSON}" --arg cost "${CATALOG_COST}" '
    def cents:
      (if type == "number" then tostring elif type == "string" then . else "" end) as $t
      | if ($t | test("^[0-9]+(\\.[0-9]{1,2})?$")) then
          $t | capture("^(?<w>[0-9]+)(?:\\.(?<f>[0-9]{1,2}))?$") as $p
          | ($p.w | tonumber) * 100 + ((($p.f // "") + "00")[0:2] | tonumber)
        else -1 end;
    ($catalog.traffic_addon) as $addon
    | ($settings.addon_bytes == $addon.bytes)
    and (($settings.expected_amount | cents) == ($cost | cents))
    and (($settings.expected_amount | cents) > 0)
  ' >/dev/null || stop_permanent "bad_settings"
}

_assert_parent_catalog() {
  local file="$1"
  jq -e --argjson settings "${SETTINGS_JSON}" --argjson catalog "${CATALOG_JSON}" --argjson parents "${PARENT_CATALOG_JSON}" '
    ($catalog.traffic_addon) as $addon
    | (.data[0].service_id | tonumber) as $sid
    | [ $parents[] | select(.service_id == $sid) ] as $hit
    | ($hit | length) == 1
    and $hit[0].category == $addon.parent_category
    and $hit[0].traffic_limit_strategy == "MONTH"
    and ($hit[0].traffic_limit_bytes | type) == "number"
    and $hit[0].traffic_limit_bytes == $settings.base_limit_bytes
  ' "${file}" >/dev/null || stop_permanent "stored_base_unconfirmed"
}

_panel_file() {
  local dest code
  dest="$(_tmp)" || stop_temporary "panel_io"
  code="$(_curl_code "${dest}" -H "$(_auth_header)" \
    "${PANEL_URL}/api/users/by-username/us_${PARENT_US_ID}")"
  if [[ "${code}" == "transport" || "${code}" =~ ^5 ]]; then
    stop_temporary "panel_unavailable"
  fi
  if [[ "${code}" == "404" ]]; then
    stop_permanent "panel_user_missing"
  fi
  if [[ "${code}" != "200" ]]; then
    stop_temporary "panel_read_${code}"
  fi
  jq -e -c '.response | type == "object"' "${dest}" >/dev/null || stop_temporary "panel_malformed"
  echo "${dest}"
}

# open, period_closed, period_not_open, period_not_confirmed, created_at_in_future, period_bounds
_period_status() {
  local panel="$1" now_epoch start_epoch end_epoch created_at created_epoch reset_at reset_epoch
  now_epoch="$(_now_epoch)"
  start_epoch="$(_epoch "${START_AT}")" || { echo "period_bounds"; return 0; }
  end_epoch="$(_epoch "${END_AT}")" || { echo "period_bounds"; return 0; }
  if (( now_epoch >= end_epoch )); then
    echo "period_closed"
    return 0
  fi
  if (( now_epoch < start_epoch )); then
    echo "period_not_open"
    return 0
  fi
  if [[ -z "${panel}" ]]; then
    echo "open"
    return 0
  fi
  created_at="$(jq -r '.response.createdAt // empty' "${panel}")"
  reset_at="$(jq -r '.response.lastTrafficResetAt // empty' "${panel}")"
  created_epoch=""
  reset_epoch=""
  if [[ -n "${created_at}" ]]; then
    created_epoch="$(_epoch "${created_at}")" || created_epoch=""
  fi
  if [[ -n "${created_epoch}" && "${created_epoch}" -gt "${now_epoch}" ]]; then
    echo "created_at_in_future"
    return 0
  fi
  if [[ -n "${reset_at}" ]]; then
    reset_epoch="$(_epoch "${reset_at}")" || reset_epoch=""
  fi
  if [[ -n "${reset_epoch}" && "${reset_epoch}" -ge "${start_epoch}" && "${reset_epoch}" -le "${now_epoch}" ]]; then
    echo "open"
    return 0
  fi
  if [[ -z "${reset_at}" && -n "${created_epoch}" && "${created_epoch}" -ge "${start_epoch}" && "${created_epoch}" -le "${now_epoch}" ]]; then
    echo "open"
    return 0
  fi
  echo "period_not_confirmed"
}

_require_period() {
  local status
  status="$(_period_status "$1")"
  case "${status}" in
    open) return 0 ;;
    period_closed|period_bounds) stop_permanent "${status}" ;;
    *) stop_temporary "${status}" ;;
  esac
}

_expire_state() {
  local raw="$1" epoch now_epoch
  [[ -n "${raw}" ]] || { echo "invalid"; return 0; }
  epoch="$(_epoch "${raw}")" || { echo "invalid"; return 0; }
  now_epoch="$(_now_epoch)"
  if (( epoch <= now_epoch )); then
    echo "past"
  else
    echo "future"
  fi
}

_require_expire_future() {
  local state
  state="$(_expire_state "$1")"
  case "${state}" in
    future) return 0 ;;
    past) stop_permanent "subscription_expired" ;;
    *) stop_permanent "expire_invalid" ;;
  esac
}

_load_panel_fields() {
  local panel="$1"
  PANEL_USERNAME="$(jq -r '.response.username // empty' "${panel}")"
  PANEL_STATUS="$(jq -r '.response.status // empty' "${panel}")"
  PANEL_STRATEGY="$(jq -r '.response.trafficLimitStrategy // empty' "${panel}")"
  PANEL_ID="$(jq -r '.response.id // empty' "${panel}")"
  PANEL_EXPIRE="$(jq -r '.response.expireAt // empty' "${panel}")"
  PANEL_LIMIT="$(jq -r '.response.trafficLimitBytes | tonumber? // empty' "${panel}")"
  [[ "${PANEL_USERNAME}" == "us_${PARENT_US_ID}" ]] || stop_permanent "panel_username_mismatch"
  [[ "${PANEL_STRATEGY}" == "MONTH" ]] || stop_permanent "strategy_mismatch"
  [[ "${PANEL_ID}" =~ ^[1-9][0-9]*$ ]] || stop_temporary "panel_malformed"
  [[ "${PANEL_LIMIT}" =~ ^[0-9]+$ ]] || stop_temporary "panel_malformed"
  case "${PANEL_STATUS}" in
    ACTIVE|LIMITED) ;;
    *) stop_permanent "panel_status" ;;
  esac
}

_note_period_crossed() {
  log "period_crossed observed_limit=${PANEL_LIMIT} applied_limit_bytes=${APPLIED_LIMIT} period_ends_at=${END_AT}"
  stop_permanent "period_crossed"
}

# Числовой id фиксируется до PATCH. Повторное чтение должно вернуть того же пользователя.
_require_patched_user() {
  [[ -z "${PATCH_ID}" || "${PANEL_ID}" == "${PATCH_ID}" ]] || stop_permanent "panel_user_mismatch"
}

_confirm_and_finish() {
  local panel="$1" patched="$2"
  _load_panel_fields "${panel}"
  if [[ "${patched}" == "yes" ]]; then
    _require_patched_user
  fi
  if [[ "$(_period_status "${panel}")" == "period_closed" ]]; then
    if [[ "${patched}" == "yes" && "${PANEL_LIMIT}" == "${APPLIED_LIMIT}" ]]; then
      _note_period_crossed
    fi
    stop_permanent "period_closed"
  fi
  _require_period "${panel}"
  _require_expire_future "${PANEL_EXPIRE}"
  [[ "${PANEL_LIMIT}" == "${APPLIED_LIMIT}" ]] || stop_permanent "limit_not_applied"
  STAGE="applied"
  log "base_limit_bytes=${BASE_LIMIT} applied_limit_bytes=${PANEL_LIMIT} reason=applied"
  echo "RESULT level=ok reason=applied" >&2
  exit 0
}

_panel_optional() {
  local dest code
  dest="$(_tmp)" || return 1
  code="$(_curl_code "${dest}" -H "$(_auth_header)" \
    "${PANEL_URL}/api/users/by-username/us_${PARENT_US_ID}")"
  if [[ "${code}" == "transport" || "${code}" =~ ^5 ]]; then
    stop_temporary "panel_unavailable"
  fi
  if [[ "${code}" == "404" ]]; then
    echo ""
    return 0
  fi
  if [[ "${code}" != "200" ]]; then
    stop_temporary "panel_read_${code}"
  fi
  jq -e -c '.response | type == "object"' "${dest}" >/dev/null || stop_temporary "panel_malformed"
  echo "${dest}"
}

# Настройки покупки приходят из Template Toolkit. Spool заново разбирает
# шаблон на каждой попытке, внутри SSH send. После общего flock срок, статус
# и списания читаются пользовательским API. settings остаются из снимка:
# пользовательский API их не отдаёт. Записи сопоставляются по user_service_id.
# Неизвестный оплаченный пакет и нечитаемый ответ — временная ошибка.
# Устаревший снимок при этом не используется.
_history_page_limit() {
  local limit="${SHM_LIST_LIMIT:-100}"
  [[ "${limit}" =~ ^[1-9][0-9]*$ ]] || stop_temporary "history_stale"
  (( limit <= 1000 )) || stop_temporary "history_stale"
  printf '%s\n' "${limit}"
}

_refresh_addon_history() {
  local rows_json kind id dest code encoded page items count offset pages limit
  local expected page_items
  local live='[]' paid='[]' merged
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
    rows_json="$(jq -c '[.]' <<<"${rows_json}")" || stop_temporary "history_stale"
  fi
  limit="$(_history_page_limit)"
  while IFS= read -r id; do
    [[ -n "${id}" ]] || continue
    dest="$(_tmp)" || stop_temporary "history_stale"
    encoded="$(jq -rn --arg id "${id}" '{user_service_id: ($id | tonumber)} | @uri')" \
      || stop_temporary "history_stale"
    code="$(_curl_code "${dest}" -H "session-id: ${SESSION_ID}" \
      "${API_URL}/shm/v1/user/service?filter=${encoded}")"
    if [[ "${code}" != "200" ]]; then
      stop_temporary "history_stale"
    fi
    if ! jq -e --arg id "${id}" --arg addon "${ADDON_SERVICE_ID}" '
      (.data | type) == "array" and (.data | length) == 1
      and (.data[0].user_service_id | tostring) == $id
      and ((.data[0].service_id | tostring) == $addon)
      and ((.data[0].status) as $status
        | ["INIT","NOT PAID","PROGRESS","ACTIVE","BLOCK","REMOVED","ERROR"] | index($status) != null)
      and (.data[0] | has("expire"))
      and ((.data[0].expire == null) or ((.data[0].expire | type) == "string"))
    ' "${dest}" >/dev/null; then
      stop_temporary "history_stale"
    fi
    live="$(jq -c --argjson row "$(jq -c '.data[0] | {user_service_id, status, expire}' "${dest}")" '. + [$row]' <<<"${live}")" \
      || stop_temporary "history_stale"
  done < <(jq -r '.[].user_service_id' <<<"${rows_json}")

  encoded="$(jq -rn --arg addon "${ADDON_SERVICE_ID}" '{service_id: ($addon | tonumber)} | @uri')" || stop_temporary "history_stale"
  offset=0
  pages=0
  expected=""
  while (( pages < 20 )); do
    dest="$(_tmp)" || stop_temporary "history_stale"
    code="$(_curl_code "${dest}" -H "session-id: ${SESSION_ID}" \
      "${API_URL}/shm/v1/user/withdraw?limit=${limit}&offset=${offset}&filter=${encoded}")"
    if [[ "${code}" != "200" ]]; then
      stop_temporary "history_stale"
    fi
    if ! jq -e --arg addon "${ADDON_SERVICE_ID}" '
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
      stop_temporary "history_stale"
    fi
    page="$(jq -c '.data' "${dest}")" || stop_temporary "history_stale"
    page_items="$(jq -r '.items | tostring' "${dest}")" || stop_temporary "history_stale"
    count="$(jq -r 'length' <<<"${page}")" || stop_temporary "history_stale"
    if [[ -z "${expected}" ]]; then
      expected="${page_items}"
    elif [[ "${expected}" != "${page_items}" ]]; then
      stop_temporary "history_stale"
    fi
    if (( count > limit || offset + count > expected )); then
      stop_temporary "history_stale"
    fi
    if (( count < limit && offset + count != expected )); then
      stop_temporary "history_stale"
    fi
    if ! jq -e -n --argjson page "${page}" --argjson paid "${paid}" '
      all($page[]; . as $row | all($paid[]; .withdraw_id != $row.withdraw_id))
    ' >/dev/null; then
      stop_temporary "history_stale"
    fi
    paid="$(jq -c --argjson page "${page}" '. + $page' <<<"${paid}")" || stop_temporary "history_stale"
    pages=$((pages + 1))
    offset=$((offset + count))
    if (( offset == expected )); then
      break
    fi
    if (( count == 0 )); then
      stop_temporary "history_stale"
    fi
  done
  if [[ -z "${expected}" ]] || (( offset != expected )); then
    stop_temporary "history_stale"
  fi
  merged="$(jq -c -n --argjson rows "${rows_json}" --argjson live "${live}" --argjson paid "${paid}" --arg self "${ADDON_US_ID:-}" --arg addon "${ADDON_SERVICE_ID}" '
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
        ((.service_id | tostring) != $addon)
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
        and ((.service_id | tostring) == $addon)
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
  ')" || stop_temporary "history_stale"
  ADDON_SERVICES_JSON="$(jq -c '.services' <<<"${merged}")" || stop_temporary "history_stale"
  ADDON_WITHDRAWS_JSON="$(jq -c '.withdraws' <<<"${merged}")" || stop_temporary "history_stale"
}

_other_live_pack() {
  local now_iso="$1" rows withdraws
  rows="${ADDON_SERVICES_JSON#__SHM_JSON__}"
  withdraws="${ADDON_WITHDRAWS_JSON#__SHM_JSON__}"
  if [[ -z "${rows//[[:space:]]/}" ]]; then
    rows="[]"
  fi
  if [[ -z "${withdraws//[[:space:]]/}" ]]; then
    withdraws="[]"
  fi
  jq -n -r --arg self "${ADDON_US_ID}" --arg parent "${PARENT_US_ID}" --arg user "${ADDON_USER_ID}" --arg addon "${ADDON_SERVICE_ID}" --arg now "${now_iso}" --argjson rows "${rows}" --argjson withdraws "${withdraws}" '
    def as_rows:
      if . == null then error("unreadable")
      elif type == "array" then
        if any(.[]; type != "object") then error("unreadable") else . end
      elif type == "object" and (.user_service_id != null or .withdraw_id != null) then [.]
      elif type == "object" then
        if any(.[]; type != "object") then error("unreadable") else [.[]] end
      else error("unreadable") end;
    def cents:
      (if type == "number" then tostring elif type == "string" then . else "" end) as $t
      | if ($t | test("^[0-9]+(\\.[0-9]{1,2})?$")) then
          $t | capture("^(?<w>[0-9]+)(?:\\.(?<f>[0-9]{1,2}))?$") as $p
          | ($p.w | tonumber) * 100 + ((($p.f // "") + "00")[0:2] | tonumber)
        else -1 end;
    def dated: (.withdraw_date | type) == "string" and (.withdraw_date | length) > 0;
    def period_end_ok:
      (try capture("^(?<y>[0-9]{4})-(?<m>[0-9]{2})-(?<d>[0-9]{2})T(?<H>[0-9]{2}):(?<M>[0-9]{2}):(?<S>[0-9]{2})Z$") catch null) as $p
      | if $p == null then false
        else ($p.y | tonumber) as $y | ($p.m | tonumber) as $m | ($p.d | tonumber) as $d
          | ($p.H | tonumber) as $hh | ($p.M | tonumber) as $mm | ($p.S | tonumber) as $ss
          | $y >= 1 and $m >= 1 and $m <= 12 and $d >= 1 and $hh <= 23 and $mm <= 59 and $ss <= 59
            and $d <= ([0,31,(if ($y % 4 == 0 and ($y % 100 != 0 or $y % 400 == 0)) then 29 else 28 end),31,30,31,30,31,31,30,31,30,31][$m])
        end;
    def paid_match($expected):
      dated
      and (.withdraw_id | type) == "number" and .withdraw_id > 0
      and (.user_id | tostring) == $user
      and (.service_id | tostring) == $addon
      and (.total | cents) == $expected;
    ($rows | as_rows) as $list
    | ($withdraws | as_rows) as $paid
    | reduce $list[] as $row ("clear";
        if . == "block" then .
        elif ($row.user_service_id | tostring) == $self then .
        elif ($row.settings | type) != "object"
          or ($row.settings.period_ends_at | type) != "string"
          or (($row.settings.expected_amount | cents) <= 0)
          or (($row.settings.parent_user_service_id | type) != "number" and ($row.settings.parent_user_service_id | type) != "string")
          or ($row.settings.parent_user_service_id | tostring | length) == 0 then error("unreadable")
        elif ($row.settings.parent_user_service_id | tostring) != $parent then .
        elif ([($row.status // "") | ascii_upcase] | .[0]) as $status
          | ($status != "ACTIVE" and $status != "REMOVED" and $status != "PROGRESS") then .
        elif ($row.settings.period_ends_at | period_end_ok | not) then error("unreadable")
        else
          [ $paid[] | select((.user_service_id | tostring) == ($row.user_service_id | tostring)) ] as $mine
          | ($row.settings.expected_amount | cents) as $expected
          | if any($mine[]; dated and ((.total | cents) <= 0)) then error("unreadable")
            elif ($row.settings.period_ends_at > $now) and any($mine[]; dated and (paid_match($expected) | not)) then error("unreadable")
            elif ($row.settings.period_ends_at > $now) and any($mine[]; paid_match($expected)) then "block"
            else . end
        end
      )
  '
}

_parent_kind() {
  local file="$1"
  jq -r --arg parent_id "${PARENT_US_ID}" --arg user "${ADDON_USER_ID}" '
    if (.data | type) != "array" then "unreadable"
    elif (.data | length) == 0 then "deleted"
    elif (.data | length) != 1 then "unreadable"
    elif (.data[0].user_service_id | tostring) != $parent_id then "foreign"
    elif ((.data[0] | has("user_id")) and ((.data[0].user_id | tostring) != $user)) then "foreign"
    elif ((.data[0].status // "") | ascii_upcase) == "REMOVED" then "removed"
    else "owned" end
  ' "${file}"
}

# Civil SHM time in server.settings.remnawave.shm_tz. Empty output means the
# value is missing, not a real zone, or not the same civil time after parsing.
_shm_civil_epoch() {
  local raw="$1" tz="$2" civil epoch back pattern
  pattern='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$'
  [[ "${raw}" =~ ${pattern} ]] || return 1
  [[ "${tz}" =~ ^[A-Za-z0-9_+/-]+$ ]] || return 1
  [[ "${tz}" != *..* && -e "/usr/share/zoneinfo/${tz}" ]] || return 1
  civil="${raw}"
  epoch="$(TZ="${tz}" date -d "${civil}" +%s 2>/dev/null)" || return 1
  [[ "${epoch}" =~ ^[0-9]+$ ]] || return 1
  back="$(TZ="${tz}" date -d "@${epoch}" +'%Y-%m-%d %H:%M:%S' 2>/dev/null)" || return 1
  [[ "${back}" == "${civil}" ]] || return 1
  printf '%s\n' "${epoch}"
}

_optional_text() {
  local raw="$1"
  raw="${raw#__SHM_JSON__}"
  jq -r 'if type == "string" then . else "" end' <<<"${raw}" 2>/dev/null || true
}

# 0 only when us.expire is strictly earlier than the purchase period end.
# A missing zone, an equal timestamp, or any parse failure is not early.
_removal_is_early() {
  local end_epoch="$1" raw tz expire_epoch
  raw="$(_optional_text "${_RAW_EXPIRE}")"
  tz="$(_optional_text "${_RAW_SHM_TZ}")"
  [[ -n "${raw}" && -n "${tz}" ]] || return 1
  expire_epoch="$(_shm_civil_epoch "${raw}" "${tz}")" || return 1
  [[ "${end_epoch}" =~ ^[0-9]+$ ]] || return 1
  (( expire_epoch < end_epoch ))
}

_used_bytes() {
  local panel="$1" used
  used="$(jq -r '
    if (.response.usedTrafficBytes | type) == "number" then (.response.usedTrafficBytes | tostring)
    elif (.response.userTraffic.usedTrafficBytes | type) == "number" then (.response.userTraffic.usedTrafficBytes | tostring)
    else "" end
  ' "${panel}" 2>/dev/null)" || return 1
  [[ "${used}" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "${used}"
}

# The confirming read may show more used bytes: the client keeps transferring
# while PATCH is in flight. A drop means the counter was reset and is rejected.
_subscription_unchanged() {
  local before="$1" after="$2" used="$3"
  jq -e --arg expire "$(jq -r '.response.expireAt // ""' "${before}")" \
        --arg strategy "$(jq -r '.response.trafficLimitStrategy // ""' "${before}")" \
        --arg status "$(jq -r '.response.status // ""' "${before}")" \
        --arg hwid "$(jq -r 'if .response.hwidDeviceLimit == null then "" else (.response.hwidDeviceLimit | tostring) end' "${before}")" \
        --argjson used "${used}" '
      .response as $user
      | (
          if ($user.usedTrafficBytes | type) == "number" then $user.usedTrafficBytes
          elif ($user.userTraffic.usedTrafficBytes | type) == "number" then $user.userTraffic.usedTrafficBytes
          else -1 end
        ) as $after
      | ($user.expireAt // "") == $expire
        and ($user.trafficLimitStrategy // "") == $strategy
        and ($user.status // "") == $status
        and (if $user.hwidDeviceLimit == null then "" else ($user.hwidDeviceLimit | tostring) end) == $hwid
        and ($after >= $used)
    ' "${after}" >/dev/null
}

_restore_base() {
  local before="${1:-}"
  local body dest code panel limit user_id username before_used
  if [[ -n "${before}" ]]; then
    before_used="$(_used_bytes "${before}")" || stop_temporary "usage_unreadable"
  fi
  PATCH_ID="${PANEL_ID}"
  body="$(_tmp)"
  jq -n --arg username "us_${PARENT_US_ID}" --argjson trafficLimitBytes "${BASE_LIMIT}" \
    '{username:$username, trafficLimitBytes:$trafficLimitBytes}' >"${body}"
  dest="$(_tmp)"
  code="$(_curl_code "${dest}" -X PATCH -H "$(_auth_header)" \
    -H "Content-Type: application/json" --data-binary @"${body}" \
    "${PANEL_URL}/api/users")"
  panel="$(_panel_optional)" || stop_temporary "panel_io"
  if [[ -z "${panel}" ]]; then
    stop_temporary "panel_unavailable"
  fi
  limit="$(jq -r '.response.trafficLimitBytes | tonumber? // empty' "${panel}")"
  user_id="$(jq -r '.response.id // empty' "${panel}")"
  username="$(jq -r '.response.username // empty' "${panel}")"
  [[ "${user_id}" == "${PATCH_ID}" && "${username}" == "us_${PARENT_US_ID}" ]] || stop_permanent "panel_user_mismatch"
  if [[ "${limit}" == "${BASE_LIMIT}" ]]; then
    if [[ -n "${before}" ]] && ! _subscription_unchanged "${before}" "${panel}" "${before_used}"; then
      stop_temporary "panel_changed"
    fi
    log "base_limit_bytes=${BASE_LIMIT} restored"
    echo "RESULT level=ok reason=restored" >&2
    exit 0
  fi
  if [[ "${code}" == "transport" || "${code}" =~ ^5 || "${code}" == "408" || "${code}" == "429" || "${code}" != "200" ]]; then
    stop_temporary "panel_unavailable"
  fi
  stop_temporary "limit_not_restored"
}

# Open-period administrator removal. The caller has already checked payment,
# parent ownership, and that the panel user exists.
_finish_early_open() {
  local panel="$1" now_epoch="$2"
  local status decision now_iso used
  STAGE="early_remove"
  PANEL_USERNAME="$(jq -r '.response.username // empty' "${panel}")"
  PANEL_ID="$(jq -r '.response.id // empty' "${panel}")"
  PANEL_LIMIT="$(jq -r '.response.trafficLimitBytes | tonumber? // empty' "${panel}")"
  PANEL_STRATEGY="$(jq -r '.response.trafficLimitStrategy // empty' "${panel}")"
  [[ "${PANEL_USERNAME}" == "us_${PARENT_US_ID}" ]] || stop_permanent "panel_username_mismatch"
  [[ "${PANEL_ID}" =~ ^[1-9][0-9]*$ ]] || stop_temporary "panel_malformed"
  [[ "${PANEL_LIMIT}" =~ ^[0-9]+$ ]] || stop_temporary "panel_malformed"
  [[ "${PANEL_STRATEGY}" == "MONTH" ]] || stop_permanent "strategy_mismatch"
  now_iso="$(date -u -d "@${now_epoch}" +%Y-%m-%dT%H:%M:%SZ)"
  decision="$(_other_live_pack "${now_iso}")" || stop_temporary "history_unreadable"
  if [[ "${decision}" == "block" ]]; then
    echo "RESULT level=ok reason=newer_pack" >&2
    exit 0
  fi
  [[ "${decision}" == "clear" ]] || stop_temporary "history_unreadable"
  status="$(_period_status "${panel}")"
  [[ "${status}" == "open" ]] || stop_temporary "${status}"
  if [[ "${PANEL_LIMIT}" == "${BASE_LIMIT}" ]]; then
    echo "RESULT level=ok reason=already_base" >&2
    exit 0
  fi
  if [[ "${PANEL_LIMIT}" != "${APPLIED_LIMIT}" ]]; then
    echo "RESULT level=ok reason=limit_kept" >&2
    exit 0
  fi
  used="$(_used_bytes "${panel}")" || stop_temporary "usage_unreadable"
  if (( used > BASE_LIMIT )); then
    stop_temporary "usage_over_base"
  fi
  _restore_base "${panel}"
}

_finish_remove() {
  local now_epoch end_epoch early parent_file parent_code reason panel reset_at reset_epoch decision now_iso
  now_epoch="$(_now_epoch)"
  end_epoch="$(_epoch "${END_AT}")" || stop_temporary "period_bounds"
  early=0
  if _removal_is_early "${end_epoch}"; then
    early=1
  fi
  # A normal pack stays until period_ends_at. An unreadable expire stays on
  # this path as well, so it cannot be mistaken for an administrator cancel.
  if (( now_epoch < end_epoch && early == 0 )); then
    stop_temporary "period_open"
  fi
  local refresh_rc=0
  set +e
  _refresh_addon_history
  refresh_rc=$?
  set -e
  if [[ "${refresh_rc}" -ne 0 && "${refresh_rc}" -ne 2 ]]; then
    stop_temporary "history_stale"
  fi
  parent_file="$(_tmp)" || stop_temporary "shm_io"
  parent_code="$(_curl_code "${parent_file}" -H "session-id: ${SESSION_ID}" \
    "$(_parent_service_url)")"
  if [[ "${parent_code}" == "transport" || "${parent_code}" =~ ^5 ]]; then
    stop_temporary "shm_unavailable"
  fi
  if [[ "${parent_code}" == "200" ]]; then
    reason="$(_parent_kind "${parent_file}")" || stop_temporary "parent_unreadable"
    case "${reason}" in
      owned|removed) _assert_parent_catalog "${parent_file}" ;;
      deleted) ;;
      foreign) stop_permanent "parent_not_owned" ;;
      *) stop_temporary "parent_unreadable" ;;
    esac
  elif [[ "${parent_code}" == "404" ]]; then
    reason="deleted"
  else
    stop_temporary "shm_parent_${parent_code}"
  fi
  panel="$(_panel_optional)" || stop_temporary "panel_io"
  if [[ -z "${panel}" ]]; then
    if [[ "${reason}" == "deleted" || "${reason}" == "removed" ]]; then
      echo "RESULT level=ok reason=parent_absent" >&2
      exit 0
    fi
    stop_temporary "panel_user_missing"
  fi
  if [[ "${reason}" == "deleted" ]]; then
    stop_temporary "parent_unconfirmed"
  fi
  # After the period ends, a previously deferred early removal uses the same
  # confirmed-reset gate as a pack that lived until period_ends_at.
  if (( early == 1 && now_epoch < end_epoch )); then
    _finish_early_open "${panel}" "${now_epoch}"
  fi
  reset_at="$(jq -r 'if (.response.lastTrafficResetAt | type) == "string" then .response.lastTrafficResetAt else "" end' "${panel}")"
  [[ -n "${reset_at}" ]] || stop_temporary "reset_not_confirmed"
  reset_epoch="$(_epoch "${reset_at}")" || stop_temporary "reset_not_confirmed"
  if (( reset_epoch < end_epoch || reset_epoch > now_epoch )); then
    stop_temporary "reset_not_confirmed"
  fi
  now_iso="$(date -u -d "@${now_epoch}" +%Y-%m-%dT%H:%M:%SZ)"
  decision="$(_other_live_pack "${now_iso}")" || stop_temporary "history_unreadable"
  if [[ "${decision}" == "block" ]]; then
    echo "RESULT level=ok reason=newer_pack" >&2
    exit 0
  fi
  [[ "${decision}" == "clear" ]] || stop_temporary "history_unreadable"
  PANEL_USERNAME="$(jq -r '.response.username // empty' "${panel}")"
  PANEL_ID="$(jq -r '.response.id // empty' "${panel}")"
  PANEL_LIMIT="$(jq -r '.response.trafficLimitBytes | tonumber? // empty' "${panel}")"
  [[ "${PANEL_USERNAME}" == "us_${PARENT_US_ID}" ]] || stop_permanent "panel_username_mismatch"
  [[ "${PANEL_ID}" =~ ^[1-9][0-9]*$ ]] || stop_temporary "panel_malformed"
  [[ "${PANEL_LIMIT}" =~ ^[0-9]+$ ]] || stop_temporary "panel_malformed"
  if [[ "${PANEL_LIMIT}" == "${BASE_LIMIT}" ]]; then
    echo "RESULT level=ok reason=already_base" >&2
    exit 0
  fi
  if [[ "${PANEL_LIMIT}" != "${APPLIED_LIMIT}" ]]; then
    echo "RESULT level=ok reason=limit_kept" >&2
    exit 0
  fi
  _restore_base
}

command -v curl >/dev/null 2>&1 || stop_permanent "curl_missing"
command -v jq >/dev/null 2>&1 || stop_permanent "jq_missing"
command -v date >/dev/null 2>&1 || stop_permanent "date_missing"
EVENT="$(_scalar "${_RAW_EVENT}")" || stop_permanent "bad_event"
SESSION_ID="$(_scalar "${_RAW_SESSION}")" || stop_permanent "bad_session"
API_URL="$(_scalar "${_RAW_API}")" || stop_permanent "bad_api_url"
PANEL_URL="$(_scalar "${_RAW_PANEL}")" || stop_permanent "bad_panel_url"
REMNAWAVE_API_TOKEN="$(_scalar "${_RAW_TOKEN}")" || stop_permanent "panel_token_missing"
ADDON_US_ID="$(_scalar "${_RAW_US}")" || stop_permanent "bad_addon_id"
ADDON_USER_ID="$(_scalar "${_RAW_USER}")" || stop_permanent "bad_user_id"
ADDON_SERVICE_ID="$(_scalar "${_RAW_SERVICE}")" || stop_permanent "unexpected_service"
ADDON_CATEGORY="$(_scalar "${_RAW_CATEGORY}")" || stop_permanent "unexpected_category"
CATALOG_COST="$(_scalar "${_RAW_COST}")" || stop_permanent "bad_catalog_cost"
[[ "${EVENT}" == "CREATE" || "${EVENT}" == "REMOVE" ]] || stop_permanent "unexpected_event"
[[ "${ADDON_US_ID}" =~ ^[1-9][0-9]*$ ]] || stop_permanent "bad_addon_id"
[[ "${ADDON_USER_ID}" =~ ^[1-9][0-9]*$ ]] || stop_permanent "bad_user_id"
[[ "${ADDON_SERVICE_ID}" =~ ^[1-9][0-9]*$ ]] || stop_permanent "unexpected_service"
[[ "${ADDON_CATEGORY}" =~ ^[a-z0-9][a-z0-9-]{0,15}$ ]] || stop_permanent "unexpected_category"

SETTINGS_JSON="$(_json_or_null "${SETTINGS_JSON}")" || stop_permanent "bad_settings"
WITHDRAW_JSON="$(_json_or_null "${WITHDRAW_JSON}")" || stop_temporary "withdraw_unreadable"
CATALOG_JSON="$(_json_or_null "${CATALOG_JSON}")" || stop_permanent "bad_catalog"
PARENT_CATALOG_JSON="$(_json_or_null "${PARENT_CATALOG_JSON}")" || stop_permanent "bad_catalog"
jq -e --argjson max "${MAX_BYTES}" '
  (.traffic_addon.brand | type) == "string" and (.traffic_addon.brand | length) > 0
  and (.traffic_addon.parent_category | type) == "string" and (.traffic_addon.parent_category | length) > 0
  and (.traffic_addon.parent_service_ids | type == "array" and length > 0)
  and (.traffic_addon.parent_service_ids | all(type == "number" and . > 0))
  and ((.traffic_addon.parent_service_ids | unique | length) == (.traffic_addon.parent_service_ids | length))
  and (.traffic_addon.bytes | type == "number" and . > 0 and . <= $max)
  and .traffic_addon.strategy == "MONTH"
  and .traffic_addon.period == "remnawave_monthly_reset"
  and .traffic_addon.reset_cron == "20 0 1 * *"
  and .traffic_addon.reset_timezone == "UTC"
  and .traffic_addon.max_purchases_per_period == 1
' >/dev/null <<<"${CATALOG_JSON}" || stop_permanent "unsupported_catalog"

PURCHASE_ID="$(jq -r '.purchase_id // empty' <<<"${SETTINGS_JSON}")"
PARENT_US_ID="$(jq -r '.parent_user_service_id // empty' <<<"${SETTINGS_JSON}")"
PERIOD="$(jq -r '.period // empty' <<<"${SETTINGS_JSON}")"
[[ "${PURCHASE_ID}" =~ ^[0-9a-f]{32}$ ]] || stop_permanent "bad_purchase_id"
[[ "${PARENT_US_ID}" =~ ^[1-9][0-9]*$ ]] || stop_permanent "bad_parent_id"
[[ "${PERIOD}" =~ ^[0-9]{4}-[0-9]{2}$ ]] || stop_permanent "bad_period"
START_AT="$(date -u -d "${PERIOD}-01 00:20:00 UTC" +'%Y-%m-%dT%H:%M:%SZ')"
END_AT="$(date -u -d "${PERIOD}-01 00:20:00 UTC + 1 month" +'%Y-%m-%dT%H:%M:%SZ')"
jq -e -n --argjson row "${SETTINGS_JSON}" --arg start "${START_AT}" --arg end "${END_AT}" --argjson max "${MAX_BYTES}" '
  def safeint: type == "number" and (floor == .) and . > 0 and . <= $max;
  def money: if type == "number" then tostring elif type == "string" then . else "" end;
  $row | (.base_limit_bytes | safeint)
    and (.addon_bytes | safeint)
    and (.applied_limit_bytes | safeint)
    and (.applied_limit_bytes == (.base_limit_bytes + .addon_bytes))
    and .period_starts_at == $start
    and .period_ends_at == $end
    and ((.expected_amount | money) | test("^[0-9]+(\\.[0-9]{1,2})?$") and (tonumber > 0))
' >/dev/null || stop_permanent "bad_settings"
BASE_LIMIT="$(jq -r '.base_limit_bytes' <<<"${SETTINGS_JSON}")"
ADDON_LIMIT="$(jq -r '.addon_bytes' <<<"${SETTINGS_JSON}")"
APPLIED_LIMIT="$(jq -r '.applied_limit_bytes' <<<"${SETTINGS_JSON}")"
_traffic_lock_acquire "${PARENT_US_ID}"

STAGE="payment"
log "catalog_cost=${CATALOG_COST} addon_bytes=${ADDON_LIMIT}"
paid="$(jq -r --argjson settings "${SETTINGS_JSON}" --arg us "${ADDON_US_ID}" --arg user "${ADDON_USER_ID}" --arg service "${ADDON_SERVICE_ID}" '
  def cents:
    (if type == "number" then tostring elif type == "string" then . else "" end) as $t
    | if ($t | test("^[0-9]+(\\.[0-9]{1,2})?$")) then
        $t | capture("^(?<w>[0-9]+)(?:\\.(?<f>[0-9]{1,2}))?$") as $p
        | ($p.w | tonumber) * 100 + ((($p.f // "") + "00")[0:2] | tonumber)
      else -1 end;
  if (.withdraw_date | type != "string" or length == 0) then "unpaid"
  elif (.user_service_id | tostring) != $us
    or (.user_id | tostring) != $user
    or (.service_id | tostring) != $service
    or (.withdraw_id | type != "number" or . <= 0)
    or ((.total | cents) <= 0)
    or ((.total | cents) != ($settings.expected_amount | cents)) then "mismatch"
  else "ok" end
' <<<"${WITHDRAW_JSON}")" || stop_temporary "withdraw_unreadable"
_assert_settings_identity
case "${paid}" in
  ok) ;;
  unpaid)
    # A new purchase must match the catalog price and volume. An already
    # paid pack keeps the terms stored on its user service. Identity above
    # still applies to both.
    _assert_settings_match_addon_catalog
    stop_temporary "payment_not_confirmed"
    ;;
  *) stop_permanent "payment_mismatch" ;;
esac

if [[ "${EVENT}" == "REMOVE" ]]; then
  _finish_remove
fi

STAGE="period_window"
_require_period ""
STAGE="parent"
_require_parent
STAGE="panel"
PANEL_FILE="$(_panel_file)"
_load_panel_fields "${PANEL_FILE}"
_require_expire_future "${PANEL_EXPIRE}"
_require_period "${PANEL_FILE}"
log "used_traffic_bytes=$(jq -r '.response.usedTrafficBytes // .response.userTraffic.usedTrafficBytes // "unknown"' "${PANEL_FILE}") panel_status=${PANEL_STATUS} base_limit_bytes=${BASE_LIMIT} applied_limit_bytes=${APPLIED_LIMIT}"

STAGE="before_patch"
_require_parent
PANEL_FILE="$(_panel_file)"
_load_panel_fields "${PANEL_FILE}"
_require_expire_future "${PANEL_EXPIRE}"
_require_period "${PANEL_FILE}"
if [[ "${PANEL_LIMIT}" == "${APPLIED_LIMIT}" ]]; then
  _confirm_and_finish "${PANEL_FILE}" "no"
fi
if [[ "${PANEL_LIMIT}" != "${BASE_LIMIT}" ]]; then
  stop_permanent "limit_conflict"
fi

STAGE="patch"
PATCH_ID="${PANEL_ID}"
patch_body="$(_tmp)"
jq -n --arg username "us_${PARENT_US_ID}" --argjson trafficLimitBytes "${APPLIED_LIMIT}" \
  '{username:$username, trafficLimitBytes:$trafficLimitBytes}' >"${patch_body}"
patch_dest="$(_tmp)"
patch_code="$(_curl_code "${patch_dest}" -X PATCH -H "$(_auth_header)" \
  -H "Content-Type: application/json" --data-binary @"${patch_body}" \
  "${PANEL_URL}/api/users")"
PANEL_FILE="$(_panel_file)"
_load_panel_fields "${PANEL_FILE}"
_require_patched_user
if [[ "$(_period_status "${PANEL_FILE}")" == "period_closed" && "${PANEL_LIMIT}" == "${APPLIED_LIMIT}" ]]; then
  _note_period_crossed
fi
if [[ "${patch_code}" == "transport" || "${patch_code}" =~ ^5 || "${patch_code}" == "408" || "${patch_code}" == "429" ]]; then
  if [[ "${PANEL_LIMIT}" == "${APPLIED_LIMIT}" ]]; then
    _confirm_and_finish "${PANEL_FILE}" "yes"
  fi
  stop_temporary "panel_unavailable"
fi
if [[ "${patch_code}" != "200" ]]; then
  stop_permanent "panel_rejected"
fi
STAGE="confirm"
_confirm_and_finish "${PANEL_FILE}" "yes"
