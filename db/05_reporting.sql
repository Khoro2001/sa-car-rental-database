-- =====================================================================================
-- Reporting layer. Analysts and BI tools read these views only; they never touch the
-- operational tables and never see names, e-mail addresses, phone numbers or licences.
-- =====================================================================================
CREATE SCHEMA reporting;
SET search_path = reporting, rental, public;

-- One row per reservation: the main fact table for BI
CREATE VIEW reporting.reservation_facts AS
SELECT
    r.reservation_id,
    r.reference,
    r.status::text                                         AS status,
    r.category_code                                        AS booked_category,
    vm.category_code                                       AS driven_category,
    coalesce(a.was_upgraded, false)                        AS was_upgraded,
    pb.code                                                AS pickup_branch,
    rb.code                                                AS return_branch,
    (r.pickup_branch_id <> r.return_branch_id)             AS is_one_way,
    r.customer_id,                                         -- pseudonymous key only
    c.loyalty_tier,
    c.home_province,
    local_date(r.created_at)                               AS booked_on,
    local_date(r.pickup_at)                                AS pickup_date,
    date_trunc('month', local_date(r.pickup_at))::date     AS pickup_month,
    rental_days(r.pickup_at, r.return_at)                  AS booked_days,
    round(extract(epoch FROM r.pickup_at - r.created_at) / 86400.0, 1) AS lead_time_days,
    (SELECT count(*) FROM reservation_extra e WHERE e.reservation_id = r.reservation_id) AS extras,
    a.odometer_in - a.odometer_out                         AS km_driven,
    CASE WHEN a.returned_at > r.return_at + interval '59 minutes'
         THEN round(extract(epoch FROM a.returned_at - r.return_at) / 3600.0, 1) END AS hours_late,
    EXISTS (SELECT 1 FROM damage_report d WHERE d.reservation_id = r.reservation_id) AS had_damage,
    r.quoted_total,
    coalesce(ch.revenue, 0)                                AS revenue,
    coalesce(ch.base, 0)                                   AS revenue_base,
    coalesce(ch.extras, 0)                                 AS revenue_extras,
    coalesce(ch.fees, 0)                                   AS revenue_fees
FROM reservation r
JOIN customer c   ON c.customer_id = r.customer_id
JOIN branch pb    ON pb.branch_id = r.pickup_branch_id
JOIN branch rb    ON rb.branch_id = r.return_branch_id
LEFT JOIN rental a ON a.reservation_id = r.reservation_id
LEFT JOIN vehicle v ON v.vehicle_id = coalesce(a.vehicle_id, r.vehicle_id)
LEFT JOIN vehicle_model vm ON vm.model_id = v.model_id
LEFT JOIN LATERAL (
    SELECT sum(amount) AS revenue,
           sum(amount) FILTER (WHERE charge_type = 'base')  AS base,
           sum(amount) FILTER (WHERE charge_type = 'extra') AS extras,
           sum(amount) FILTER (WHERE charge_type NOT IN ('base', 'extra')) AS fees
      FROM charge_line cl WHERE cl.reservation_id = r.reservation_id) ch ON true;

-- Monthly revenue by branch and charge type
CREATE VIEW reporting.monthly_revenue AS
SELECT date_trunc('month', local_date(cl.created_at))::date AS month,
       b.code AS branch, cl.charge_type::text AS charge_type,
       count(DISTINCT cl.reservation_id) AS reservations,
       sum(cl.amount) AS revenue
FROM charge_line cl
JOIN reservation r ON r.reservation_id = cl.reservation_id
JOIN branch b ON b.branch_id = r.pickup_branch_id
GROUP BY 1, 2, 3;

