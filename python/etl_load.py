"""Загрузка набора Kiva в PostgreSQL.

Скрипт читает четыре CSV из data/raw, раскладывает их по таблицам
sql/schema.sql, дописывает синтетические поля (люди, финансы, залоги,
поручители, график платежей) и загружает всё через COPY в одной транзакции.

Запуск:
    python python/etl_load.py                  # весь набор
    python python/etl_load.py --limit 10000    # первые 10 000 займов

Подключение берётся из переменной окружения KIVA_DSN.
Повторный запуск с тем же --seed даёт те же данные: таблицы
очищаются через truncate ... restart identity.
"""

from __future__ import annotations

import argparse
import os
import random
import sys
import time
from pathlib import Path

import numpy as np
import pandas as pd
import psycopg
from faker import Faker
from faker.providers.person.ru_RU import Provider as RuNames

DEFAULT_DSN = "postgresql://postgres:postgres@localhost:5433/kiva"
RAW_DIR = Path(__file__).resolve().parent.parent / "data" / "raw"
COPY_CHUNK_ROWS = 100_000

# Доли для синтетики. Подобраны так, чтобы запросы аналитика возвращали
# непустой результат, а триггер на 50% выручки было на чём показать.
REPEAT_BORROWER_SHARE = 0.15
LIMIT_VIOLATION_SHARE = 0.05
COLLATERAL_SHARE = 0.85
GUARANTOR_SHARE = 0.45
TROUBLED_PAYER_SHARE = 0.15

# Порядок важен: справочники раньше займов, займы раньше дочерних таблиц.
TABLES_IN_LOAD_ORDER = [
    "countries",
    "regions",
    "sectors",
    "activities",
    "field_partners",
    "loan_themes",
    "borrowers",
    "borrower_financials",
    "loans",
    "guarantors",
    "collaterals",
    "payment_schedule",
]

# Таблицы с identity, у которых ключи задаёт загрузчик.
IDENTITY_COLUMNS = {
    "countries": "country_id",
    "sectors": "sector_id",
    "activities": "activity_id",
    "borrowers": "borrower_id",
    "guarantors": "guarantor_id",
    "collaterals": "collateral_id",
}


