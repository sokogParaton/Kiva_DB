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
-- Каких столбцов ждёт скрипт (проверяется в начале):
--   borrowers           (borrower_id)
--   guarantors          (первичный ключ любой)
--   borrower_financials (borrower_id, year, revenue)
--   loans               (loan_id, borrower_id, loan_amount, posted_date, status)
-- Погашенный займ: loans.status = 'repaid'.
-- =====================================================================

SET client_min_messages = warning;

-- ---------------------------------------------------------------------
-- 0. Проверка, что в схеме есть нужные таблицы и столбцы.
--    Если чего-то нет, скрипт сразу останавливается и пишет, чего именно.
-- ---------------------------------------------------------------------
DO $$
DECLARE
    v_missing text;
BEGIN
    SELECT string_agg(r.tbl || '.' || r.col, ', ' ORDER BY r.tbl, r.col)
      INTO v_missing
      FROM (VALUES
                ('borrowers',           'borrower_id'),
                ('borrower_financials', 'borrower_id'),
                ('borrower_financials', 'year'),
                ('borrower_financials', 'revenue'),
                ('loans',               'loan_id'),
                ('loans',               'borrower_id'),
                ('loans',               'loan_amount'),
                ('loans',               'posted_date'),
                ('loans',               'status')
           ) AS r(tbl, col)
     WHERE NOT EXISTS (SELECT 1
                         FROM information_schema.columns c
                        WHERE c.table_schema = 'public'
                          AND c.table_name   = r.tbl
                          AND c.column_name  = r.col);

    IF to_regclass('public.guarantors') IS NULL THEN
        v_missing := concat_ws(', ', v_missing, 'guarantors');
    END IF;

    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'В схеме public не хватает: %', v_missing
            USING HINT = 'Сначала выполните sql/schema.sql. Если столбцы названы иначе, '
                         'поправьте имена в sql/triggers_functions.sql.';
    END IF;
END
$$;


-- =====================================================================
-- 1. Функция кредитного риска
-- =====================================================================
-- Долг: сумма займов заёмщика, которые ещё не погашены (status <> 'repaid').
-- Выручка: последний год, за который есть данные в borrower_financials.
-- Отношение долг / выручка:
--   больше 0,5         -> HIGH   (тот же порог, что в триггере на 50%)
--   от 0,25 до 0,5     -> MEDIUM
--   меньше 0,25        -> LOW
-- Нет непогашенных займов -> LOW.
-- Есть долг, но нет выручки или она <= 0 -> HIGH.
-- Заёмщика нет в базе -> NULL.
--
-- Функция читает loans по borrower_id; без индекса на loans(borrower_id)
-- REFRESH mv_borrower_risk будет идти очень долго.
CREATE OR REPLACE FUNCTION fn_credit_risk(p_borrower_id integer)
RETURNS text
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_debt    numeric;
    v_revenue numeric;
    v_ratio   numeric;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM borrowers WHERE borrower_id = p_borrower_id) THEN
        RETURN NULL;
    END IF;

    SELECT coalesce(sum(l.loan_amount), 0)
      INTO v_debt
      FROM loans l
     WHERE l.borrower_id = p_borrower_id
       AND l.status IS DISTINCT FROM 'repaid';

    IF v_debt = 0 THEN
        RETURN 'LOW';
    END IF;

    SELECT f.revenue
      INTO v_revenue
      FROM borrower_financials f
     WHERE f.borrower_id = p_borrower_id
       AND f.revenue IS NOT NULL
     ORDER BY f.year DESC
     LIMIT 1;

    IF v_revenue IS NULL OR v_revenue <= 0 THEN
        RETURN 'HIGH';
    END IF;

    v_ratio := v_debt / v_revenue;

    RETURN CASE
               WHEN v_ratio > 0.5  THEN 'HIGH'
               WHEN v_ratio > 0.25 THEN 'MEDIUM'
               ELSE 'LOW'
           END;
END;
$$;

