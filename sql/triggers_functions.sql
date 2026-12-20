-- =====================================================================
-- Функции и триггеры администратора БД.
--
--   1. fn_credit_risk(borrower_id): уровень кредитного риска HIGH / MEDIUM / LOW
--   2. trg_loans_check_revenue: займ не больше 50% выручки заёмщика за прошлый год
--   3. audit_log и триггеры аудита на borrowers, guarantors,
--      borrower_financials, loans
--
-- Порядок развёртывания: schema.sql -> загрузка данных (etl_load.py) ->
-- views.sql -> этот файл -> roles.sql. Триггеры создаются после загрузки:
-- проверка 50% и аудит не должны срабатывать на каждую из ~1,5 млн строк
-- при первичной загрузке.
--
-- Скрипт можно запускать повторно: объекты пересоздаются, данные audit_log
-- сохраняются.
--
-- Каких столбцов ждёт скрипт (проверяется в начале, имена из sql/schema.sql):
--   borrowers           (borrower_id)
--   guarantors          (первичный ключ любой)
--   borrower_financials (borrower_id, financial_year, revenue)
--   loans               (loan_id, borrower_id, loan_amount, outstanding_amount,
--                        posted_date, disbursed_date)
-- =====================================================================

set client_min_messages = warning;

-- ---------------------------------------------------------------------
-- 0. Проверка, что в схеме есть нужные таблицы и столбцы.
--    Если чего-то нет, скрипт сразу останавливается и пишет, чего именно.
-- ---------------------------------------------------------------------
do $$
declare
    v_missing text;
begin
    select string_agg(
               required.table_name || '.' || required.column_name,
               ', '
               order by required.table_name, required.column_name
           )
      into v_missing
      from (values
                ('borrowers',           'borrower_id'),
                ('borrower_financials', 'borrower_id'),
                ('borrower_financials', 'financial_year'),
                ('borrower_financials', 'revenue'),
                ('loans',               'loan_id'),
                ('loans',               'borrower_id'),
                ('loans',               'loan_amount'),
                ('loans',               'outstanding_amount'),
                ('loans',               'posted_date'),
                ('loans',               'disbursed_date')
           ) as required (table_name, column_name)
     where not exists (
               select 1
                 from information_schema.columns
                where columns.table_schema = 'public'
                  and columns.table_name   = required.table_name
                  and columns.column_name  = required.column_name
           );

    if to_regclass('public.guarantors') is null then
        v_missing := concat_ws(', ', v_missing, 'guarantors');
    end if;

    if v_missing is not null then
        raise exception 'В схеме public не хватает: %', v_missing
            using hint = 'Сначала выполните sql/schema.sql. Если столбцы названы иначе, '
                         'поправьте имена в sql/triggers_functions.sql.';
    end if;
end
$$;


-- =====================================================================
-- 1. Функция кредитного риска
-- =====================================================================
-- Долг и выручка считаются так же, как в витрине mv_borrower_risk (views.sql):
--   дата среза  = max(loans.posted_date), данные Kiva заканчиваются 2017 годом;
--   долг        = сумма outstanding_amount по займам, выданным не позже даты среза;
--   выручка     = за год даты среза, а если его нет, за последний год до него.
-- Отношение долг / выручка:
--   больше 0,5         -> HIGH   (тот же порог, что в триггере на 50%)
--   от 0,25 до 0,5     -> MEDIUM
--   меньше 0,25        -> LOW
-- Нет долга -> LOW.
-- Есть долг, но нет выручки или она равна 0 -> HIGH.
-- Заёмщика нет в базе -> NULL.
--
-- Дату среза функция считает один раз за транзакцию и запоминает в настройке
-- kiva.snapshot_date: витрина вызывает функцию для каждого из ~570 тыс.
-- заёмщиков, и max(posted_date) по всей таблице на каждый вызов занял бы часы.
-- Займы ищутся по индексу loans_borrower_idx из schema.sql.
create or replace function fn_credit_risk(p_borrower_id integer)
returns text
language plpgsql
as $$
declare
    v_snapshot_date date;
    v_debt          numeric;
    v_revenue       numeric;
    v_ratio         numeric;
