# Администрирование БД

Раздел администратора: окружение, функция риска, триггеры, аудит, роли и статистика.

| Файл | Что внутри |
| --- | --- |
| `docker-compose.yml` | PostgreSQL 16 с `pg_stat_statements` |
| `docker/initdb/01_extensions.sql` | создание расширения при первом запуске |
| `sql/triggers_functions.sql` | `fn_credit_risk`, триггер на 50% выручки, `audit_log` и триггеры аудита |
| `sql/roles.sql` | роли и права по `docs/analysis/access_matrix.md` |
| `sql/stats.sql` | частые и долгие запросы, seq scan и index scan, индексы, размер таблиц |
| `sql/demo_triggers.sql` | демонстрация ошибки триггера и журнала аудита |
| `sql/demo_roles.sql` | демонстрация `permission denied` для каждой роли |
| `docs/screenshots/` | скриншоты демонстраций |

## Запуск

```powershell
docker compose up -d
docker compose exec db psql -U postgres -d kiva
```

Порт на хосте 5433: на 5432 часто уже работает локальный PostgreSQL. Строка подключения с хоста:

```
postgresql://postgres:postgres@localhost:5433/kiva
```

Поменять порт, пароль или имя базы можно в файле `.env` рядом с `docker-compose.yml` (`POSTGRES_PORT`, `POSTGRES_PASSWORD`, `POSTGRES_DB`).

Папка `sql/` смонтирована в контейнер как `/sql`, поэтому любой скрипт запускается так:

```powershell
docker compose exec -T db psql -U postgres -d kiva -v ON_ERROR_STOP=1 -f /sql/<файл>.sql
```

Пересоздать базу с нуля: `docker compose down -v`, потом снова `docker compose up -d`.

## Порядок развёртывания

1. `sql/schema.sql`
2. загрузка данных (`python/etl_load.py`)
3. `sql/views.sql` (пока функции риска нет, ставит заглушку)
4. `sql/triggers_functions.sql` (заменяет заглушку настоящей функцией)
5. `refresh materialized view mv_borrower_risk;`
6. `sql/indexes.sql`
7. `sql/roles.sql`

Триггеры создаются после загрузки. Если создать их раньше, проверка на 50% отклонит около 5% займов, а аудит запишет в журнал каждую из ~1,5 млн строк.

При повторной загрузке в уже настроенную базу триггеры на время загрузки отключают:

```sql
alter table loans disable trigger user;
-- загрузка
alter table loans enable trigger user;
```

То же для `borrowers`, `guarantors`, `borrower_financials`. Другой вариант для суперпользователя: `set session_replication_role = replica;` в сессии загрузки.

## Какие столбцы нужны скриптам

`triggers_functions.sql` обращается к таблицам из `sql/schema.sql` по именам столбцов. В начале скрипта стоит проверка: если чего-то нет, он останавливается и перечисляет, чего не хватает.

| Таблица | Столбцы |
| --- | --- |
| `borrowers` | `borrower_id` |
| `borrower_financials` | `borrower_id`, `financial_year`, `revenue` |
| `loans` | `loan_id`, `borrower_id`, `loan_amount`, `outstanding_amount`, `posted_date`, `disbursed_date` |
| `guarantors` | любой первичный ключ |

Скрипты проверены на `schema.sql` и `views.sql` из ветки `analyst` с синтетическими данными на 20 тыс. заёмщиков и 23 тыс. займов.

## Функция риска `fn_credit_risk(borrower_id)`

Долг и выручка считаются так же, как в витрине `mv_borrower_risk`:

- дата среза: `max(posted_date)` по всем займам;
- долг: сумма `outstanding_amount` по займам, выданным не позже даты среза (`disbursed_date <= дата среза`);
- выручка: за год даты среза, а если его нет, за последний год до него.

| Долг / выручка | Риск |
| --- | --- |
| больше 0,5 | HIGH |
| от 0,25 до 0,5 | MEDIUM |
| меньше 0,25 | LOW |

Нет долга: LOW. Есть долг, но нет выручки: HIGH. Заёмщика нет в базе: NULL.

