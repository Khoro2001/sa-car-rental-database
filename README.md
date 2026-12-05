# Car-Rental Operations Database

**A PostgreSQL database that runs a car-rental company: bookings, pickups, returns, pricing, invoicing, fleet maintenance and security, with the business rules enforced inside the database itself.**

The company is fictional: 10 branches across five provinces and 208 cars in seven categories. Everything else is real database work. A simulation drives nearly two years of daily operations through the database's own functions, so every rule has been exercised on more than 20,000 bookings. GitHub Actions rebuilds the database from scratch every week, runs the test suite, re-runs the simulation up to the current date, checks that every rental reconciles to the cent, benchmarks the indexes and publishes the reports.

🔗 **Live dashboard:** https://khoro2001.github.io/sa-car-rental-database/

![Dashboard overview](docs/images/dashboard_overview.png)

---

## At a glance

| | |
|---|---|
| Tables | 21 in the operational schema, normalised to third normal form |
| Business functions and triggers | 24 PL/pgSQL and SQL functions (4 of them trigger functions), 9 triggers |
| Reporting views | 11, with no personal data |
| Automated tests | 21 tests against a real PostgreSQL 16 database |
| Simulated activity (to 5 Dec 2026) | 22,962 reservations, 18,982 rentals, 38,790 invoice lines, 57,997 payments, 80,314 audit entries |
| Reconciliation exceptions | **0**: every closed booking is fully paid and its deposit refunded |
| Fastest win from indexing | Availability search **78× faster** (111 ms → 1.4 ms) |

---

## What the database guarantees

These rules hold for every client, whether a counter app, a website or a script, because they live in the database:

| Rule | How it is enforced |
|---|---|
| A car can never be double-booked | `EXCLUDE USING gist (vehicle_id WITH =, period WITH &&)` on live bookings. Safe even when two agents book at the same moment: the loser's insert fails and the function moves on to the next car. |
| Drivers must be 21+ with a licence valid until the return date | Checked in `create_reservation`, refused with error codes `RN002` / `RN003` |
| Price lists and seasons never overlap | Exclusion constraints on date ranges |
| Each day is priced correctly | `day_price()` uses the rate valid **on that date** times that date's season multiplier, so a booking across 1 January is priced on two price lists |
| Bookings only move forward | Trigger allows `booked → active → completed` (or cancelled / no-show) and freezes closed bookings |
| Financial records are permanent | Invoice lines, payments and reservations cannot be deleted (trigger) |
| Cars are serviced on time | Trigger opens a workshop job and takes the car off the road when it passes its service interval |
| One open workshop job per car | Partial unique index |
| Customers are never charged for the company's failures | A cancellation for lack of a car (`no_vehicle`) never carries a fee |
| Staff see only their own branch | Row-level security policies on reservations, rentals, invoices and payments |
| Analysts never see personal data | Analysts can only read the `reporting` schema; names, e-mails, phone numbers and licences are not in it |
| Every change is traceable | Audit trigger records old and new values for bookings, vehicle status, prices and settings |

Errors use custom SQLSTATE codes (`RN001` no car, `RN002` too young, `RN003` licence, `RN004` dates, `RN006` wrong state, `RN010` closed record), so an application can react to the reason without parsing messages.

---

## Business logic in the database

| Function | What it does |
|---|---|
| `quote()` | Itemised price: each day at its own rate and season, extras with a cap, one-way fee by province |
| `available_vehicles()` | Cars that can take a booking: right category, at the pickup branch at that time (projected from earlier bookings and transfers), a 2-hour turnaround, and returned where the car's next booking starts. Ordered **best fit** (see below). |
| `create_reservation()` | Validates the driver, prices the booking and allocates a car, retrying on concurrent conflicts |
| `try_reservation()` | The same, but a refusal is logged in `booking_rejection` as lost demand instead of raising an error |
| `pickup()` | Hands over the allocated car. If it isn't ready, it allocates another one; if none, a free upgrade. Takes the deposit. |
| `return_vehicle()` | Final invoice: booked days and extras, late-return days at 1.25×, kilometres over the allowance, missing fuel, damage (capped at the deposit). Takes payment, refunds the deposit and updates the car's mileage and location. |
| `cancel_reservation()` | Free up to 24 hours before pickup, one day's charge after that, always free when the company cancels |
| `mark_no_shows()` | Charges one day for bookings not collected within 24 hours |
| `rebalance_fleet()` | Nightly: idle cars away from home, with no future bookings, are driven back, and the transfer cost is recorded |
| `complete_maintenance()` | Closes a workshop job and puts the car back on the road |
| `refresh_loyalty_tiers()` | Silver at 3+ and gold at 6+ completed rentals in 12 months |

