-- =====================================================================================
-- Car-rental operations database: core schema
-- PostgreSQL 16. Normalised to third normal form. Business rules are enforced by the
-- database itself (constraints, exclusion constraints, triggers), not only by the app.
-- =====================================================================================

CREATE EXTENSION IF NOT EXISTS btree_gist;     -- lets an exclusion constraint mix "=" with range overlap

DROP SCHEMA IF EXISTS reporting CASCADE;
DROP SCHEMA IF EXISTS rental CASCADE;
CREATE SCHEMA rental;
SET search_path = rental, public;

-- ---------- Enumerated types --------------------------------------------------------
CREATE TYPE vehicle_status     AS ENUM ('available', 'rented', 'maintenance', 'retired');
CREATE TYPE reservation_status AS ENUM ('booked', 'active', 'completed', 'cancelled', 'no_show');
CREATE TYPE payment_kind       AS ENUM ('deposit', 'rental', 'refund');
CREATE TYPE payment_method     AS ENUM ('card', 'eft', 'cash');
CREATE TYPE charge_type        AS ENUM ('base', 'extra', 'one_way', 'late_return', 'excess_km', 'fuel',
                                        'damage', 'cancellation', 'no_show');

-- ---------- Locations ---------------------------------------------------------------
CREATE TABLE province (
    province_code char(2) PRIMARY KEY,
    name          text NOT NULL UNIQUE
);

CREATE TABLE branch (
    branch_id     smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code          char(3)  NOT NULL UNIQUE CHECK (code ~ '^[A-Z]{3}$'),
    name          text     NOT NULL UNIQUE,
    city          text     NOT NULL,
    province_code char(2)  NOT NULL REFERENCES province,
    branch_type   text     NOT NULL CHECK (branch_type IN ('airport', 'city')),
    opened_on     date     NOT NULL,
    is_active     boolean  NOT NULL DEFAULT true
);

-- ---------- Fleet -------------------------------------------------------------------
CREATE TABLE vehicle_category (
    category_code  text          PRIMARY KEY CHECK (category_code ~ '^[A-Z]{3,6}$'),
    name           text          NOT NULL UNIQUE,
    seats          smallint      NOT NULL CHECK (seats BETWEEN 2 AND 16),
    transmission   text          NOT NULL CHECK (transmission IN ('manual', 'automatic')),
    deposit_amount numeric(10,2) NOT NULL CHECK (deposit_amount >= 0),
    upgrade_to     text          REFERENCES vehicle_category,          -- next category up, for free upgrades
    sort_order     smallint      NOT NULL UNIQUE
);

CREATE TABLE vehicle_model (
    model_id      integer  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    make          text     NOT NULL,
    model         text     NOT NULL,
    category_code text     NOT NULL REFERENCES vehicle_category,
    fuel_type     text     NOT NULL CHECK (fuel_type IN ('petrol', 'diesel', 'hybrid')),
    tank_litres   smallint NOT NULL CHECK (tank_litres BETWEEN 20 AND 120),
    UNIQUE (make, model)
);

CREATE TABLE vehicle (
    vehicle_id          integer        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    registration        text           NOT NULL UNIQUE CHECK (registration ~ '^[A-Z]{2} [0-9]{2} [A-Z]{2} (GP|WC|ZN|EC|FS)$'),
    vin                 char(17)       NOT NULL UNIQUE CHECK (vin ~ '^[A-HJ-NPR-Z0-9]{17}$'),
    model_id            integer        NOT NULL REFERENCES vehicle_model,
    model_year          smallint       NOT NULL CHECK (model_year BETWEEN 2018 AND 2030),
    home_branch_id      smallint       NOT NULL REFERENCES branch,
    current_branch_id   smallint       NOT NULL REFERENCES branch,
    acquired_on         date           NOT NULL,
    odometer_km         integer        NOT NULL DEFAULT 0 CHECK (odometer_km >= 0),
    last_service_km     integer        NOT NULL DEFAULT 0 CHECK (last_service_km >= 0),
    service_interval_km integer        NOT NULL DEFAULT 15000 CHECK (service_interval_km > 0),
    status              vehicle_status NOT NULL DEFAULT 'available',
    CHECK (last_service_km <= odometer_km)
);

-- ---------- Pricing (history kept; periods may not overlap) -------------------------
CREATE TABLE rate (
    category_code     text          NOT NULL REFERENCES vehicle_category,
    valid_from        date          NOT NULL,
    valid_to          date,                                            -- NULL = still current
    daily_rate        numeric(10,2) NOT NULL CHECK (daily_rate > 0),
    km_allowance_day  smallint      NOT NULL CHECK (km_allowance_day > 0),
    excess_km_rate    numeric(6,2)  NOT NULL CHECK (excess_km_rate >= 0),
    PRIMARY KEY (category_code, valid_from),
    CHECK (valid_to IS NULL OR valid_to > valid_from),
    EXCLUDE USING gist (category_code WITH =, daterange(valid_from, valid_to) WITH &&)
);

