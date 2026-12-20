-- Индексы под запросы из sql/queries.sql и витрину mv_borrower_risk.
-- Запускать после загрузки данных: строить индекс по готовой таблице
-- быстрее, чем обновлять его при каждой вставке COPY.
-- Сравнение планов до и после: README.md, раздел «EXPLAIN».

-- Дату среза max(posted_date) считают все семь запросов и витрина.
-- Без индекса это параллельный seq scan всех займов, с индексом
-- PostgreSQL читает одну крайнюю запись (Index Only Scan Backward).
-- Запрос 7 по этому же индексу берёт только займы последнего года.
create index if not exists loans_posted_date_idx
    on loans using btree (posted_date);

-- Запрос 1 фильтрует год как extract(year from ...), а extract возвращает
-- numeric. Условие получается financial_year::numeric = ..., и обычный
-- индекс по financial_year не подходит. Индекс по тому же выражению
-- отдаёт пять лучших строк года уже в нужном порядке, без сортировки
-- двух миллионов строк.
create index if not exists borrower_financials_year_profit_idx
    on borrower_financials using btree (
        (financial_year::numeric),
        net_profit desc,
        borrower_id
    );

-- Залоги договора: запрос 2 суммирует их по loan_id, а при удалении
-- договора внешний ключ ищет его залоги. include хранит сумму в индексе,
-- чтобы агрегат читал только индекс (Index Only Scan) без таблицы.
create index if not exists collaterals_loan_idx
    on collaterals using btree (loan_id)
    include (collateral_value);

-- Для запроса 6 нужны взносы, неоплаченные на дату среза. Отдельный индекс
-- оплаченных/неоплаченных взносов не помогает: таких строк около трети,
-- и последовательное чтение таблицы выходит дешевле. Ускорение запроса 6
-- даёт только индекс по posted_date для даты среза.

-- Уникальный индекс витрины нужен для refresh ... concurrently:
-- пересчёт не блокирует чтение отчётов (см. python/db_access.py).
create unique index if not exists mv_borrower_risk_anon_idx
    on mv_borrower_risk using btree (anon_id);

-- Внешние ключи guarantors, payment_schedule и borrower_financials
-- уже покрыты ведущими столбцами их первичных и уникальных ключей,
-- loans.borrower_id — индексом loans_borrower_idx из schema.sql.

analyze loans, borrower_financials, collaterals, mv_borrower_risk;
