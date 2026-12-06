#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
main="${root}/templates/shm-remnawave.template.sh"
addon="${root}/templates/shm-remnawave-traffic-addon.template.sh"
bash -n "${main}"
bash -n "${addon}"

extract() {
  local file="$1" begin="$2" end="$3"
  awk -v begin="${begin}" -v end="${end}" '
    $0 == begin { on = 1; next }
    $0 == end { on = 0 }
    on { print }
  ' "${file}"
}

decision="$(mktemp)"
{
  sed -n '/^_now_epoch()/,/^}/p' "${main}"
  sed -n '/^_shm_civil_epoch()/,/^}/p' "${main}"
  sed -n '/^_expire_before_period_end()/,/^}/p' "${main}"
  sed -n '/^_pack_applies_now()/,/^}/p' "${main}"
  extract "${main}" "# BEGIN_TESTABLE addon_limit_decision" "# END_TESTABLE addon_limit_decision"
  cat <<'EOF'
fail() { echo "fail:$*"; exit 7; }
_refresh_addon_history() { return "${REFRESH_RC:-0}"; }
_effective_traffic_limit_strategy() { printf '%s\n' "${STRATEGY}"; }
EOF
} >"${decision}"

run_decision() {
  export ADDON_MATCH_MODE ADDON_HISTORY_MODE ADDON_SERVICE_ID ADDON_CATALOG_BYTES STRATEGY
  export ADDON_SERVICES_JSON ADDON_WITHDRAWS_JSON PANEL_TRAFFIC_LIMIT REFRESH_RC
  export PARENT_US_ID PARENT_USER_ID PANEL_RESET_AT TRAFFIC_ADDON_CLOCK_FILE REMNAWAVE_SHM_TZ
  export PARENT_SERVICE_ID
  bash -c '
    set -euo pipefail
    source "$1"
    _addon_limit_decision "$2"
  ' bash "${decision}" "$1"
}

BASE=322122547200
PACK=322122547200
TOTAL=644245094400
grant() {
  local base="${1:-$BASE}" addon="${2:-$PACK}" applied="${3:-$TOTAL}"
  ADDON_SERVICES_JSON="$(jq -nc --argjson sid "${ADDON_SERVICE_ID}" --argjson base "${base}" --argjson addon "${addon}" --argjson applied "${applied}" '[{
    user_service_id:900, service_id:$sid, status:"ACTIVE", expire:"2026-12-01 03:20:00",
    settings:{parent_user_service_id:18432, period:"2026-11", period_starts_at:"2026-11-01T00:20:00Z", period_ends_at:"2026-12-01T00:20:00Z",
      base_limit_bytes:$base, addon_bytes:$addon, applied_limit_bytes:$applied, expected_amount:"150.00", purchase_id:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]')"
  ADDON_WITHDRAWS_JSON="$(jq -nc --argjson sid "${ADDON_SERVICE_ID}" '[{user_service_id:900, service_id:$sid, withdraw_id:1, user_id:763, withdraw_date:"2026-11-02 12:00:00", total:"150.00"}]')"
}

check() {
  local name="$1" got="$2" want="$3"
  if [[ "${got}" != "${want}" ]]; then
    echo "${name}: got [${got}] want [${want}]" >&2
    exit 1
  fi
  echo "ok ${name}"
}

export PARENT_US_ID=18432 PARENT_USER_ID=763 PANEL_RESET_AT="" REMNAWAVE_SHM_TZ="Europe/Moscow"
export PARENT_SERVICE_ID="" TRAFFIC_ADDON_CLOCK_FILE=""
export ADDON_MATCH_MODE=none ADDON_HISTORY_MODE=skip ADDON_SERVICE_ID="" ADDON_CATALOG_BYTES="" STRATEGY=MONTH
export ADDON_SERVICES_JSON='[]' ADDON_WITHDRAWS_JSON='[]' PANEL_TRAFFIC_LIMIT="${BASE}" REFRESH_RC=0
check "no addon uses catalog" "$(run_decision "${BASE}")" "use ${BASE}"