begin
    if not exists (
        select 1
          from borrowers
         where borrowers.borrower_id = p_borrower_id
    ) then
        return null;
    end if;

    v_snapshot_date := nullif(current_setting('kiva.snapshot_date', true), '')::date;
    if v_snapshot_date is null then
        select max(loans.posted_date)
          into v_snapshot_date
          from loans;
        -- true: значение живёт до конца текущей транзакции
        perform set_config('kiva.snapshot_date', v_snapshot_date::text, true);
    end if;

    -- disbursed_date is null: займ ещё не выдан, это не долг
    select coalesce(sum(loans.outstanding_amount), 0)
      into v_debt
      from loans
     where loans.borrower_id = p_borrower_id
       and loans.outstanding_amount > 0
       and loans.disbursed_date <= v_snapshot_date;

    if v_debt = 0 then
        return 'LOW';
    end if;

    select borrower_financials.revenue
      into v_revenue
      from borrower_financials
     where borrower_financials.borrower_id = p_borrower_id
       and borrower_financials.financial_year <= extract(year from v_snapshot_date)
     order by borrower_financials.financial_year desc
     limit 1;

    if v_revenue is null or v_revenue <= 0 then
        return 'HIGH';
    end if;

    v_ratio := v_debt / v_revenue;

    return case
               when v_ratio > 0.5  then 'HIGH'
               when v_ratio > 0.25 then 'MEDIUM'
               else 'LOW'
           end;
end;
$$;

comment on function fn_credit_risk(integer) is
    'Кредитный риск заёмщика: остаток долга на дату среза / выручка за год среза. HIGH > 0.5, MEDIUM > 0.25, иначе LOW';


-- =====================================================================
-- 2. Проверка: сумма займа не больше 50% выручки за прошлый год
-- =====================================================================
-- «Прошлый год» считается от даты займа (posted_date), а не от текущей даты:
-- данные Kiva заканчиваются 2017 годом. Для займа от 2016-05-10 берётся
-- выручка за 2015 год. Если выручки за этот год нет, займ тоже не проходит:
-- проверить правило не на чем.
--
-- security definer: проверка читает borrower_financials с правами владельца,
-- поэтому работает для любой роли, которой разрешено писать в loans.
create or replace function fn_check_loan_revenue()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    v_year    integer;
    v_revenue numeric;
begin
    -- при UPDATE проверяем, только если изменилось что-то из участвующего в правиле
    if tg_op = 'UPDATE'
       and new.loan_amount is not distinct from old.loan_amount
       and new.borrower_id is not distinct from old.borrower_id
       and new.posted_date is not distinct from old.posted_date then
        return new;
    end if;

    v_year := extract(year from coalesce(new.posted_date, current_date))::integer - 1;

    select borrower_financials.revenue
      into v_revenue
      from borrower_financials
     where borrower_financials.borrower_id = new.borrower_id
       and borrower_financials.financial_year = v_year;

    if v_revenue is null then
        raise exception 'Займ % отклонён: у заёмщика % нет выручки за % год',
                        new.loan_id, new.borrower_id, v_year
            using errcode = 'check_violation',
                  hint    = 'Сначала внесите выручку в borrower_financials.';
    end if;

    -- предел округляем вниз до копеек, чтобы в сообщении он не оказался
    -- больше настоящих 50%
    if new.loan_amount > v_revenue * 0.5 then
        raise exception 'Займ % отклонён: сумма % больше 50%% выручки заёмщика % за % год (выручка %, предел %)',
                        new.loan_id, new.loan_amount, new.borrower_id, v_year,
                        v_revenue, trunc(v_revenue * 0.5, 2)
            using errcode = 'check_violation';
    end if;

    return new;
end;
$$;

comment on function fn_check_loan_revenue() is
    'BEFORE-триггер на loans: сумма займа не больше 50% выручки заёмщика за год, предшествующий дате займа';

drop trigger if exists trg_loans_check_revenue on loans;
create trigger trg_loans_check_revenue
    before insert or update of loan_amount, borrower_id, posted_date
    on loans
    for each row
    execute function fn_check_loan_revenue();