Порог 0,5 совпадает с правилом триггера: заёмщик с долгом больше половины выручки уже не получил бы новый займ. На тестовых данных `risk_level` в витрине совпал с расчётом по её же столбцам `total_debt` и `revenue` у всех заёмщиков.

Витрина вызывает функцию для каждого заёмщика. Чтобы не искать `max(posted_date)` по всей таблице на каждый вызов, функция считает дату среза один раз за транзакцию и хранит её в настройке `kiva.snapshot_date`. Займы заёмщика ищутся по индексу `loans_borrower_idx` из `schema.sql`. Пересчёт витрины на 20 тыс. заёмщиков занял 1,2 секунды.

Сигнатура `fn_credit_risk(integer) returns text` совпадает с заглушкой из `views.sql`, поэтому `create or replace` заменяет заглушку, и витрина начинает считать настоящий риск после `refresh`.

## Триггер на 50% выручки

`trg_loans_check_revenue`: `before insert or update of loan_amount, borrower_id, posted_date on loans`.

Займ отклоняется, если сумма больше 50% выручки заёмщика за год, предшествующий `posted_date`, или если выручки за этот год нет. Год считается от даты займа, а не от текущей даты: данные Kiva заканчиваются 2017 годом.

Триггер срабатывает только при изменении суммы, заёмщика или даты. Изменение остатка долга или даты выдачи у старого займа, который нарушает правило, проходит без ошибки.

Ошибка выдаётся с кодом `23514` (`check_violation`), как у обычного `CHECK`. Приложение может отличить её от других ошибок и откатить транзакцию.

Функция объявлена `SECURITY DEFINER`: выручку она читает с правами владельца, поэтому проверка работает для любой роли, которой разрешено писать в `loans`.

## Аудит

Таблица `audit_log`:

| Столбец | Что хранит |
| --- | --- |
| `changed_at` | время изменения (`clock_timestamp()`) |
| `db_user` | пользователь, под которым подключились (`session_user`) |
| `client_addr`, `application` | IP клиента и `application_name` |
| `table_name`, `operation` | таблица и операция: INSERT, UPDATE, DELETE, TRUNCATE |
| `row_key` | первичный ключ строки в JSON |
| `changed_fields` | для UPDATE: какие столбцы изменились |
| `old_data`, `new_data` | строка до и после изменения в JSON |

Триггер `trg_audit_row` (AFTER, на каждую строку) стоит на `borrowers`, `guarantors`, `borrower_financials`, `loans`. Для TRUNCATE отдельный триггер на уровне оператора.

Как устроено:

- одна функция `fn_audit_row()` на все таблицы; первичный ключ она находит по системному каталогу, так что от имён столбцов не зависит;
- UPDATE без фактических изменений в журнал не пишется;
- функция `SECURITY DEFINER`, её владелец `audit_owner`: роль без входа, которая владеет только журналом и этой функцией, как предлагает п. 4 матрицы доступа;
- пользователям не нужно право INSERT на `audit_log`, и вписать туда что-то вручную они не могут;
- пользователь берётся из `session_user`: внутри `SECURITY DEFINER` `current_user` равен владельцу функции;
- `UPDATE`, `DELETE` и `TRUNCATE` на `audit_log` запрещены триггером даже суперпользователю.

В `old_data` и `new_data` попадают паспортные данные и телефоны, поэтому читать журнал может только `db_admin`.

## Роли

Роли и права взяты из `docs/analysis/access_matrix.md`.

| Группа | Пользователь | Назначение |
| --- | --- | --- |
| `credit_operator` | `operator_user` | оформляет договоры, вносит данные клиентов и платежи |
| `loan_committee` | `committee_user` | проверяет условия займа перед выдачей |
| `credit_analyst` | `analyst_user` | строит отчёты без доступа к карточкам |
| `db_admin` | `admin_user` | обслуживает базу, читает журнал изменений |
| `audit_owner` | нет | владелец `audit_log` и `fn_audit_row` |

Права выдаются групповым ролям, пользователи получают их через членство. Новому сотруднику достаточно `grant credit_operator to <логин>;`.

