-- =====================================================================
-- Роли и права доступа по docs/analysis/access_matrix.md.
--
-- Групповые роли (без входа) задают права, пользователи (с входом)
-- получают права через членство в группе. У каждого сотрудника своя
-- учётная запись, чтобы в audit_log было видно автора изменения.
--
--   Группа           Пользователь     Кто это
--   credit_operator  operator_user    оформляет договоры, вносит клиентов и платежи
--   loan_committee   committee_user   проверяет условия займа перед выдачей
--   credit_analyst   analyst_user     строит отчёты без доступа к карточкам
--   db_admin         admin_user       обслуживает базу, читает журнал изменений
--   audit_owner      (без входа)      владелец audit_log и функции аудита
--
-- Что кому доступно (S select, I insert, U update, D delete, "-" нет доступа):
--
--   Объект                          operator  committee  analyst  admin
--   справочники (countries,
--   regions, sectors, activities,
--   field_partners, loan_themes)    S         S          S        SIUD
--   borrowers                       SIU       S(1)       -        SIUD
--   guarantors                      SIU       S(2)       -        SIUD
--   loans, collaterals,
--   payment_schedule,
--   borrower_financials             SIU       S          -        SIUD
--   v_borrowers_anon,
--   mv_borrower_risk                S         S          S        S
--   audit_log                       -         -          -        S
--   pg_stat_statements              -         -          -        S
--   fn_credit_risk (execute)        да        да         нет      да
--
--   (1) только столбцы borrower_id, full_name
--   (2) только столбцы guarantor_id, loan_id, full_name
--
-- Аналитик видит заёмщиков только через v_borrowers_anon и mv_borrower_risk.
-- Представления выполняются с правами владельца, поэтому прав на базовые
-- таблицы ему не нужно.
--
-- DELETE есть только у администратора: оператор не может стереть историю
-- договоров. audit_log не может изменить никто, записи в него добавляет
-- функция аудита с правами audit_owner (см. triggers_functions.sql).
--
-- Запускать после schema.sql, views.sql и triggers_functions.sql
-- от владельца БД (postgres). Скрипт можно запускать повторно.
--
-- Пароли ниже учебные, для демонстрации. На реальном сервере их задают
-- отдельно: alter role ... password '...'.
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
    -- групповые роли и технический владелец журнала
    for group_role in
        select unnest(array['credit_operator', 'loan_committee', 'credit_analyst',
                            'db_admin', 'audit_owner']) as role_name
    loop
        if not exists (select 1 from pg_roles where pg_roles.rolname = group_role.role_name) then
            execute format('create role %I nologin', group_role.role_name);
        end if;
    end loop;

    -- пользователи
    for login_user in
        select *
          from (values
                    ('operator_user',  'credit_operator', 'operator_pass'),
                    ('committee_user', 'loan_committee',  'committee_pass'),
                    ('analyst_user',   'credit_analyst',  'analyst_pass'),
                    ('admin_user',     'db_admin',        'admin_pass')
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

comment on role credit_operator is 'Оператор: оформляет договоры, вносит данные клиентов и платежи, без удаления';
comment on role loan_committee  is 'Кредитный комитет: читает договоры и финансы, из карточек только ФИО';
comment on role credit_analyst  is 'Аналитик: справочники и обезличенные представления';
comment on role db_admin        is 'Администратор: полный доступ к данным, журнал только на чтение';
comment on role audit_owner     is 'Технический владелец audit_log и функции аудита, вход запрещён';


-- ---------------------------------------------------------------------
-- 2. Закрываем всё, что по умолчанию открыто для PUBLIC
-- ---------------------------------------------------------------------
do $$
begin
    execute format('revoke all on database %I from public', current_database());
    execute format('grant connect on database %I to credit_operator, loan_committee, credit_analyst, db_admin',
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
revoke all on all tables    in schema public from credit_operator, loan_committee, credit_analyst, db_admin;
revoke all on all sequences in schema public from credit_operator, loan_committee, credit_analyst, db_admin;

grant usage on schema public to credit_operator, loan_committee, credit_analyst, db_admin, audit_owner;


-- ---------------------------------------------------------------------
-- 3. Владелец журнала аудита
-- ---------------------------------------------------------------------
-- fn_audit_row объявлена security definer и пишет в audit_log с правами
-- своего владельца. Отдельная роль без входа: от её имени нельзя
-- подключиться и записать в журнал что-то в обход триггеров.
alter table audit_log owner to audit_owner;
alter function fn_audit_row() owner to audit_owner;


-- ---------------------------------------------------------------------
-- 4. Права на таблицы и представления
-- ---------------------------------------------------------------------
-- Если объекта нет (например, views.sql ещё не выполнен), право
-- пропускается с NOTICE, и скрипт не падает.
set client_min_messages = notice;

do $$
declare
    access_rule record;
    v_object    text;
begin
    for access_rule in
        select *
          from (values
                    -- справочники
                    ('credit_operator', 'select',
                     array['countries', 'regions', 'sectors', 'activities',
                           'field_partners', 'loan_themes']),
                    ('loan_committee',  'select',
                     array['countries', 'regions', 'sectors', 'activities',
                           'field_partners', 'loan_themes']),
                    ('credit_analyst',  'select',
                     array['countries', 'regions', 'sectors', 'activities',
                           'field_partners', 'loan_themes']),

                    -- карточки, договоры, расчёты и финансы
                    ('credit_operator', 'select, insert, update',
                     array['borrowers', 'guarantors', 'loans', 'collaterals',
                           'payment_schedule', 'borrower_financials']),
                    ('loan_committee',  'select',
                     array['loans', 'collaterals', 'payment_schedule',
                           'borrower_financials']),

                    -- администратор: всё по данным
                    ('db_admin',        'select, insert, update, delete',
                     array['countries', 'regions', 'sectors', 'activities',
                           'field_partners', 'loan_themes', 'borrowers', 'guarantors',
                           'loans', 'collaterals', 'payment_schedule',
                           'borrower_financials']),

                    -- представления для отчётов: всем четырём ролям
                    ('credit_operator', 'select', array['v_borrowers_anon', 'mv_borrower_risk']),
                    ('loan_committee',  'select', array['v_borrowers_anon', 'mv_borrower_risk']),
                    ('credit_analyst',  'select', array['v_borrowers_anon', 'mv_borrower_risk']),
                    ('db_admin',        'select', array['v_borrowers_anon', 'mv_borrower_risk']),

                    -- журнал: только администратор и только на чтение
                    ('db_admin',        'select', array['audit_log'])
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

-- Комитету из карточек нужно только установить участников договора.
-- Право на отдельные столбцы: select * from borrowers даст permission denied.
revoke select on borrowers  from loan_committee;
revoke select on guarantors from loan_committee;
grant select (borrower_id, full_name)           on borrowers  to loan_committee;
grant select (guarantor_id, loan_id, full_name) on guarantors to loan_committee;

-- Последовательности identity-ключей для INSERT
grant usage, select on all sequences in schema public to credit_operator, db_admin;

-- Функция риска. Аналитику нельзя: по внутреннему номеру клиента он
-- узнал бы его риск в обход обезличивания.
grant execute on function fn_credit_risk(integer) to credit_operator, loan_committee, db_admin;

-- Статистика запросов (sql/stats.sql): текст чужих запросов в
-- pg_stat_statements виден только членам pg_read_all_stats.
grant pg_read_all_stats to db_admin;

do $$
begin
    if to_regclass('public.pg_stat_statements') is not null then
        grant select on public.pg_stat_statements to db_admin;
    end if;
end
$$;

reset client_min_messages;


-- ---------------------------------------------------------------------
-- 5. Проверка: итоговые права по таблицам и представлениям
-- ---------------------------------------------------------------------
-- Каждая роль против каждого объекта схемы public; в вывод попадают пары,
-- где есть SELECT на таблицу целиком или на часть столбцов.
with project_roles as (
    select pg_roles.rolname as role_name
      from pg_roles
     where pg_roles.rolname in ('credit_operator', 'loan_committee', 'credit_analyst', 'db_admin')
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
    case
        when has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'SELECT')
        then concat_ws(', ',
                 'SELECT',
                 case when has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'INSERT') then 'INSERT' end,
                 case when has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'UPDATE') then 'UPDATE' end,
                 case when has_table_privilege(project_roles.role_name, public_relations.relation_oid, 'DELETE') then 'DELETE' end)
        -- право только на часть столбцов: перечисляем их
        else 'SELECT (' || (
                 select string_agg(pg_attribute.attname, ', ' order by pg_attribute.attnum)
                 from pg_attribute
                 where pg_attribute.attrelid = public_relations.relation_oid
                   and pg_attribute.attnum > 0
                   and not pg_attribute.attisdropped
                   and has_column_privilege(project_roles.role_name, public_relations.relation_oid,
                                            pg_attribute.attnum, 'SELECT')
             ) || ')'
    end as privileges
from public_relations
cross join project_roles
-- true и при праве на таблицу целиком, и при праве на отдельные столбцы
where has_any_column_privilege(project_roles.role_name, public_relations.relation_oid, 'SELECT')
order by
    object,
    role;
