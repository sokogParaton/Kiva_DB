"""EXPLAIN (ANALYZE, BUFFERS) для запросов из sql/queries.sql.

Для каждого запроса делает один «холодный» прогон и три «тёплых»,
сохраняет планы в docs/explain/<label>/ и сводку в summary.csv.

Холодный кэш: перед холодным прогоном каждого запроса выполняется
--restart-cmd (например, "docker compose restart db"). Перезапуск
очищает shared buffers PostgreSQL. Кэш файлов ОС он не очищает:
на Linux для этого нужен echo 3 > /proc/sys/vm/drop_caches, на macOS
sudo purge, на Windows/Docker Desktop перезапуск виртуальной машины.

    python python/explain_runner.py before --restart-cmd "docker compose restart db"
    psql -f sql/indexes.sql
    python python/explain_runner.py after --restart-cmd "docker compose restart db"
"""

from __future__ import annotations

import argparse
import csv
import os
import re
import statistics
import subprocess
import time
from pathlib import Path

import psycopg

ROOT = Path(__file__).resolve().parent.parent
QUERIES_FILE = ROOT / "sql" / "queries.sql"
OUTPUT_DIR = ROOT / "docs" / "explain"
DEFAULT_DSN = "postgresql://postgres:postgres@localhost:5433/kiva"
DEFAULT_QUERIES = [1, 2, 3, 6, 7]
WARM_RUNS = 3


def read_queries() -> dict[int, str]:
    """Делит queries.sql по заголовкам вида '-- 1. ...'."""
    blocks = re.split(r"(?m)^(?=-- \d+\.)", QUERIES_FILE.read_text())
    queries = {}
    for block in blocks:
        match = re.match(r"-- (\d+)\.", block)
        if match:
            queries[int(match.group(1))] = block.strip().rstrip(";")
    return queries


def wait_for_server(dsn: str, timeout: float = 60) -> None:
    deadline = time.monotonic() + timeout
    while True:
        try:
            psycopg.connect(dsn).close()
            return
        except psycopg.OperationalError:
            if time.monotonic() > deadline:
                raise
            time.sleep(1)


def buffer_count(line: str, kind: str) -> int:
    match = re.search(rf"\b{kind}=(\d+)", line)
    return int(match.group(1)) if match else 0


def explain(dsn: str, query: str) -> tuple[str, dict]:
    """Один прогон EXPLAIN: и сохранённый план, и цифры берутся из него.

    Первая строка Buffers относится к корневому узлу и включает все
    дочерние. Строка Buffers из раздела Planning идёт позже.
    """
    with psycopg.connect(dsn) as connection, connection.cursor() as cursor:
        cursor.execute(f"explain (analyze, buffers) {query}")
        text = "\n".join(line for (line,) in cursor.fetchall())
    root_buffers = next(
        (line for line in text.splitlines() if line.strip().startswith("Buffers:")), ""
    )
    shared = root_buffers.split("temp")[0]
    temp = root_buffers.partition("temp")[2]
    return text, {
        "execution_ms": float(re.search(r"Execution Time: ([\d.]+) ms", text).group(1)),
        "shared_hit": buffer_count(shared, "hit"),
        "shared_read": buffer_count(shared, "read"),
        "temp_written": buffer_count(temp, "written"),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("label", help="before или after")
    parser.add_argument("--queries", type=int, nargs="+", default=DEFAULT_QUERIES)
    parser.add_argument("--restart-cmd", help="команда перезапуска сервера перед холодным прогоном")
    parser.add_argument("--dsn", default=os.environ.get("KIVA_DSN", DEFAULT_DSN))
    args = parser.parse_args()

    queries = read_queries()
    output = OUTPUT_DIR / args.label
    output.mkdir(parents=True, exist_ok=True)
    summary = []

    for number in args.queries:
        query = queries[number]
        if args.restart_cmd:
            subprocess.run(args.restart_cmd, shell=True, check=True, capture_output=True)
            wait_for_server(args.dsn)

        cold_text, cold = explain(args.dsn, query)
        warm = [explain(args.dsn, query) for _ in range(WARM_RUNS)]
        warm_text, warm_last = warm[-1]

        (output / f"q{number}_cold.txt").write_text(cold_text + "\n")
        (output / f"q{number}_warm.txt").write_text(warm_text + "\n")
        row = {
            "query": number,
            "cold_ms": round(cold["execution_ms"], 1),
            "cold_shared_read": cold["shared_read"],
            "warm_ms_median": round(statistics.median(m["execution_ms"] for _, m in warm), 1),
            "warm_shared_hit": warm_last["shared_hit"],
            "warm_temp_written": warm_last["temp_written"],
        }
        summary.append(row)
        print(row, flush=True)

    with open(output / "summary.csv", "w", newline="") as file:
        writer = csv.DictWriter(file, fieldnames=summary[0].keys())
        writer.writeheader()
        writer.writerows(summary)


if __name__ == "__main__":
    main()
