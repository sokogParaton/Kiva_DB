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
-- отдельно: alter role ... PASSWORD '...'.
-- =====================================================================

set client_min_messages = warning;

-- ---------------------------------------------------------------------
-- 1. Роли
-- ---------------------------------------------------------------------
do $$
declare
    group_role record;
    login_user record;
begin
    -- групповые роли
    for group_role in
        select unnest(array['kiva_admin', 'kiva_officer', 'kiva_analyst', 'kiva_auditor']) as role_name
    loop
        if not exists (select 1 from pg_roles where pg_roles.rolname = group_role.role_name) then
            execute format('create role %I nologin', group_role.role_name);
        end if;
    end loop;

    -- пользователи
    for login_user in
        select *
          from (values
                    ('admin_user',   'kiva_admin',   'admin_pass'),
                    ('officer_user', 'kiva_officer', 'officer_pass'),
                    ('analyst_user', 'kiva_analyst', 'analyst_pass'),
                    ('auditor_user', 'kiva_auditor', 'auditor_pass')
               ) as users (user_name, group_name, password)
    loop
        if not exists (select 1 from pg_roles where pg_roles.rolname = login_user.user_name) then
            execute format('create role %I login', login_user.user_name);
        end if;
        execute format('alter role %I login nosuperuser nocreatedb nocreaterole password %L',
                       login_user.user_name, login_user.password);
        execute format('grant %I to %I', login_user.group_name, login_user.user_name);
    end loop;
end
$$;

comment on role kiva_admin   is 'Администратор данных: полный доступ к данным, журнал только на чтение';
comment on role kiva_officer is 'Кредитный специалист: ведёт заёмщиков, финансы и займы, без удаления';
comment on role kiva_analyst is 'Аналитик: справочники, займы и обезличенные представления';
comment on role kiva_auditor is 'Аудитор: журнал изменений и статистика запросов';


-- ---------------------------------------------------------------------
-- 2. Закрываем всё, что по умолчанию открыто для PUBLIC
-- ---------------------------------------------------------------------
do $$
begin
    execute format('revoke all on database %I from public', current_database());
    execute format('grant connect on database %I to kiva_admin, kiva_officer, kiva_analyst, kiva_auditor',
                   current_database());
end
$$;

revoke create on schema public from public;
revoke all on all tables    in schema public from public;
revoke all on all sequences in schema public from public;

revoke all on function fn_credit_risk(integer)  from public;
revoke all on function fn_check_loan_revenue()  from public;
revoke all on function fn_audit_row()           from public;
revoke all on function fn_audit_log_readonly()  from public;

-- Повторный запуск: сначала снимаем выданное раньше, потом выдаём заново,
-- чтобы права точно совпадали с матрицей выше.
revoke all on all tables    in schema public from kiva_admin, kiva_officer, kiva_analyst, kiva_auditor;
revoke all on all sequences in schema public from kiva_admin, kiva_officer, kiva_analyst, kiva_auditor;

grant usage on schema public to kiva_admin, kiva_officer, kiva_analyst, kiva_auditor;


-- ---------------------------------------------------------------------
-- 3. Права на объекты
-- ---------------------------------------------------------------------
-- Матрица доступа из шапки файла. Если объекта нет (например, views.sql
-- ещё не выполнен), право пропускается с NOTICE, и скрипт не падает.
set client_min_messages = notice;

do $$
declare
    access_rule record;
    v_object    text;
begin
    for access_rule in
        select *
          from (values
                    -- администратор: всё по данным, журнал только читает
                    ('kiva_admin',   'select, insert, update, delete',
                     array['countries', 'regions', 'sectors', 'activities', 'field_partners',
                           'loan_themes', 'borrowers', 'guarantors', 'borrower_financials',
                           'loans', 'collaterals', 'payment_schedule']),
                    ('kiva_admin',   'select',
                     array['v_borrowers_anon', 'mv_borrower_risk', 'audit_log']),

                    -- кредитный специалист: заёмщики, финансы, займы без удаления
                    ('kiva_officer', 'select, insert, update',
                     array['borrowers', 'guarantors', 'borrower_financials',
                           'loans', 'collaterals', 'payment_schedule']),
                    ('kiva_officer', 'select',
                     array['countries', 'regions', 'sectors', 'activities', 'field_partners',
                           'loan_themes', 'v_borrowers_anon', 'mv_borrower_risk']),

                    -- аналитик: без ПДн и коммерческой тайны
                    ('kiva_analyst', 'select',
                     array['countries', 'regions', 'sectors', 'activities', 'field_partners',
                           'loan_themes', 'loans', 'collaterals', 'payment_schedule',
                           'v_borrowers_anon', 'mv_borrower_risk']),

                    -- аудитор: только журнал
                    ('kiva_auditor', 'select',
                     array['audit_log'])
               ) as access_matrix (role_name, privileges, objects)
    loop
        foreach v_object in array access_rule.objects
        loop
            if to_regclass('public.' || quote_ident(v_object)) is null then
                raise notice 'Пропущено: объекта public.% нет, права для % не выданы',
                             v_object, access_rule.role_name;
            else
                execute format('grant %s on table public.%I to %I',
                               access_rule.privileges, v_object, access_rule.role_name);
            end if;
        end loop;
    end loop;
end
$$;

set client_min_messages = warning;

-- Последовательности нужны для INSERT в таблицы с serial-ключами
grant usage, select on all sequences in schema public to kiva_admin, kiva_officer;

-- Функция риска: администратору и кредитному специалисту.
-- Аналитик видит готовый результат в mv_borrower_risk.
grant execute on function fn_credit_risk(integer) to kiva_admin, kiva_officer;

-- Статистика запросов (sql/stats.sql): текст чужих запросов в
-- pg_stat_statements виден только членам pg_read_all_stats.
grant pg_read_all_stats to kiva_admin, kiva_auditor;

do $$
begin
    if to_regclass('public.pg_stat_statements') is not null then
        grant select on public.pg_stat_statements to kiva_admin, kiva_auditor;
    end if;
end
$$;

reset client_min_messages;


-- ---------------------------------------------------------------------
-- 4. Проверка: итоговые права по таблицам и представлениям
-- ---------------------------------------------------------------------
-- Каждая проектная роль против каждого объекта схемы public;
-- в вывод попадают пары, где есть хотя бы SELECT.
with project_roles as (
    select pg_roles.rolname as role_name
      from pg_roles
     where pg_roles.rolname in ('kiva_admin', 'kiva_officer', 'kiva_analyst', 'kiva_auditor')
),
public_relations as (
    select
        pg_class.oid as relation_oid,
        pg_class.relname as relation_name
    from pg_class
    join pg_namespace
        on pg_namespace.oid = pg_class.relnamespace
    where pg_namespace.nspname = 'public'
      -- r: таблица, v: представление, m: материализованное, p: секционированная
      and pg_class.relkind in ('r', 'v', 'm', 'p')
)
select
    public_relations.relation_name as object,
    project_roles.role_name as role,
    concat_ws(', ',
        case when has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'SELECT') then 'SELECT' end,
        case when has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'INSERT') then 'INSERT' end,
        case when has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'UPDATE') then 'UPDATE' end,
        case when has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'DELETE') then 'DELETE' end
    ) as privileges
from public_relations
cross join project_roles
where has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'SELECT')
order by
    object,
    role;