ADDON_MATCH_MODE=unlinked ADDON_HISTORY_MODE=read ADDON_SERVICE_ID=17
grant
PANEL_TRAFFIC_LIMIT="${TOTAL}"
check "unlinked pack is not lowered" "$(run_decision "${BASE}")" "use ${TOTAL}"
ADDON_SERVICES_JSON='[]'
ADDON_WITHDRAWS_JSON='[]'
PANEL_TRAFFIC_LIMIT=0
check "unlinked unlimited promotion uses catalog" "$(run_decision "${BASE}")" "use ${BASE}"
PANEL_TRAFFIC_LIMIT="${TOTAL}"
check "confirmed empty unlinked history uses catalog" "$(run_decision "${BASE}")" "use ${BASE}"
REFRESH_RC=2
check "unconfirmed unlinked history does not lower an elevated limit" "$(run_decision "${BASE}")" "preserve"
PANEL_TRAFFIC_LIMIT=0
check "unconfirmed unlinked history still applies the base to unlimited" "$(run_decision "${BASE}")" "use ${BASE}"
REFRESH_RC=0
PANEL_TRAFFIC_LIMIT="${TOTAL}"
ADDON_SERVICES_JSON='null'
check "unlinked unreadable history keeps panel" "$(run_decision "${BASE}")" "preserve"
ADDON_MATCH_MODE=none ADDON_HISTORY_MODE=skip
ADDON_SERVICES_JSON='[]'
ADDON_WITHDRAWS_JSON='[]'
PANEL_TRAFFIC_LIMIT="${BASE}"

ADDON_MATCH_MODE=ambiguous
check "ambiguous keeps panel" "$(run_decision "${BASE}")" "preserve"

ADDON_MATCH_MODE=one ADDON_HISTORY_MODE=skip ADDON_SERVICE_ID=17 ADDON_CATALOG_BYTES="${PACK}"
check "missing history keeps panel" "$(run_decision "${BASE}")" "preserve"

STRATEGY=NO_RESET
check "no reset ignores a match" "$(run_decision "${BASE}")" "use ${BASE}"
STRATEGY=MONTH
ADDON_HISTORY_MODE=read
grant
PANEL_TRAFFIC_LIMIT="${BASE}"
check "paid pack is kept" "$(run_decision "${BASE}")" "use ${TOTAL}"
PANEL_TRAFFIC_LIMIT="${TOTAL}"
check "paid total is kept" "$(run_decision "${BASE}")" "use ${TOTAL}"
PANEL_TRAFFIC_LIMIT=1
check "foreign panel limit is kept" "$(run_decision "${BASE}")" "preserve"

grant 1 "${PACK}" $((1 + PACK))
PANEL_TRAFFIC_LIMIT="${BASE}"
check "tampered base is not applied" "$(run_decision "${BASE}")" "preserve"
grant "${BASE}" 1 $((BASE + 1))
PANEL_TRAFFIC_LIMIT="${BASE}"
check "stored volume survives a catalog change" "$(run_decision "${BASE}")" "use $((BASE + 1))"
ADDON_SERVICES_JSON="$(jq -nc --argjson sid "${ADDON_SERVICE_ID}" --argjson base "${BASE}" '[{
    user_service_id:900, service_id:$sid, status:"ACTIVE", expire:"2026-12-01 03:20:00",
    settings:{parent_user_service_id:18432, period:"2026-11", period_starts_at:"2026-11-01T00:20:00Z", period_ends_at:"2026-12-01T00:20:00Z",
      base_limit_bytes:$base, addon_bytes:1, applied_limit_bytes:$base, expected_amount:"150.00", purchase_id:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]')"
check "inconsistent stored volume is not applied" "$(run_decision "${BASE}")" "preserve"

for parent in 10 11 12 13; do
  PARENT_SERVICE_ID="${parent}"
  ADDON_SERVICE_ID=18
  grant
  PANEL_TRAFFIC_LIMIT="${TOTAL}"
  check "promo to ${parent} keeps the pack" "$(run_decision "${BASE}")" "use ${TOTAL}"
done

ADDON_SERVICE_ID=21
grant
PANEL_TRAFFIC_LIMIT="${BASE}"
check "third brand pack is kept" "$(run_decision "${BASE}")" "use ${TOTAL}"

clock="$(mktemp)"
printf '2026-12-01T00:19:59Z\n' >"${clock}"
export TRAFFIC_ADDON_CLOCK_FILE="${clock}"
ADDON_SERVICE_ID=17
grant
PANEL_TRAFFIC_LIMIT="${TOTAL}"
check "pack remains just before the window ends" "$(run_decision "${BASE}")" "use ${TOTAL}"
printf '2026-12-01T00:20:00Z\n' >"${clock}"
export PANEL_RESET_AT="2026-12-01T00:20:00Z"
check "confirmed reset drops the pack" "$(run_decision "${BASE}")" "use ${BASE}"
export PANEL_RESET_AT=""
check "unconfirmed reset keeps the pack" "$(run_decision "${BASE}")" "use ${TOTAL}"

first="$(run_decision "${BASE}")"
second="$(run_decision "${BASE}")"
check "repeat event is stable" "${first}" "${second}"

ADDON_SERVICES_JSON='not-json'
REFRESH_RC=2
check "unreadable history keeps panel" "$(run_decision "${BASE}")" "preserve"