-- Fleet utilisation: share of available vehicle-days that a car was out on rent
CREATE VIEW reporting.monthly_utilisation AS
WITH months AS (
    SELECT generate_series(date_trunc('month', min(picked_up_at)), date_trunc('month', now()), interval '1 month')::date AS month
    FROM rental
),
fleet AS (
    SELECT mo.month, m.category_code,
           sum(greatest(0, least(mo.month + interval '1 month', now())::date - greatest(mo.month, v.acquired_on))) AS fleet_days
    FROM months mo
    CROSS JOIN vehicle v
    JOIN vehicle_model m USING (model_id)
    GROUP BY 1, 2
),
rented AS (
    SELECT mo.month, m.category_code,
           sum(extract(epoch FROM
               least(coalesce(a.returned_at, now()), mo.month + interval '1 month')
             - greatest(a.picked_up_at, mo.month::timestamptz)) / 86400.0) AS rented_days
    FROM rental a
    JOIN vehicle v USING (vehicle_id)
    JOIN vehicle_model m USING (model_id)
    JOIN months mo ON a.picked_up_at < mo.month + interval '1 month' AND coalesce(a.returned_at, now()) > mo.month
    GROUP BY 1, 2
)
SELECT f.month, f.category_code, f.fleet_days, round(coalesce(r.rented_days, 0), 1) AS rented_days,
       round(100 * coalesce(r.rented_days, 0) / nullif(f.fleet_days, 0), 1) AS utilisation_pct
FROM fleet f LEFT JOIN rented r USING (month, category_code)
WHERE f.fleet_days > 0;

-- Demand that could not be served, with the revenue it would have brought in
CREATE VIEW reporting.lost_demand AS
SELECT date_trunc('month', local_date(j.attempted_at))::date AS month,
       b.code AS branch, j.category_code, j.reason_code, count(*) AS requests,
       round(sum(rental_days(j.pickup_at, j.return_at) * day_price(j.category_code, local_date(j.pickup_at))), 2) AS estimated_revenue
FROM booking_rejection j
JOIN branch b ON b.branch_id = j.pickup_branch_id
GROUP BY 1, 2, 3, 4;

-- One-way traffic between branches (drives repositioning costs)
CREATE VIEW reporting.branch_flows AS
SELECT pb.code AS from_branch, rb.code AS to_branch, count(*) AS rentals
FROM reservation r
JOIN branch pb ON pb.branch_id = r.pickup_branch_id
JOIN branch rb ON rb.branch_id = r.return_branch_id
WHERE r.status IN ('active', 'completed')
GROUP BY 1, 2;

-- Current state of every vehicle
CREATE VIEW reporting.fleet_status AS
SELECT v.vehicle_id, v.registration, m.make, m.model, m.category_code, b.code AS current_branch,
       v.status::text AS status, v.model_year, v.acquired_on, v.odometer_km,
       v.service_interval_km - (v.odometer_km - v.last_service_km) AS km_to_next_service,
       (SELECT count(*) FROM rental a WHERE a.vehicle_id = v.vehicle_id) AS rentals,
       (SELECT coalesce(sum(cost), 0) FROM maintenance x WHERE x.vehicle_id = v.vehicle_id) AS maintenance_cost
FROM vehicle v
JOIN vehicle_model m USING (model_id)
JOIN branch b ON b.branch_id = v.current_branch_id;

-- Customer value and segment (no personal details)
CREATE VIEW reporting.customer_value AS
WITH c AS (
    SELECT r.customer_id,
           count(*) FILTER (WHERE r.status = 'completed') AS rentals,
           sum(ch.amount) AS revenue,
           min(r.pickup_at) FILTER (WHERE r.status = 'completed') AS first_rental,
           max(r.pickup_at) FILTER (WHERE r.status = 'completed') AS last_rental
    FROM reservation r
    LEFT JOIN LATERAL (SELECT sum(amount) AS amount FROM charge_line cl WHERE cl.reservation_id = r.reservation_id) ch ON true
    GROUP BY 1
)
SELECT c.customer_id, cu.loyalty_tier, cu.home_province,
       CASE WHEN extract(year FROM age(cu.date_of_birth)) < 30 THEN '21-29'
            WHEN extract(year FROM age(cu.date_of_birth)) < 45 THEN '30-44'
            WHEN extract(year FROM age(cu.date_of_birth)) < 60 THEN '45-59' ELSE '60+' END AS age_band,
       c.rentals, coalesce(round(c.revenue, 2), 0) AS revenue,
       local_date(c.first_rental) AS first_rental, local_date(c.last_rental) AS last_rental,
       CASE WHEN c.rentals = 0 THEN 'No completed rental'
            WHEN c.last_rental < now() - interval '9 months' THEN 'Lapsed'
            WHEN c.rentals >= 4 THEN 'Loyal'
            WHEN c.first_rental > now() - interval '3 months' THEN 'New'
            ELSE 'Occasional' END AS segment
FROM c JOIN customer cu USING (customer_id);

