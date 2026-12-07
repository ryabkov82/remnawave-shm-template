# Subscription Naming — инфраструктурная миграция description (VFF / FC)

Статус: production release. Текущие ревизии: vpnbot —
`d0dd68988c81977ee1fefecaaf5957b657841d4d`
(`vff-fc-prod-20261207-standard-title`), remnawave-shm-template —
`870d24c10193f1875f889f7e2710e03af6296cec`
(`prod-20261207-standard-title`). Выложено и принято 2026-12-07.
Предыдущий релиз инфраструктуры — vpnbot `8bd8a62ea58d59a3187bb084e4373f859de13ec7`,
remnawave-shm-template `6350262ad8daa8503e8436395fd31f24f1e10cb6`,
vff-remnawave-auto `2e0ec2f0aa54c199a55e6605306089ef01896bbd` (2026-12-06).

## Контекст

- Remnawave Panel 3.4.8; SHM 3.7.0.
- Единственный писатель `users.description` до текущего изменения — SHM-шаблон
  CREATE (`SHM: login=..., name=..., url=...`). UPDATE/ACTIVATE/PROLONGATE description не пишут.
- Прикладная часть vpnbot (`8bd8a62`) синхронизирует пользовательское имя в `description`
  (суффикс ` (имя)`) с защитой `SyncProtected`.
- External Squad profile-title фактически работает как
  `rwEncodeBase64:VPN for Friends{{DESCRIPTION}}` и
  `rwEncodeBase64:Friends Connect{{DESCRIPTION}}`.

## Инвентаризация (2026-12-06)

| Класс | Кол-во | Фактический результат |
|---|---|---|
| `SHM:` (служебное) | 4915 | перенесено **исходной строкой** в `user_meta.metadata.shm_service_info`; `description` очищен |
| пустое/null | 29 | без изменений |
| прочее | 5 | **не тронуто** (тестовые учётки) |

Миграция выполнена 2026-12-06. Проверка: 4954/4954, `conflict=0`, `error=0`,
`missing=0`. Резервная копия:
`/home/sergey/.local/state/vff-description-migration/backup.json`
(SHA-256 `69aaf5f81b890b01205204336a8c1504842fcb6e8f5a35cfd3fd6f926f1b5ce9`,
4920 записей: 4915 `SHM:` + 5 прочих). Backup не изменяется.

Пять «прочих» description — тестовые/rollout-учётки, не клиенты:
- `hy2-test-a`, `hy2-test-b` — «HY2 per-user auth test account; not a customer»
- `vff_s02_test` — «Temporary VFF-STD-S02 rollout test»
- `vff-s03-happ-test` — «Temporary Happ test user … Safe to delete.»
- `vff_split_test` — «Isolated XRAY_JSON split-routing Happ test; not a customer»

## Контракты API

- `GET /api/metadata/user/{id}` → `{response:{metadata:{...}}}`; 404 — отсутствует
  (scope `metadata:get-user`).
- `PUT /api/metadata/user/{id}` тело `{metadata:{...}}` — **заменяет** объект целиком
  (scope `metadata:upsert-user`); слияние выполняется на стороне клиента.
- `PATCH /api/users` `{id, description}` — частичное обновление; `null` очищает.

## Изменённые файлы (закоммичены)

### remnawave-shm-template (`6350262`)
- `templates/shm-remnawave.template.sh` — CREATE: `description: null`, сервисная информация
  **исходной строкой** в `user_meta.metadata.shm_service_info` (идемпотентно: отсутствующее
  значение дополняется на повторном CREATE, существующее не перезаписывается; fail-closed
  чтение metadata; readback после записи); REMOVE: удаление `vpnbot_name_<us.id>`
  (best-effort); `_http_put`/`_user_metadata_read` helpers; версия v1.8.
- `scripts/migrate_description.py` — инструмент миграции: dry-run / backup-only / apply /
  verify / restore; **неизменяемый** backup (mkstemp 0600, атомарная публикация через
  `os.link` без перезаписи, выделенный закрытый каталог 0700 **вне Git** — по умолчанию
  `~/.local/state/vff-description-migration/backup.json`); повторная проверка фактического
  состояния перед изменением; идемпотентный skip и конфликты; безопасный restore только
  затронутых записей; итоговые счётчики и ненулевой код при неполном результате.