lockdir="$(mktemp -d)"
main_lock="$(sed -n '/^_traffic_lock_acquire()/,/^}/p' "${main}")"
addon_lock="$(sed -n '/^_traffic_lock_acquire()/,/^}/p' "${addon}")"
[[ "${main_lock}" == *'vff-traffic-${id}.lock'* ]]
[[ "${addon_lock}" == *'vff-traffic-${id}.lock'* ]]
export TRAFFIC_LOCK_DIR="${lockdir}" TRAFFIC_LOCK_WAIT=1
bash -c "
  set -euo pipefail
  fail() { exit 1; }
  log() { :; }
  TRAFFIC_LOCK_HELD=0
  ${main_lock}
  _traffic_lock_acquire 18432
  sleep 3
" &
holder=$!
sleep 0.4
set +e
bash -c "
  set -euo pipefail
  stop_temporary() { echo \"\$1\"; exit 3; }
  stop_permanent() { echo \"\$1\"; exit 4; }
  log() { :; }
  TRAFFIC_LOCK_HELD=0
  ${addon_lock}
  _traffic_lock_acquire 18432
" >"${lockdir}/waiter.out" 2>"${lockdir}/waiter.err"
waiter_rc=$?
set -e
wait "${holder}"
check "shared lock blocks the other template" "${waiter_rc}" "3"
check "shared lock timeout reason" "$(<"${lockdir}/waiter.out")" "lock_timeout"

python3 - "${addon}" <<'PY'
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text()
early = text.split("\n_finish_early_open()", 1)[1].split("\n_finish_remove()", 1)[0]
remove = text.split("\n_finish_remove()", 1)[1].split("\ncommand -v curl", 1)[0]
if remove.find("reset_not_confirmed") > remove.find("_restore_base"):
    raise SystemExit("remove restores before the reset is confirmed")
if early.find("usage_over_base") > early.find("_restore_base"):
    raise SystemExit("early removal restores while usage is above the base")
if "vff-traffic-" not in text:
    raise SystemExit("addon lock name changed")
print("ok removal waits for a confirmed reset")
PY

assert_lib="$(mktemp)"
{
  echo 'stop_permanent() { echo "$1"; exit 9; }'
  sed -n '/^_assert_settings_identity()/,/^}/p' "${addon}"
  sed -n '/^_assert_settings_match_addon_catalog()/,/^}/p' "${addon}"
  sed -n '/^_assert_parent_catalog()/,/^}/p' "${addon}"
} >"${assert_lib}"
run_assert() {
  bash -c 'set -euo pipefail; source "$1"; _assert_settings_identity; _assert_settings_match_addon_catalog; _assert_parent_catalog "$2"; echo ok' bash "${assert_lib}" "$1"
}
catalog='{"traffic_addon":{"brand":"vff","parent_category":"vpn-mz-test","parent_service_ids":[3,4,5,6],"bytes":322122547200,"strategy":"MONTH","period":"remnawave_monthly_reset","reset_cron":"20 0 1 * *","reset_timezone":"UTC","max_purchases_per_period":1}}'
parents='[{"service_id":3,"category":"vpn-mz-test","traffic_limit_bytes":322122547200,"traffic_limit_strategy":"MONTH"}]'
settings='{"base_limit_bytes":322122547200,"addon_bytes":322122547200,"applied_limit_bytes":644245094400,"expected_amount":"150.00"}'
parent='{"data":[{"service_id":3}]}'
export CATALOG_JSON="${catalog}" PARENT_CATALOG_JSON="${parents}" SETTINGS_JSON="${settings}" CATALOG_COST="150.00" ADDON_CATEGORY="traffic-add-vff"
parent_file="$(mktemp)"
printf '%s' "${parent}" >"${parent_file}"
check "catalog agreement" "$(run_assert "${parent_file}")" "ok"
SETTINGS_JSON='{"base_limit_bytes":322122547200,"addon_bytes":1,"applied_limit_bytes":322122547201,"expected_amount":"150.00","brand":"other","category":"vpn-other"}'
set +e
bad="$(run_assert "${parent_file}" 2>&1)"
bad_rc=$?
set -e
check "substituted settings are refused" "${bad_rc}:${bad}" "9:bad_settings"
SETTINGS_JSON='{"base_limit_bytes":322122547200,"addon_bytes":322122547200,"applied_limit_bytes":644245094400,"expected_amount":"150.00","brand":"other"}'
set +e
bad="$(run_assert "${parent_file}" 2>&1)"
bad_rc=$?
set -e
check "paid-shaped settings with another brand are refused" "${bad_rc}:${bad}" "9:bad_settings"
SETTINGS_JSON='{"base_limit_bytes":322122547200,"addon_bytes":322122547200,"applied_limit_bytes":644245094400,"expected_amount":"150.00","category":"traffic-other"}'
set +e
bad="$(run_assert "${parent_file}" 2>&1)"
bad_rc=$?
set -e
check "paid-shaped settings with another category are refused" "${bad_rc}:${bad}" "9:bad_settings"
SETTINGS_JSON='{"base_limit_bytes":322122547200,"addon_bytes":322122547200,"applied_limit_bytes":644245094400,"expected_amount":"150.00","brand":"vff","category":"traffic-add-vff"}'
check "matching identity is accepted" "$(run_assert "${parent_file}")" "ok"

race="$(mktemp)"
{
  sed -n '/^_now_epoch()/,/^}/p' "${main}"
  sed -n '/^_shm_civil_epoch()/,/^}/p' "${main}"
  sed -n '/^_expire_before_period_end()/,/^}/p' "${main}"
  sed -n '/^_pack_applies_now()/,/^}/p' "${main}"
  sed -n '/^_panel_max_time()/,/^}/p' "${main}"
  sed -n '/^_history_page_limit()/,/^}/p' "${main}"
  sed -n '/^_refresh_addon_history()/,/^}/p' "${main}"
  extract "${main}" "# BEGIN_TESTABLE addon_limit_decision" "# END_TESTABLE addon_limit_decision"
  cat <<'EOF'
fail() { echo "fail:$*"; exit 7; }
_effective_traffic_limit_strategy() { printf '%s\n' "${STRATEGY}"; }
EOF
} >"${race}"
curl_bin="$(mktemp -d)"
cat >"${curl_bin}/curl" <<'EOF'
#!/bin/bash
dest=""
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) dest="$2"; shift 2 ;;
    --max-time|-w|-H) shift 2 ;;
    -skS|-sS|-s|-k) shift ;;
    *) url="$1"; shift ;;
  esac