-- Integrity check: every completed rental is fully paid and its deposit refunded
CREATE VIEW reporting.payment_reconciliation AS
SELECT r.reservation_id, r.reference, r.status::text AS status,
       coalesce((SELECT sum(amount) FROM charge_line cl WHERE cl.reservation_id = r.reservation_id), 0) AS charged,
       coalesce((SELECT sum(amount) FROM payment p WHERE p.reservation_id = r.reservation_id AND p.kind = 'rental'), 0) AS paid,
       coalesce((SELECT sum(amount) FROM payment p WHERE p.reservation_id = r.reservation_id AND p.kind IN ('deposit', 'refund')), 0) AS deposit_balance
FROM reservation r
WHERE r.status IN ('completed', 'cancelled', 'no_show');

CREATE VIEW reporting.reconciliation_exceptions AS
SELECT * FROM reporting.payment_reconciliation
WHERE charged <> paid OR deposit_balance <> 0;

-- Rentals that should have come back already
CREATE VIEW reporting.overdue_rentals AS
SELECT r.reference, b.code AS return_branch, r.return_at,
       round(extract(epoch FROM now() - r.return_at) / 3600.0, 1) AS hours_overdue
FROM reservation r JOIN branch b ON b.branch_id = r.return_branch_id
WHERE r.status = 'active' AND r.return_at < now();

-- Headline numbers for the last 12 months vs the 12 months before
CREATE VIEW reporting.kpi_summary AS
WITH f AS (SELECT * FROM reporting.reservation_facts),
cur AS (SELECT * FROM f WHERE pickup_date >  current_date - 365 AND pickup_date <= current_date),
prev AS (SELECT * FROM f WHERE pickup_date > current_date - 730 AND pickup_date <= current_date - 365)
SELECT
    (SELECT round(sum(revenue)) FROM cur)                                             AS revenue_12m,
    (SELECT round(100 * (sum(cur.revenue) / nullif((SELECT sum(revenue) FROM prev), 0) - 1), 1) FROM cur) AS revenue_growth_pct,
    (SELECT count(*) FROM cur WHERE status = 'completed')                             AS rentals_12m,
    (SELECT round(avg(revenue)) FROM cur WHERE status = 'completed')                  AS avg_revenue_per_rental,
    (SELECT round(avg(booked_days), 1) FROM cur WHERE status = 'completed')           AS avg_rental_days,
    (SELECT round(100.0 * count(*) FILTER (WHERE status = 'cancelled') / count(*), 1) FROM cur) AS cancellation_rate_pct,
    (SELECT round(100.0 * count(*) FILTER (WHERE status = 'no_show') / count(*), 1) FROM cur)   AS no_show_rate_pct,
    (SELECT round(100.0 * count(*) FILTER (WHERE was_upgraded) / nullif(count(*) FILTER (WHERE status = 'completed'), 0), 1) FROM cur) AS upgrade_rate_pct,
    (SELECT round(100.0 * count(*) FILTER (WHERE hours_late IS NOT NULL) / nullif(count(*) FILTER (WHERE status = 'completed'), 0), 1) FROM cur) AS late_return_rate_pct,
    (SELECT round(100.0 * count(*) FILTER (WHERE is_one_way) / count(*), 1) FROM cur WHERE status = 'completed') AS one_way_rate_pct,
    (SELECT round(100.0 * count(*) FILTER (WHERE had_damage) / nullif(count(*) FILTER (WHERE status = 'completed'), 0), 1) FROM cur) AS damage_rate_pct,
    (SELECT sum(requests) FROM reporting.lost_demand WHERE month > current_date - 365) AS rejected_requests_12m,
    (SELECT round(sum(estimated_revenue)) FROM reporting.lost_demand WHERE month > current_date - 365 AND reason_code = 'RN001') AS lost_revenue_no_car_12m,
    (SELECT round(100 * sum(rented_days) / sum(fleet_days), 1) FROM reporting.monthly_utilisation
      WHERE month >= date_trunc('month', current_date - 365) AND month < date_trunc('month', current_date)) AS avg_utilisation_pct,
    (SELECT count(*) FROM rental.vehicle WHERE status <> 'retired')                   AS fleet_size,
    (SELECT count(*) FROM reporting.reconciliation_exceptions)                       AS reconciliation_exceptions,
    now()                                                                              AS generated_at;