- `tests/test_template_*.py` — обновлены; добавлены INF-01/02/03-проверки
  (backfill, отсутствие перезаписи, fail-closed не-объект metadata, verbatim строка).
- `tests/test_migrate_description.py` — юнит-тесты инструмента (INF-03..07).

### vff-remnawave-auto (`2e0ec2f`)
- `inventory/group_vars/subscription/main.yml` — `profile_title` обоих squad:
  `!unsafe "VPN for Friends{{DESCRIPTION}}"` и
  `!unsafe "Friends Connect{{DESCRIPTION}}"` (итог рендера:
  `rwEncodeBase64:VPN for Friends{{DESCRIPTION}}`,
  `rwEncodeBase64:Friends Connect{{DESCRIPTION}}`).

## Результаты тестирования и приёмки

- remnawave-shm-template: **300 тестов OK** (bash -n, python unittest; вкл. новые metadata-тесты).
- vff-remnawave-auto: **59 тестов OK** (test_subpage_branding).
- Jinja2-рендер инвентаря: точные ожидаемые значения подтверждены.
- Шаблон `templates.remnawave` на релизе 2026-12-06 имел SHA-256
  `eccac373d36ddad9ee2b5e38fd7abd459128cbc838edc477fa0bfb8ee640afca` и совпадал с
  файлом из `6350262`. Текущий шаблон — в разделе «Стандартный суффикс».
- Фактическая приёмка 2026-12-06: миграция 4915/4915, verify 4954/4954; VFF и FC
  выложены, naming-флаги `enabled=true`/`sync_enabled=true`; динамический profile-title
  активен. VFF — `VPN for Friends (Семья)`, FC — `Friends Connect` (FC без пользовательских
  имён на приёмке). Техническая и ручная приёмка владельцем пройдены.

## Миграция (выполнена)

Выполнено 2026-12-06: 4915/4915, verify 4954/4954, `conflict=error=missing=0`.
Резервная копия и её SHA-256 указаны выше и не изменяются. Ниже — процедура,
использованная для миграции и пригодная для точечного восстановления.

1. **dry-run**: `migrate_description.py --dry-run` — классификация и отчёт, без изменений.
2. **backup-only**: `--backup-only` — неизменяемая копия (mkstemp 0600, без перезаписи)
   `{id, username, classification, old_description, old_metadata}` для SHM/other-строк;
   по умолчанию пишется в выделенный закрытый каталог 0700 **вне Git**
   (`~/.local/state/vff-description-migration/backup.json`); повторный запуск с тем же путём отклоняется.
3. **apply**: `--apply --backup ./backup.json` — для каждой SHM-строки:
   повторно читает `description`+`metadata` и сверяет с backup → merge `shm_service_info`
   (исходная строка) → `PUT metadata` → verify GET (полное соответствие) →
   `PATCH description=null` → verify GET описания. Изменение/конфликт — пропуск с
   регистрацией; verify-фейл не очищает description; уже мигрированные — skip.
4. **verify**: `--verify --backup ./backup.json` — read-only по **полному** списку
   пользователей: у SHM-строк description очищен и metadata соответствует; нестандартные
   description разрешены только пяти согласованным username (`hy2-test-a`, `hy2-test-b`,
   `vff_s02_test`, `vff-s03-happ-test`, `vff_split_test`) и остаются неизменными; вне backup
   не допускаются служебные SHM-description и неизвестные нестандартные description;
   идентичность записей сверяется с backup, исчезнувшие записи учитываются в missing;
   счётчики processed/skipped/conflict/error/missing; ненулевой код при любой ошибке или
   неподтверждённой операции.
5. **restore** (откат): `--restore ./backup.json` — только затронутые SHM-строки; четыре
   состояния (исходная/частичная/полная/восстановленная) обрабатываются раздельно;
   неожиданные состояния — conflict; исходное отсутствие metadata восстанавливается как `{}`
   (у API user_meta нет DELETE).

   **До открытия функции клиентам** (миграционное окно): массовый `--restore` разрешён —
   восстанавливает legacy-description и metadata из backup.

   **После открытия функции клиентам**: массовый `--restore` legacy-description **запрещён**
   (перезаписал бы пользовательские имена); выполняется только точечно, по согласованию.