CREATE TABLE season (
    season_id  integer      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name       text         NOT NULL,
    starts_on  date         NOT NULL,
    ends_on    date         NOT NULL,                                  -- inclusive
    multiplier numeric(4,2) NOT NULL CHECK (multiplier BETWEEN 0.5 AND 2.0),
    CHECK (ends_on >= starts_on),
    EXCLUDE USING gist (daterange(starts_on, ends_on, '[]') WITH &&)   -- seasons never overlap
);

CREATE TABLE extra (
    extra_code  text          PRIMARY KEY,
    name        text          NOT NULL UNIQUE,
    daily_price numeric(8,2)  NOT NULL CHECK (daily_price >= 0),
    max_charge  numeric(8,2)  CHECK (max_charge IS NULL OR max_charge >= daily_price)
);

-- Business settings in one place, so fees are data, not hard-coded numbers
CREATE TABLE setting (
    key   text          PRIMARY KEY,
    value numeric(12,2) NOT NULL,
    note  text          NOT NULL
);

-- ---------- People ------------------------------------------------------------------
CREATE TABLE customer (
    customer_id     integer     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    first_name      text        NOT NULL,
    last_name       text        NOT NULL,
    email           text        NOT NULL CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    phone           text        NOT NULL CHECK (phone ~ '^\+27[0-9]{9}$'),
    date_of_birth   date        NOT NULL,
    licence_number  text        NOT NULL UNIQUE,
    licence_expiry  date        NOT NULL,
    home_province   char(2)     REFERENCES province,
    loyalty_tier    text        NOT NULL DEFAULT 'standard' CHECK (loyalty_tier IN ('standard', 'silver', 'gold')),
    created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX customer_email_uq ON customer (lower(email));   -- case-insensitive uniqueness

CREATE TABLE employee (
    employee_id integer  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    branch_id   smallint NOT NULL REFERENCES branch,
    full_name   text     NOT NULL,
    job_role    text     NOT NULL CHECK (job_role IN ('agent', 'manager', 'technician')),
    db_username text     UNIQUE                                        -- links a database login to a branch (row-level security)
);

-- ---------- Bookings and rentals ----------------------------------------------------
CREATE TABLE reservation (
    reservation_id   bigint             GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reference        text               GENERATED ALWAYS AS ('RS' || lpad(reservation_id::text, 7, '0')) STORED UNIQUE,
    customer_id      integer            NOT NULL REFERENCES customer,
    category_code    text               NOT NULL REFERENCES vehicle_category,   -- what the customer booked
    vehicle_id       integer            REFERENCES vehicle,                     -- the car allocated to it
    pickup_branch_id smallint           NOT NULL REFERENCES branch,
    return_branch_id smallint           NOT NULL REFERENCES branch,
    pickup_at        timestamptz        NOT NULL,
    return_at        timestamptz        NOT NULL,
    status           reservation_status NOT NULL DEFAULT 'booked',
    quoted_total     numeric(10,2)      NOT NULL CHECK (quoted_total >= 0),
    created_at       timestamptz        NOT NULL,
    created_by       integer            REFERENCES employee,
    cancelled_at     timestamptz,
    cancellation_reason text CHECK (cancellation_reason IN ('customer', 'no_vehicle')),
    period           tstzrange          GENERATED ALWAYS AS (tstzrange(pickup_at, return_at, '[)')) STORED,
    CHECK (return_at > pickup_at),
    CHECK (return_at <= pickup_at + interval '90 days'),
    CHECK (created_at <= pickup_at),
    CHECK ((status = 'cancelled') = (cancelled_at IS NOT NULL)),
    CHECK ((status = 'cancelled') = (cancellation_reason IS NOT NULL)),
    -- THE key rule: the same vehicle can never be committed to two overlapping bookings
    CONSTRAINT no_double_booking EXCLUDE USING gist (vehicle_id WITH =, period WITH &&)
        WHERE (vehicle_id IS NOT NULL AND status IN ('booked', 'active'))
);

CREATE TABLE reservation_extra (
    reservation_id bigint   NOT NULL REFERENCES reservation ON DELETE CASCADE,
    extra_code     text     NOT NULL REFERENCES extra,
    quantity       smallint NOT NULL DEFAULT 1 CHECK (quantity BETWEEN 1 AND 4),
    PRIMARY KEY (reservation_id, extra_code)
);

-- What actually happened at the counter
CREATE TABLE rental (
    reservation_id   bigint      PRIMARY KEY REFERENCES reservation,
    vehicle_id       integer     NOT NULL REFERENCES vehicle,
    picked_up_at     timestamptz NOT NULL,
    odometer_out     integer     NOT NULL CHECK (odometer_out >= 0),
    fuel_out_pct     smallint    NOT NULL CHECK (fuel_out_pct BETWEEN 0 AND 100),
    was_upgraded     boolean     NOT NULL DEFAULT false,
    returned_at      timestamptz,
    odometer_in      integer,
    fuel_in_pct      smallint    CHECK (fuel_in_pct BETWEEN 0 AND 100),
    CHECK (returned_at IS NULL OR returned_at > picked_up_at),
    CHECK (odometer_in IS NULL OR odometer_in >= odometer_out),
    CHECK ((returned_at IS NULL) = (odometer_in IS NULL) AND (returned_at IS NULL) = (fuel_in_pct IS NULL))
);

CREATE TABLE charge_line (
    charge_id      bigint        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reservation_id bigint        NOT NULL REFERENCES reservation,
    charge_type    charge_type   NOT NULL,
    description    text          NOT NULL,
    amount         numeric(10,2) NOT NULL,
    created_at     timestamptz   NOT NULL
);

CREATE TABLE payment (
    payment_id     bigint         GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reservation_id bigint         NOT NULL REFERENCES reservation,
    kind           payment_kind   NOT NULL,
    method         payment_method NOT NULL,
    amount         numeric(10,2)  NOT NULL,
    paid_at        timestamptz    NOT NULL,
    CHECK ((kind = 'refund') = (amount < 0) OR amount = 0)
);

CREATE TABLE damage_report (
    damage_id          bigint        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reservation_id     bigint        NOT NULL REFERENCES reservation,
    vehicle_id         integer       NOT NULL REFERENCES vehicle,
    reported_at        timestamptz   NOT NULL,
    severity           text          NOT NULL CHECK (severity IN ('minor', 'moderate', 'major')),
    description        text          NOT NULL,
    repair_cost        numeric(10,2) NOT NULL CHECK (repair_cost >= 0),
    charged_to_customer numeric(10,2) NOT NULL CHECK (charged_to_customer >= 0),
    CHECK (charged_to_customer <= repair_cost)
);

CREATE TABLE maintenance (
    maintenance_id bigint        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    vehicle_id     integer       NOT NULL REFERENCES vehicle,
    branch_id      smallint      NOT NULL REFERENCES branch,
    kind           text          NOT NULL CHECK (kind IN ('service', 'repair')),
    reason         text          NOT NULL,
    odometer_km    integer       NOT NULL,
    started_at     timestamptz   NOT NULL,
    completed_at   timestamptz,
    cost           numeric(10,2) CHECK (cost >= 0),
    CHECK (completed_at IS NULL OR completed_at >= started_at)
);
-- a vehicle can only have one open maintenance job at a time
CREATE UNIQUE INDEX maintenance_one_open_job ON maintenance (vehicle_id) WHERE completed_at IS NULL;

-- Cars driven back to their home branch after one-way rentals
CREATE TABLE vehicle_transfer (
    transfer_id    bigint        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    vehicle_id     integer       NOT NULL REFERENCES vehicle,
    from_branch_id smallint      NOT NULL REFERENCES branch,
    to_branch_id   smallint      NOT NULL REFERENCES branch,
    departed_at    timestamptz   NOT NULL,
    cost           numeric(10,2) NOT NULL CHECK (cost >= 0),
    CHECK (from_branch_id <> to_branch_id)
);

-- Demand the business could not serve (for fleet planning)
CREATE TABLE booking_rejection (
    rejection_id     bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id      integer     REFERENCES customer,
    category_code    text        REFERENCES vehicle_category,
    pickup_branch_id smallint    REFERENCES branch,
    pickup_at        timestamptz,
    return_at        timestamptz,
    reason_code      text        NOT NULL,
    reason           text        NOT NULL,
    attempted_at     timestamptz NOT NULL
);

-- Who changed what, when (filled by triggers)
CREATE TABLE audit_log (
    audit_id   bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name text        NOT NULL,
    row_key    text        NOT NULL,
    action     text        NOT NULL CHECK (action IN ('INSERT', 'UPDATE', 'DELETE')),
    changed_by text        NOT NULL DEFAULT current_user,
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    old_data   jsonb,
    new_data   jsonb
);

COMMENT ON TABLE  reservation IS 'A booking. vehicle_id is the car allocated; it can change at pickup (reallocation or free upgrade).';
COMMENT ON CONSTRAINT no_double_booking ON reservation IS 'A vehicle cannot hold two live bookings whose periods overlap.';
COMMENT ON TABLE  rental IS 'The rental agreement: what was recorded at pickup and return.';
COMMENT ON TABLE  charge_line IS 'Final invoice lines. Revenue = sum(amount).';
COMMENT ON TABLE  booking_rejection IS 'Requests that could not be booked, with the reason. Used to measure lost demand.';
