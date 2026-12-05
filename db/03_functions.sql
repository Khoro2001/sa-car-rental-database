-- =====================================================================================
-- Business logic: pricing, availability, booking, pickup, return, cancellation
--
-- Every operation that changes data goes through one of these functions, so the rules
-- live in one place and every client (counter app, website, scripts) behaves the same.
--
-- Errors use custom SQLSTATE codes so callers can react to the reason:
--   RN001 no vehicle available        RN002 driver too young
--   RN003 licence not valid           RN004 invalid dates
--   RN005 branch inactive             RN006 wrong reservation state
--   RN007 invalid return data         RN010 closed record cannot be changed
-- =====================================================================================
SET search_path = rental, public;

-- ---------- Small helpers -----------------------------------------------------------
CREATE FUNCTION setting_value(p_key text) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = rental, public AS $$ SELECT value FROM rental.setting WHERE key = p_key $$;

CREATE FUNCTION rental_days(p_from timestamptz, p_to timestamptz) RETURNS integer
LANGUAGE sql IMMUTABLE AS $$ SELECT greatest(1, ceil(extract(epoch FROM p_to - p_from) / 86400.0))::integer $$;

-- Local (South African) calendar date of a moment
CREATE FUNCTION local_date(p_at timestamptz) RETURNS date
LANGUAGE sql IMMUTABLE AS $$ SELECT (p_at AT TIME ZONE 'Africa/Johannesburg')::date $$;

-- The moment the business event happened. Functions set it so triggers can use it.
CREATE FUNCTION event_time() RETURNS timestamptz
LANGUAGE sql STABLE AS $$ SELECT coalesce(nullif(current_setting('rental.event_time', true), '')::timestamptz, now()) $$;

CREATE FUNCTION set_event_time(p_at timestamptz) RETURNS void
LANGUAGE sql AS $$ SELECT set_config('rental.event_time', p_at::text, true) $$;

-- ---------- Pricing -----------------------------------------------------------------
-- Price of one rental day: the rate valid on that date times that date's season multiplier
CREATE FUNCTION day_price(p_category text, p_day date) RETURNS numeric
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = rental, public AS $$
DECLARE v_price numeric;
BEGIN
    SELECT r.daily_rate * coalesce((SELECT s.multiplier FROM rental.season s
                                     WHERE p_day BETWEEN s.starts_on AND s.ends_on), 1)
      INTO v_price
      FROM rental.rate r
     WHERE r.category_code = p_category
       AND p_day >= r.valid_from AND (r.valid_to IS NULL OR p_day < r.valid_to);
    IF v_price IS NULL THEN
        RAISE EXCEPTION 'No rate for category % on %', p_category, p_day;
    END IF;
    RETURN round(v_price, 2);
END $$;

CREATE FUNCTION rate_on(p_category text, p_day date) RETURNS rental.rate
LANGUAGE sql STABLE AS $$
    SELECT * FROM rental.rate
     WHERE category_code = p_category AND p_day >= valid_from AND (valid_to IS NULL OR p_day < valid_to)
$$;

-- Itemised quote: base days, extras and the one-way fee
CREATE FUNCTION quote(p_category text, p_pickup_branch smallint, p_return_branch smallint,
                      p_pickup_at timestamptz, p_return_at timestamptz, p_extras text[] DEFAULT '{}')
