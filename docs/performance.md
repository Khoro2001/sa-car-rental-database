# Index performance

Measured on the simulated data set by `scripts/benchmark.py`, which the pipeline re-runs on every build. Each query ran 15 times with the index and 15 times without it (the index is dropped inside a transaction and rolled back). Times are medians of PostgreSQL's own execution time.

Data size: 22,878 reservations, 38,661 invoice lines, 79,897 audit rows.

| Query | Index | Index size | Without index | With index | Faster by | Plan without → with |
|---|---|---|---:|---:|---:|---|
| Find free cars for a booking (runs on every booking request) | `reservation_vehicle_pickup_idx` | 912 kB | 166.080 ms | 1.469 ms | 113× | Bitmap Heap Scan on reservation → Bitmap Heap Scan on reservation |
| Today's pickups at one branch (counter screen) | `reservation_live_pickups_idx` | 416 kB | 1.515 ms | 0.016 ms | 95× | Bitmap Heap Scan on reservation → Index Scan on reservation |
| A customer's rental history | `reservation_customer_idx` | 1016 kB | 1.540 ms | 0.019 ms | 81× | Seq Scan on reservation → Index Scan on reservation |
| Invoice lines for one reservation | `charge_line_reservation_idx` | 880 kB | 1.689 ms | 0.011 ms | 154× | Seq Scan on charge_line → Index Scan on charge_line |
| Revenue for one month (BRIN index on a time-ordered table) | `charge_line_created_brin` | 24 kB | 11.632 ms | 6.109 ms | 2× | Seq Scan on charge_line → Bitmap Heap Scan on charge_line |

## Notes

- **Availability search** runs on every booking request, once per candidate car. Without the composite index on `(vehicle_id, pickup_at)` each check scans the whole reservation table, so the cost grows with every booking ever made. With it, each check reads a few index entries.
- **Partial index for live bookings.** Only `booked` and `active` rows are indexed, so the index stays small even as completed history grows.
- **Foreign keys are not indexed automatically in PostgreSQL.** `charge_line.reservation_id` is the classic case: without an index, opening one invoice scans every invoice line.
- **BRIN index.** Invoice lines are written in time order and never updated, so a block-range index a few kilobytes in size lets date-range queries skip most of the table. A B-tree on the same column is dozens of times larger.
- At this data size every query is already fast. The point is how the cost grows: the unindexed versions scale with the size of the table, the indexed ones barely move.
