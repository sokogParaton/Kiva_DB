begin;

-- Аналитик связывает отчёты по случайному коду, без доступа к карточке клиента.
create view v_borrowers_anon as
select anon_id
from borrowers;

-- Если администратор ещё не установил функцию, оставляем риск неизвестным.
-- Её можно заменить через create or replace function fn_credit_risk(integer)
-- returns text, затем обновить витрину. Готовую функцию не меняем.
do $setup$
begin
    if to_regprocedure('public.fn_credit_risk(integer)') is null then
        create function public.fn_credit_risk(integer)
        returns text
        language sql
        as 'select null::text';
    end if;
end
$setup$;

-- Одна строка на заёмщика. Без отчётности за нужный год финансы остаются null.
create materialized view mv_borrower_risk as
with snapshot as (
    select max(posted_date) as as_of from loans
),
debt_by_borrower as (
    select
        borrower_id,
        count(*) as open_loan_count,
        sum(outstanding_amount) as total_debt
    from loans
    where outstanding_amount > 0
        and disbursed_date <= (select as_of from snapshot)
    group by borrower_id
)
select
    borrowers.anon_id,
    snapshot.as_of,
    borrower_financials.financial_year,
    borrower_financials.revenue,
    borrower_financials.net_profit,
    coalesce(debt_by_borrower.open_loan_count, 0) as open_loan_count,
    coalesce(debt_by_borrower.total_debt, 0) as total_debt,
    public.fn_credit_risk(borrowers.borrower_id) as risk_level
from borrowers
cross join snapshot
left join borrower_financials
    on borrower_financials.borrower_id = borrowers.borrower_id
    and borrower_financials.financial_year = extract(year from snapshot.as_of)
left join debt_by_borrower on debt_by_borrower.borrower_id = borrowers.borrower_id
with no data;

-- После новых загрузок достаточно повторить эту команду.
refresh materialized view mv_borrower_risk;

commit;
