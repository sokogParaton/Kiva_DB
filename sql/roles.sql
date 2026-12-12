-- =====================================================================
-- Роли и права доступа.
--
-- Групповые роли (без входа) задают права, пользователи (с входом)
-- получают права через членство в группе.
--
--   Группа        Пользователь   Кто это
--   kiva_admin    admin_user     администратор данных
--   kiva_officer  officer_user   кредитный специалист: ведёт заёмщиков и займы
--   kiva_analyst  analyst_user   аналитик: только обезличенные данные
--   kiva_auditor  auditor_user   аудитор: журнал изменений и статистика
--
-- Что кому доступно (S SELECT, I INSERT, U UPDATE, D DELETE, "-" нет доступа):
--
--   Объект                         admin   officer  analyst  auditor
--   borrowers, guarantors          SIUD    SIU      -        -
--   borrower_financials            SIUD    SIU      -        -
--   loans, collaterals,
--   payment_schedule               SIUD    SIU      S        -
--   справочники (countries,
--   regions, sectors, activities,
--   field_partners, loan_themes)   SIUD    S        S        -
--   v_borrowers_anon               S       S        S        -
--   mv_borrower_risk               S       S        S        -
--   audit_log                      S       -        -        S
--   pg_stat_statements             S       -        -        S
--
-- Таблицы с ПДн (borrowers, guarantors) и коммерческой тайной
-- (borrower_financials) аналитику закрыты: заёмщиков он видит через
-- v_borrowers_anon, риск через mv_borrower_risk. Представления выполняются
-- с правами владельца, поэтому прав на базовые таблицы аналитику не нужно.
--
-- DELETE есть только у администратора: кредитный специалист не может
-- стереть заёмщика или займ, только исправить. audit_log не может изменить
-- никто, записи в него добавляет триггер (см. triggers_functions.sql).
--
-- Запускать после schema.sql, views.sql и triggers_functions.sql
-- от владельца БД (postgres). Скрипт можно запускать повторно.
--
-- Пароли ниже учебные, для демонстрации. На реальном сервере их задают
-- отдельно: ALTER ROLE ... PASSWORD '...'.
-- =====================================================================

SET client_min_messages = warning;

-- ---------------------------------------------------------------------
-- 1. Роли
-- ---------------------------------------------------------------------
DO $$
DECLARE
    r record;
BEGIN
    -- групповые роли
    FOR r IN SELECT unnest(ARRAY['kiva_admin', 'kiva_officer', 'kiva_analyst', 'kiva_auditor']) AS name
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.name) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', r.name);
        END IF;
    END LOOP;

    -- пользователи
    FOR r IN SELECT * FROM (VALUES
                 ('admin_user',   'kiva_admin',   'admin_pass'),
                 ('officer_user', 'kiva_officer', 'officer_pass'),
                 ('analyst_user', 'kiva_analyst', 'analyst_pass'),
                 ('auditor_user', 'kiva_auditor', 'auditor_pass')
             ) AS t(name, grp, pass)
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.name) THEN
            EXECUTE format('CREATE ROLE %I LOGIN', r.name);
        END IF;
        EXECUTE format('ALTER ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD %L',
                       r.name, r.pass);
        EXECUTE format('GRANT %I TO %I', r.grp, r.name);
    END LOOP;
END
$$;

COMMENT ON ROLE kiva_admin   IS 'Администратор данных: полный доступ к данным, журнал только на чтение';
COMMENT ON ROLE kiva_officer IS 'Кредитный специалист: ведёт заёмщиков, финансы и займы, без удаления';
COMMENT ON ROLE kiva_analyst IS 'Аналитик: справочники, займы и обезличенные представления';
COMMENT ON ROLE kiva_auditor IS 'Аудитор: журнал изменений и статистика запросов';


-- ---------------------------------------------------------------------
-- 2. Закрываем всё, что по умолчанию открыто для PUBLIC
-- ---------------------------------------------------------------------
DO $$
BEGIN
    EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database());
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO kiva_admin, kiva_officer, kiva_analyst, kiva_auditor',
                   current_database());
END
$$;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES    IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

REVOKE ALL ON FUNCTION fn_credit_risk(integer)  FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_check_loan_revenue()  FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_audit_row()           FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_audit_log_readonly()  FROM PUBLIC;

-- Повторный запуск: сначала снимаем выданное раньше, потом выдаём заново,
-- чтобы права точно совпадали с матрицей выше.
REVOKE ALL ON ALL TABLES    IN SCHEMA public FROM kiva_admin, kiva_officer, kiva_analyst, kiva_auditor;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM kiva_admin, kiva_officer, kiva_analyst, kiva_auditor;