RETURNS TABLE (charge_type rental.charge_type, description text, amount numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_days  integer := rental.rental_days(p_pickup_at, p_return_at);
    v_start date    := rental.local_date(p_pickup_at);
    v_base  numeric;
    v_same  boolean;
BEGIN
    SELECT sum(rental.day_price(p_category, v_start + i)) INTO v_base FROM generate_series(0, v_days - 1) i;
    charge_type := 'base'; description := format('%s day(s), %s', v_days, p_category); amount := v_base;
    RETURN NEXT;

    RETURN QUERY
        SELECT 'extra'::rental.charge_type, e.name,
               round(least(e.daily_price * v_days, coalesce(e.max_charge, e.daily_price * v_days)), 2)
          FROM rental.extra e WHERE e.extra_code = ANY (p_extras);

    IF p_pickup_branch <> p_return_branch THEN
        SELECT a.province_code = b.province_code INTO v_same
          FROM rental.branch a, rental.branch b WHERE a.branch_id = p_pickup_branch AND b.branch_id = p_return_branch;
        charge_type := 'one_way';
        description := CASE WHEN v_same THEN 'One-way fee (same province)' ELSE 'One-way fee (other province)' END;
        amount      := rental.setting_value(CASE WHEN v_same THEN 'one_way_fee_same_prov' ELSE 'one_way_fee_other_prov' END);
        RETURN NEXT;
    END IF;
END $$;

-- ---------- Availability ------------------------------------------------------------
-- Where a vehicle will be at a given moment: where its last booking before then ends,
-- or where it was last transferred to, whichever happened later
CREATE FUNCTION vehicle_location(p_vehicle integer, p_at timestamptz) RETURNS smallint
LANGUAGE sql STABLE AS $$
    SELECT coalesce(
        (SELECT branch_id FROM (
            (SELECT r.return_branch_id AS branch_id, r.pickup_at AS moved_at FROM rental.reservation r
              WHERE r.vehicle_id = p_vehicle AND r.status IN ('booked', 'active', 'completed') AND r.pickup_at < p_at
              ORDER BY r.pickup_at DESC LIMIT 1)
            UNION ALL
            (SELECT t.to_branch_id, t.departed_at FROM rental.vehicle_transfer t
              WHERE t.vehicle_id = p_vehicle AND t.departed_at < p_at
              ORDER BY t.departed_at DESC LIMIT 1)
         ) last_move ORDER BY moved_at DESC LIMIT 1),
        (SELECT v.home_branch_id FROM rental.vehicle v WHERE v.vehicle_id = p_vehicle))
$$;

-- Vehicles that can take a booking. A 2-hour turnaround is kept between rentals, and if the
-- vehicle already has a later booking, it must be returned to the branch that booking starts from.
--
-- Candidates are ordered "best fit": the car whose existing bookings sit closest around the
-- requested period comes first. Packing bookings tightly leaves free time in long, usable
-- blocks instead of scattering short gaps across the fleet (measured: far fewer refusals).
CREATE FUNCTION available_vehicles(p_category text, p_pickup_branch smallint, p_return_branch smallint,
                                   p_from timestamptz, p_to timestamptz, p_as_of timestamptz DEFAULT now())
RETURNS TABLE (vehicle_id integer, idle_hours_before numeric, idle_hours_after numeric)
LANGUAGE sql STABLE AS $$
    SELECT v.vehicle_id,
           round(extract(epoch FROM p_from - coalesce(prev.return_at, p_as_of)) / 3600.0, 1),
           round(extract(epoch FROM nxt.pickup_at - p_to) / 3600.0, 1)
      FROM rental.vehicle v
      JOIN rental.vehicle_model m USING (model_id)
      LEFT JOIN LATERAL (SELECT r.return_at FROM rental.reservation r
                          WHERE r.vehicle_id = v.vehicle_id AND r.status IN ('booked', 'active') AND r.return_at <= p_from
                          ORDER BY r.return_at DESC LIMIT 1) prev ON true
      LEFT JOIN LATERAL (SELECT r.pickup_at, r.pickup_branch_id FROM rental.reservation r
                          WHERE r.vehicle_id = v.vehicle_id AND r.status = 'booked' AND r.pickup_at >= p_to
                          ORDER BY r.pickup_at LIMIT 1) nxt ON true
     WHERE m.category_code = p_category
       AND v.status <> 'retired'
       AND v.acquired_on <= rental.local_date(p_from)
       AND NOT (v.status = 'maintenance' AND p_from < p_as_of + interval '2 days')
       AND rental.vehicle_location(v.vehicle_id, p_from) = p_pickup_branch
       AND NOT EXISTS (SELECT 1 FROM rental.reservation r
                        WHERE r.vehicle_id = v.vehicle_id AND r.status IN ('booked', 'active')
                          AND r.period && tstzrange(p_from - interval '2 hours', p_to + interval '2 hours'))
       AND coalesce(nxt.pickup_branch_id, p_return_branch) = p_return_branch
     ORDER BY (nxt.pickup_at IS NULL),                                          -- slot the booking into an existing gap first
              coalesce(p_from - prev.return_at, interval '1000 days')
                + coalesce(nxt.pickup_at - p_to, interval '1000 days'),       -- then the tightest gap
              v.odometer_km                                                    -- then spread kilometres
$$;

-- ---------- Booking -----------------------------------------------------------------
CREATE FUNCTION create_reservation(p_customer integer, p_category text, p_pickup_branch smallint,
                                   p_return_branch smallint, p_pickup_at timestamptz, p_return_at timestamptz,
                                   p_extras text[] DEFAULT '{}', p_employee integer DEFAULT NULL,
                                   p_as_of timestamptz DEFAULT now())
RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rental, public AS $$
DECLARE
    c        customer%ROWTYPE;
    v_id     bigint;
    v_total  numeric;
    v_car    integer;
BEGIN
    PERFORM set_event_time(p_as_of);
    IF p_return_at <= p_pickup_at OR p_pickup_at < p_as_of THEN
        RAISE EXCEPTION 'Return must be after pickup, and pickup cannot be in the past' USING ERRCODE = 'RN004';
    END IF;
    IF EXISTS (SELECT 1 FROM branch WHERE branch_id IN (p_pickup_branch, p_return_branch) AND NOT is_active) THEN
        RAISE EXCEPTION 'Branch is not active' USING ERRCODE = 'RN005';
    END IF;

    SELECT * INTO STRICT c FROM customer WHERE customer_id = p_customer;
    IF extract(year FROM age(local_date(p_pickup_at), c.date_of_birth)) < setting_value('min_driver_age') THEN
        RAISE EXCEPTION 'Driver must be at least % on the pickup date', setting_value('min_driver_age') USING ERRCODE = 'RN002';
    END IF;
    IF c.licence_expiry < local_date(p_return_at) THEN
        RAISE EXCEPTION 'Driving licence expires before the return date' USING ERRCODE = 'RN003';
    END IF;

    SELECT sum(q.amount) INTO v_total FROM quote(p_category, p_pickup_branch, p_return_branch, p_pickup_at, p_return_at, p_extras) q;

    -- Try candidate vehicles in order. If another session grabs the same car at the same moment,
    -- the no_double_booking constraint rejects our insert and we simply try the next car.
    FOR v_car IN SELECT a.vehicle_id FROM available_vehicles(p_category, p_pickup_branch, p_return_branch,
                                                             p_pickup_at, p_return_at, p_as_of) a LOOP
        BEGIN
            INSERT INTO reservation (customer_id, category_code, vehicle_id, pickup_branch_id, return_branch_id,
                                     pickup_at, return_at, quoted_total, created_at, created_by)
            VALUES (p_customer, p_category, v_car, p_pickup_branch, p_return_branch,
                    p_pickup_at, p_return_at, v_total, p_as_of, p_employee)
            RETURNING reservation_id INTO v_id;
            EXIT;
        EXCEPTION WHEN exclusion_violation THEN
            CONTINUE;
        END;
    END LOOP;

    IF v_id IS NULL THEN
        RAISE EXCEPTION 'No % vehicle available at this branch for these dates', p_category USING ERRCODE = 'RN001';
    END IF;

    INSERT INTO reservation_extra (reservation_id, extra_code)
    SELECT v_id, unnest(p_extras);
    RETURN v_id;
END $$;

-- Same as create_reservation, but a refusal is logged as lost demand instead of raising an error
CREATE FUNCTION try_reservation(p_customer integer, p_category text, p_pickup_branch smallint,
                                p_return_branch smallint, p_pickup_at timestamptz, p_return_at timestamptz,
                                p_extras text[] DEFAULT '{}', p_employee integer DEFAULT NULL,
                                p_as_of timestamptz DEFAULT now())
RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rental, public AS $$
BEGIN
    RETURN create_reservation(p_customer, p_category, p_pickup_branch, p_return_branch,
                              p_pickup_at, p_return_at, p_extras, p_employee, p_as_of);
EXCEPTION WHEN SQLSTATE 'RN001' OR SQLSTATE 'RN002' OR SQLSTATE 'RN003' OR SQLSTATE 'RN004' OR SQLSTATE 'RN005' THEN
    INSERT INTO booking_rejection (customer_id, category_code, pickup_branch_id, pickup_at, return_at,
                                   reason_code, reason, attempted_at)
    VALUES (p_customer, p_category, p_pickup_branch, p_pickup_at, p_return_at, SQLSTATE, SQLERRM, p_as_of);
    RETURN NULL;
END $$;

-- ---------- Cancellation and no-shows -----------------------------------------------
-- p_reason = 'no_vehicle' is used when the company cannot supply a car: no fee is ever charged then
CREATE FUNCTION cancel_reservation(p_reservation bigint, p_at timestamptz DEFAULT now(), p_reason text DEFAULT 'customer')
RETURNS numeric
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rental, public AS $$
DECLARE r reservation%ROWTYPE; v_fee numeric := 0;
BEGIN
    PERFORM set_event_time(p_at);
    SELECT * INTO STRICT r FROM reservation WHERE reservation_id = p_reservation FOR UPDATE;
    IF r.status <> 'booked' THEN
        RAISE EXCEPTION 'Only booked reservations can be cancelled (this one is %)', r.status USING ERRCODE = 'RN006';
    END IF;
    IF p_reason = 'customer' AND r.pickup_at - p_at < make_interval(hours => setting_value('free_cancel_hours')::int) THEN
        v_fee := day_price(r.category_code, local_date(r.pickup_at));
        INSERT INTO charge_line (reservation_id, charge_type, description, amount, created_at)
        VALUES (p_reservation, 'cancellation', 'Late cancellation: one day charged', v_fee, p_at);
        INSERT INTO payment (reservation_id, kind, method, amount, paid_at) VALUES (p_reservation, 'rental', 'card', v_fee, p_at);
    END IF;
    UPDATE reservation SET status = 'cancelled', cancelled_at = p_at, cancellation_reason = p_reason
     WHERE reservation_id = p_reservation;
    RETURN v_fee;
END $$;

CREATE FUNCTION mark_no_shows(p_as_of timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rental, public AS $$
DECLARE r record; n integer := 0; v_fee numeric;
BEGIN
    PERFORM set_event_time(p_as_of);
    FOR r IN SELECT reservation_id, category_code, pickup_at FROM reservation
              WHERE status = 'booked'
                AND pickup_at + make_interval(hours => setting_value('no_show_after_hours')::int) < p_as_of
              FOR UPDATE LOOP
        v_fee := day_price(r.category_code, local_date(r.pickup_at));
        INSERT INTO charge_line (reservation_id, charge_type, description, amount, created_at)
        VALUES (r.reservation_id, 'no_show', 'No-show: one day charged', v_fee, p_as_of);
        INSERT INTO payment (reservation_id, kind, method, amount, paid_at) VALUES (r.reservation_id, 'rental', 'card', v_fee, p_as_of);
        UPDATE reservation SET status = 'no_show' WHERE reservation_id = r.reservation_id;
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- ---------- Pickup ------------------------------------------------------------------
-- If the allocated car is not ready (late return, in the workshop, at another branch), another car
-- of the same category is allocated. If none is free, the customer gets a free upgrade.
CREATE FUNCTION pickup(p_reservation bigint, p_at timestamptz DEFAULT now(), p_fuel_pct smallint DEFAULT 100,
                       p_method rental.payment_method DEFAULT 'card')
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rental, public AS $$
DECLARE
    r        reservation%ROWTYPE;
    v_cat    text;
    v_car    integer;
    v_up     boolean := false;
BEGIN
    PERFORM set_event_time(p_at);
    SELECT * INTO STRICT r FROM reservation WHERE reservation_id = p_reservation FOR UPDATE;
    IF r.status <> 'booked' THEN
        RAISE EXCEPTION 'Reservation % is %, not booked', r.reference, r.status USING ERRCODE = 'RN006';
    END IF;

    v_cat := r.category_code;
    WHILE v_cat IS NOT NULL AND v_car IS NULL LOOP
        SELECT v.vehicle_id INTO v_car
          FROM vehicle v JOIN vehicle_model m USING (model_id)
         WHERE m.category_code = v_cat AND v.status = 'available' AND v.current_branch_id = r.pickup_branch_id
           AND NOT EXISTS (SELECT 1 FROM reservation o
                            WHERE o.vehicle_id = v.vehicle_id AND o.reservation_id <> r.reservation_id
                              AND o.status IN ('booked', 'active') AND o.period && tstzrange(p_at, r.return_at))
         ORDER BY (v.vehicle_id = r.vehicle_id) DESC, v.odometer_km      -- keep the allocated car if it is ready
         LIMIT 1
         FOR UPDATE OF v SKIP LOCKED;
        IF v_car IS NULL THEN
            SELECT upgrade_to INTO v_cat FROM vehicle_category WHERE category_code = v_cat;
            v_up := true;
        END IF;
    END LOOP;
    IF v_car IS NULL THEN
        RAISE EXCEPTION 'No vehicle ready at the branch for %', r.reference USING ERRCODE = 'RN001';
    END IF;

    UPDATE reservation SET vehicle_id = v_car, status = 'active' WHERE reservation_id = p_reservation;
    INSERT INTO rental (reservation_id, vehicle_id, picked_up_at, odometer_out, fuel_out_pct, was_upgraded)
    SELECT p_reservation, v_car, p_at, v.odometer_km, p_fuel_pct, v_up FROM vehicle v WHERE v.vehicle_id = v_car;
    UPDATE vehicle SET status = 'rented' WHERE vehicle_id = v_car;
    INSERT INTO payment (reservation_id, kind, method, amount, paid_at)
    SELECT p_reservation, 'deposit', p_method, deposit_amount, p_at FROM vehicle_category WHERE category_code = r.category_code;
    RETURN v_car;
END $$;

-- ---------- Return ------------------------------------------------------------------
CREATE FUNCTION return_vehicle(p_reservation bigint, p_at timestamptz, p_odometer_in integer, p_fuel_in_pct smallint,
                               p_damage_severity text DEFAULT NULL, p_repair_cost numeric DEFAULT 0,
                               p_method rental.payment_method DEFAULT 'card')
RETURNS numeric
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rental, public AS $$
DECLARE
    r          reservation%ROWTYPE;
    a          rental.rental%ROWTYPE;
    rt         rate%ROWTYPE;
    v_tank     smallint;
    v_days     integer;
    v_late     integer := 0;
    v_excess   integer;
    v_litres   numeric;
    v_deposit  numeric;
    v_charged  numeric := 0;
    v_total    numeric;
BEGIN
    PERFORM set_event_time(p_at);
    SELECT * INTO STRICT r FROM reservation WHERE reservation_id = p_reservation FOR UPDATE;
    IF r.status <> 'active' THEN
        RAISE EXCEPTION 'Reservation % is %, not active', r.reference, r.status USING ERRCODE = 'RN006';
    END IF;
    SELECT * INTO STRICT a FROM rental.rental WHERE reservation_id = p_reservation;
    IF p_odometer_in < a.odometer_out OR p_at <= a.picked_up_at THEN
        RAISE EXCEPTION 'Return odometer and time must be after pickup' USING ERRCODE = 'RN007';
    END IF;

    v_days := rental_days(r.pickup_at, r.return_at);
    rt     := rate_on(r.category_code, local_date(r.pickup_at));
    SELECT m.tank_litres INTO v_tank FROM vehicle v JOIN vehicle_model m USING (model_id) WHERE v.vehicle_id = a.vehicle_id;
    SELECT deposit_amount INTO v_deposit FROM vehicle_category WHERE category_code = r.category_code;

    -- 1. What was booked (always at the booked category's price, even after a free upgrade)
    INSERT INTO charge_line (reservation_id, charge_type, description, amount, created_at)
    SELECT p_reservation, q.charge_type, q.description, q.amount, p_at
      FROM quote(r.category_code, r.pickup_branch_id, r.return_branch_id, r.pickup_at, r.return_at,
                 ARRAY(SELECT extra_code FROM reservation_extra WHERE reservation_id = p_reservation)) q;

    -- 2. Late return: each started day after the grace period, at a premium
    IF p_at > r.return_at + make_interval(mins => setting_value('late_grace_minutes')::int) THEN
        v_late := ceil(extract(epoch FROM p_at - r.return_at) / 86400.0)::int;
        INSERT INTO charge_line (reservation_id, charge_type, description, amount, created_at)
        VALUES (p_reservation, 'late_return', format('%s late day(s)', v_late),
                round(v_late * day_price(r.category_code, local_date(r.return_at)) * setting_value('late_day_multiplier'), 2), p_at);
    END IF;

    -- 3. Kilometres above the allowance
    v_excess := (p_odometer_in - a.odometer_out) - rt.km_allowance_day * (v_days + v_late);
    IF v_excess > 0 THEN
        INSERT INTO charge_line (reservation_id, charge_type, description, amount, created_at)
        VALUES (p_reservation, 'excess_km', format('%s km over the allowance', v_excess), round(v_excess * rt.excess_km_rate, 2), p_at);
    END IF;

    -- 4. Missing fuel
    IF p_fuel_in_pct < a.fuel_out_pct THEN
        v_litres := round(v_tank * (a.fuel_out_pct - p_fuel_in_pct) / 100.0, 1);
        INSERT INTO charge_line (reservation_id, charge_type, description, amount, created_at)
        VALUES (p_reservation, 'fuel', format('%s litres refuelled', v_litres),
                round(v_litres * setting_value('fuel_price_per_litre') + setting_value('refuel_service_fee'), 2), p_at);
    END IF;

    -- 5. Damage: the customer pays up to the deposit; the car goes to the workshop
    IF p_damage_severity IS NOT NULL THEN
        v_charged := least(p_repair_cost, v_deposit);
        INSERT INTO damage_report (reservation_id, vehicle_id, reported_at, severity, description, repair_cost, charged_to_customer)
        VALUES (p_reservation, a.vehicle_id, p_at, p_damage_severity, initcap(p_damage_severity) || ' damage found at return',
                p_repair_cost, v_charged);
        INSERT INTO charge_line (reservation_id, charge_type, description, amount, created_at)
        VALUES (p_reservation, 'damage', 'Damage (liability capped at the deposit)', v_charged, p_at);
        INSERT INTO maintenance (vehicle_id, branch_id, kind, reason, odometer_km, started_at)
        VALUES (a.vehicle_id, r.return_branch_id, 'repair', p_damage_severity || ' damage', p_odometer_in, p_at);
    END IF;

    UPDATE rental.rental SET returned_at = p_at, odometer_in = p_odometer_in, fuel_in_pct = p_fuel_in_pct
     WHERE reservation_id = p_reservation;
    UPDATE vehicle
       SET odometer_km = p_odometer_in, current_branch_id = r.return_branch_id,
           status = CASE WHEN p_damage_severity IS NOT NULL THEN 'maintenance'::vehicle_status ELSE 'available' END
     WHERE vehicle_id = a.vehicle_id;                                      -- the service-due trigger may send it to the workshop
    UPDATE reservation SET status = 'completed' WHERE reservation_id = p_reservation;

    SELECT sum(amount) INTO v_total FROM charge_line WHERE reservation_id = p_reservation;
    INSERT INTO payment (reservation_id, kind, method, amount, paid_at) VALUES
        (p_reservation, 'rental', p_method, v_total, p_at),
        (p_reservation, 'refund', p_method, -v_deposit, p_at);
    RETURN v_total;
END $$;

-- ---------- Workshop ----------------------------------------------------------------
CREATE FUNCTION complete_maintenance(p_maintenance bigint, p_at timestamptz, p_cost numeric)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rental, public AS $$
DECLARE m maintenance%ROWTYPE;
BEGIN
    PERFORM set_event_time(p_at);
    UPDATE maintenance SET completed_at = p_at, cost = p_cost
     WHERE maintenance_id = p_maintenance AND completed_at IS NULL
    RETURNING * INTO m;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Maintenance job % is not open', p_maintenance USING ERRCODE = 'RN006';
    END IF;
    UPDATE vehicle
       SET status = 'available',
           last_service_km = CASE WHEN m.kind = 'service' THEN odometer_km ELSE last_service_km END
     WHERE vehicle_id = m.vehicle_id AND status = 'maintenance';
END $$;

-- Nightly repositioning: idle cars away from home, with no future bookings, are driven home
CREATE FUNCTION rebalance_fleet(p_as_of timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rental, public AS $$
DECLARE n integer;
BEGIN
    PERFORM set_event_time(p_as_of);
    WITH moved AS (
        INSERT INTO vehicle_transfer (vehicle_id, from_branch_id, to_branch_id, departed_at, cost)
        SELECT v.vehicle_id, v.current_branch_id, v.home_branch_id, p_as_of,
               setting_value(CASE WHEN f.province_code = h.province_code THEN 'transfer_cost_same_prov'
                                  ELSE 'transfer_cost_other_prov' END)
          FROM vehicle v
          JOIN branch f ON f.branch_id = v.current_branch_id
          JOIN branch h ON h.branch_id = v.home_branch_id
         WHERE v.status = 'available' AND v.current_branch_id <> v.home_branch_id
           AND NOT EXISTS (SELECT 1 FROM reservation r WHERE r.vehicle_id = v.vehicle_id AND r.status IN ('booked', 'active'))
        RETURNING vehicle_id, to_branch_id
    )
    UPDATE vehicle v SET current_branch_id = m.to_branch_id FROM moved m WHERE v.vehicle_id = m.vehicle_id;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;

-- Loyalty tiers from completed rentals in the last 12 months: 6+ gold, 3+ silver
CREATE FUNCTION refresh_loyalty_tiers(p_as_of timestamptz DEFAULT now())
RETURNS integer
LANGUAGE sql SECURITY DEFINER SET search_path = rental, public AS $$
    WITH n AS (
        SELECT c.customer_id,
               CASE WHEN count(r.*) >= 6 THEN 'gold' WHEN count(r.*) >= 3 THEN 'silver' ELSE 'standard' END AS tier
          FROM customer c
          LEFT JOIN reservation r ON r.customer_id = c.customer_id AND r.status = 'completed'
                                 AND r.return_at > p_as_of - interval '12 months' AND r.return_at <= p_as_of
         GROUP BY c.customer_id
    ), u AS (
        UPDATE customer c SET loyalty_tier = n.tier FROM n
         WHERE n.customer_id = c.customer_id AND c.loyalty_tier <> n.tier
        RETURNING 1
    )
    SELECT count(*)::integer FROM u
$$;

-- ---------- Triggers ----------------------------------------------------------------
-- When a returned car passes its service interval, it is booked into the workshop automatically
CREATE FUNCTION trg_service_due() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = 'available' AND NEW.odometer_km - NEW.last_service_km >= NEW.service_interval_km
       AND NOT EXISTS (SELECT 1 FROM rental.maintenance WHERE vehicle_id = NEW.vehicle_id AND completed_at IS NULL) THEN
        NEW.status := 'maintenance';
        INSERT INTO rental.maintenance (vehicle_id, branch_id, kind, reason, odometer_km, started_at)
        VALUES (NEW.vehicle_id, NEW.current_branch_id, 'service',
                format('Scheduled service at %s km', NEW.odometer_km), NEW.odometer_km, rental.event_time());
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER vehicle_service_due BEFORE UPDATE OF odometer_km, status ON vehicle
    FOR EACH ROW EXECUTE FUNCTION trg_service_due();

-- Reservations move forward only, and closed ones are frozen
CREATE FUNCTION trg_reservation_flow() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.status IN ('completed', 'cancelled', 'no_show') THEN
        RAISE EXCEPTION 'Reservation % is % and cannot be changed', OLD.reference, OLD.status USING ERRCODE = 'RN010';
    END IF;
    IF NEW.status <> OLD.status AND NOT (
         (OLD.status = 'booked' AND NEW.status IN ('active', 'cancelled', 'no_show')) OR
         (OLD.status = 'active' AND NEW.status = 'completed')) THEN
        RAISE EXCEPTION 'Status cannot go from % to %', OLD.status, NEW.status USING ERRCODE = 'RN006';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER reservation_flow BEFORE UPDATE ON reservation FOR EACH ROW EXECUTE FUNCTION trg_reservation_flow();

-- Financial records are append-only
CREATE FUNCTION trg_no_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% rows cannot be deleted; add a correcting entry instead', TG_TABLE_NAME USING ERRCODE = 'RN010';
END $$;
CREATE TRIGGER charge_line_no_delete BEFORE DELETE ON charge_line FOR EACH ROW EXECUTE FUNCTION trg_no_delete();
CREATE TRIGGER payment_no_delete     BEFORE DELETE ON payment     FOR EACH ROW EXECUTE FUNCTION trg_no_delete();
CREATE TRIGGER reservation_no_delete BEFORE DELETE ON reservation FOR EACH ROW EXECUTE FUNCTION trg_no_delete();

-- Generic audit trail. The trigger arguments name the key column(s) of the audited table.
CREATE FUNCTION trg_audit() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_row jsonb := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
    v_key text  := '';
    i     integer;
BEGIN
    FOR i IN 0 .. TG_NARGS - 1 LOOP
        v_key := v_key || CASE WHEN i > 0 THEN '@' ELSE '' END || (v_row ->> TG_ARGV[i]);
    END LOOP;
    INSERT INTO rental.audit_log (table_name, row_key, action, old_data, new_data)
    VALUES (TG_TABLE_NAME, v_key, TG_OP,
            CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
            CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END);
    RETURN NULL;
END $$;
CREATE TRIGGER reservation_audit AFTER UPDATE OF status, vehicle_id ON reservation
    FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status OR OLD.vehicle_id IS DISTINCT FROM NEW.vehicle_id)
    EXECUTE FUNCTION trg_audit('reservation_id');
CREATE TRIGGER vehicle_audit AFTER UPDATE OF status ON vehicle
    FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION trg_audit('vehicle_id');
CREATE TRIGGER rate_audit    AFTER INSERT OR UPDATE OR DELETE ON rate    FOR EACH ROW EXECUTE FUNCTION trg_audit('category_code', 'valid_from');
CREATE TRIGGER setting_audit AFTER INSERT OR UPDATE OR DELETE ON setting FOR EACH ROW EXECUTE FUNCTION trg_audit('key');
