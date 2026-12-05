"""Tests for the database rules. Each test runs against a freshly built database."""
from __future__ import annotations

import os
import sys
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

import psycopg
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from build_db import build  # noqa: E402

SAST = ZoneInfo("Africa/Johannesburg")
ADMIN_DSN = os.environ.get("RENTAL_ADMIN_DSN", "host=/tmp/pg user=postgres dbname=postgres")
TEST_DB = "rental_test"
T0 = datetime(2026, 3, 2, 9, 0, tzinfo=SAST)         # a Monday outside any season


def dsn(db=TEST_DB, user="postgres"):
    base = dict(p.split("=") for p in ADMIN_DSN.split())
    base.update(dbname=db, user=user)
    return " ".join(f"{k}={v}" for k, v in base.items())


@pytest.fixture(scope="session")
def database():
    with psycopg.connect(ADMIN_DSN, autocommit=True) as admin:
        admin.execute(f"DROP DATABASE IF EXISTS {TEST_DB} WITH (FORCE)")
        admin.execute(f"CREATE DATABASE {TEST_DB}")
    build(dsn())
    return dsn()


@pytest.fixture
def db(database):
    """A connection inside a transaction that is rolled back after each test."""
    with psycopg.connect(database) as con:
        con.execute("SET timezone = 'Africa/Johannesburg'")
        seed(con)
        yield con
        con.rollback()


def seed(con):
    con.execute("""
        INSERT INTO rental.vehicle (registration, vin, model_id, model_year, home_branch_id, current_branch_id, acquired_on,
                                    odometer_km, last_service_km)
        SELECT 'TS ' || lpad(g::text, 2, '0') || ' AA GP', rpad('TSTVXN' || g, 17, '0'), m.model_id, 2025, 1, 1, '2025-01-01', 1000, 1000
          FROM generate_series(1, 2) g, rental.vehicle_model m WHERE m.make = 'Suzuki' AND m.model = 'Swift';
        INSERT INTO rental.vehicle (registration, vin, model_id, model_year, home_branch_id, current_branch_id, acquired_on,
                                    odometer_km, last_service_km)
        SELECT 'TS 50 BB GP', 'TSTVXNCMP00000001', model_id, 2025, 1, 1, '2025-01-01', 1000, 1000
          FROM rental.vehicle_model WHERE make = 'Hyundai' AND model = 'i20';
        INSERT INTO rental.customer (first_name, last_name, email, phone, date_of_birth, licence_number, licence_expiry, created_at)
        VALUES ('Adult', 'Driver', 'adult@example.com', '+27821234567', '1985-05-05', 'LIC001', '2030-01-01', '2025-01-01'),
               ('Young', 'Driver', 'young@example.com', '+27821234568', '2006-05-05', 'LIC002', '2030-01-01', '2025-01-01'),
               ('Expiring', 'Driver', 'exp@example.com', '+27821234569', '1980-01-01', 'LIC003', '2026-03-03', '2025-01-01');
        INSERT INTO rental.employee (branch_id, full_name, job_role, db_username) VALUES
               (1, 'JNB Agent', 'agent', 'agent_jnb'), (4, 'CPT Agent', 'agent', 'agent_cpt');
    """)


def cust(con, email):
    return con.execute("SELECT customer_id FROM rental.customer WHERE email = %s", (email,)).fetchone()[0]


def book(con, category="ECON", start=T0, days=3, pickup=1, ret=1, customer="adult@example.com", extras=(), as_of=None):
    return con.execute(
        "SELECT rental.create_reservation(%s::int,%s,%s::smallint,%s::smallint,%s,%s,%s::text[],NULL,%s)",
        (cust(con, customer), category, pickup, ret, start, start + timedelta(days=days), list(extras),
         as_of or start - timedelta(days=5))).fetchone()[0]


def sqlstate(con, sql, params=()):
    with pytest.raises(psycopg.Error) as e, con.transaction():
        con.execute(sql, params)
    return e.value.sqlstate