| Объект | operator | committee | analyst | admin |
| --- | --- | --- | --- | --- |
| справочники | S | S | S | SIUD |
| `borrowers` | SIU | S: `borrower_id`, `full_name` | нет | SIUD |
| `guarantors` | SIU | S: `guarantor_id`, `loan_id`, `full_name` | нет | SIUD |
| `loans`, `collaterals`, `payment_schedule`, `borrower_financials` | SIU | S | нет | SIUD |
| `v_borrowers_anon`, `mv_borrower_risk` | S | S | S | S |
| `audit_log`, `pg_stat_statements` | нет | нет | нет | S |
| `fn_credit_risk` | да | да | нет | да |

S = SELECT, I = INSERT, U = UPDATE, D = DELETE.

Что сделано в `roles.sql`:

- `revoke all on database ... from public`, подключаться могут только четыре роли;
- `revoke create on schema public from public`: создавать таблицы в `public` никто, кроме владельца, не может;
- со всех таблиц, последовательностей и функций проекта сняты права `PUBLIC`;
- `USAGE` на схему выдан ролям явно;
- комитет видит в карточках только ФИО: право выдано на отдельные столбцы, `select *` и `select passport` дают `permission denied`;
- аналитик видит заёмщиков только через `v_borrowers_anon` и `mv_borrower_risk`: представления выполняются с правами владельца, доступ к `borrowers` ему не нужен;
- аналитику не выдан `execute` на `fn_credit_risk`: по внутреннему номеру клиента он узнал бы его риск в обход обезличивания;
- `DELETE` есть только у администратора;
- `db_admin` входит в `pg_read_all_stats`, чтобы видеть текст чужих запросов в `pg_stat_statements`.

Если `views.sql` ещё не выполнен, `roles.sql` не падает: права на отсутствующие объекты пропускаются с NOTICE. После `views.sql` скрипт запускают ещё раз.

Пароли в `roles.sql` учебные. На реальном сервере их меняют: `alter role analyst_user password '...';`.

## Статистика

`sql/stats.sql` выводит:

1. ТОП-10 запросов по числу вызовов;
2. ТОП-10 по суммарному времени (с долей от всего времени) и по среднему времени вызова;
3. seq scan и index scan по каждой таблице, долю index scan, мёртвые строки, время последнего VACUUM и ANALYZE;
4. использование каждого индекса и отдельно индексы, по которым ни разу не искали;
5. размер таблиц: данные, индексы, всего; размер базы;
6. попадание в кэш по таблицам и индексам.

`pg_stat_statements.track = all` в `docker-compose.yml`: в статистику попадают и запросы внутри функций, например запросы `fn_credit_risk`.

Перед замером «до/после индексов» статистику сбрасывают: `select pg_stat_statements_reset(); select pg_stat_reset();`.

## Демонстрация

```powershell
docker compose exec -T db psql -U postgres -d kiva -f /sql/demo_triggers.sql
docker compose exec -T db psql -U postgres -d kiva -f /sql/demo_roles.sql
```

Оба скрипта работают в транзакциях и откатывают их, данные не меняются.

`demo_triggers.sql`: займ на 1 больше предела и новый займ втрое больше предела отклоняются. Займ на сумму предела проходит. Изменения суммы и выручки видны в `audit_log` со старыми и новыми значениями. Попытки исправить журнал отклоняются.

`demo_roles.sql`: подключается под каждым пользователем и пробует разрешённые и запрещённые операции.

Скриншоты в `docs/screenshots/`:

| Файл | Что на нём |
| --- | --- |
| `01_analyst_permission_denied.png` | аналитик читает витрину, но не карточки, договоры, финансы, журнал и функцию риска |
| `02_committee_column_access.png` | комитет видит ФИО и риск, но не паспорт, и не может менять договоры |
| `03_operator_permission_denied.png` | оператор не может удалять, читать журнал, менять справочники и создавать таблицы |
| `04_admin_audit_log_readonly.png` | администратор не может изменить журнал и создать роль; суперпользователю удалить записи журнала не даёт триггер |
| `05_trigger_loan_over_50_percent.png` | триггер отклоняет UPDATE и INSERT сверх 50% и займ без выручки за прошлый год |
| `06_audit_log.png` | изменения `operator_user` в журнале глазами `admin_user` |

Скриншоты сняты на `schema.sql` и `views.sql` из ветки `analyst` с синтетическими данными. После полной загрузки их снимают заново теми же скриптами.
