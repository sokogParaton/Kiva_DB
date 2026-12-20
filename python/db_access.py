"""Работа с базой Kiva из Python (psycopg 3).

Паттерн «Materialized View как read model»: запись идёт в базовые таблицы
(LoanWriter), отчёты читаются только из витрины mv_borrower_risk
(RiskReader). Витрина отстаёт от таблиц, пока её не пересчитают командой
refresh, поэтому после каждой загрузки или пачки записей вызываем
refresh_read_model().

Примеры:
    python python/db_access.py borrower 42
    python python/db_access.py export reports/borrower_risk.csv
    python python/db_access.py quality
    python python/db_access.py demo-transaction
    python python/db_access.py demo-read-model

Подключение берётся из переменной окружения KIVA_DSN.
"""

from __future__ import annotations

import argparse
import os
from dataclasses import dataclass
from datetime import date
from decimal import Decimal
from pathlib import Path

import pandas as pd
import psycopg
from psycopg import sql
from psycopg.rows import dict_row

DEFAULT_DSN = "postgresql://postgres:postgres@localhost:5433/kiva"

# Ключи, по которым ищем дубли. Первичные и уникальные ключи схемы
# и так их запрещают, проверка нужна для копий без ограничений
# и как контроль после загрузки.
KEYS = {
    "countries": ["country_id"],
    "regions": ["country_id", "region_name"],
    "sectors": ["sector_id"],
    "activities": ["sector_id", "activity_name"],
    "field_partners": ["partner_id"],
    "loan_themes": ["theme_id"],
    "borrowers": ["passport"],
    "borrower_financials": ["borrower_id", "financial_year"],
    "loans": ["loan_id"],
    "guarantors": ["loan_id", "passport"],
    "collaterals": ["collateral_id"],
    "payment_schedule": ["loan_id", "installment_no"],
}


def connect(dsn: str | None = None) -> psycopg.Connection:
    return psycopg.connect(dsn or os.environ.get("KIVA_DSN", DEFAULT_DSN))


# ---------------------------------------------------------------------------
# Чтение по ключу
# ---------------------------------------------------------------------------

def get_borrower(connection: psycopg.Connection, borrower_id: int) -> dict | None:
    """Карточка заёмщика и сводка по его займам.

    Значение передаём параметром %s: драйвер отправляет его отдельно
    от текста запроса, поэтому подставить SQL через borrower_id нельзя.
    """
    query = """
        select
            borrowers.borrower_id,
            borrowers.full_name,
            borrowers.phone,
            count(loans.loan_id) as loan_count,
            coalesce(sum(loans.loan_amount), 0) as total_loan_amount,
            coalesce(sum(loans.outstanding_amount), 0) as total_outstanding
        from borrowers
        left join loans on loans.borrower_id = borrowers.borrower_id
        where borrowers.borrower_id = %s
        group by borrowers.borrower_id
    """
    with connection.cursor(row_factory=dict_row) as cursor:
        cursor.execute(query, (borrower_id,))
        return cursor.fetchone()


# ---------------------------------------------------------------------------
# Запись: базовые таблицы
# ---------------------------------------------------------------------------

@dataclass
class NewLoan:
    loan_id: int
    borrower_id: int
    country_id: int
    activity_id: int
    loan_amount: Decimal
    posted_date: date
    term_in_months: int
    collateral_values: list[Decimal]


class LoanWriter:
    """Сторона записи: договор и залоги в одной транзакции."""

    def __init__(self, connection: psycopg.Connection):
        self.connection = connection

    def create_loan(self, loan: NewLoan) -> None:
        """Вставляет договор и все его залоги или не вставляет ничего.

        Блок transaction() делает commit при нормальном выходе и rollback,
        если внутри возникло исключение. Исключение уходит вызывающему коду.
        """
        with self.connection.transaction(), self.connection.cursor() as cursor:
            cursor.execute(
                """
                insert into loans (
                    loan_id, borrower_id, country_id, activity_id,
                    loan_amount, funded_amount, outstanding_amount,
                    posted_date, disbursed_date, term_in_months
                )
                values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                """,
                (
                    loan.loan_id, loan.borrower_id, loan.country_id, loan.activity_id,
                    loan.loan_amount, loan.loan_amount, loan.loan_amount,
                    loan.posted_date, loan.posted_date, loan.term_in_months,
                ),
            )
            cursor.executemany(
                "insert into collaterals (loan_id, collateral_value) values (%s, %s)",
                [(loan.loan_id, value) for value in loan.collateral_values],
            )

    def delete_loan(self, loan_id: int) -> None:
        with self.connection.transaction(), self.connection.cursor() as cursor:
            cursor.execute("delete from collaterals where loan_id = %s", (loan_id,))
            cursor.execute("delete from loans where loan_id = %s", (loan_id,))