# ---------- Pricing ---------------------------------------------------------------------
def test_quote_uses_rate_and_season_for_each_day(db):
    # 30 Nov 2026 is normal price; 1 Dec starts the summer season (x1.35)
    rows = db.execute("""SELECT charge_type::text, amount FROM rental.quote('ECON', 1::smallint, 1::smallint,
                         '2026-11-30 10:00+02', '2026-12-02 10:00+02')""").fetchall()
    assert [(t, float(a)) for t, a in rows] == [("base", pytest.approx(423 + 423 * 1.35))]


def test_price_change_applies_from_its_start_date(db):
    rows = db.execute("""SELECT amount FROM rental.quote('ECON', 1::smallint, 1::smallint,
                         '2025-12-31 10:00+02', '2026-01-01 10:00+02')""").fetchall()
    assert float(rows[0][0]) == pytest.approx(399 * 1.35)   # one day, priced on 31 Dec 2025 at the old rate


def test_one_way_fee_depends_on_province(db):
    same = db.execute("SELECT amount FROM rental.quote('ECON',1::smallint,2::smallint,%s,%s) WHERE charge_type='one_way'",
                      (T0, T0 + timedelta(days=1))).fetchone()[0]
    other = db.execute("SELECT amount FROM rental.quote('ECON',1::smallint,4::smallint,%s,%s) WHERE charge_type='one_way'",
                       (T0, T0 + timedelta(days=1))).fetchone()[0]
    assert (same, other) == (450, 1850)


def test_extras_are_capped(db):
    amount = db.execute("""SELECT amount FROM rental.quote('ECON',1::smallint,1::smallint,%s,%s,ARRAY['GPS'])
                           WHERE charge_type = 'extra'""", (T0, T0 + timedelta(days=20))).fetchone()[0]
    assert amount == 600                              # 20 x R60 = R1,200, capped at R600


# ---------- Booking rules ---------------------------------------------------------------
def test_same_car_cannot_be_double_booked(db):
    rid = book(db)
    car = db.execute("SELECT vehicle_id FROM rental.reservation WHERE reservation_id = %s", (rid,)).fetchone()[0]
    state = sqlstate(db, """INSERT INTO rental.reservation (customer_id, category_code, vehicle_id, pickup_branch_id,
                            return_branch_id, pickup_at, return_at, quoted_total, created_at)
                            VALUES (%s,'ECON',%s,1,1,%s,%s,0,%s)""",
                     (cust(db, "adult@example.com"), car, T0 + timedelta(days=1), T0 + timedelta(days=4), T0 - timedelta(days=1)))
    assert state == "23P01"                           # exclusion_violation from no_double_booking


def test_booking_uses_next_free_car_then_refuses(db):
    a, b = book(db), book(db)
    cars = db.execute("SELECT count(DISTINCT vehicle_id) FROM rental.reservation WHERE reservation_id IN (%s,%s)", (a, b)).fetchone()[0]
    assert cars == 2
    assert sqlstate(db, "SELECT rental.create_reservation(%s::int,'ECON',1::smallint,1::smallint,%s,%s,'{}',NULL,%s)",
                    (cust(db, "adult@example.com"), T0, T0 + timedelta(days=3), T0 - timedelta(days=5))) == "RN001"


def test_driver_under_21_is_refused(db):
    assert sqlstate(db, "SELECT rental.create_reservation(%s::int,'ECON',1::smallint,1::smallint,%s,%s,'{}',NULL,%s)",
                    (cust(db, "young@example.com"), T0, T0 + timedelta(days=2), T0 - timedelta(days=1))) == "RN002"


def test_licence_must_be_valid_until_return(db):
    assert sqlstate(db, "SELECT rental.create_reservation(%s::int,'ECON',1::smallint,1::smallint,%s,%s,'{}',NULL,%s)",
                    (cust(db, "exp@example.com"), T0, T0 + timedelta(days=3), T0 - timedelta(days=1))) == "RN003"


