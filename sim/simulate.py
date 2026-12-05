"""Simulate the company's day-to-day operations from 1 January 2025 to today.

Every booking, pickup, return, cancellation and workshop job goes through the database's
own business functions, exactly as a counter application would use them. That makes the
simulation a large end-to-end test: if any rule in the database were wrong, the run would
fail or the reconciliation view would show exceptions.

The company, customers and fleet are fictional. Randomness is seeded, so the history is
identical on every run; only the days after the previous run are new.
"""
from __future__ import annotations

import bisect
import itertools
import math
import os
import random
import string
import sys
from collections import defaultdict
from datetime import date, datetime, time, timedelta
from zoneinfo import ZoneInfo

import psycopg

SAST = ZoneInfo("Africa/Johannesburg")
START = date(2025, 1, 1)
DSN = os.environ.get("RENTAL_DSN", "host=/tmp/pg user=postgres dbname=rental_dev")
rng = random.Random(2025)

# ---------------------------------------------------------------------------------------
# Fleet plan: vehicles per branch, and the share of each category
# ---------------------------------------------------------------------------------------
FLEET = {"JNB": 46, "CPT": 40, "DUR": 28, "SDT": 18, "CBD": 16, "PTA": 14, "PLZ": 14, "GRJ": 12, "UMH": 10, "BFN": 10}
MIX = {"ECON": 0.30, "COMP": 0.22, "MID": 0.15, "SUV": 0.15, "BAKKIE": 0.07, "PREM": 0.06, "VAN": 0.05}
PROVINCE_PLATE = {"GP": "GP", "WC": "WC", "KZ": "ZN", "EC": "EC", "FS": "FS"}
# Share of daily booking requests per branch
DEMAND = {"JNB": 0.22, "CPT": 0.20, "DUR": 0.13, "SDT": 0.08, "CBD": 0.08, "PTA": 0.06, "PLZ": 0.07,
          "GRJ": 0.06, "UMH": 0.05, "BFN": 0.05}
# Month-of-year demand factor (holiday peaks in December and around Easter and July)
SEASON = {1: 1.15, 2: 0.85, 3: 0.95, 4: 1.10, 5: 0.85, 6: 1.00, 7: 1.10, 8: 0.95, 9: 1.00, 10: 1.05, 11: 1.00, 12: 1.45}
BASE_REQUESTS_PER_DAY = 40
# Branches in the same city that a customer will try if their first choice has no car
SISTER = {"JNB": "SDT", "SDT": "JNB", "PTA": "SDT", "CPT": "CBD", "CBD": "CPT", "DUR": "UMH", "UMH": "DUR"}
# Categories a customer would accept instead (similar size, or one step up or down)
ALTERNATIVES = {"ECON": ["COMP"], "COMP": ["ECON", "MID"], "MID": ["COMP", "SUV"], "SUV": ["MID", "BAKKIE"],
                "BAKKIE": ["SUV"], "PREM": ["MID", "SUV"], "VAN": ["SUV"]}
ANNUAL_GROWTH = 0.08

FIRST = ["Thabo", "Lerato", "Sipho", "Nomvula", "Pieter", "Annelie", "Ayesha", "Ravi", "Zanele", "Johan", "Michelle",
         "Bongani", "Precious", "Kagiso", "Naledi", "David", "Sarah", "Mohammed", "Fatima", "Lindiwe", "Tshepo", "Karabo",
         "Busisiwe", "Willem", "Elize", "Priya", "Kevin", "Nandi", "Themba", "Refilwe", "Jacques", "Chantelle", "Ahmed",
         "Lungile", "Mpho", "Andile", "Grace", "Hendrik", "Megan", "Sibusiso", "Palesa", "Yusuf", "Kamogelo", "Ruan",
         "Leila", "Vusi", "Ntombi", "Craig", "Anita", "Musa"]
LAST = ["Nkosi", "Dlamini", "Mokoena", "van der Merwe", "Botha", "Naidoo", "Khumalo", "Pillay", "Smith", "Mahlangu",
        "Ndlovu", "Pretorius", "Jacobs", "Mthembu", "Molefe", "Govender", "Williams", "Sithole", "Venter", "Zulu",
        "Mabaso", "Adams", "Petersen", "Baloyi", "Coetzee", "Moodley", "Hendricks", "Maseko", "Steyn", "Cele",
        "Fourie", "Ntuli", "Ismail", "du Plessis", "Mkhize", "Chetty", "Ramaphosa-Maluleke", "Kruger", "Shabalala", "Daniels"]
