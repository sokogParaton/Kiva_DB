-- 1. Пять заёмщиков с самой высокой чистой прибылью за последний год данных.
-- Сначала выбираем пятёрку, затем суммируем остатки по всем годам выдачи.
with snapshot as (
    select max(posted_date) as as_of from loans
),
top_borrowers as (
    select borrower_id, net_profit
    from borrower_financials
    where financial_year = (select extract(year from as_of) from snapshot)
    order by net_profit desc, borrower_id
    limit 5
)
select
    borrowers.anon_id,
    top_borrowers.net_profit,
    coalesce(sum(loans.outstanding_amount), 0) as total_debt
from top_borrowers
join borrowers using (borrower_id)
left join loans
    on loans.borrower_id = top_borrowers.borrower_id
    and loans.disbursed_date <= (select as_of from snapshot)
group by top_borrowers.borrower_id, borrowers.anon_id, top_borrowers.net_profit
order by top_borrowers.net_profit desc, top_borrowers.borrower_id;

-- 2. По каким договорам залог покрывает меньше 80% суммы займа?
-- У договора может быть несколько залогов. Если их нет, покрытие равно нулю.
select
    loans.loan_id,
    loans.loan_amount,
    coalesce(collateral_by_loan.total_value, 0) as collateral_amount
from loans
left join (
    select loan_id, sum(collateral_value) as total_value
    from collaterals
    group by loan_id
) as collateral_by_loan using (loan_id)
where coalesce(collateral_by_loan.total_value, 0) < loans.loan_amount * 0.80
order by loans.loan_id;

-- 3. Сколько займов выдали в каждой стране к последней дате публикации?
select
    countries.country_name,
    count(*) as loan_count,
    sum(loans.loan_amount) as total_amount
from loans
join countries using (country_id)
where loans.disbursed_date <= (select max(posted_date) from loans)
group by countries.country_name
order by total_amount desc, countries.country_name;

-- 4. Какие виды деятельности лидируют по сумме выдач в своём секторе?
-- При одинаковых суммах даём одинаковое место.
with totals_by_activity as (
    select activity_id, sum(loan_amount) as total_amount
    from loans
    where disbursed_date <= (select max(posted_date) from loans)
    group by activity_id
)
select
    sectors.sector_name,
    activities.activity_name,
    totals_by_activity.total_amount,
    dense_rank() over (
        partition by sectors.sector_id
        order by totals_by_activity.total_amount desc
    ) as place_in_sector
from totals_by_activity
join activities using (activity_id)
join sectors using (sector_id)
order by sectors.sector_name, place_in_sector, activities.activity_name;

-- 5. Кто получил несколько займов и сколько ещё должен по ним?
select
    borrowers.anon_id,
    count(*) as loan_count,
    sum(loans.outstanding_amount) as total_debt
from loans
join borrowers using (borrower_id)
where loans.disbursed_date <= (select max(posted_date) from loans)
group by borrowers.anon_id
having count(*) > 1
order by loan_count desc, borrowers.anon_id;

-- 6. По каким договорам на дату среза просрочены платежи?
-- Если взнос оплатили после среза, на дату среза просрочка ещё была.
with snapshot as (
    select max(posted_date) as as_of from loans
)
select
    payment_schedule.loan_id,
    count(*) as overdue_count,
    sum(payment_schedule.payment_amount) as overdue_amount,
    snapshot.as_of - min(payment_schedule.due_date) as days_overdue
from payment_schedule
cross join snapshot
where payment_schedule.due_date < snapshot.as_of
    and (payment_schedule.paid_date is null or payment_schedule.paid_date > snapshot.as_of)
group by payment_schedule.loan_id, snapshot.as_of
order by overdue_amount desc, payment_schedule.loan_id;

-- 7. Сколько средств не хватило до полной суммы заявок по каждому партнёру?
-- Берём заявки последнего календарного года публикаций с известным партнёром.
select
    field_partners.partner_id,
    field_partners.partner_name,
    count(*) as loan_count,
    sum(loans.loan_amount - loans.funded_amount) as funding_gap
from loans
join field_partners using (partner_id)
where loans.posted_date >= (
    select date_trunc('year', max(posted_date)::timestamp)::date from loans
)
    and loans.funded_amount < loans.loan_amount
group by field_partners.partner_id, field_partners.partner_name
order by funding_gap desc, field_partners.partner_id;