def test_refusals_are_logged_as_lost_demand(db):
    db.execute("SELECT rental.try_reservation(%s::int,'ECON',1::smallint,1::smallint,%s,%s,'{}',NULL,%s)",
               (cust(db, "young@example.com"), T0, T0 + timedelta(days=2), T0 - timedelta(days=1)))
    assert db.execute("SELECT reason_code FROM rental.booking_rejection").fetchall() == [("RN002",)]


# ---------- Rental lifecycle ------------------------------------------------------------
def test_full_rental_with_late_return_excess_km_and_fuel(db):
    rid = book(db, days=2)
    db.execute("SELECT rental.pickup(%s::bigint, %s, 100::smallint)", (rid, T0))
    out = db.execute("SELECT odometer_out FROM rental.rental WHERE reservation_id = %s", (rid,)).fetchone()[0]
    # 5 hours late (one late day), 900 km (allowance 200 x 3 days = 600), tank at half
    total = db.execute("SELECT rental.return_vehicle(%s::bigint, %s, %s::int, 50::smallint)",
                       (rid, T0 + timedelta(days=2, hours=5), out + 900)).fetchone()[0]
    lines = dict(db.execute("SELECT charge_type::text, amount FROM rental.charge_line WHERE reservation_id = %s", (rid,)).fetchall())
    assert lines["base"] == 2 * 423
    assert lines["late_return"] == pytest.approx(423 * 1.25)
    assert lines["excess_km"] == pytest.approx(300 * 2.65)
    assert lines["fuel"] == pytest.approx(18.5 * 24.50 + 150)      # half of a 37-litre tank
    assert total == pytest.approx(sum(lines.values()))
    assert db.execute("SELECT count(*) FROM reporting.reconciliation_exceptions").fetchone()[0] == 0


def test_free_upgrade_when_booked_category_is_not_ready(db):
    rid = book(db)
    db.execute("UPDATE rental.vehicle SET status = 'maintenance' WHERE vehicle_id IN (SELECT v.vehicle_id FROM rental.vehicle v "
               "JOIN rental.vehicle_model m USING (model_id) WHERE m.category_code = 'ECON')")
    db.execute("SELECT rental.pickup(%s::bigint, %s)", (rid, T0))
    upgraded, cat = db.execute("""SELECT a.was_upgraded, m.category_code FROM rental.rental a JOIN rental.vehicle v USING (vehicle_id)
                                  JOIN rental.vehicle_model m USING (model_id) WHERE a.reservation_id = %s""", (rid,)).fetchone()
    assert upgraded and cat == "COMP"


def test_late_cancellation_costs_one_day_early_is_free(db):
    early, late = book(db), book(db)
    assert db.execute("SELECT rental.cancel_reservation(%s::bigint, %s)", (early, T0 - timedelta(days=2))).fetchone()[0] == 0
    assert db.execute("SELECT rental.cancel_reservation(%s::bigint, %s)", (late, T0 - timedelta(hours=3))).fetchone()[0] == 423


def test_company_cancellation_is_never_charged(db):
    rid = book(db)
    fee = db.execute("SELECT rental.cancel_reservation(%s::bigint, %s, 'no_vehicle')", (rid, T0)).fetchone()[0]
    assert fee == 0


def test_no_show_is_charged_one_day(db):
    rid = book(db)
    assert db.execute("SELECT rental.mark_no_shows(%s)", (T0 + timedelta(hours=25),)).fetchone()[0] == 1
    assert db.execute("SELECT status::text FROM rental.reservation WHERE reservation_id = %s", (rid,)).fetchone()[0] == "no_show"