VIN_CHARS = "ABCDEFGHJKLMNPRSTUVWXYZ0123456789"


def at(d: date, hour: float) -> datetime:
    """A local South African moment on day d at a (fractional) hour."""
    return datetime.combine(d, time(0), SAST) + timedelta(hours=hour)


class Sim:
    def __init__(self, con: psycopg.Connection, end: datetime):
        self.con = con
        self.end = end
        self.branch = dict(con.execute("SELECT code, branch_id FROM rental.branch").fetchall())
        self.branch_prov = dict(con.execute("SELECT code, province_code FROM rental.branch").fetchall())
        self.models = defaultdict(list)
        for mid, cat in con.execute("SELECT model_id, category_code FROM rental.vehicle_model"):
            self.models[cat].append(mid)
        self.planned_return: dict[int, datetime] = {}
        self.planned_cancel: dict[int, datetime] = {}
        self.planned_noshow: set[int] = set()
        self.stats = defaultdict(int)

    # ---------- set-up ----------------------------------------------------------------
    def seed(self) -> None:
        self.seed_fleet()
        self.seed_people()

    def seed_fleet(self) -> None:
        used = set()
        rows = []
        for code, n in FLEET.items():
            plate = PROVINCE_PLATE[self.branch_prov[code]]
            # largest-remainder split of n cars across categories, then shuffled so top-ups are a mix
            quota = {c: share * n for c, share in MIX.items()}
            counts = {c: int(q) for c, q in quota.items()}
            for c in sorted(quota, key=lambda c: quota[c] - counts[c], reverse=True)[: n - sum(counts.values())]:
                counts[c] += 1
            cats = [c for c, k in counts.items() for _ in range(k)]
            rng.shuffle(cats)
            for i, cat in enumerate(cats):
                # Most of the fleet is bought before launch; a top-up arrives before each summer peak
                acquired = (date(2024, rng.randint(6, 12), rng.randint(1, 28)) if i < int(n * 0.85)
                            else date(rng.choice([2025, 2026]), 10, rng.randint(1, 28)))
                while True:
                    reg = (f"{rng.choice(string.ascii_uppercase)}{rng.choice(string.ascii_uppercase)} {rng.randint(10, 99)} "
                           f"{rng.choice(string.ascii_uppercase)}{rng.choice(string.ascii_uppercase)} {plate}")
                    if reg not in used:
                        used.add(reg)
                        break
                vin = "".join(rng.choice(VIN_CHARS) for _ in range(17))
                b = self.branch[code]
                rows.append((reg, vin, rng.choice(self.models[cat]), acquired.year if acquired.month > 6 else acquired.year - 1,
                             b, b, acquired, rng.randint(5, 900)))
        with self.con.cursor() as cur:
            cur.executemany("""INSERT INTO rental.vehicle (registration, vin, model_id, model_year, home_branch_id,
                               current_branch_id, acquired_on, odometer_km) VALUES (%s,%s,%s,%s,%s,%s,%s,%s)""", rows)
        self.con.execute("UPDATE rental.vehicle SET last_service_km = odometer_km")

    def seed_people(self) -> None:
        rows, seen = [], set()
        provs = ["GP"] * 45 + ["WC"] * 25 + ["KZ"] * 18 + ["EC"] * 7 + ["FS"] * 5
        for i in range(4200):
            f, l = rng.choice(FIRST), rng.choice(LAST)
            age = rng.choices([19, 20, rng.randint(21, 29), rng.randint(30, 44), rng.randint(45, 59), rng.randint(60, 78)],
                              [2, 2, 22, 38, 26, 10])[0]
            dob = date(2025, 1, 1) - timedelta(days=int(age * 365.25) + rng.randint(0, 364))
            expiry = date(rng.choices([2025, 2026, 2027, 2028, 2029, 2030, 2031], [2, 3, 15, 20, 20, 20, 20])[0],
                          rng.randint(1, 12), rng.randint(1, 28))
            email = f"{f}.{l}.{i}".lower().replace(" ", "") + "@example.com"
            lic = "".join(rng.choice(string.digits) for _ in range(10)) + rng.choice(string.ascii_uppercase) + rng.choice(string.ascii_uppercase)
            if lic in seen:
                continue
            seen.add(lic)
            phone = "+27" + rng.choice("678") + "".join(rng.choice(string.digits) for _ in range(8))
            created = at(START, 0) + timedelta(days=rng.randint(-200, 650), hours=rng.uniform(7, 21))
            rows.append((f, l, email, phone, dob, lic, expiry, rng.choice(provs), created))
        with self.con.cursor() as cur:
            cur.executemany("""INSERT INTO rental.customer (first_name, last_name, email, phone, date_of_birth,
                               licence_number, licence_expiry, home_province, created_at)
                               VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s)""", rows)
        emp = []
        for code, b in self.branch.items():
            emp += [(b, f"{rng.choice(FIRST)} {rng.choice(LAST)}", "manager", None),
                    (b, f"{rng.choice(FIRST)} {rng.choice(LAST)}", "agent", f"agent_{code.lower()}"),
                    (b, f"{rng.choice(FIRST)} {rng.choice(LAST)}", "agent", None),
                    (b, f"{rng.choice(FIRST)} {rng.choice(LAST)}", "technician", None)]
        with self.con.cursor() as cur:
            cur.executemany("INSERT INTO rental.employee (branch_id, full_name, job_role, db_username) VALUES (%s,%s,%s,%s)", emp)
        self.customers = self.con.execute("SELECT customer_id, created_at FROM rental.customer ORDER BY created_at").fetchall()
        self.cust_created = [c[1] for c in self.customers]
        self.agents = defaultdict(list)
        for eid, b in self.con.execute("SELECT employee_id, branch_id FROM rental.employee WHERE job_role = 'agent'"):
            self.agents[b].append(eid)
        # A minority of customers rent often: weights follow a long-tailed distribution
        self.cust_cum = list(itertools.accumulate(rng.paretovariate(1.6) for _ in self.customers))

    # ---------- one simulated day -----------------------------------------------------
    def day(self, d: date) -> None:
        events: list[tuple[datetime, int, object]] = []
        years = (d - START).days / 365.25
        n = self.poisson(BASE_REQUESTS_PER_DAY * SEASON[d.month] * (1 + ANNUAL_GROWTH) ** years * (1.1 if d.weekday() < 5 else 0.75))
        for _ in range(n):
            booked_at = at(d, rng.uniform(6, 22.5))
            events.append((booked_at, 0, ("book", booked_at)))

        for rid, pickup_at in self.con.execute(
                "SELECT reservation_id, pickup_at FROM rental.reservation WHERE status = 'booked' AND pickup_at >= %s AND pickup_at < %s",
                (at(d, 0), at(d + timedelta(days=1), 0))):
            if rid in self.planned_cancel or rid in self.planned_noshow:
                continue
            events.append((pickup_at + timedelta(minutes=rng.uniform(-30, 75)), 2, ("pickup", rid)))
        for rid, when in list(self.planned_cancel.items()):
            if at(d, 0) <= when < at(d + timedelta(days=1), 0):
                events.append((when, 1, ("cancel", rid)))
        for rid, when in list(self.planned_return.items()):
            if at(d, 0) <= when < at(d + timedelta(days=1), 0):
                events.append((when, 3, ("return", rid)))

        handlers = {"book": lambda _, when: self.book(when), "cancel": self.cancel,
                    "pickup": self.pickup, "return": self.return_}
        for when, _, (kind, arg) in sorted(events, key=lambda e: (e[0], e[1])):
            if when <= self.end:
                handlers[kind](arg, when)

        close = min(at(d, 23.5), self.end)
        self.workshop(close)
        self.con.execute("SELECT rental.mark_no_shows(%s)", (close,))
        self.stats["transfers"] += self.con.execute("SELECT rental.rebalance_fleet(%s)", (close,)).fetchone()[0]
        if d.day == 1:
            self.con.execute("SELECT rental.refresh_loyalty_tiers(%s)", (close,))

    @staticmethod
    def poisson(lam: float) -> int:
        l, k, p = math.exp(-lam), 0, 1.0
        while True:
            p *= rng.random()
            if p <= l:
                return k
            k += 1

    # ---------- events ----------------------------------------------------------------
    def book(self, now: datetime) -> None:
        k = bisect.bisect_right(self.cust_created, now)            # customers who had signed up by now
        cust = self.customers[bisect.bisect_left(self.cust_cum, rng.random() * self.cust_cum[k - 1])][0]
        code = rng.choices(list(DEMAND), weights=list(DEMAND.values()))[0]
        airport = code in ("JNB", "CPT", "DUR", "PLZ", "GRJ", "BFN")
        weights = {"ECON": 30, "COMP": 22, "MID": 15, "SUV": 17 if airport else 12, "BAKKIE": 7,
                   "PREM": 7 if code in ("JNB", "CPT", "SDT", "CBD") else 3, "VAN": 5}
        cat = rng.choices(list(weights), weights=list(weights.values()))[0]
        lead_days = min(rng.expovariate(1 / 11), 120)
        pickup = (now + timedelta(days=lead_days)).astimezone(SAST)
        pickup = at(pickup.date(), round(rng.uniform(7, 18) * 2) / 2)
        if pickup < now + timedelta(hours=2):
            pickup = at((now + timedelta(days=1)).date(), round(rng.uniform(7, 18) * 2) / 2)
        days = max(1, min(30, round(rng.lognormvariate(1.15, 0.6))))
        ret = pickup + timedelta(days=days, hours=rng.choice([-2, -1, 0, 0, 0, 1, 2]))
        ret_code = code
        if rng.random() < 0.12:
            same = [b for b, p in self.branch_prov.items() if p == self.branch_prov[code] and b != code]
            ret_code = rng.choice(same) if same and rng.random() < 0.55 else rng.choice([b for b in self.branch if b != code])
        extras = [e for e, p in (("GPS", 0.10), ("CHILD_SEAT", 0.08), ("ADD_DRIVER", 0.12), ("WIFI", 0.06)) if rng.random() < p]
        # The customer's first choice, then what they would accept instead
        options = [(cat, code)] + [(alt, code) for alt in ALTERNATIVES[cat] if rng.random() < 0.6]
        if code in SISTER and rng.random() < 0.6:
            options.append((cat, SISTER[code]))
        rid = None
        for i, (c, br) in enumerate(options):
            b = self.branch[br]
            r_code = ret_code if ret_code != code else br
            args = (cust, c, b, self.branch[r_code], pickup, ret, extras, rng.choice(self.agents[b]), now)
            if i < len(options) - 1:
                # earlier choices: try quietly; only a final refusal is logged as lost demand
                try:
                    with self.con.transaction():
                        rid = self.con.execute("SELECT rental.create_reservation(%s::int,%s,%s::smallint,%s::smallint,%s,%s,"
                                               "%s::text[],%s::int,%s)", args).fetchone()[0]
                    break
                except psycopg.Error as exc:
                    if exc.sqlstate != "RN001":     # not eligible at all (age, licence): no point trying more cars
                        rid = self.con.execute("SELECT rental.try_reservation(%s::int,%s,%s::smallint,%s::smallint,%s,%s,"
                                               "%s::text[],%s::int,%s)", args).fetchone()[0]
                        break
                    self.stats["switched"] += 1
            else:
                rid = self.con.execute("SELECT rental.try_reservation(%s::int,%s,%s::smallint,%s::smallint,%s,%s,"
                                       "%s::text[],%s::int,%s)", args).fetchone()[0]
        if rid is None:
            self.stats["rejected"] += 1
            return
        self.stats["booked"] += 1
        u = rng.random()
        if u < 0.11:                                   # customer cancels
            span = (pickup - now).total_seconds()
            self.planned_cancel[rid] = now + timedelta(seconds=span * rng.uniform(0.05, 0.98))
        elif u < 0.135:                                # customer never turns up
            self.planned_noshow.add(rid)

    def cancel(self, rid: int, now: datetime) -> None:
        self.planned_cancel.pop(rid, None)
        self.con.execute("SELECT rental.cancel_reservation(%s::bigint,%s,'customer')", (rid, now))
        self.stats["cancelled"] += 1

    def pickup(self, rid: int, now: datetime) -> None:
        fuel = 100 if rng.random() < 0.93 else rng.choice([75, 88])
        try:
            with self.con.transaction():
                self.con.execute("SELECT rental.pickup(%s::bigint,%s,%s::smallint)", (rid, now, fuel))
        except psycopg.Error as exc:
            if exc.sqlstate != "RN001":
                raise
            # No car ready even with an upgrade: the company cancels and the customer pays nothing
            self.con.execute("SELECT rental.cancel_reservation(%s::bigint,%s,'no_vehicle')", (rid, now))
            self.stats["walked"] += 1
            return
        ret = self.con.execute("SELECT return_at FROM rental.reservation WHERE reservation_id = %s", (rid,)).fetchone()[0]
        u = rng.random()
        if u < 0.82:
            actual = ret - timedelta(minutes=rng.uniform(0, 240))
        elif u < 0.88:
            actual = ret + timedelta(minutes=rng.uniform(0, 55))
        elif u < 0.975:
            actual = ret + timedelta(hours=rng.uniform(1.2, 8))
        else:
            actual = ret + timedelta(hours=rng.uniform(20, 60))
        self.planned_return[rid] = max(actual, now + timedelta(hours=3))
        self.stats["picked_up"] += 1

    def return_(self, rid: int, now: datetime) -> None:
        self.planned_return.pop(rid, None)
        out, cat, picked = self.con.execute(
            """SELECT a.odometer_out, r.category_code, a.picked_up_at FROM rental.rental a
               JOIN rental.reservation r USING (reservation_id) WHERE a.reservation_id = %s""", (rid,)).fetchone()
        days = max(0.3, (now - picked).total_seconds() / 86400)
        per_day = max(15, rng.gauss(150 if cat in ("SUV", "BAKKIE", "VAN") else 120, 70))
        if rng.random() < 0.07:
            per_day *= 2.2                              # road trips
        km = int(per_day * days)
        fuel = 100 if rng.random() < 0.72 else rng.choice([25, 38, 50, 63, 75, 88])
        u, sev, cost = rng.random(), None, 0
        if u < 0.002:
            sev, cost = "major", rng.uniform(40000, 120000)
        elif u < 0.010:
            sev, cost = "moderate", rng.uniform(8000, 25000)
        elif u < 0.035:
            sev, cost = "minor", rng.uniform(1500, 6000)
        self.con.execute("SELECT rental.return_vehicle(%s::bigint,%s,%s::int,%s::smallint,%s::text,%s::numeric)",
                         (rid, now, out + km, fuel, sev, round(cost, 2)))
        self.stats["returned"] += 1

    def workshop(self, now: datetime) -> None:
        jobs = self.con.execute(
            """SELECT m.maintenance_id, m.kind, m.reason, m.started_at, vm.category_code,
                      (SELECT repair_cost FROM rental.damage_report d WHERE d.vehicle_id = m.vehicle_id
                        ORDER BY reported_at DESC LIMIT 1)
               FROM rental.maintenance m JOIN rental.vehicle v USING (vehicle_id) JOIN rental.vehicle_model vm USING (model_id)
               WHERE m.completed_at IS NULL""").fetchall()
        for mid, kind, reason, started, cat, repair in jobs:
            hours = 26 if kind == "service" else {"minor": 50, "moderate": 130, "major": 300}[reason.split()[0]]
            if started + timedelta(hours=hours) <= now:
                cost = (rng.uniform(2800, 4600) * (1.6 if cat in ("PREM", "VAN") else 1.0) if kind == "service"
                        else float(repair) * rng.uniform(0.9, 1.1))
                self.con.execute("SELECT rental.complete_maintenance(%s::bigint,%s,%s::numeric)", (mid, started + timedelta(hours=hours), round(cost, 2)))
                self.stats[f"{kind}_done"] += 1


def run(dsn: str = DSN, end: datetime | None = None) -> dict:
    end = end or datetime.now(SAST)
    with psycopg.connect(dsn, autocommit=True) as con:
        con.execute("SET timezone = 'Africa/Johannesburg'")
        sim = Sim(con, end)
        sim.seed()
        d = START
        while at(d, 0) <= end:
            sim.day(d)
            if d.day == 1:
                print(f"  {d:%Y-%m}  booked {sim.stats['booked']:>6,}  returned {sim.stats['returned']:>6,}  "
                      f"rejected {sim.stats['rejected']:>5,}", flush=True)
            d += timedelta(days=1)
    return dict(sim.stats)


if __name__ == "__main__":
    stats = run(sys.argv[1] if len(sys.argv) > 1 else DSN)
    print({k: v for k, v in sorted(stats.items())})
