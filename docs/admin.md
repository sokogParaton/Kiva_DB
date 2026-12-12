# Администрирование БД

Раздел администратора: окружение, функция риска, триггеры, аудит, роли и статистика.

| Файл | Что внутри |
| --- | --- |
| `docker-compose.yml` | PostgreSQL 16 с `pg_stat_statements` |
| `docker/initdb/01_extensions.sql` | создание расширения при первом запуске |
| `sql/triggers_functions.sql` | `fn_credit_risk`, триггер на 50% выручки, `audit_log` и триггеры аудита |
| `sql/roles.sql` | роли, `REVOKE` с `PUBLIC`, права по матрице доступа |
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
3. `sql/views.sql`
4. `sql/triggers_functions.sql`
5. `refresh materialized view mv_borrower_risk;` (витрина пересчитывается уже с настоящей функцией риска)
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

`triggers_functions.sql` обращается к таблицам по именам столбцов. В начале скрипта стоит проверка: если чего-то нет, он останавливается и перечисляет, чего не хватает.

| Таблица | Столбцы |
| --- | --- |
| `borrowers` | `borrower_id` |
| `borrower_financials` | `borrower_id`, `year`, `revenue` |
| `loans` | `loan_id`, `borrower_id`, `loan_amount`, `posted_date`, `status` |
| `guarantors` | любой первичный ключ |

Погашенный займ: `loans.status = 'repaid'`. `fn_credit_risk` принимает `integer`. Заглушка в `views.sql` должна иметь ту же сигнатуру `fn_credit_risk(integer) returns text`, иначе `CREATE OR REPLACE` не заменит её, а создаст вторую функцию.

## Функция риска `fn_credit_risk(borrower_id)`

Долг: сумма займов заёмщика со статусом, отличным от `repaid`. Выручка: последний год, за который она есть в `borrower_financials`.

| Долг / выручка | Риск |
| --- | --- |
| больше 0,5 | HIGH |
| от 0,25 до 0,5 | MEDIUM |
| меньше 0,25 | LOW |

Нет непогашенных займов: LOW. Есть долг, но нет выручки: HIGH. Заёмщика нет в базе: NULL.

Порог 0,5 совпадает с правилом триггера: заёмщик с долгом больше половины выручки уже не получил бы новый займ.

Функция ищет займы по `borrower_id`. Без индекса на `loans(borrower_id)` пересчёт `mv_borrower_risk` на 570 тыс. заёмщиков будет идти очень долго.

## Триггер на 50% выручки

`trg_loans_check_revenue`: `BEFORE INSERT OR UPDATE OF loan_amount, borrower_id, posted_date ON loans`.

Займ отклоняется, если сумма больше 50% выручки заёмщика за год, предшествующий `posted_date`, или если выручки за этот год нет. Год считается от даты займа, а не от текущей даты: данные Kiva заканчиваются 2017 годом.

Триггер срабатывает только при изменении суммы, заёмщика или даты. Смена статуса старого займа, который нарушает правило, проходит без ошибки.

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
- функция `SECURITY DEFINER`: пользователям не нужно право INSERT на `audit_log`, и вписать туда что-то вручную они не могут;
- пользователь берётся из `session_user`: внутри `SECURITY DEFINER` `current_user` равен владельцу функции;
- `UPDATE`, `DELETE` и `TRUNCATE` на `audit_log` запрещены триггером даже владельцу.

В `old_data` и `new_data` попадают паспортные данные и телефоны, поэтому читать журнал могут только `kiva_admin` и `kiva_auditor`.

## Роли

| Группа | Пользователь | Назначение |
| --- | --- | --- |
| `kiva_admin` | `admin_user` | администратор данных |
| `kiva_officer` | `officer_user` | кредитный специалист |
| `kiva_analyst` | `analyst_user` | аналитик |
| `kiva_auditor` | `auditor_user` | аудитор |

Права выдаются групповым ролям, пользователи получают их через членство. Новому сотруднику достаточно `grant kiva_analyst to <логин>;`.

| Объект | admin | officer | analyst | auditor |
| --- | --- | --- | --- | --- |
| `borrowers`, `guarantors`, `borrower_financials` | SIUD | SIU | нет | нет |
| `loans`, `collaterals`, `payment_schedule` | SIUD | SIU | S | нет |
| справочники | SIUD | S | S | нет |
| `v_borrowers_anon`, `mv_borrower_risk` | S | S | S | нет |
| `audit_log`, `pg_stat_statements` | S | нет | нет | S |

S = SELECT, I = INSERT, U = UPDATE, D = DELETE.

Что сделано в `roles.sql`:

- `REVOKE ALL ON DATABASE ... FROM PUBLIC`, подключаться могут только четыре роли;
- `REVOKE CREATE ON SCHEMA public FROM PUBLIC`: создавать таблицы в `public` никто, кроме владельца, не может;
- со всех таблиц, последовательностей и функций проекта сняты права `PUBLIC`;
- `USAGE` на схему выдан четырём ролям явно;
- аналитик видит заёмщиков только через `v_borrowers_anon`: представление выполняется с правами владельца, доступ к `borrowers` ему не нужен;
- `DELETE` есть только у администратора;
- `kiva_admin` и `kiva_auditor` входят в `pg_read_all_stats`, чтобы видеть текст чужих запросов в `pg_stat_statements`.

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

`pg_stat_statements.track = all` в `docker-compose.yml`: в статистику попадают и запросы внутри функций, например три запроса `fn_credit_risk`.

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
| `01_analyst_permission_denied.png` | аналитик: ПДн, финансы, изменение займов, журнал, функция риска |
| `02_officer_permission_denied.png` | кредитный специалист: удаление, журнал, справочники, `CREATE TABLE` |
| `03_auditor_admin_permission_denied.png` | аудитор и администратор не могут изменить журнал и создать роль; владельцу удалить записи журнала не даёт триггер |
| `04_trigger_loan_over_50_percent.png` | триггер отклоняет UPDATE и INSERT сверх 50% и займ без выручки за прошлый год |
| `05_audit_log.png` | изменения `officer_user` в журнале глазами `auditor_user` |

Скриншоты сняты на тестовой схеме с синтетическими данными до готовности `schema.sql`. После полной загрузки их снимают заново теми же скриптами.
