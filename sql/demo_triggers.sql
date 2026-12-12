-- =====================================================================
-- Демонстрация: ошибка триггера на 50% выручки и журнал аудита.
--
-- Запуск (после triggers_functions.sql):
--   docker compose exec -T db psql -U postgres -d kiva -f /sql/demo_triggers.sql
--
-- Всё выполняется в одной транзакции и в конце откатывается:
-- данные и audit_log после демонстрации не меняются.
-- =====================================================================

\set ON_ERROR_STOP 0
\set ON_ERROR_ROLLBACK on
\set VERBOSITY default
\pset footer off

BEGIN;

\echo
\echo '=== Займ для демонстрации: выручка за прошлый год есть, сумма в пределах 50% ==='
SELECT l.loan_id,
       l.borrower_id,
       l.loan_amount,
       l.posted_date,
       f.year                    AS revenue_year,
       f.revenue,
       trunc(f.revenue * 0.5, 2) AS limit_50
  FROM loans l
  JOIN borrower_financials f
    ON f.borrower_id = l.borrower_id
   AND f.year = extract(year FROM l.posted_date)::integer - 1
 WHERE l.loan_amount <= f.revenue * 0.5
 ORDER BY l.loan_id
 LIMIT 1
\gset demo_

SELECT :demo_loan_id AS loan_id, :demo_borrower_id AS borrower_id,
       :demo_loan_amount AS loan_amount, :demo_revenue AS revenue_prev_year,
       :demo_limit_50 AS limit_50;

SELECT coalesce(max(audit_id), 0) AS audit_before FROM audit_log \gset

\echo
\echo '=== 1. UPDATE: сумма займа на 1 больше предела. Ожидаем ERROR от триггера ==='
UPDATE loans
   SET loan_amount = :demo_limit_50 + 1
 WHERE loan_id = :demo_loan_id;

\echo
\echo '=== 2. INSERT: новый займ на сумму втрое больше предела. Ожидаем ERROR ==='
INSERT INTO loans OVERRIDING SYSTEM VALUE
SELECT (jsonb_populate_record(
            NULL::loans,
            to_jsonb(l) || jsonb_build_object(
                'loan_id',     (SELECT max(loan_id) + 1 FROM loans),
                'loan_amount', :demo_limit_50 * 3))).*
  FROM loans l
 WHERE l.loan_id = :demo_loan_id;

\echo
\echo '=== 3. UPDATE: сумма равна пределу в 50% выручки. Проходит, попадает в аудит ==='
UPDATE loans
   SET loan_amount = :demo_limit_50
 WHERE loan_id = :demo_loan_id;

\echo
\echo '=== 4. UPDATE выручки заёмщика (+10%). Попадает в аудит ==='
UPDATE borrower_financials
   SET revenue = round(revenue * 1.1, 2)
 WHERE borrower_id = :demo_borrower_id
   AND year = :demo_revenue_year;

\echo
\echo '=== 5. UPDATE без изменений. В аудит не попадает ==='
UPDATE loans
   SET loan_amount = loan_amount
 WHERE loan_id = :demo_loan_id;

\echo
\echo '=== 6. Записи audit_log, появившиеся в этой транзакции ==='
\x on
SELECT a.audit_id,
       a.changed_at::timestamp(0) AS changed_at,
       a.db_user,
       a.application,
       a.table_name,
       a.operation,
       a.row_key,
       a.changed_fields,
       (SELECT jsonb_object_agg(k, a.old_data -> k) FROM unnest(a.changed_fields) AS k) AS old_values,
       (SELECT jsonb_object_agg(k, a.new_data -> k) FROM unnest(a.changed_fields) AS k) AS new_values
  FROM audit_log a
 WHERE a.audit_id > :audit_before
 ORDER BY a.audit_id;
\x off

\echo
\echo '=== 7. Попытка исправить или удалить запись журнала. Ожидаем ERROR ==='
UPDATE audit_log SET db_user = 'someone_else' WHERE audit_id > :audit_before;
DELETE FROM audit_log WHERE audit_id > :audit_before;

\echo
\echo '=== 8. Функция риска для заёмщика ==='
SELECT :demo_borrower_id AS borrower_id, fn_credit_risk(:demo_borrower_id) AS credit_risk;

\echo
\echo '=== Распределение риска на первых 10 000 заёмщиков ==='
SELECT fn_credit_risk(b.borrower_id) AS credit_risk, count(*) AS borrowers
  FROM (SELECT borrower_id FROM borrowers ORDER BY borrower_id LIMIT 10000) AS b
 GROUP BY 1
 ORDER BY 1;

ROLLBACK;

\echo
\echo 'Транзакция откачена, данные не изменились.'