-- =====================================================================
-- 3. Журнал аудита
-- =====================================================================
create table if not exists audit_log (
    audit_id       bigint      generated always as identity primary key,
    changed_at     timestamptz not null default clock_timestamp(),
    db_user        text        not null default session_user,
    client_addr    inet                 default inet_client_addr(),
    application    text,
    table_name     text        not null,
    operation      text        not null
                   check (operation in ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')),
    row_key        jsonb,      -- первичный ключ изменённой строки
    changed_fields text[],     -- для UPDATE: какие столбцы изменились
    old_data       jsonb,      -- строка до изменения (UPDATE, DELETE)
    new_data       jsonb       -- строка после изменения (INSERT, UPDATE)
);

comment on table audit_log is
    'Журнал изменений borrowers, guarantors, borrower_financials, loans. Содержит ПДн в old_data/new_data, читать может только db_admin';
comment on column audit_log.db_user is 'session_user: под кем подключились к БД';

create index if not exists ix_audit_log_table_time on audit_log (table_name, changed_at);
create index if not exists ix_audit_log_row_key    on audit_log using gin (row_key jsonb_path_ops);

-- Одна функция на все таблицы. Пишет в audit_log с правами владельца
-- (security definer), поэтому ролям, которые меняют данные, право INSERT
-- на audit_log не нужно и подделать журнал они не могут.
-- Кто изменил, берётся из session_user: внутри security definer current_user
-- равен владельцу функции.
create or replace function fn_audit_row()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    v_old     jsonb;
    v_new     jsonb;
    v_row     jsonb;
    v_key     jsonb;
    v_changed text[];
begin
    if tg_level = 'STATEMENT' then
        -- TRUNCATE: построчных данных нет, пишем только факт
        insert into audit_log (application, table_name, operation)
        values (current_setting('application_name', true), tg_table_name, tg_op);
        return null;
    end if;

    if tg_op in ('UPDATE', 'DELETE') then
        v_old := to_jsonb(old);
    end if;
    if tg_op in ('INSERT', 'UPDATE') then
        v_new := to_jsonb(new);
    end if;

    if tg_op = 'UPDATE' then
        select array_agg(new_field.key order by new_field.key)
          into v_changed
          from jsonb_each(v_new) as new_field
         where new_field.value is distinct from v_old -> new_field.key;

        -- UPDATE без фактических изменений в журнал не пишем
        if v_changed is null then
            return null;
        end if;
    end if;

    -- первичный ключ строки по каталогу, без привязки к именам столбцов
    v_row := coalesce(v_new, v_old);
    select jsonb_object_agg(pk_column.attname, v_row -> pk_column.attname::text)
      into v_key
      from pg_index as pk_index
      join pg_attribute as pk_column
        on pk_column.attrelid = pk_index.indrelid
       and pk_column.attnum = any (pk_index.indkey)
     where pk_index.indrelid = tg_relid
       and pk_index.indisprimary;

    insert into audit_log (
        application,
        table_name,
        operation,
        row_key,
        changed_fields,
        old_data,
        new_data
    )
    values (
        current_setting('application_name', true),
        tg_table_name,
        tg_op,
        v_key,
        v_changed,
        v_old,
        v_new
    );

    return null;   -- AFTER-триггер, результат не используется
end;
$$;

comment on function fn_audit_row() is
    'AFTER-триггер аудита: кто, когда, таблица, операция, старые и новые данные в JSON';

-- Журнал только дописывается: UPDATE и DELETE запрещены даже владельцу
-- (снять запрет можно только явным DROP TRIGGER, и это видно).
create or replace function fn_audit_log_readonly()
returns trigger
language plpgsql
as $$
begin
    raise exception 'audit_log только дописывается: % запрещён', tg_op
        using errcode = 'insufficient_privilege';
end;
$$;

drop trigger if exists trg_audit_log_readonly on audit_log;
create trigger trg_audit_log_readonly
    before update or delete or truncate on audit_log
    for each statement
    execute function fn_audit_log_readonly();

-- Триггеры аудита на четыре таблицы с ПДн и коммерческой тайной
do $$
declare
    v_table text;
begin
    foreach v_table in array array['borrowers', 'guarantors', 'borrower_financials', 'loans']
    loop
        execute format('drop trigger if exists trg_audit_row on %I', v_table);
        execute format('create trigger trg_audit_row
                            after insert or update or delete on %I
                            for each row execute function fn_audit_row()', v_table);

        execute format('drop trigger if exists trg_audit_truncate on %I', v_table);
        execute format('create trigger trg_audit_truncate
                            after truncate on %I
                            for each statement execute function fn_audit_row()', v_table);
    end loop;
end
$$;

reset client_min_messages;
