-- =====================================================================================
-- Roles, permissions and row-level security
--
--   rental_agent    counter staff. Can read and act on their own branch's bookings only,
--                   and can only change data through the business functions.
--   rental_analyst  BI and reporting. Reads the reporting views only; no personal data.
-- =====================================================================================
SET search_path = rental, public;

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rental_agent')   THEN CREATE ROLE rental_agent NOLOGIN;   END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rental_analyst') THEN CREATE ROLE rental_analyst NOLOGIN; END IF;
    -- Example logins (passwords are set outside the repository)
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'agent_jnb')   THEN CREATE ROLE agent_jnb LOGIN IN ROLE rental_agent;     END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'agent_cpt')   THEN CREATE ROLE agent_cpt LOGIN IN ROLE rental_agent;     END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'bi_reader')   THEN CREATE ROLE bi_reader LOGIN IN ROLE rental_analyst;   END IF;
END $$;

REVOKE ALL ON SCHEMA rental, reporting FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA rental FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA rental FROM PUBLIC;

-- Agents: read reference data and their branch's operational data; write only via functions
GRANT USAGE ON SCHEMA rental TO rental_agent;
GRANT SELECT ON branch, vehicle_category, vehicle_model, vehicle, rate, season, extra, setting,
                customer, reservation, reservation_extra, rental.rental, charge_line, payment TO rental_agent;
GRANT EXECUTE ON FUNCTION quote(text, smallint, smallint, timestamptz, timestamptz, text[]),
                          available_vehicles(text, smallint, smallint, timestamptz, timestamptz, timestamptz),
                          create_reservation(integer, text, smallint, smallint, timestamptz, timestamptz, text[], integer, timestamptz),
                          cancel_reservation(bigint, timestamptz, text),
                          pickup(bigint, timestamptz, smallint, payment_method),
                          return_vehicle(bigint, timestamptz, integer, smallint, text, numeric, payment_method),
                          rental_days(timestamptz, timestamptz), local_date(timestamptz), day_price(text, date),
                          setting_value(text), vehicle_location(integer, timestamptz)
      TO rental_agent;

-- Which branch does the logged-in user work at?
CREATE FUNCTION my_branch() RETURNS smallint
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = rental, public AS $$
    SELECT branch_id FROM employee WHERE db_username = session_user   -- session_user: the login, even inside SECURITY DEFINER
$$;
GRANT EXECUTE ON FUNCTION my_branch() TO rental_agent;

ALTER TABLE reservation ENABLE ROW LEVEL SECURITY;
ALTER TABLE rental.rental ENABLE ROW LEVEL SECURITY;
ALTER TABLE charge_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE payment ENABLE ROW LEVEL SECURITY;

-- An agent sees bookings that start or end at their branch
CREATE POLICY branch_reservations ON reservation FOR SELECT TO rental_agent
    USING (pickup_branch_id = my_branch() OR return_branch_id = my_branch());
-- Child tables follow the parent: the sub-query is itself filtered by the policy above
CREATE POLICY branch_rentals  ON rental.rental FOR SELECT TO rental_agent
    USING (EXISTS (SELECT 1 FROM reservation r WHERE r.reservation_id = rental.reservation_id));
CREATE POLICY branch_charges  ON charge_line  FOR SELECT TO rental_agent
    USING (EXISTS (SELECT 1 FROM reservation r WHERE r.reservation_id = charge_line.reservation_id));
CREATE POLICY branch_payments ON payment      FOR SELECT TO rental_agent
    USING (EXISTS (SELECT 1 FROM reservation r WHERE r.reservation_id = payment.reservation_id));

-- Analysts: reporting views only (views run with the owner's rights, so no table access is needed)
GRANT USAGE ON SCHEMA reporting, rental TO rental_analyst;    -- schema usage alone gives no table access
GRANT EXECUTE ON FUNCTION rental_days(timestamptz, timestamptz), local_date(timestamptz), day_price(text, date),
                          setting_value(text) TO rental_analyst;
GRANT SELECT ON ALL TABLES IN SCHEMA reporting TO rental_analyst;