done
[[ -n "${dest}" && -n "${url}" ]] || exit 1
if [[ "${url}" == *"/shm/v1/user/service?"* ]]; then
  printf '%s' '{"data":[{"user_service_id":900,"service_id":17,"status":"ACTIVE","expire":"2026-12-01 03:20:00"}],"items":1}' >"${dest}"
elif [[ "${url}" == *"/shm/v1/user/withdraw?"* ]]; then
  printf '%s' '{"data":[{"user_service_id":900,"service_id":17,"withdraw_id":1,"user_id":763,"withdraw_date":"2026-11-02 12:00:00","total":"150.00"}],"items":1}' >"${dest}"
else
  exit 1
fi
printf '200'
EOF
chmod 700 "${curl_bin}/curl"
printf '2026-11-15T12:00:00Z\n' >"${clock}"
export TRAFFIC_ADDON_CLOCK_FILE="${clock}" PANEL_RESET_AT="" STRATEGY=MONTH
export ADDON_MATCH_MODE=unlinked ADDON_HISTORY_MODE=read ADDON_SERVICE_ID="" ADDON_CATALOG_BYTES=""
export PARENT_US_ID=18432 PARENT_USER_ID=763 SESSION_ID=test-session API_URL=http://shm.test
export PATH="${curl_bin}:${PATH}"
ADDON_SERVICES_JSON="$(jq -nc --argjson base "${BASE}" --argjson addon "${PACK}" --argjson applied "${TOTAL}" '[{
  user_service_id:900, service_id:17, status:"NOT PAID", expire:"",
  settings:{parent_user_service_id:18432, period:"2026-11", period_starts_at:"2026-11-01T00:20:00Z", period_ends_at:"2026-12-01T00:20:00Z",
    base_limit_bytes:$base, addon_bytes:$addon, applied_limit_bytes:$applied, expected_amount:"150.00", purchase_id:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]')"
ADDON_WITHDRAWS_JSON='[]'
PANEL_TRAFFIC_LIMIT="${TOTAL}"
check "prolongate keeps 600 GiB after the unpaid render is paid under the lock" "$(bash -c 'set -euo pipefail; source "$1"; _addon_limit_decision "$2"' bash "${race}" "${BASE}")" "use ${TOTAL}"
ADDON_SERVICES_JSON='[]'
ADDON_WITHDRAWS_JSON='[]'
PANEL_TRAFFIC_LIMIT="${TOTAL}"
check "unlinked empty render does not lower 600 GiB" "$(bash -c 'set -euo pipefail; source "$1"; _addon_limit_decision "$2"' bash "${race}" "${BASE}")" "preserve"
PANEL_TRAFFIC_LIMIT=0
check "unlinked empty render still moves unlimited to the catalog base" "$(bash -c 'set -euo pipefail; source "$1"; _addon_limit_decision "$2"' bash "${race}" "${BASE}")" "use ${BASE}"

rm -rf "${decision}" "${clock}" "${lockdir}" "${assert_lib}" "${parent_file}" "${race}" "${curl_bin}"
echo "template checks passed"
