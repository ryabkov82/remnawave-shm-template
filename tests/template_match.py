"""Substitute the catalog-match block the way Template Toolkit would.

The production block discovers one addon service from the SHM catalog. These
tests do not boot SHM. For the historical VFF fixtures they reproduce the
same result: services 3–6 in vpn-mz-test with strategy MONTH select service
17. Another MONTH parent is unlinked: its own purchase history is still read,
and an empty history uses the catalog limit.
"""

from __future__ import annotations

PACK = 322122547200
_BEGIN = "# BEGIN_TESTABLE addon_match\n"
_END = "# END_TESTABLE addon_match\n"
_VFF_PARENTS = {"3", "4", "5", "6"}


def substitute_match(
    text: str,
    *,
    event: str = "",
    category: str = "",
    service_id: str = "",
    strategy: str = "",
    rows_json: str = "[]",
    withdraws_json: str = "[]",
    force: str = "",
    addon_service_id: str = "17",
    addon_bytes: int = PACK,
) -> str:
    start = text.find(_BEGIN)
    end = text.find(_END, start if start >= 0 else 0)
    if start < 0 or end < 0:
        raise AssertionError("addon match block is missing")
    end += len(_END)
    linked = force == "one" or (
        not force
        and event in ("ACTIVATE", "PROLONGATE")
        and str(strategy).upper() == "MONTH"
        and category == "vpn-mz-test"
        and str(service_id) in _VFF_PARENTS
    )
    unlinked = force == "unlinked" or (
        not force
        and not linked
        and event in ("ACTIVATE", "PROLONGATE")
        and str(strategy).upper() == "MONTH"
    )
    if force == "ambiguous":
        body = 'ADDON_MATCH_MODE="ambiguous"\n'
    elif linked or unlinked:
        mode = "one" if linked else "unlinked"
        identity = ""
        if linked:
            identity = (
                f'ADDON_SERVICE_ID="{addon_service_id}"\n'
                f'ADDON_CATALOG_BYTES="{addon_bytes}"\n'
            )
        body = (
            f'ADDON_MATCH_MODE="{mode}"\n'
            + identity
            + 'ADDON_HISTORY_MODE="read"\n'
            "ADDON_SERVICES_JSON=\"$(cat <<'__SHM_ADDON_SERVICES_JSON__'\n"
            f"__SHM_JSON__{rows_json}\n"
            "__SHM_ADDON_SERVICES_JSON__\n"
            ')\"\n'
            'ADDON_SERVICES_JSON="${ADDON_SERVICES_JSON#__SHM_JSON__}"\n'
            "ADDON_WITHDRAWS_JSON=\"$(cat <<'__SHM_ADDON_WITHDRAWS_JSON__'\n"
            f"__SHM_JSON__{withdraws_json}\n"
            "__SHM_ADDON_WITHDRAWS_JSON__\n"
            ')\"\n'
            'ADDON_WITHDRAWS_JSON="${ADDON_WITHDRAWS_JSON#__SHM_JSON__}"\n'
        )
    else:
        body = ""
    return text[:start] + body + text[end:]