def test_service_is_booked_automatically_when_due(db):
    car = db.execute("SELECT min(vehicle_id) FROM rental.vehicle").fetchone()[0]
    db.execute("UPDATE rental.vehicle SET odometer_km = last_service_km + 15000 WHERE vehicle_id = %s", (car,))
    status = db.execute("SELECT status::text FROM rental.vehicle WHERE vehicle_id = %s", (car,)).fetchone()[0]
    job = db.execute("SELECT kind FROM rental.maintenance WHERE vehicle_id = %s AND completed_at IS NULL", (car,)).fetchone()
    assert status == "maintenance" and job == ("service",)


def test_idle_car_away_from_home_is_driven_back(db):
    db.execute("UPDATE rental.vehicle SET current_branch_id = 4 WHERE registration = 'TS 01 AA GP'")
    assert db.execute("SELECT rental.rebalance_fleet(%s)", (T0,)).fetchone()[0] == 1
    assert db.execute("SELECT cost FROM rental.vehicle_transfer").fetchone()[0] == 2600


# ---------- Data protection ---------------------------------------------------------------
def test_closed_reservation_cannot_be_changed(db):
    rid = book(db)
    db.execute("SELECT rental.cancel_reservation(%s::bigint, %s)", (rid, T0 - timedelta(days=2)))
    assert sqlstate(db, "UPDATE rental.reservation SET status = 'booked' WHERE reservation_id = %s", (rid,)) == "RN010"


def test_status_cannot_skip_steps(db):
    rid = book(db)
    assert sqlstate(db, "UPDATE rental.reservation SET status = 'completed' WHERE reservation_id = %s", (rid,)) == "RN006"


def test_financial_rows_cannot_be_deleted(db):
    rid = book(db)
    db.execute("SELECT rental.cancel_reservation(%s::bigint, %s)", (rid, T0 - timedelta(hours=1)))
    assert sqlstate(db, "DELETE FROM rental.charge_line") == "RN010"


def test_status_changes_are_audited(db):
    rid = book(db)
    db.execute("SELECT rental.pickup(%s::bigint, %s)", (rid, T0))
    changes = db.execute("""SELECT old_data->>'status', new_data->>'status' FROM rental.audit_log
                            WHERE table_name = 'reservation' AND row_key = %s""", (str(rid),)).fetchall()
    assert ("booked", "active") in changes


# ---------- Security (needs committed data, so it uses its own connections) -----------------
def test_agents_only_see_their_branch_and_analysts_no_personal_data(database):
    with psycopg.connect(database) as con:
        con.execute("SET timezone = 'Africa/Johannesburg'")
        seed(con)
        jnb = book(con, pickup=1, ret=1)
        cpt_customer = cust(con, "adult@example.com")
        con.execute("""INSERT INTO rental.vehicle (registration, vin, model_id, model_year, home_branch_id, current_branch_id, acquired_on)
                       SELECT 'TS 77 CC WC', 'TSTVXNCPT00000001', model_id, 2025, 4, 4, '2025-01-01'
                       FROM rental.vehicle_model WHERE make = 'Suzuki' AND model = 'Swift'""")
        cpt = book(con, pickup=4, ret=4)
        con.commit()
        try:
            with psycopg.connect(dsn(user="agent_jnb")) as agent:
                seen = {r[0] for r in agent.execute("SELECT reservation_id FROM rental.reservation")}
                assert jnb in seen and cpt not in seen
            with psycopg.connect(dsn(user="bi_reader")) as bi:
                assert bi.execute("SELECT count(*) FROM reporting.reservation_facts").fetchone()[0] >= 2
                with pytest.raises(psycopg.errors.InsufficientPrivilege):
                    bi.execute("SELECT email FROM rental.customer")
        finally:
            con.execute("ALTER TABLE rental.reservation DISABLE TRIGGER reservation_no_delete")
            for t in ("reservation_extra", "audit_log", "reservation", "employee", "customer", "vehicle"):
                con.execute(f"DELETE FROM rental.{t}")
            con.execute("ALTER TABLE rental.reservation ENABLE TRIGGER reservation_no_delete")
            con.commit()
            assert cpt_customer