def refresh_read_model(connection: psycopg.Connection) -> None:
    """Пересчитывает витрину после записи в базовые таблицы.

    С уникальным индексом по anon_id (sql/indexes.sql) пересчёт идёт
    concurrently: читатели видят старую версию, пока строится новая.
    Без индекса падаем обратно на обычный refresh, который блокирует чтение.
    """
    with connection.cursor() as cursor:
        cursor.execute(
            """
            select exists (
                select
                from pg_index
                where indrelid = 'mv_borrower_risk'::regclass
                    and indisunique
            )
            """
        )
        has_unique_index = cursor.fetchone()[0]
    statement = (
        "refresh materialized view concurrently mv_borrower_risk"
        if has_unique_index
        else "refresh materialized view mv_borrower_risk"
    )
    with connection.transaction(), connection.cursor() as cursor:
        cursor.execute(statement)


# ---------------------------------------------------------------------------
# Чтение: витрина
# ---------------------------------------------------------------------------

class RiskReader:
    """Сторона чтения: отчёты берутся только из mv_borrower_risk."""

    def __init__(self, connection: psycopg.Connection):
        self.connection = connection

    def to_frame(self) -> pd.DataFrame:
        # DataFrame собираем из строк курсора: pandas.read_sql официально
        # поддерживает только SQLAlchemy и sqlite3 и на psycopg 3 предупреждает.
        with self.connection.cursor() as cursor:
            cursor.execute(
                """
                select
                    anon_id,
                    as_of,
                    financial_year,
                    revenue,
                    net_profit,
                    open_loan_count,
                    total_debt,
                    risk_level
                from mv_borrower_risk
                order by total_debt desc, anon_id
                """
            )
            columns = [column.name for column in cursor.description]
            return pd.DataFrame(cursor.fetchall(), columns=columns)

    def export_csv(self, path: Path) -> pd.DataFrame:
        frame = self.to_frame()
        path.parent.mkdir(parents=True, exist_ok=True)
        frame.to_csv(path, index=False)
        return frame

    def debt_of_borrower(self, borrower_id: int) -> Decimal | None:
        # Витрина хранит только anon_id, связь с borrower_id есть у оператора.
        with self.connection.cursor() as cursor:
            cursor.execute(
                """
                select mv_borrower_risk.total_debt
                from mv_borrower_risk
                join borrowers using (anon_id)
                where borrowers.borrower_id = %s
                """,
                (borrower_id,),
            )
            row = cursor.fetchone()
            return row[0] if row else None


# ---------------------------------------------------------------------------
# Качество данных
# ---------------------------------------------------------------------------

def data_quality(connection: psycopg.Connection) -> pd.DataFrame:
    """Строки, пропуски по столбцам и дубли по ключам для каждой таблицы.

    Имена таблиц и столбцов собираем через sql.Identifier: они попадают
    в запрос в кавычках, как идентификаторы, а не как произвольный текст.
    """
    report = []
    with connection.cursor() as cursor:
        for table, key in KEYS.items():
            cursor.execute(
                """
                select column_name
                from information_schema.columns
                where table_schema = 'public'
                    and table_name = %s
                order by ordinal_position
                """,
                (table,),
            )
            columns = [name for (name,) in cursor.fetchall()]

            null_counts = sql.SQL(", ").join(
                sql.SQL("count(*) - count({column})").format(column=sql.Identifier(column))
                for column in columns
            )
            key_columns = sql.SQL(", ").join(map(sql.Identifier, key))
            cursor.execute(
                sql.SQL(
                    """
                    select
                        count(*) as row_count,
                        count(*) - count(distinct ({key})) as duplicate_keys,
                        {null_counts}
                    from {table}
                    """
                ).format(table=sql.Identifier(table), key=key_columns, null_counts=null_counts)
            )
            row_count, duplicate_keys, *nulls = cursor.fetchone()
            report.append({
                "table": table,
                "rows": row_count,
                "duplicate_keys": duplicate_keys,
                "nulls": ", ".join(
                    f"{column}={count}" for column, count in zip(columns, nulls) if count
                ) or "—",
            })
    return pd.DataFrame(report)


# ---------------------------------------------------------------------------
# Демонстрации
# ---------------------------------------------------------------------------

