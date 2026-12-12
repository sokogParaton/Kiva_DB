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
\echo '############ АНАЛИТИК (analyst_user, credit_analyst) ############'
select current_user, session_user;
begin;

\echo '--- можно: справочники и обезличенные представления'
select count(*) as countries_count from countries;
select * from v_borrowers_anon limit 3;
select anon_id, total_debt, risk_level from mv_borrower_risk limit 3;

\echo '--- нельзя: карточки заёмщиков и поручителей (ПДн)'
select * from borrowers limit 1;
select * from guarantors limit 1;
\echo '--- нельзя: договоры и финансы (связаны с заёмщиком)'
select * from loans limit 1;
select * from borrower_financials limit 1;
\echo '--- нельзя: журнал аудита и функция риска по номеру клиента'
select * from audit_log limit 1;
select fn_credit_risk(:demo_borrower_id);

rollback;

-- ---------------------------------------------------------------------
\c - committee_user
\echo
\echo '############ КРЕДИТНЫЙ КОМИТЕТ (committee_user, loan_committee) ############'
select current_user, session_user;
begin;

\echo '--- можно: ФИО участников договора, договоры и финансы, функция риска'
select borrower_id, full_name from borrowers where borrowers.borrower_id = :demo_borrower_id;
select count(*) as loans_count from loans;
select fn_credit_risk(:demo_borrower_id) as credit_risk;

\echo '--- нельзя: паспорт и телефон заёмщика'
select * from borrowers limit 1;
select passport from borrowers limit 1;
\echo '--- нельзя: менять договоры'
update loans set loan_amount = loans.loan_amount where loans.loan_id = :demo_loan_id;

rollback;

-- ---------------------------------------------------------------------
\c - operator_user
\echo
\echo '############ ОПЕРАТОР (operator_user, credit_operator) ############'
select current_user, session_user;
begin;

\echo '--- можно: читать и изменять карточки, договоры, финансы'
select count(*) as borrowers_count from borrowers;
update borrower_financials
set revenue = borrower_financials.revenue
where borrower_financials.borrower_id = :demo_borrower_id;

\echo '--- нельзя: удалять договоры и заёмщиков'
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
\c - admin_user
\echo
\echo '############ АДМИНИСТРАТОР (admin_user, db_admin) ############'
select current_user, session_user;
begin;

\echo '--- можно: все данные, журнал и статистика на чтение'
select count(*) as borrowers_count from borrowers;
select count(*) as audit_rows from audit_log;
select count(*) as statements from pg_stat_statements;

\echo '--- нельзя: изменять журнал аудита'
update audit_log set db_user = 'someone_else';
delete from audit_log;
\echo '--- нельзя: создавать роли'
create role hacker login;

rollback;

-- ---------------------------------------------------------------------
\c - postgres
\echo
\echo '############ ВЛАДЕЛЕЦ БД (postgres) ############'
\echo '--- даже суперпользователю журнал не даёт удалять записи (триггер)'
begin;
delete from audit_log;
rollback;
