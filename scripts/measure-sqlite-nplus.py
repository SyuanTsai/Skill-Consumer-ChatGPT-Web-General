#!/usr/bin/env python3
"""Run a deterministic SQLite N+1 query-count comparison for SYP-222."""

from __future__ import annotations

import json
import platform
import sqlite3
import statistics
import time


DATASET_SIZES = (10, 100, 500)
SAMPLE_COUNT = 5
HOLDINGS_PER_ACCOUNT = 3


class QueryCounter:
    def __init__(self) -> None:
        self.count = 0

    def reset(self) -> None:
        self.count = 0

    def trace(self, statement: str) -> None:
        if statement.lstrip().upper().startswith("SELECT"):
            self.count += 1


def seed(connection: sqlite3.Connection) -> None:
    connection.executescript(
        """
        CREATE TABLE accounts (
            id INTEGER PRIMARY KEY,
            name TEXT NOT NULL
        );
        CREATE TABLE holdings (
            id INTEGER PRIMARY KEY,
            account_id INTEGER NOT NULL REFERENCES accounts(id),
            label TEXT NOT NULL
        );
        CREATE INDEX ix_holdings_account_id ON holdings(account_id);
        """
    )
    connection.executemany(
        "INSERT INTO accounts(id, name) VALUES (?, ?)",
        ((account_id, f"Account {account_id}") for account_id in range(1, 1001)),
    )
    connection.executemany(
        "INSERT INTO holdings(id, account_id, label) VALUES (?, ?, ?)",
        (
            (
                (account_id - 1) * HOLDINGS_PER_ACCOUNT + holding_number,
                account_id,
                f"Holding {account_id}-{holding_number}",
            )
            for account_id in range(1, 1001)
            for holding_number in range(1, HOLDINGS_PER_ACCOUNT + 1)
        ),
    )
    connection.commit()


def read_n_plus_one(connection: sqlite3.Connection, size: int) -> list[tuple[int, str, list[str]]]:
    accounts = connection.execute(
        "SELECT id, name FROM accounts ORDER BY id LIMIT ?", (size,)
    ).fetchall()
    return [
        (
            account_id,
            name,
            [
                row[0]
                for row in connection.execute(
                    "SELECT label FROM holdings WHERE account_id = ? ORDER BY id",
                    (account_id,),
                ).fetchall()
            ],
        )
        for account_id, name in accounts
    ]


def read_joined(connection: sqlite3.Connection, size: int) -> list[tuple[int, str, list[str]]]:
    rows = connection.execute(
        """
        SELECT a.id, a.name, h.label
        FROM accounts AS a
        LEFT JOIN holdings AS h ON h.account_id = a.id
        WHERE a.id IN (SELECT id FROM accounts ORDER BY id LIMIT ?)
        ORDER BY a.id, h.id
        """,
        (size,),
    ).fetchall()

    results: list[tuple[int, str, list[str]]] = []
    for account_id, name, label in rows:
        if not results or results[-1][0] != account_id:
            results.append((account_id, name, []))
        if label is not None:
            results[-1][2].append(label)
    return results


def measure(
    connection: sqlite3.Connection,
    counter: QueryCounter,
    mode: str,
    size: int,
) -> tuple[list[tuple[int, str, list[str]]], dict[str, object]]:
    reader = read_n_plus_one if mode == "n-plus-one" else read_joined
    elapsed_ms: list[float] = []
    query_counts: list[int] = []
    last_result: list[tuple[int, str, list[str]]] = []

    reader(connection, size)  # Warm-up is excluded from measured samples.
    for _ in range(SAMPLE_COUNT):
        counter.reset()
        started = time.perf_counter_ns()
        last_result = reader(connection, size)
        elapsed_ms.append((time.perf_counter_ns() - started) / 1_000_000)
        query_counts.append(counter.count)

    return last_result, {
        "mode": mode,
        "rows": size,
        "samples": SAMPLE_COUNT,
        "queryCounts": query_counts,
        "queryCountMin": min(query_counts),
        "queryCountMax": max(query_counts),
        "elapsedMs": [round(value, 6) for value in elapsed_ms],
        "elapsedMeanMs": round(statistics.fmean(elapsed_ms), 6),
        "elapsedMinMs": round(min(elapsed_ms), 6),
        "elapsedMaxMs": round(max(elapsed_ms), 6),
    }


def main() -> None:
    connection = sqlite3.connect(":memory:")
    seed(connection)

    # Register only after Arrange/seed completes, so setup statements are excluded.
    counter = QueryCounter()
    connection.set_trace_callback(counter.trace)

    measurements: list[dict[str, object]] = []
    for size in DATASET_SIZES:
        n_plus_one_result, n_plus_one = measure(connection, counter, "n-plus-one", size)
        joined_result, joined = measure(connection, counter, "single-join", size)

        expected_query_count = size + 1
        if n_plus_one["queryCountMin"] != expected_query_count or n_plus_one["queryCountMax"] != expected_query_count:
            raise AssertionError(f"Unexpected N+1 query count for {size} rows")
        if joined["queryCountMin"] != 1 or joined["queryCountMax"] != 1:
            raise AssertionError(f"Joined query count is not fixed for {size} rows")
        if n_plus_one_result != joined_result:
            raise AssertionError(f"Result mismatch for {size} rows")

        n_plus_one["correctnessMatch"] = True
        joined["correctnessMatch"] = True
        measurements.extend((n_plus_one, joined))

    report = {
        "schemaVersion": 1,
        "purpose": "SYP-222 verify-data-access-performance reproducible N+1 validation",
        "scope": "Synthetic deterministic SQLite harness; not a production workload benchmark",
        "environment": {
            "python": platform.python_version(),
            "sqlite": sqlite3.sqlite_version,
            "database": "SQLite in-memory",
        },
        "arrange": {
            "accountsSeeded": 1000,
            "holdingsPerAccount": HOLDINGS_PER_ACCOUNT,
            "queryCounterRegisteredAfterSeed": True,
            "warmUpExcluded": True,
        },
        "measurements": measurements,
        "conclusion": {
            "nPlusOneObserved": True,
            "nPlusOneQueryFormula": "rows + 1",
            "singleJoinBound": 1,
            "returnedDataEquivalent": True,
            "elapsedTimeUsedAsCiThreshold": False,
        },
    }
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