COMMENT ON FUNCTION fn_credit_risk(integer) IS
    'Кредитный риск заёмщика по отношению непогашенного долга к выручке за последний год: HIGH > 0.5, MEDIUM > 0.25, иначе LOW';


-- =====================================================================
-- 2. Проверка: сумма займа не больше 50% выручки за прошлый год
-- =====================================================================
-- «Прошлый год» считается от даты займа (posted_date), а не от текущей даты:
-- данные Kiva заканчиваются 2017 годом. Для займа от 2016-05-10 берётся
-- выручка за 2015 год. Если выручки за этот год нет, займ тоже не проходит:
-- проверить правило не на чем.
--
-- SECURITY DEFINER: проверка читает borrower_financials с правами владельца,
-- поэтому работает для любой роли, которой разрешено писать в loans.
CREATE OR REPLACE FUNCTION fn_check_loan_revenue()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_year    integer;
    v_revenue numeric;
BEGIN
    -- при UPDATE проверяем, только если изменилось что-то из участвующего в правиле
    IF TG_OP = 'UPDATE'
       AND NEW.loan_amount IS NOT DISTINCT FROM OLD.loan_amount
       AND NEW.borrower_id IS NOT DISTINCT FROM OLD.borrower_id
       AND NEW.posted_date IS NOT DISTINCT FROM OLD.posted_date THEN
        RETURN NEW;
    END IF;

    v_year := extract(year FROM coalesce(NEW.posted_date, current_date))::integer - 1;

    SELECT f.revenue
      INTO v_revenue
      FROM borrower_financials f
     WHERE f.borrower_id = NEW.borrower_id
       AND f.year = v_year;

    IF v_revenue IS NULL THEN
        RAISE EXCEPTION 'Займ % отклонён: у заёмщика % нет выручки за % год',
                        NEW.loan_id, NEW.borrower_id, v_year
            USING ERRCODE = 'check_violation',
                  HINT    = 'Сначала внесите выручку в borrower_financials.';
    END IF;

    IF NEW.loan_amount > v_revenue * 0.5 THEN
        RAISE EXCEPTION 'Займ % отклонён: сумма % больше 50%% выручки заёмщика % за % год (выручка %, предел %)',
                        NEW.loan_id, NEW.loan_amount, NEW.borrower_id, v_year,
                        v_revenue, trunc(v_revenue * 0.5, 2)
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION fn_check_loan_revenue() IS
    'BEFORE-триггер на loans: сумма займа не больше 50% выручки заёмщика за год, предшествующий дате займа';

DROP TRIGGER IF EXISTS trg_loans_check_revenue ON loans;
CREATE TRIGGER trg_loans_check_revenue
    BEFORE INSERT OR UPDATE OF loan_amount, borrower_id, posted_date
    ON loans
    FOR EACH ROW
    EXECUTE FUNCTION fn_check_loan_revenue();