### A design decision, tested
Cars are allocated when the booking is made. The first version picked the car with the lowest mileage. The final version uses **best fit**: the car whose existing bookings sit closest around the new one, which keeps free time in longer, usable blocks.

To check that this was worth it, the full simulation was run twice with identical demand, once with each rule. Best fit refused 6,696 requests against 6,815, about **2% fewer**, and completed 72 more rentals. That is a real but small gain. The test showed that the order in which cars are picked was never the main problem: the size of each pool of cars was (see below).

---

## What the data shows

From the last 12 months of simulated operations:

- **R35.4m revenue** from 10,296 completed rentals, R3,395 per rental, 3.8 days on average.
- **Fleet utilisation of 53%, yet R11.3m of bookings turned away.** Both are true because the fleet is split into 70 small pools (10 branches × 7 categories), many with only one to three cars. One pool is full while the same kind of car sits idle at the next branch.
- **SUVs and bakkies cause the most lost revenue** (R3.2m and R1.9m). Bakkies are only 41% utilised overall: there are too few at each branch to absorb peaks.
- **One-way rentals cost money twice.** About 10% of rentals end at another branch, and driving the cars back cost R787,000 over 523 transfers.
- **Recommendation:** share cars between branches in the same city (OR Tambo, Sandton and Menlyn; the two Cape Town branches; the two Durban branches) before buying more, and move some economy capacity into SUVs and bakkies at the busiest branches.

These findings come from simulated data, but the queries, views and reasoning are the same ones a real operator would use.

---

## Architecture

```
db/01_schema.sql          tables, types, constraints, exclusion constraints
db/02_reference_data.sql  provinces, branches, categories, models, prices, seasons, extras, settings
db/03_functions.sql       business functions and triggers (PL/pgSQL)
db/04_indexes.sql         indexes, each tied to a named query pattern
db/05_reporting.sql       reporting schema: 11 views, no personal data
db/06_security.sql        roles, grants, row-level security
        │
        ▼
scripts/build_db.py       builds the whole database from scratch, in order
sim/simulate.py           runs daily operations from Jan 2025 to today through the functions
tests/                    21 pytest tests against a real database
scripts/benchmark.py      measures each index with and without it  → docs/performance.md
scripts/export_reports.py exports the reporting views, draws the ER diagram → data/reports/, docs/erd.md
        │
        ▼
Dashboard (GitHub Pages) · Power BI report (PBIP)
```

The full entity-relationship diagram, generated from the live catalogue, is in [docs/erd.md](docs/erd.md).

### Core tables

| Area | Tables |
|---|---|
| Locations | `province`, `branch` |
| Fleet | `vehicle_category` (with upgrade path), `vehicle_model`, `vehicle`, `maintenance`, `vehicle_transfer` |
| Pricing | `rate` (price history), `season`, `extra`, `setting` (every fee and threshold is data, not code) |
| People | `customer`, `employee` (linked to database logins for row-level security) |
| Operations | `reservation`, `reservation_extra`, `rental` (the agreement at the counter), `damage_report` |
| Money | `charge_line` (invoice lines), `payment` |
| Control | `booking_rejection` (lost demand), `audit_log` |

---

## Performance

Indexes are justified with measurements. `scripts/benchmark.py` runs each query 15 times with its index and 15 times without it (dropping the index inside a transaction that is rolled back) and writes the results to [docs/performance.md](docs/performance.md) on every build:

| Query | Without index | With index |
|---|---:|---:|
| Find free cars for a booking | 111 ms | 1.4 ms |
| Today's pickups at a branch (partial index) | 0.85 ms | 0.008 ms |
| A customer's history | 1.4 ms | 0.013 ms |
| One reservation's invoice (foreign key index) | 1.1 ms | 0.004 ms |
| A month's revenue (BRIN index, 24 kB) | 7.1 ms | 3.5 ms |

---

## Testing

21 tests run against a real PostgreSQL database in CI, each inside a transaction that is rolled back:

- **Pricing:** season multipliers per day, a price change mid-booking, one-way fees by province, capped extras
- **Booking rules:** double booking blocked by the constraint, next free car allocated, refusal when full, under-21, expiring licence, refusals logged
- **Rental lifecycle:** a full rental with late return, excess kilometres and fuel (exact amounts checked), free upgrade, cancellation fees, company cancellations, no-shows, automatic servicing, fleet rebalancing
- **Data protection:** frozen closed bookings, no skipped status steps, append-only finance, audit trail
- **Security:** an agent at one branch cannot see another branch's bookings; the BI login can read reports but gets "permission denied" on customer data

The simulation is the integration test: after nearly two years of activity, the CI build fails unless `reporting.reconciliation_exceptions` is empty.

Writing the tests caught a real security bug. Inside a `SECURITY DEFINER` function, `current_user` is the function's owner, not the person logged in, so the branch lookup for row-level security returned nothing. It now uses `session_user`.

---

## Power BI report

A Power BI Project (PBIP) in `powerbi/`, with the semantic model and report pages stored as text. It loads the exported reporting views from this repository.

| Page | Contents |
|---|---|
| **Overview** | Branch slicer; revenue, rentals, revenue per rental, average days; revenue by month, branch and charge type |
| **Fleet** | Category slicer; utilisation; cars due for service; utilisation by category over time; fleet status table |
| **Lost demand** | Revenue turned away by branch, category and month; one-way traffic between branches |
| **Service quality** | Cancellation, late return, free upgrade and damage rates; revenue by customer segment and loyalty tier |

---

## Tech stack

| Area | Tools |
|---|---|
| Database | PostgreSQL 16 |
| Database features | PL/pgSQL functions and triggers, exclusion constraints (btree_gist), range types, row-level security, B-tree, partial and BRIN indexes |
| Simulation and scripts | Python 3.12 (psycopg 3, pandas) |
| Testing | pytest against a real PostgreSQL database |
| CI | GitHub Actions with a PostgreSQL service container (build, test, simulate, reconcile, benchmark, export) |
| Documentation | Mermaid entity-relationship diagram generated from the catalogue; benchmark report |
| Dashboard | HTML, CSS and JavaScript with Chart.js and PapaParse, hosted on GitHub Pages |
| BI | Power BI Project (PBIP): TMDL semantic model, PBIR report, DAX measures |

---

## Skills demonstrated

- **Relational design:** third normal form, natural and surrogate keys, enumerated types, generated columns, temporal price history
- **Advanced constraints:** exclusion constraints with range types, partial unique indexes, cross-column checks
- **PL/pgSQL:** business functions, custom error codes, exception handling and retry, `SECURITY DEFINER` with a fixed `search_path`
- **Triggers:** state machines, append-only tables, automatic workflows, a generic audit trail
- **Security:** roles, least-privilege grants, row-level security, separating personal data from reporting
- **Performance:** composite, partial and BRIN indexes, measured with `EXPLAIN ANALYZE`
- **Testing and CI:** pytest against a PostgreSQL service container, rebuilt from scratch on every run
- **Reporting:** analytical views for BI, a live dashboard and a Power BI report

---

## Repository structure

```
sa-car-rental-database/
├── db/                  # schema, reference data, functions, indexes, reporting views, security
├── sim/simulate.py      # two years of daily operations through the database functions
├── scripts/             # build, benchmark, export
├── tests/               # 21 database tests
├── data/reports/        # exported reporting views (refreshed weekly)
├── docs/                # dashboard, ER diagram, performance results, screenshots
├── powerbi/             # Power BI project, generator and theme
└── .github/workflows/build.yml
```

## Licence

MIT. See [LICENSE](LICENSE). The company, people and vehicles are fictional; any resemblance to a real business or person is coincidental.
