"""Measure what each index is worth: run its query with the index and without it.

Each query runs 15 times per case and the median execution time is reported. The
"without" case drops the index inside a transaction that is rolled back, so the
database is never left without it. Results are written to docs/performance.md.
"""
import os
import pathlib
import statistics
import sys

import psycopg

ROOT = pathlib.Path(__file__).resolve().parents[1]
DSN = os.environ.get("RENTAL_DSN", "host=/tmp/pg user=postgres dbname=rental_dev")
RUNS = 15

CASES = [
    ("Find free cars for a booking (runs on every booking request)", "reservation_vehicle_pickup_idx",
     "SELECT * FROM rental.available_vehicles('ECON', 1::smallint, 1::smallint, now() + interval '7 days', "
     "now() + interval '10 days', now())"),
    ("Today's pickups at one branch (counter screen)", "reservation_live_pickups_idx",
     "SELECT reservation_id, reference, pickup_at FROM rental.reservation WHERE pickup_branch_id = 1 "
     "AND status IN ('booked', 'active') AND pickup_at >= current_date AND pickup_at < current_date + 1"),
    ("A customer's rental history", "reservation_customer_idx",
     "SELECT reference, pickup_at, status FROM rental.reservation WHERE customer_id = {customer} "
     "ORDER BY pickup_at DESC LIMIT 10"),
    ("Invoice lines for one reservation", "charge_line_reservation_idx",
     "SELECT charge_type, amount FROM rental.charge_line WHERE reservation_id = {reservation}"),
    ("Revenue for one month (BRIN index on a time-ordered table)", "charge_line_created_brin",
     "SELECT sum(amount) FROM rental.charge_line WHERE created_at >= date_trunc('month', now()) - interval '6 months' "
     "AND created_at < date_trunc('month', now()) - interval '5 months'"),
]


def timed(con, sql):
    times, plan = [], None
    for _ in range(RUNS):
        row = con.execute("EXPLAIN (ANALYZE, FORMAT JSON) " + sql).fetchone()[0][0]
        times.append(row["Execution Time"])
        plan = plan or row["Plan"]
    return statistics.median(times), plan


def scan_types(plan, out=None):
    out = out if out is not None else []
    out.append(plan["Node Type"] + (f" on {plan['Relation Name']}" if "Relation Name" in plan else ""))
    for child in plan.get("Plans", []):
        scan_types(child, out)
    scans = [n for n in out if "Scan" in n and " on " in n]
    # show the scan on the table the index belongs to
    return [n for n in scans if n.endswith((" reservation", " charge_line"))] or scans


def main(dsn=DSN):
    with psycopg.connect(dsn) as con:
        con.execute("ANALYZE")
        con.commit()
        customer = con.execute("SELECT customer_id FROM rental.reservation GROUP BY 1 ORDER BY count(*) DESC LIMIT 1").fetchone()[0]
        reservation = con.execute("SELECT max(reservation_id) FROM rental.charge_line").fetchone()[0]
        sizes = dict(con.execute("""SELECT relname, n_live_tup FROM pg_stat_user_tables WHERE schemaname = 'rental'""").fetchall())
        rows = []
        for title, index, sql in CASES:
            sql = sql.format(customer=customer, reservation=reservation)
            with_ms, with_plan = timed(con, sql)
            con.execute(f"DROP INDEX rental.{index}")
            without_ms, without_plan = timed(con, sql)
            con.rollback()                                   # the index comes back
            size = con.execute(f"SELECT pg_size_pretty(pg_relation_size('rental.{index}'))").fetchone()[0]
            rows.append((title, index, size, without_ms, with_ms, scan_types(without_plan)[0], scan_types(with_plan)[0]))
            print(f"{index}: {without_ms:.2f} ms -> {with_ms:.2f} ms")

    lines = ["# Index performance", "",
             "Measured on the simulated data set by `scripts/benchmark.py`, which the pipeline re-runs on every build. "
             f"Each query ran {RUNS} times with the index and {RUNS} times without it (the index is dropped inside a "
             "transaction and rolled back). Times are medians of PostgreSQL's own execution time.", "",
             f"Data size: {sizes.get('reservation', 0):,} reservations, {sizes.get('charge_line', 0):,} invoice lines, "
             f"{sizes.get('audit_log', 0):,} audit rows.", "",
             "| Query | Index | Index size | Without index | With index | Faster by | Plan without → with |",
             "|---|---|---|---:|---:|---:|---|"]
    for title, index, size, wo, wi, p_wo, p_wi in rows:
        lines.append(f"| {title} | `{index}` | {size} | {wo:.3f} ms | {wi:.3f} ms | {wo / max(wi, 0.001):.0f}× | {p_wo} → {p_wi} |")
    lines += ["", "## Notes", "",
              "- **Availability search** runs on every booking request, once per candidate car. Without the composite "
              "index on `(vehicle_id, pickup_at)` each check scans the whole reservation table, so the cost grows with "
              "every booking ever made. With it, each check reads a few index entries.",
              "- **Partial index for live bookings.** Only `booked` and `active` rows are indexed, so the index stays small "
              "even as completed history grows.",
              "- **Foreign keys are not indexed automatically in PostgreSQL.** `charge_line.reservation_id` is the "
              "classic case: without an index, opening one invoice scans every invoice line.",
              "- **BRIN index.** Invoice lines are written in time order and never updated, so a block-range index a few "
              "kilobytes in size lets date-range queries skip most of the table. A B-tree on the same column is dozens of times larger.",
              "- At this data size every query is already fast. The point is how the cost grows: the unindexed versions "
              "scale with the size of the table, the indexed ones barely move.", ""]
    (ROOT / "docs" / "performance.md").write_text("\n".join(lines))


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else DSN)
