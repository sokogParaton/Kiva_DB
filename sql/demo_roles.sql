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
SELECT min(loan_id) AS loan_id, min(borrower_id) AS borrower_id FROM loans \gset demo_

-- ---------------------------------------------------------------------
\c - analyst_user
\echo
\echo '############ АНАЛИТИК (analyst_user) ############'
SELECT current_user, session_user;
BEGIN;

\echo '--- можно: займы и обезличенные данные'
SELECT count(*) AS loans_count FROM loans;
SELECT * FROM v_borrowers_anon LIMIT 3;
SELECT * FROM mv_borrower_risk LIMIT 3;

\echo '--- нельзя: ПДн заёмщиков и поручителей'
SELECT * FROM borrowers LIMIT 1;
SELECT * FROM guarantors LIMIT 1;
\echo '--- нельзя: финансы заёмщиков (коммерческая тайна)'
SELECT * FROM borrower_financials LIMIT 1;
\echo '--- нельзя: изменять данные'
UPDATE loans SET loan_amount = loan_amount WHERE loan_id = :demo_loan_id;
\echo '--- нельзя: журнал аудита и функция риска напрямую'
SELECT * FROM audit_log LIMIT 1;
SELECT fn_credit_risk(:demo_borrower_id);

ROLLBACK;

-- ---------------------------------------------------------------------
\c - officer_user
\echo
\echo '############ КРЕДИТНЫЙ СПЕЦИАЛИСТ (officer_user) ############'
SELECT current_user, session_user;
BEGIN;

\echo '--- можно: читать и изменять заёмщиков, финансы, займы'
SELECT count(*) AS borrowers_count FROM borrowers;
SELECT fn_credit_risk(:demo_borrower_id) AS credit_risk;
UPDATE borrower_financials SET revenue = revenue
 WHERE borrower_id = :demo_borrower_id;

\echo '--- нельзя: удалять займы и заёмщиков'
DELETE FROM loans WHERE loan_id = :demo_loan_id;
DELETE FROM borrowers WHERE borrower_id = :demo_borrower_id;
\echo '--- нельзя: читать и писать журнал аудита'
SELECT * FROM audit_log LIMIT 1;
INSERT INTO audit_log (table_name, operation) VALUES ('loans', 'DELETE');
\echo '--- нельзя: изменять справочники'
DELETE FROM countries;
\echo '--- нельзя: создавать объекты в схеме public'
CREATE TABLE my_table (id integer);

ROLLBACK;

-- ---------------------------------------------------------------------
\c - auditor_user
\echo
\echo '############ АУДИТОР (auditor_user) ############'
SELECT current_user, session_user;
BEGIN;

\echo '--- можно: читать журнал аудита и статистику запросов'
SELECT count(*) AS audit_rows FROM audit_log;
SELECT count(*) AS statements FROM pg_stat_statements;

\echo '--- нельзя: изменять журнал'
UPDATE audit_log SET db_user = 'someone_else';
DELETE FROM audit_log;
\echo '--- нельзя: данные заёмщиков'
SELECT * FROM borrowers LIMIT 1;

ROLLBACK;

-- ---------------------------------------------------------------------
\c - admin_user
\echo
\echo '############ АДМИНИСТРАТОР ДАННЫХ (admin_user) ############'
SELECT current_user, session_user;
BEGIN;

\echo '--- можно: все данные, включая ПДн, и журнал на чтение'
SELECT count(*) AS borrowers_count FROM borrowers;
SELECT count(*) AS audit_rows FROM audit_log;

\echo '--- нельзя: изменять журнал аудита'
DELETE FROM audit_log;
\echo '--- нельзя: создавать роли'
CREATE ROLE hacker LOGIN;

ROLLBACK;

-- ---------------------------------------------------------------------
\c - postgres
\echo
\echo '############ ВЛАДЕЛЕЦ БД (postgres) ############'
\echo '--- даже владельцу журнал не даёт удалять записи (триггер)'
BEGIN;
DELETE FROM audit_log;
ROLLBACK;