def sample_loan(connection: psycopg.Connection, collateral_values: list[Decimal]) -> NewLoan:
    """Новый договор для заёмщика с первым номером на дату среза.

    Сумму берём в 10% выручки за прошлый год, чтобы триггер лимита
    администратора не отклонил вставку.
    """
    with connection.cursor(row_factory=dict_row) as cursor:
        cursor.execute(
            """
            with snapshot as (
                select max(posted_date) as as_of from loans
            )
            select
                (select max(loan_id) + 1 from loans) as loan_id,
                loans.borrower_id,
                loans.country_id,
                loans.activity_id,
                snapshot.as_of,
                round(borrower_financials.revenue * 0.10, 2) as loan_amount
            from loans
            cross join snapshot
            join borrower_financials
                on borrower_financials.borrower_id = loans.borrower_id
                and borrower_financials.financial_year = extract(year from snapshot.as_of) - 1
            order by loans.borrower_id, loans.loan_id
            limit 1
            """
        )
        row = cursor.fetchone()
    return NewLoan(
        loan_id=row["loan_id"],
        borrower_id=row["borrower_id"],
        country_id=row["country_id"],
        activity_id=row["activity_id"],
        loan_amount=row["loan_amount"],
        posted_date=row["as_of"],
        term_in_months=12,
        collateral_values=collateral_values,
    )


def loan_exists(connection: psycopg.Connection, loan_id: int) -> bool:
    with connection.cursor() as cursor:
        cursor.execute("select exists (select from loans where loan_id = %s)", (loan_id,))
        return cursor.fetchone()[0]


def demo_transaction(connection: psycopg.Connection) -> None:
    # Второй залог нулевой и нарушает CHECK (collateral_value > 0).
    loan = sample_loan(connection, [Decimal("100.00"), Decimal("0.00")])
    print(f"Вставляем договор {loan.loan_id} с двумя залогами, второй нулевой")
    try:
        LoanWriter(connection).create_loan(loan)
    except psycopg.errors.CheckViolation as error:
        print(f"Ошибка: {error.diag.message_primary}")
    print(f"Договор {loan.loan_id} в базе после отката: {loan_exists(connection, loan.loan_id)}")


def demo_read_model(connection: psycopg.Connection) -> None:
    writer = LoanWriter(connection)
    reader = RiskReader(connection)
    loan = sample_loan(connection, [Decimal("50.00")])

    print(f"Долг заёмщика {loan.borrower_id} в витрине: {reader.debt_of_borrower(loan.borrower_id)}")
    writer.create_loan(loan)
    print(f"Записали договор {loan.loan_id} на {loan.loan_amount}")
    print(f"Витрина до refresh: {reader.debt_of_borrower(loan.borrower_id)}")
    refresh_read_model(connection)
    print(f"Витрина после refresh: {reader.debt_of_borrower(loan.borrower_id)}")

    # Возвращаем базу в исходное состояние.
    writer.delete_loan(loan.loan_id)
    refresh_read_model(connection)
    print(f"Договор {loan.loan_id} удалён, витрина пересчитана")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dsn", default=os.environ.get("KIVA_DSN", DEFAULT_DSN))
    commands = parser.add_subparsers(dest="command", required=True)
    borrower = commands.add_parser("borrower", help="карточка заёмщика по borrower_id")
    borrower.add_argument("borrower_id", type=int)
    export = commands.add_parser("export", help="витрина mv_borrower_risk в CSV")
    export.add_argument("path", type=Path)
    commands.add_parser("quality", help="строки, пропуски и дубли по таблицам")
    commands.add_parser("refresh", help="пересчитать витрину")
    commands.add_parser("demo-transaction", help="откат вставки при ошибке")
    commands.add_parser("demo-read-model", help="запись в таблицы, чтение из витрины")
    args = parser.parse_args()

    with connect(args.dsn) as connection:
        # Каждая запись открывает свою транзакцию через connection.transaction().
        connection.autocommit = True
        if args.command == "borrower":
            print(get_borrower(connection, args.borrower_id) or "Заёмщик не найден")
        elif args.command == "export":
            frame = RiskReader(connection).export_csv(args.path)
            print(f"{len(frame):,} строк записано в {args.path}")
            print(frame.head())
        elif args.command == "quality":
            with pd.option_context("display.max_colwidth", None, "display.width", 200):
                print(data_quality(connection).to_string(index=False))
        elif args.command == "refresh":
            refresh_read_model(connection)
            print("mv_borrower_risk пересчитана")
        elif args.command == "demo-transaction":
            demo_transaction(connection)
        elif args.command == "demo-read-model":
            demo_read_model(connection)


if __name__ == "__main__":
    main()