def log(message: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {message}", flush=True)


def clean_text(series: pd.Series) -> pd.Series:
    """Обрезает пробелы, пустую строку превращает в NA."""
    cleaned = series.astype("string").str.strip()
    return cleaned.mask(cleaned == "")


def to_int(series: pd.Series) -> pd.Series:
    """'247.0' -> 247, пусто -> NA."""
    return pd.to_numeric(clean_text(series), errors="raise").round().astype("Int64")


def to_cents(series: pd.Series) -> np.ndarray:
    return np.rint(pd.to_numeric(series).to_numpy() * 100).astype(np.int64)


def utc_date(series: pd.Series) -> pd.Series:
    """'2014-01-01 06:12:39+00:00' -> дата в UTC, пусто -> NaT."""
    return pd.to_datetime(clean_text(series), utc=True).dt.tz_localize(None).dt.normalize()


def read_csv(name: str, columns: list[str], nrows: int | None = None) -> pd.DataFrame:
    # keep_default_na=False: иначе pandas превращает строку "NA" в пропуск.
    return pd.read_csv(
        RAW_DIR / name,
        usecols=columns,
        dtype=str,
        keep_default_na=False,
        nrows=nrows,
    )


# ---------------------------------------------------------------------------
# Данные Kiva
# ---------------------------------------------------------------------------

def read_kiva(limit: int | None) -> dict[str, pd.DataFrame]:
    loans_raw = read_csv(
        "kiva_loans.csv",
        [
            "id", "funded_amount", "loan_amount", "activity", "sector",
            "country_code", "country", "region", "partner_id", "posted_time",
            "disbursed_time", "funded_time", "term_in_months", "borrower_genders",
        ],
        nrows=limit,
    )
    themes_raw = read_csv(
        "loan_theme_ids.csv", ["id", "Loan Theme ID", "Loan Theme Type"]
    )
    themes_by_region = read_csv(
        "loan_themes_by_region.csv",
        ["Partner ID", "Field Partner Name", "country", "region"],
    )
    mpi_regions = read_csv("kiva_mpi_region_locations.csv", ["country", "region"])

    loans = pd.DataFrame({
        "loan_id": to_int(loans_raw["id"]),
        "country_name": clean_text(loans_raw["country"]),
        "country_code": clean_text(loans_raw["country_code"]),
        "region_name": clean_text(loans_raw["region"]),
        "sector_name": clean_text(loans_raw["sector"]),
        "activity_name": clean_text(loans_raw["activity"]),
        "partner_id": to_int(loans_raw["partner_id"]),
        "loan_cents": to_cents(loans_raw["loan_amount"]),
        "funded_cents": to_cents(loans_raw["funded_amount"]),
        "posted_date": utc_date(loans_raw["posted_time"]),
        "disbursed_date": utc_date(loans_raw["disbursed_time"]),
        "funded_date": utc_date(loans_raw["funded_time"]),
        "term_in_months": to_int(loans_raw["term_in_months"]),
        # Первый пол из списка группы заёмщиков задаёт пол синтетического ФИО.
        "gender": clean_text(loans_raw["borrower_genders"].str.split(",").str[0]),
    })

    themes = pd.DataFrame({
        "loan_id": to_int(themes_raw["id"]),
        "theme_id": clean_text(themes_raw["Loan Theme ID"]),
        "theme_type": clean_text(themes_raw["Loan Theme Type"]),
    }).dropna(subset=["theme_id"])
    loans = loans.merge(themes[["loan_id", "theme_id"]], on="loan_id", how="left")

    return {
        "loans": loans,
        "themes": themes,
        "themes_by_region": pd.DataFrame({
            "partner_id": to_int(themes_by_region["Partner ID"]),
            "partner_name": clean_text(themes_by_region["Field Partner Name"]),
            "country_name": clean_text(themes_by_region["country"]),
            "region_name": clean_text(themes_by_region["region"]),
        }),
        "mpi_regions": pd.DataFrame({
            "country_name": clean_text(mpi_regions["country"]),
            "region_name": clean_text(mpi_regions["region"]),
        }),
    }


def build_dictionaries(kiva: dict[str, pd.DataFrame]) -> dict[str, pd.DataFrame]:
    loans = kiva["loans"]
    location_sources = [
        loans[["country_name", "region_name"]],
        kiva["themes_by_region"][["country_name", "region_name"]],
        kiva["mpi_regions"],
    ]
    locations = pd.concat(location_sources).dropna(subset=["country_name"])

    # Двухбуквенный код берём только из kiva_loans.csv.
    country_codes = loans.dropna(subset=["country_code"]).drop_duplicates("country_name")
    countries = (
        pd.DataFrame({"country_name": sorted(locations["country_name"].unique())})
        .merge(country_codes[["country_name", "country_code"]], on="country_name", how="left")
    )
    countries.insert(0, "country_id", np.arange(1, len(countries) + 1))

    regions = (
        locations.dropna(subset=["region_name"])
        .drop_duplicates()
        .merge(countries[["country_id", "country_name"]], on="country_name")
        .sort_values(["country_id", "region_name"])
        [["country_id", "region_name"]]
    )

    sectors = pd.DataFrame({"sector_name": sorted(loans["sector_name"].unique())})
    sectors.insert(0, "sector_id", np.arange(1, len(sectors) + 1))

    activities = (
        loans[["sector_name", "activity_name"]]
        .drop_duplicates()
        .merge(sectors, on="sector_name")
        .sort_values(["sector_id", "activity_name"])
    )
    activities.insert(0, "activity_id", np.arange(1, len(activities) + 1))

    partner_names = (
        kiva["themes_by_region"].dropna(subset=["partner_id"])
        .drop_duplicates("partner_id")[["partner_id", "partner_name"]]
    )
    partner_ids = pd.concat([loans["partner_id"], partner_names["partner_id"]]).dropna().unique()
    field_partners = (
        pd.DataFrame({"partner_id": pd.array(sorted(partner_ids), dtype="Int64")})
        .merge(partner_names, on="partner_id", how="left")
    )

    loan_themes = (
        kiva["themes"].drop_duplicates("theme_id")
        .sort_values("theme_id")[["theme_id", "theme_type"]]
    )

    return {
        "countries": countries,
        "regions": regions,
        "sectors": sectors,
        "activities": activities[["activity_id", "sector_id", "activity_name"]],
        "field_partners": field_partners,
        "loan_themes": loan_themes,
    }


# ---------------------------------------------------------------------------
# Синтетика
# ---------------------------------------------------------------------------

def assign_borrowers(loans: pd.DataFrame, rng: np.random.Generator) -> pd.Series:
    """Около 15% займов отдаёт заёмщику, который уже брал займ в той же стране.

    Займы идут в порядке публикации. Повторный займ получает заёмщика
    одного из более ранних «первых» займов этой страны.
    """
    order = loans.sort_values(["posted_date", "loan_id"]).index
    country = loans.loc[order, "country_name"].to_numpy()
    is_repeat = rng.random(len(order)) < REPEAT_BORROWER_SHARE

    borrower_of_row = np.empty(len(order), dtype=np.int64)
    next_borrower_id = 1
    first_loans_by_country: dict[str, list[int]] = {}
    for position, country_name in enumerate(country):
        earlier = first_loans_by_country.setdefault(country_name, [])
        if is_repeat[position] and earlier:
            borrower_of_row[position] = earlier[rng.integers(len(earlier))]
        else:
            borrower_of_row[position] = next_borrower_id
            earlier.append(next_borrower_id)
            next_borrower_id += 1
    return pd.Series(borrower_of_row, index=order).reindex(loans.index)


def unique_passports(count: int, rng: np.random.Generator) -> np.ndarray:
    """Серия и номер без повторов: '4512 034871'."""
    numbers = np.unique(rng.integers(10**9, 10**10, size=int(count * 1.05) + 10))
    while len(numbers) < count:
        extra = rng.integers(10**9, 10**10, size=count)
        numbers = np.unique(np.concatenate([numbers, extra]))
    text = pd.Series(rng.permutation(numbers)[:count].astype(str))
    return (text.str[:4] + " " + text.str[4:]).to_numpy()


def phones(count: int, rng: np.random.Generator) -> np.ndarray:
    digits = pd.Series(rng.integers(900_000_0000, 999_999_9999, size=count).astype(str))
    return (
        "+7 " + digits.str[:3] + " " + digits.str[3:6] + "-" + digits.str[6:8] + "-" + digits.str[8:]
    ).to_numpy()


def full_names(genders: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    """ФИО из словарей Faker ru_RU. Пол без данных выбираем случайно."""
    unknown = ~np.isin(genders, ["male", "female"])
    genders = genders.copy()
    genders[unknown] = np.where(rng.random(unknown.sum()) < 0.5, "male", "female")

    result = np.empty(len(genders), dtype=object)
    for gender in ("male", "female"):
        mask = genders == gender
        size = mask.sum()
        last = np.array(getattr(RuNames, f"last_names_{gender}"))
        first = np.array(getattr(RuNames, f"first_names_{gender}"))
        middle = np.array(getattr(RuNames, f"middle_names_{gender}"))
        result[mask] = (
            pd.Series(last[rng.integers(len(last), size=size)])
            + " " + first[rng.integers(len(first), size=size)]
            + " " + middle[rng.integers(len(middle), size=size)]
        ).to_numpy()
    return result


def build_borrowers(loans: pd.DataFrame, rng: np.random.Generator) -> pd.DataFrame:
    first_loans = loans.sort_values(["posted_date", "loan_id"]).drop_duplicates("borrower_id")
    first_loans = first_loans.sort_values("borrower_id")
    count = len(first_loans)
    return pd.DataFrame({
        "borrower_id": first_loans["borrower_id"].to_numpy(),
        "full_name": full_names(first_loans["gender"].fillna("").to_numpy(dtype=str), rng),
        "passport": unique_passports(count, rng),
        "phone": phones(count, rng),
    })


def build_financials(loans: pd.DataFrame, snapshot: pd.Timestamp,
                     rng: np.random.Generator) -> pd.DataFrame:
    """Выручка и прибыль по годам: от года перед первым займом до года среза.

    Триггер администратора сравнивает сумму займа с выручкой за прошлый год.
    Неизвестно, от какой даты он считает год, поэтому проверяем оба варианта:
    год перед публикацией и год перед выдачей. Около 5% займов получают
    выручку меньше двух сумм займа, остальные укладываются в правило.
    """
    is_violation = rng.random(len(loans)) < LIMIT_VIOLATION_SHARE
    reference = pd.concat([
        pd.DataFrame({
            "borrower_id": loans["borrower_id"],
            "financial_year": loans["posted_date"].dt.year - 1,
            "loan_cents": loans["loan_cents"],
            "is_violation": is_violation,
        }),
        pd.DataFrame({
            "borrower_id": loans["borrower_id"],
            "financial_year": loans["disbursed_date"].dt.year - 1,
            "loan_cents": loans["loan_cents"],
            "is_violation": is_violation,
        }).dropna(subset=["financial_year"]),
    ])
    reference["financial_year"] = reference["financial_year"].astype(int)

    # Все годы каждого заёмщика, от первого нужного до года среза.
    first_year = reference.groupby("borrower_id")["financial_year"].min()
    year_count = snapshot.year - first_year + 1
    financials = pd.DataFrame({
        "borrower_id": np.repeat(first_year.index.to_numpy(), year_count.to_numpy()),
    })
    financials["financial_year"] = (
        np.repeat(first_year.to_numpy(), year_count.to_numpy())
        + financials.groupby("borrower_id").cumcount().to_numpy()
    )

    # Базовая траектория: стартовая выручка и годовой рост около 3%.
    largest_loan = reference.groupby("borrower_id")["loan_cents"].max()
    start = largest_loan * 2 * rng.lognormal(mean=0.6, sigma=0.4, size=len(largest_loan))
    growth = rng.normal(loc=0.03, scale=0.10, size=len(financials))
    financials["growth"] = growth
    cumulative = np.exp(financials.groupby("borrower_id")["growth"].cumsum().to_numpy())
    revenue = start.reindex(financials["borrower_id"]).to_numpy() * cumulative

    # Годы, к которым привязаны займы: поднимаем выручку до лимита или,
    # для нарушителей, опускаем ниже двух сумм займа.
    by_year = ["borrower_id", "financial_year"]
    compliant_max = reference[~reference["is_violation"]].groupby(by_year)["loan_cents"].max()
    violating_min = reference[reference["is_violation"]].groupby(by_year)["loan_cents"].min()

    key = pd.MultiIndex.from_frame(financials[by_year])
    compliant_floor = compliant_max.reindex(key).fillna(0).to_numpy(dtype=float) * 2
    violating_min = violating_min.reindex(key).to_numpy(dtype=float)

    revenue = np.maximum(revenue, compliant_floor * rng.uniform(1.02, 1.30, size=len(revenue)))
    only_violating = ~np.isnan(violating_min) & (compliant_floor == 0)
    revenue[only_violating] = (
        violating_min[only_violating] * 2 * rng.uniform(0.50, 0.95, size=only_violating.sum())
    )

    margin = rng.normal(loc=0.12, scale=0.10, size=len(revenue))
    financials["revenue_cents"] = np.rint(revenue).astype(np.int64)
    financials["profit_cents"] = np.rint(revenue * margin).astype(np.int64)
    return financials[["borrower_id", "financial_year", "revenue_cents", "profit_cents"]]


def months_between(start: pd.Series, end: pd.Timestamp) -> np.ndarray:
    return ((end - start).dt.days / 30.4375).to_numpy()


def build_schedule(loans: pd.DataFrame, snapshot: pd.Timestamp, share: float,
                   rng: np.random.Generator) -> pd.DataFrame:
    """Ежемесячный график для части выданных займов.

    85% заёмщиков платят вовремя, у 15% платежи прекращаются после
    случайного взноса. Оплаты позже среза не показываем: на дату среза
    о них ещё ничего не известно.
    """
    disbursed = loans[loans["disbursed_date"].notna() & (loans["disbursed_date"] <= snapshot)]
    picked = disbursed[rng.random(len(disbursed)) < share]
    terms = picked["term_in_months"].to_numpy(dtype=np.int64)

    rows = pd.DataFrame({
        "loan_id": np.repeat(picked["loan_id"].to_numpy(dtype=np.int64), terms),
        "loan_cents": np.repeat(picked["loan_cents"].to_numpy(), terms),
        "term": np.repeat(terms, terms),
    })
    rows["installment_no"] = rows.groupby("loan_id").cumcount() + 1

    # Взнос округляем вниз до цента, остаток копеек уходит в последний взнос.
    regular = rows["loan_cents"] // rows["term"]
    is_last = rows["installment_no"] == rows["term"]
    rows["payment_cents"] = np.where(
        is_last, rows["loan_cents"] - regular * (rows["term"] - 1), regular)

    # Срок взноса: тот же день месяца после выдачи, не позже 28-го числа.
    start = np.repeat(picked["disbursed_date"].to_numpy(dtype="datetime64[D]"), terms)
    start_month = start.astype("datetime64[M]")
    day = np.minimum((start - start_month).astype(int), 27)
    rows["due_date"] = (
        (start_month + rows["installment_no"].to_numpy()).astype("datetime64[D]") + day
    )

    troubled = rng.random(len(picked)) < TROUBLED_PAYER_SHARE
    stop_after = np.where(troubled, rng.integers(0, np.maximum(terms, 1)), terms)
    rows["stop_after"] = np.repeat(stop_after, terms)

    delay = pd.to_timedelta(rng.integers(-3, 6, size=len(rows)), unit="D")
    paid = rows["due_date"] + delay
    is_paid = (rows["installment_no"] <= rows["stop_after"]) & (paid <= snapshot)
    rows["paid_date"] = paid.where(is_paid)
    return rows[["loan_id", "installment_no", "due_date", "payment_cents", "paid_date"]]


def outstanding_cents(loans: pd.DataFrame, schedule: pd.DataFrame,
                      snapshot: pd.Timestamp, rng: np.random.Generator) -> np.ndarray:
    """Остаток долга на дату среза.

    Без выдачи к дате среза остаток нулевой. Для займов с графиком
    остаток равен сумме займа минус оплаченные взносы. Для остальных
    считаем равномерное погашение с небольшим шумом, а 10% займов
    после окончания срока оставляем с хвостом долга.
    """
    is_disbursed = loans["disbursed_date"].notna() & (loans["disbursed_date"] <= snapshot)
    elapsed = np.nan_to_num(months_between(loans["disbursed_date"], snapshot))
    term = loans["term_in_months"].to_numpy(dtype=float)
    amount = loans["loan_cents"].to_numpy()

    remaining_share = np.clip(1 - elapsed / term, 0, 1) * rng.uniform(0.9, 1.1, size=len(loans))
    expired_tail = (elapsed >= term) & (rng.random(len(loans)) < 0.10)
    remaining_share[expired_tail] = rng.uniform(0.05, 0.5, size=expired_tail.sum())
    result = np.rint(np.clip(remaining_share, 0, 1) * amount).astype(np.int64)

    paid = (
        schedule[schedule["paid_date"].notna()]
        .groupby("loan_id")["payment_cents"].sum()
    )
    scheduled = loans["loan_id"].isin(schedule["loan_id"]).to_numpy()
    paid_by_loan = paid.reindex(loans["loan_id"]).fillna(0).to_numpy(dtype=np.int64)
    result[scheduled] = amount[scheduled] - paid_by_loan[scheduled]

    result[~is_disbursed.to_numpy()] = 0
    return result


def build_collaterals(loans: pd.DataFrame, rng: np.random.Generator) -> pd.DataFrame:
    """1–3 предмета залога у 85% займов. Покрытие от 50% до 160% суммы займа."""
    picked = loans[rng.random(len(loans)) < COLLATERAL_SHARE]
    items = rng.integers(1, 4, size=len(picked))
    coverage = rng.uniform(0.5, 1.6, size=len(picked))
    total = picked["loan_cents"].to_numpy() * coverage

    rows = pd.DataFrame({
        "loan_id": np.repeat(picked["loan_id"].to_numpy(dtype=np.int64), items),
        "total": np.repeat(total, items),
        "weight": rng.uniform(0.2, 1.0, size=items.sum()),
    })
    rows["weight"] /= rows.groupby("loan_id")["weight"].transform("sum")
    rows["value_cents"] = np.maximum(np.rint(rows["total"] * rows["weight"]), 1).astype(np.int64)
    rows.insert(0, "collateral_id", np.arange(1, len(rows) + 1))
    return rows[["collateral_id", "loan_id", "value_cents"]]


def build_guarantors(loans: pd.DataFrame, passports: np.ndarray,
                     rng: np.random.Generator) -> pd.DataFrame:
    """Один или два поручителя у 45% займов. Паспорта не пересекаются с заёмщиками."""
    picked = loans[rng.random(len(loans)) < GUARANTOR_SHARE]
    count = np.where(rng.random(len(picked)) < 0.2, 2, 1)
    total = count.sum()
    genders = np.where(rng.random(total) < 0.5, "male", "female")
    return pd.DataFrame({
        "guarantor_id": np.arange(1, total + 1),
        "loan_id": np.repeat(picked["loan_id"].to_numpy(dtype=np.int64), count),
        "full_name": full_names(genders, rng),
        "passport": passports[:total],
        "phone": phones(total, rng),
    })


# ---------------------------------------------------------------------------
# Загрузка
# ---------------------------------------------------------------------------

def money(cents) -> pd.Series:
    return pd.Series(np.asarray(cents) / 100)


def iso_date(series: pd.Series) -> pd.Series:
    return pd.Series(series).dt.strftime("%Y-%m-%d")


def copy_frame(cursor: psycopg.Cursor, table: str, frame: pd.DataFrame) -> None:
    """COPY в формате CSV: пустое поле без кавычек становится null."""
    columns = ", ".join(frame.columns)
    with cursor.copy(f"copy {table} ({columns}) from stdin with (format csv)") as copy:
        for start in range(0, len(frame), COPY_CHUNK_ROWS):
            chunk = frame.iloc[start:start + COPY_CHUNK_ROWS]
            copy.write(chunk.to_csv(header=False, index=False, float_format="%.2f"))
    log(f"{table}: {len(frame):,} строк")


def existing_tables(cursor: psycopg.Cursor) -> set[str]:
    cursor.execute(
        """
        select table_name
        from information_schema.tables
        where table_schema = 'public'
        """
    )
    return {name for (name,) in cursor.fetchall()}


def load(dsn: str, frames: dict[str, pd.DataFrame]) -> None:
    with psycopg.connect(dsn) as connection:
        with connection.transaction(), connection.cursor() as cursor:
            missing = set(TABLES_IN_LOAD_ORDER) - existing_tables(cursor)
            if missing:
                sys.exit(f"Нет таблиц {sorted(missing)}. Сначала выполните sql/schema.sql.")

            # Триггеры администратора (лимит 50% и аудит) на время загрузки
            # отключаем: иначе 5% «нарушителей» оборвут загрузку, а журнал
            # получит миллионы строк. Внешние ключи остаются включёнными.
            for table in TABLES_IN_LOAD_ORDER:
                cursor.execute(f"alter table {table} disable trigger user")

            cursor.execute(
                f"truncate {', '.join(TABLES_IN_LOAD_ORDER)} restart identity cascade"
            )
            for table in TABLES_IN_LOAD_ORDER:
                copy_frame(cursor, table, frames[table])

            for table, column in IDENTITY_COLUMNS.items():
                cursor.execute(
                    f"""
                    select setval(
                        pg_get_serial_sequence('{table}', '{column}'),
                        coalesce(max({column}), 1),
                        max({column}) is not null
                    )
                    from {table}
                    """
                )
            for table in TABLES_IN_LOAD_ORDER:
                cursor.execute(f"alter table {table} enable trigger user")

        # Витрина — read model: после записи в базовые таблицы её пересчитываем.
        connection.autocommit = True
        with connection.cursor() as cursor:
            cursor.execute("select to_regclass('public.mv_borrower_risk') is not null")
            if cursor.fetchone()[0]:
                cursor.execute("refresh materialized view mv_borrower_risk")
                log("mv_borrower_risk пересчитана")
            cursor.execute("vacuum analyze")
            log("vacuum analyze выполнен")


def build_frames(limit: int | None, schedule_share: float, seed: int) -> dict[str, pd.DataFrame]:
    random.seed(seed)
    Faker.seed(seed)
    rng = np.random.default_rng(seed)

    log(f"читаю CSV из {RAW_DIR}" + (f", первые {limit:,} займов" if limit else ""))
    kiva = read_kiva(limit)
    loans = kiva["loans"]
    dictionaries = build_dictionaries(kiva)

    # Дата среза — последняя публикация в загруженных строках, как в queries.sql.
    snapshot = loans["posted_date"].max()
    log(f"займов: {len(loans):,}, дата среза: {snapshot.date()}")

    loans["borrower_id"] = assign_borrowers(loans, rng)
    borrowers = build_borrowers(loans, rng)
    financials = build_financials(loans, snapshot, rng)
    schedule = build_schedule(loans, snapshot, schedule_share, rng)
    loans["outstanding_cents"] = outstanding_cents(loans, schedule, snapshot, rng)
    collaterals = build_collaterals(loans, rng)
    guarantor_passports = unique_passports(len(loans), rng)
    # Паспорта поручителей не должны совпасть с паспортами заёмщиков.
    guarantor_passports = guarantor_passports[
        ~pd.Series(guarantor_passports).isin(borrowers["passport"]).to_numpy()
    ]
    guarantors = build_guarantors(loans, guarantor_passports, rng)

    loans = (
        loans
        .merge(dictionaries["countries"][["country_id", "country_name"]], on="country_name")
        .merge(dictionaries["sectors"], on="sector_name")
        .merge(dictionaries["activities"], on=["sector_id", "activity_name"])
        .sort_values("loan_id")
        .reset_index(drop=True)
    )

    return {
        **dictionaries,
        "borrowers": borrowers,
        "borrower_financials": pd.DataFrame({
            "borrower_id": financials["borrower_id"].to_numpy(),
            "financial_year": financials["financial_year"].to_numpy(),
            "revenue": money(financials["revenue_cents"]),
            "net_profit": money(financials["profit_cents"]),
        }),
        "loans": pd.DataFrame({
            "loan_id": loans["loan_id"],
            "borrower_id": loans["borrower_id"],
            "country_id": loans["country_id"],
            "region_name": loans["region_name"],
            "activity_id": loans["activity_id"],
            "partner_id": loans["partner_id"],
            "theme_id": loans["theme_id"],
            "loan_amount": money(loans["loan_cents"]),
            "funded_amount": money(loans["funded_cents"]),
            "outstanding_amount": money(loans["outstanding_cents"]),
            "posted_date": iso_date(loans["posted_date"]),
            "disbursed_date": iso_date(loans["disbursed_date"]),
            "funded_date": iso_date(loans["funded_date"]),
            "term_in_months": loans["term_in_months"],
        }),
        "guarantors": guarantors,
        "collaterals": pd.DataFrame({
            "collateral_id": collaterals["collateral_id"].to_numpy(),
            "loan_id": collaterals["loan_id"].to_numpy(),
            "collateral_value": money(collaterals["value_cents"]),
        }),
        "payment_schedule": pd.DataFrame({
            "loan_id": schedule["loan_id"].to_numpy(),
            "installment_no": schedule["installment_no"].to_numpy(),
            "due_date": iso_date(schedule["due_date"]).to_numpy(),
            "payment_amount": money(schedule["payment_cents"]),
            "paid_date": iso_date(schedule["paid_date"]).to_numpy(),
        }),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--limit", type=int, help="загрузить только первые N займов")
    parser.add_argument("--schedule-share", type=float, default=0.2,
                        help="доля выданных займов с графиком платежей (по умолчанию 0.2)")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--dsn", default=os.environ.get("KIVA_DSN", DEFAULT_DSN))
    args = parser.parse_args()

    started = time.monotonic()
    frames = build_frames(args.limit, args.schedule_share, args.seed)
    load(args.dsn, frames)
    log(f"готово за {time.monotonic() - started:.0f} с")


if __name__ == "__main__":
    main()
