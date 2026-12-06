# Subscription Naming — инфраструктурная миграция description (VFF / FC)

Статус: подготовка (локальный review-кандидат). Миграция и выкладка не выполнялись.

## Контекст

- Remnawave 3.4.8; SHM 3.7.0.
- Единственный писатель `users.description` до текущего изменения — SHM-шаблон
  CREATE (`SHM: login=..., name=..., url=...`). UPDATE/ACTIVATE/PROLONGATE description не пишут.
- Прикладная часть vpnbot (ветка `review/subscription-naming`, ревизия `79dbf81`) синхронизирует
  пользовательское имя в `description` (суффикс ` (имя)`) с защитой `SyncProtected`.
- External Squad profile-title переключается на `rwEncodeBase64:<Brand>{{DESCRIPTION}}`.

## Инвентаризация (2026-12-06)

| Класс | Кол-во | Действие |
|---|---|---|
| `SHM:` (служебное) | 4903 | перенести в `user_meta.metadata.shm_service_info`, очистить `description` |
| пустое/null | 29 | без изменений |
| прочее | 5 | **не трогать** (тестовые учётки) |

`user_meta` — 0 строк (пусто).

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

## Изменённые файлы (локально, не закоммичены)

### remnawave-shm-template (worktree `remnawave-shm-template-naming`)
- `templates/shm-remnawave.template.sh` — CREATE: `description: null`, сервисная информация
  в `user_meta` через `_save_user_metadata` (merge, без перезаписи); REMOVE: удаление
  `vpnbot_name_<us.id>` (best-effort); `_http_put` helper; версия v1.8.
- `scripts/migrate_description.py` — инструмент миграции (dry-run / backup-only / apply / restore).
- `tests/test_template_create_idempotent.py`, `tests/test_template_remove_idempotent.py`,
  `tests/test_template_user_payload.py` — обновлены под новое поведение; добавлены
  проверки metadata (сохранение hostile-текста как JSON, merge).
- `tests/test_migrate_description.py` — юнит-тесты инструмента.

### vff-remnawave-auto (worktree `vff-remnawave-auto-naming`)
- `inventory/group_vars/subscription/main.yml` — `profile_title` обоих squad с
  `{% raw %}{{DESCRIPTION}}{% endraw %}` (итог рендера:
  `rwEncodeBase64:VPN for Friends{{DESCRIPTION}}`,
  `rwEncodeBase64:Friends Connect{{DESCRIPTION}}`).

## Результаты тестирования

- remnawave-shm-template: **276 тестов OK** (bash -n, python unittest; вкл. новые metadata-тесты).
- vff-remnawave-auto: **59 тестов OK** (test_subpage_branding).
- Jinja2-рендер инвентаря: точные ожидаемые значения подтверждены.

## План миграции

1. **dry-run**: `migrate_description.py --dry-run` — классификация и отчёт, без изменений.
2. **backup-only**: `--backup-only --backup ./backup.json` — закрытая копия (0600)
   `{id, username, old_description, old_metadata}` для всех SHM/other-строк.
3. **apply**: `--apply --backup ./backup.json` — для каждой SHM-строки:
   read existing metadata → merge `shm_service_info` → `PUT metadata` → verify GET →
   `PATCH description=null`. Verify-фейл не очищает description.
4. **verify**: inventory description — только пусто (29) + 5 «прочих»; `user_meta` заполнен.
5. **restore** (откат): `--restore ./backup.json`.

Пять «прочих» строк инструмент не трогает автоматически.

## План выкладки и отката

1. Выкладка нового SHM-шаблона (CREATE→user_meta, REMOVE→vpnbot_name_). Новые подписки
   создаются без служебного description.
2. Миграция существующих description (шаги выше), verify.
3. Ansible: включение `profile_title: <Brand>{{DESCRIPTION}}`. Флаги vpnbot выключены →
   description пуст → title = только бренд (безопасно).
4. Verify profile-title контрольной подписки (read-only): `base64:VlBOIGZvciBGcmllbmRz…`.
5. Включение feature flags vpnbot: VFF, затем FC.
6. Приёмочные проверки кабинетов + обновление подписки без повторного импорта.

Откат (обратный порядок): выключение флагов → откат Ansible (прежний profile_title) →
`--restore` (восстановление description/metadata из backup) → при необходимости откат шаблона.

## Риски

- **Остаточное окно гонки REMOVE** в прикладной части (REMOVE после повторной проверки
  до PATCH) — документировано, PATCH для удалённой подписки безвреден.
- **5 «прочих» description** (тестовые учётки) остаются в description; при включённом
  динамическом title их текст попадёт в profile-title этих учёток — не клиенты, допустимо;
  при желании очищаются вручную отдельным согласованным шагом.
- **Масштаб**: ~4903 строк; операция пакетная — выполнять с контролем темпа и повторным
  запуском (инструмент идемпотентен по verify).
- **Scope токена**: требуется `metadata:get-user`, `metadata:upsert-user`, `users:read`,
  `users:update` (панельный токен `*` покрывает).
- **UPSERT заменяет metadata целиком** — слияние только на клиенте (инструмент и шаблон
  реализуют merge).
- **Порядок обязателен**: шаблон → миграция → Ansible → флаги; иначе служебный description
  попадёт в profile-title.
