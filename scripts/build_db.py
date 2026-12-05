"""Create (or re-create) the database and apply every SQL file in db/ in order."""
import os
import pathlib
import sys

import psycopg

ROOT = pathlib.Path(__file__).resolve().parents[1]
DSN = os.environ.get("RENTAL_DSN", "host=/tmp/pg user=postgres dbname=rental_dev")


def build(dsn: str = DSN) -> None:
    with psycopg.connect(dsn, autocommit=True) as con:
        con.execute("SET client_min_messages = warning")
        con.execute("ALTER DATABASE " + con.info.dbname + " SET timezone = 'Africa/Johannesburg'")
        con.execute("SET timezone = 'Africa/Johannesburg'")
        for path in sorted((ROOT / "db").glob("*.sql")):
            con.execute(path.read_text())
            print(f"applied {path.name}")


if __name__ == "__main__":
    build(sys.argv[1] if len(sys.argv) > 1 else DSN)
