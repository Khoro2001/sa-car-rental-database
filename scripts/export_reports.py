"""Export the reporting views to CSV for the dashboard and Power BI, and draw the ER diagram."""
import json
from decimal import Decimal
import os
import pathlib
import sys

import pandas as pd
import psycopg

ROOT = pathlib.Path(__file__).resolve().parents[1]
DSN = os.environ.get("RENTAL_DSN", "host=/tmp/pg user=postgres dbname=rental_dev")
OUT = ROOT / "data" / "reports"
VIEWS = ["reservation_facts", "monthly_revenue", "monthly_utilisation", "lost_demand", "branch_flows",
         "fleet_status", "customer_value", "overdue_rentals", "reconciliation_exceptions"]


def erd(con) -> str:
    """Mermaid ER diagram of the operational schema, read from the system catalogue."""
    cols = con.execute("""
        SELECT c.table_name, c.column_name, c.udt_name,
               EXISTS (SELECT 1 FROM information_schema.key_column_usage k JOIN information_schema.table_constraints t
                         USING (constraint_schema, constraint_name)
                        WHERE t.constraint_type = 'PRIMARY KEY' AND k.table_schema = 'rental'
                          AND k.table_name = c.table_name AND k.column_name = c.column_name) AS pk
          FROM information_schema.columns c
          JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
         WHERE c.table_schema = 'rental' AND t.table_type = 'BASE TABLE' AND c.table_name <> 'audit_log'
         ORDER BY c.table_name, c.ordinal_position""").fetchall()
    fks = con.execute("""
        SELECT DISTINCT cl.relname, rf.relname
          FROM pg_constraint k JOIN pg_class cl ON cl.oid = k.conrelid JOIN pg_class rf ON rf.oid = k.confrelid
         WHERE k.contype = 'f' AND cl.relnamespace = 'rental'::regnamespace AND cl.relname <> rf.relname
         ORDER BY 1, 2""").fetchall()
    lines = ["erDiagram"]
    for child, parent in fks:
        lines.append(f"    {parent} ||--o{{ {child} : has")
    table = None
    for t, c, typ, pk in cols:
        if t != table:
            if table:
                lines.append("    }")
            lines.append(f"    {t} {{")
            table = t
        lines.append(f"        {typ.lstrip('_')} {c}{' PK' if pk else ''}")
    lines.append("    }")
    return "\n".join(lines)


def main(dsn=DSN):
    OUT.mkdir(parents=True, exist_ok=True)
    with psycopg.connect(dsn) as con:
        con.execute("SET timezone = 'Africa/Johannesburg'")
        for v in VIEWS:
            cur = con.execute(f"SELECT * FROM reporting.{v}")
            df = pd.DataFrame(cur.fetchall(), columns=[d.name for d in cur.description])
            df.to_csv(OUT / f"{v}.csv", index=False)
            print(f"{v}: {len(df):,} rows")
        cur = con.execute("SELECT * FROM reporting.kpi_summary")
        kpi = dict(zip([d.name for d in cur.description], cur.fetchone()))
        counts = dict(con.execute("""SELECT relname, n_live_tup FROM pg_stat_user_tables WHERE schemaname = 'rental'""").fetchall())
        kpi["table_rows"] = {k: counts[k] for k in sorted(counts)}
        kpi["functions"] = con.execute("SELECT count(*) FROM pg_proc WHERE pronamespace = 'rental'::regnamespace").fetchone()[0]
        kpi["reporting_views"] = con.execute("SELECT count(*) FROM pg_views WHERE schemaname = 'reporting'").fetchone()[0]
        (OUT / "kpi_summary.json").write_text(json.dumps(kpi, indent=2, default=lambda o: float(o) if isinstance(o, Decimal) else str(o)))
        (ROOT / "docs" / "erd.md").write_text("# Entity-relationship diagram\n\nGenerated from the live database catalogue "
                                              "by `scripts/export_reports.py` (the audit log is left out for readability).\n\n"
                                              "```mermaid\n" + erd(con) + "\n```\n")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else DSN)