Пять «прочих» строк инструмент не трогает автоматически (ни migrate, ни restore).

## Выкладка и откат (выполнено)

Выложено 2026-12-06: SHM-шаблон `6350262`, миграция 4915, dynamic profile-title,
naming-флаги VFF/FC включены, приёмка пройдена. Ниже — выполненная
последовательность и сохраняющаяся процедура отката.

1. Выкладка нового SHM-шаблона (CREATE→user_meta, REMOVE→vpnbot_name_). Новые подписки
   создаются без служебного description.
2. Миграция существующих description (шаги выше), verify.
3. Ansible: включение `profile_title: <Brand>{{DESCRIPTION}}`. Флаги vpnbot выключены →
   description пуст → title = только бренд (безопасно).
4. Verify profile-title контрольной подписки (read-only): `base64:VlBOIGZvciBGcmllbmRz…`.
5. Включение feature flags vpnbot: VFF, затем FC.
6. Приёмочные проверки кабинетов + обновление подписки без повторного импорта.

Откат **до открытия функции клиентам** (обратный порядок): выключение флагов → откат
Ansible (прежний profile_title) → `--restore` (восстановление description/metadata из backup)
→ при необходимости откат шаблона.

Откат **после открытия функции клиентам**: массовый `--restore` legacy-description запрещён —
выключение флагов и откат Ansible не трогают уже присвоенные пользовательские имена;
восстановление описаний выполняется точечно и по отдельному согласованию.

## Риски

- **Остаточное окно гонки REMOVE** в прикладной части (REMOVE после повторной проверки
  до PATCH) — документировано, PATCH для удалённой подписки безвреден.
- **5 «прочих» description** (тестовые учётки) остаются в description; при включённом
  динамическом title их текст попадёт в profile-title этих учёток — не клиенты, допустимо;
  при желании очищаются вручную отдельным согласованным шагом.
- **Масштаб**: 4915 строк; миграция выполнена пакетно с повторным verify
  (инструмент идемпотентен; результат 4954/4954, conflict/error/missing=0).
- **Scope токена**: требуется `metadata:get-user`, `metadata:upsert-user`, `users:read`,
  `users:update` (панельный токен `*` покрывает).
- **UPSERT заменяет metadata целиком** — слияние только на клиенте (инструмент и шаблон
  реализуют merge).
- **Порядок обязателен**: шаблон → миграция → Ansible → флаги; иначе служебный description
  попадёт в profile-title.

## Стандартный суффикс — выполнено 2026-12-07

CREATE новой подписки записывает `description` ` / <user_service_id>`.
Повторный CREATE и продление существующий description не меняют. Свой суффикс
` (Имя)` и стандартный суффикс при сохранении metadata обрабатываются как имя,
а не как пустая служебная строка. Шаблон дополнения трафика не изменялся.
External Squads остались `Бренд{{DESCRIPTION}}`.

Установленный шаблон `remnawave` совпадает с файлом из `870d24c`: SHA-256
`9fc52259ce4cf6a426ab518c8fd4d85b20e3ab126d02335c1c1d074cbe5c6751`, 85493 байта.
Дополнение `remnawave_traffic_addon` осталось
`2d30f35ce95a74f1202aac43cda63a9b05c47c7292d28f7d40893dd86563b1e3`, 49247 байт.
Ядро SHM не перезапускалось.

Пустые description заполнены отдельно, из vpnbot
`d0dd68988c81977ee1fefecaaf5957b657841d4d`: 4769 записей, ошибок 0.
Повторный dry-run: подходящих 0, уже стандартных 4769, своих имён 2.
109 пустых подписок вне VPN-for-Friends и Friends-Connect не изменялись.
Пять тестовых description не изменялись.

Приёмка владельцем пройдена. VFF: услуги 12410 и 12411, CREATE и REMOVE
успешны, у 12411 два изменения description. Friends Connect: услуга 12412,
CREATE, два изменения description и REMOVE. С момента установки шаблона
задания CREATE шаблона `remnawave` только `SUCCESS`: два `mz create` и один
`fc create`. Оба имени «Семья» сохранены: `us_7742` и `us_12136`.
