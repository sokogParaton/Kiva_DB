-- =====================================================================
-- Демонстрация разграничения доступа: разрешённые операции и
-- permission denied на запрещённых.
--
-- Запуск (после roles.sql), внутри контейнера, от postgres:
--   docker compose exec -T db psql -U postgres -d kiva -f /sql/demo_roles.sql
--
-- Скрипт переподключается под каждым пользователем (\c). Внутри
-- контейнера вход по локальному сокету без пароля, снаружи psql
-- спросит пароль из roles.sql.
-- Каждый блок выполняется в транзакции и откатывается: даже если право
-- по ошибке окажется выдано, данные не изменятся.
-- =====================================================================

\set ON_ERROR_STOP 0
\set ON_ERROR_ROLLBACK on
\pset footer off

-- id для примеров берём заранее, пока подключены как postgres
select
    min(loans.loan_id) as loan_id,
    min(loans.borrower_id) as borrower_id
from loans \gset demo_

-- ---------------------------------------------------------------------
\c - analyst_user
\echo
\echo '############ АНАЛИТИК (analyst_user) ############'
select current_user, session_user;
begin;

\echo '--- можно: займы и обезличенные данные'
select count(*) as loans_count from loans;
select * from v_borrowers_anon limit 3;
select * from mv_borrower_risk limit 3;

\echo '--- нельзя: ПДн заёмщиков и поручителей'
select * from borrowers limit 1;
select * from guarantors limit 1;
\echo '--- нельзя: финансы заёмщиков (коммерческая тайна)'
select * from borrower_financials limit 1;
\echo '--- нельзя: изменять данные'
update loans set loan_amount = loans.loan_amount where loans.loan_id = :demo_loan_id;
\echo '--- нельзя: журнал аудита и функция риска напрямую'
select * from audit_log limit 1;
select fn_credit_risk(:demo_borrower_id);

rollback;

-- ---------------------------------------------------------------------
\c - officer_user
\echo
\echo '############ КРЕДИТНЫЙ СПЕЦИАЛИСТ (officer_user) ############'
select current_user, session_user;
begin;

\echo '--- можно: читать и изменять заёмщиков, финансы, займы'
select count(*) as borrowers_count from borrowers;
select fn_credit_risk(:demo_borrower_id) as credit_risk;
update borrower_financials
set revenue = borrower_financials.revenue
where borrower_financials.borrower_id = :demo_borrower_id;

\echo '--- нельзя: удалять займы и заёмщиков'
delete from loans where loans.loan_id = :demo_loan_id;
delete from borrowers where borrowers.borrower_id = :demo_borrower_id;
\echo '--- нельзя: читать и писать журнал аудита'
select * from audit_log limit 1;
insert into audit_log (table_name, operation) values ('loans', 'DELETE');
\echo '--- нельзя: изменять справочники'
delete from countries;
\echo '--- нельзя: создавать объекты в схеме public'
create table my_table (id integer);

rollback;

-- ---------------------------------------------------------------------
\c - auditor_user
\echo
\echo '############ АУДИТОР (auditor_user) ############'
select current_user, session_user;
begin;

\echo '--- можно: читать журнал аудита и статистику запросов'
select count(*) as audit_rows from audit_log;
select count(*) as statements from pg_stat_statements;

\echo '--- нельзя: изменять журнал'
update audit_log set db_user = 'someone_else';
delete from audit_log;
\echo '--- нельзя: данные заёмщиков'
select * from borrowers limit 1;

rollback;

-- ---------------------------------------------------------------------
\c - admin_user
\echo
\echo '############ АДМИНИСТРАТОР ДАННЫХ (admin_user) ############'
select current_user, session_user;
begin;

\echo '--- можно: все данные, включая ПДн, и журнал на чтение'
select count(*) as borrowers_count from borrowers;
select count(*) as audit_rows from audit_log;

\echo '--- нельзя: изменять журнал аудита'
delete from audit_log;
\echo '--- нельзя: создавать роли'
create role hacker login;

rollback;

-- ---------------------------------------------------------------------
\c - postgres
\echo
\echo '############ ВЛАДЕЛЕЦ БД (postgres) ############'
\echo '--- даже владельцу журнал не даёт удалять записи (триггер)'
begin;
delete from audit_log;
rollback;