-- =====================================================================
-- 3. Журнал аудита
-- =====================================================================
CREATE TABLE IF NOT EXISTS audit_log (
    audit_id       bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    changed_at     timestamptz NOT NULL DEFAULT clock_timestamp(),
    db_user        text        NOT NULL DEFAULT session_user,
    client_addr    inet                 DEFAULT inet_client_addr(),
    application    text,
    table_name     text        NOT NULL,
    operation      text        NOT NULL
                   CHECK (operation IN ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')),
    row_key        jsonb,      -- первичный ключ изменённой строки
    changed_fields text[],     -- для UPDATE: какие столбцы изменились
    old_data       jsonb,      -- строка до изменения (UPDATE, DELETE)
    new_data       jsonb       -- строка после изменения (INSERT, UPDATE)
);

COMMENT ON TABLE audit_log IS
    'Журнал изменений borrowers, guarantors, borrower_financials, loans. Содержит ПДн в old_data/new_data, доступ только у администратора и аудитора';
COMMENT ON COLUMN audit_log.db_user IS 'session_user: под кем подключились к БД';

CREATE INDEX IF NOT EXISTS ix_audit_log_table_time ON audit_log (table_name, changed_at);
CREATE INDEX IF NOT EXISTS ix_audit_log_row_key    ON audit_log USING gin (row_key jsonb_path_ops);

-- Одна функция на все таблицы. Пишет в audit_log с правами владельца
-- (SECURITY DEFINER), поэтому ролям, которые меняют данные, право INSERT
-- на audit_log не нужно и подделать журнал они не могут.
-- Кто изменил, берётся из session_user: внутри SECURITY DEFINER current_user
-- равен владельцу функции.
CREATE OR REPLACE FUNCTION fn_audit_row()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_old     jsonb;
    v_new     jsonb;
    v_row     jsonb;
    v_key     jsonb;
    v_changed text[];
BEGIN
    IF TG_LEVEL = 'STATEMENT' THEN
        -- TRUNCATE: построчных данных нет, пишем только факт
        INSERT INTO audit_log (application, table_name, operation)
        VALUES (current_setting('application_name', true), TG_TABLE_NAME, TG_OP);
        RETURN NULL;
    END IF;

    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        v_old := to_jsonb(OLD);
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        v_new := to_jsonb(NEW);
    END IF;

    IF TG_OP = 'UPDATE' THEN
        SELECT array_agg(n.key ORDER BY n.key)
          INTO v_changed
          FROM jsonb_each(v_new) AS n
         WHERE n.value IS DISTINCT FROM v_old -> n.key;

        -- UPDATE без фактических изменений в журнал не пишем
        IF v_changed IS NULL THEN
            RETURN NULL;
        END IF;
    END IF;

    -- первичный ключ строки по каталогу, без привязки к именам столбцов
    v_row := coalesce(v_new, v_old);
    SELECT jsonb_object_agg(a.attname, v_row -> a.attname::text)
      INTO v_key
      FROM pg_index i
      JOIN pg_attribute a
        ON a.attrelid = i.indrelid
       AND a.attnum = ANY (i.indkey)
     WHERE i.indrelid = TG_RELID
       AND i.indisprimary;

    INSERT INTO audit_log (application, table_name, operation,
                           row_key, changed_fields, old_data, new_data)
    VALUES (current_setting('application_name', true), TG_TABLE_NAME, TG_OP,
            v_key, v_changed, v_old, v_new);

    RETURN NULL;   -- AFTER-триггер, результат не используется
END;
$$;

COMMENT ON FUNCTION fn_audit_row() IS
    'AFTER-триггер аудита: кто, когда, таблица, операция, старые и новые данные в JSON';

-- Журнал только дописывается: UPDATE и DELETE запрещены даже владельцу
-- (снять запрет можно только явным DROP TRIGGER, и это видно).
CREATE OR REPLACE FUNCTION fn_audit_log_readonly()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'audit_log только дописывается: % запрещён', TG_OP
        USING ERRCODE = 'insufficient_privilege';
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_log_readonly ON audit_log;
CREATE TRIGGER trg_audit_log_readonly
    BEFORE UPDATE OR DELETE OR TRUNCATE ON audit_log
    FOR EACH STATEMENT
    EXECUTE FUNCTION fn_audit_log_readonly();

-- Триггеры аудита на четыре таблицы с ПДн и коммерческой тайной
DO $$
DECLARE
    v_table text;
BEGIN
    FOREACH v_table IN ARRAY ARRAY['borrowers', 'guarantors', 'borrower_financials', 'loans']
    LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_row ON %I', v_table);
        EXECUTE format('CREATE TRIGGER trg_audit_row
                            AFTER INSERT OR UPDATE OR DELETE ON %I
                            FOR EACH ROW EXECUTE FUNCTION fn_audit_row()', v_table);

        EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_truncate ON %I', v_table);
        EXECUTE format('CREATE TRIGGER trg_audit_truncate
                            AFTER TRUNCATE ON %I
                            FOR EACH STATEMENT EXECUTE FUNCTION fn_audit_row()', v_table);
    END LOOP;
END
$$;

RESET client_min_messages;
