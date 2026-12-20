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

begin;

\echo
\echo '=== Займ для демонстрации: выручка за прошлый год есть, сумма в пределах 50% ==='
-- первый по номеру займ, который сейчас проходит правило триггера;
-- его поля сохраняются в переменные psql :demo_loan_id, :demo_limit_50 и т. д.
select
    loans.loan_id,
    loans.borrower_id,
    loans.loan_amount,
    loans.posted_date,
    borrower_financials.financial_year as revenue_year,
    borrower_financials.revenue,
    trunc(borrower_financials.revenue * 0.5, 2) as limit_50
from loans
join borrower_financials
    on borrower_financials.borrower_id = loans.borrower_id
    -- выручка за год, предшествующий году займа, как в триггере
    and borrower_financials.financial_year = extract(year from loans.posted_date)::integer - 1
where loans.loan_amount <= borrower_financials.revenue * 0.5
order by loans.loan_id
limit 1
\gset demo_

select
    :demo_loan_id as loan_id,
    :demo_borrower_id as borrower_id,
    :demo_loan_amount as loan_amount,
    :demo_revenue as revenue_prev_year,
    :demo_limit_50 as limit_50;

select coalesce(max(audit_log.audit_id), 0) as audit_before
from audit_log \gset

\echo
\echo '=== 1. UPDATE: сумма займа на 1 больше предела. Ожидаем ERROR от триггера ==='
update loans
set loan_amount = :demo_limit_50 + 1
where loans.loan_id = :demo_loan_id;

\echo
\echo '=== 2. INSERT: новый займ на сумму втрое больше предела. Ожидаем ERROR ==='
-- копия демонстрационного займа с новым номером и суммой; через jsonb,
-- чтобы не перечислять столбцы loans
insert into loans overriding system value
select (
    jsonb_populate_record(
        null::loans,
        to_jsonb(source_loan) || jsonb_build_object(
            'loan_id',     (select max(loans.loan_id) + 1 from loans),
            'loan_amount', :demo_limit_50 * 3
        )
    )
).*
from loans as source_loan
where source_loan.loan_id = :demo_loan_id;

\echo
\echo '=== 3. UPDATE: сумма равна пределу в 50% выручки. Проходит, попадает в аудит ==='
update loans
set loan_amount = :demo_limit_50
where loans.loan_id = :demo_loan_id;

\echo
\echo '=== 4. UPDATE выручки заёмщика (+10%). Попадает в аудит ==='
update borrower_financials
set revenue = round(borrower_financials.revenue * 1.1, 2)
where borrower_financials.borrower_id = :demo_borrower_id
  and borrower_financials.financial_year = :demo_revenue_year;

\echo
\echo '=== 5. UPDATE без изменений. В аудит не попадает ==='
update loans
set loan_amount = loans.loan_amount
where loans.loan_id = :demo_loan_id;

\echo
\echo '=== 6. Записи audit_log, появившиеся в этой транзакции ==='
\x on
-- old_values и new_values: только изменённые поля из old_data и new_data
select
    audit_log.audit_id,
    audit_log.changed_at::timestamp(0) as changed_at,
    audit_log.db_user,
    audit_log.application,
    audit_log.table_name,
    audit_log.operation,
    audit_log.row_key,
    audit_log.changed_fields,
    (
        select jsonb_object_agg(changed_field, audit_log.old_data -> changed_field)
        from unnest(audit_log.changed_fields) as changed_field
    ) as old_values,
    (
        select jsonb_object_agg(changed_field, audit_log.new_data -> changed_field)
        from unnest(audit_log.changed_fields) as changed_field
    ) as new_values
from audit_log
where audit_log.audit_id > :audit_before
order by audit_log.audit_id;
\x off

\echo
\echo '=== 7. Попытка исправить или удалить запись журнала. Ожидаем ERROR ==='
update audit_log
set db_user = 'someone_else'
where audit_log.audit_id > :audit_before;

delete from audit_log
where audit_log.audit_id > :audit_before;

\echo
\echo '=== 8. Функция риска для заёмщика ==='
select
    :demo_borrower_id as borrower_id,
    fn_credit_risk(:demo_borrower_id) as credit_risk;

\echo
\echo '=== Распределение риска на первых 10 000 заёмщиков ==='
-- ограничение 10 000: функция считается на каждого заёмщика отдельно,
-- на всех 570 тыс. запрос шёл бы долго
with first_borrowers as (
    select borrowers.borrower_id
    from borrowers
    order by borrowers.borrower_id
    limit 10000
)
select
    fn_credit_risk(first_borrowers.borrower_id) as credit_risk,
    count(*) as borrowers
from first_borrowers
group by credit_risk
order by credit_risk;

rollback;

\echo
\echo 'Транзакция откачена, данные не изменились.'
