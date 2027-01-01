"""Substitute the values that Template Toolkit computes from SHM objects.

These tests do not boot SHM: the pack list is passed as SHM would render it.
"""

from __future__ import annotations

_BEGIN = "# BEGIN_TESTABLE addon_packs\n"
_END = "# END_TESTABLE addon_packs\n"


def substitute_match(text: str, *, packs: str = "", paid_at: str = "", months: str = "1.0000") -> str:
    start = text.index(_BEGIN)
    end = text.index(_END, start)
    text = text[:start] + f'ADDON_PACKS="{packs}"\n' + text[end + len(_END):]
    text = text.replace("{{ us.withdraw.months }}", months)
    return text.replace("{{ us.withdraw.withdraw_date }}", paid_at)