GRANT USAGE ON SCHEMA public TO kiva_admin, kiva_officer, kiva_analyst, kiva_auditor;


-- ---------------------------------------------------------------------
-- 3. Права на объекты
-- ---------------------------------------------------------------------
-- Матрица доступа из шапки файла. Если объекта нет (например, views.sql
-- ещё не выполнен), право пропускается с NOTICE, и скрипт не падает.
SET client_min_messages = notice;

DO $$
DECLARE
    r     record;
    v_obj text;
BEGIN
    FOR r IN SELECT * FROM (VALUES
        -- администратор: всё по данным, журнал только читает
        ('kiva_admin',   'SELECT, INSERT, UPDATE, DELETE',
         ARRAY['countries', 'regions', 'sectors', 'activities', 'field_partners',
               'loan_themes', 'borrowers', 'guarantors', 'borrower_financials',
               'loans', 'collaterals', 'payment_schedule']),
        ('kiva_admin',   'SELECT',
         ARRAY['v_borrowers_anon', 'mv_borrower_risk', 'audit_log']),

        -- кредитный специалист: заёмщики, финансы, займы без удаления
        ('kiva_officer', 'SELECT, INSERT, UPDATE',
         ARRAY['borrowers', 'guarantors', 'borrower_financials',
               'loans', 'collaterals', 'payment_schedule']),
        ('kiva_officer', 'SELECT',
         ARRAY['countries', 'regions', 'sectors', 'activities', 'field_partners',
               'loan_themes', 'v_borrowers_anon', 'mv_borrower_risk']),

        -- аналитик: без ПДн и коммерческой тайны
        ('kiva_analyst', 'SELECT',
         ARRAY['countries', 'regions', 'sectors', 'activities', 'field_partners',
               'loan_themes', 'loans', 'collaterals', 'payment_schedule',
               'v_borrowers_anon', 'mv_borrower_risk']),

        -- аудитор: только журнал
        ('kiva_auditor', 'SELECT',
         ARRAY['audit_log'])
    ) AS m(role_name, privs, objects)
    LOOP
        FOREACH v_obj IN ARRAY r.objects
        LOOP
            IF to_regclass('public.' || quote_ident(v_obj)) IS NULL THEN
                RAISE NOTICE 'Пропущено: объекта public.% нет, права для % не выданы',
                             v_obj, r.role_name;
            ELSE
                EXECUTE format('GRANT %s ON TABLE public.%I TO %I',
                               r.privs, v_obj, r.role_name);
            END IF;
        END LOOP;
    END LOOP;
END
$$;

SET client_min_messages = warning;

-- Последовательности нужны для INSERT в таблицы с serial-ключами
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO kiva_admin, kiva_officer;

-- Функция риска: администратору и кредитному специалисту.
-- Аналитик видит готовый результат в mv_borrower_risk.
GRANT EXECUTE ON FUNCTION fn_credit_risk(integer) TO kiva_admin, kiva_officer;

-- Статистика запросов (sql/stats.sql): текст чужих запросов в
-- pg_stat_statements виден только членам pg_read_all_stats.
GRANT pg_read_all_stats TO kiva_admin, kiva_auditor;

DO $$
BEGIN
    IF to_regclass('public.pg_stat_statements') IS NOT NULL THEN
        GRANT SELECT ON public.pg_stat_statements TO kiva_admin, kiva_auditor;
    END IF;
END
$$;

RESET client_min_messages;


-- ---------------------------------------------------------------------
-- 4. Проверка: итоговые права по таблицам
-- ---------------------------------------------------------------------
SELECT c.relname AS object,
       r.rolname AS role,
       concat_ws(', ',
           CASE WHEN has_table_privilege(r.rolname, c.oid, 'SELECT') THEN 'SELECT' END,
           CASE WHEN has_table_privilege(r.rolname, c.oid, 'INSERT') THEN 'INSERT' END,
           CASE WHEN has_table_privilege(r.rolname, c.oid, 'UPDATE') THEN 'UPDATE' END,
           CASE WHEN has_table_privilege(r.rolname, c.oid, 'DELETE') THEN 'DELETE' END
       ) AS privileges
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'public'
 CROSS JOIN (SELECT rolname FROM pg_roles
              WHERE rolname IN ('kiva_admin', 'kiva_officer', 'kiva_analyst', 'kiva_auditor')) r
 WHERE c.relkind IN ('r', 'v', 'm', 'p')
   AND has_table_privilege(r.rolname, c.oid, 'SELECT')
 ORDER BY c.relname, r.rolname;
