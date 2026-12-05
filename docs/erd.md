# Entity-relationship diagram

Generated from the live database catalogue by `scripts/export_reports.py` (the audit log is left out for readability).

```mermaid
erDiagram
    branch ||--o{ booking_rejection : has
    customer ||--o{ booking_rejection : has
    vehicle_category ||--o{ booking_rejection : has
    province ||--o{ branch : has
    reservation ||--o{ charge_line : has
    province ||--o{ customer : has
    reservation ||--o{ damage_report : has
    vehicle ||--o{ damage_report : has
    branch ||--o{ employee : has
    branch ||--o{ maintenance : has
    vehicle ||--o{ maintenance : has
    reservation ||--o{ payment : has
    vehicle_category ||--o{ rate : has
    reservation ||--o{ rental : has
    vehicle ||--o{ rental : has
    branch ||--o{ reservation : has
    customer ||--o{ reservation : has
    employee ||--o{ reservation : has
    vehicle ||--o{ reservation : has
    vehicle_category ||--o{ reservation : has
    extra ||--o{ reservation_extra : has
    reservation ||--o{ reservation_extra : has
    branch ||--o{ vehicle : has
    vehicle_model ||--o{ vehicle : has
    vehicle_category ||--o{ vehicle_model : has
    branch ||--o{ vehicle_transfer : has
    vehicle ||--o{ vehicle_transfer : has
    booking_rejection {
        int8 rejection_id PK
        int4 customer_id
        text category_code
        int2 pickup_branch_id
        timestamptz pickup_at
        timestamptz return_at
        text reason_code
        text reason
        timestamptz attempted_at
    }
    branch {
        int2 branch_id PK
        bpchar code
        text name
        text city
        bpchar province_code
        text branch_type
        date opened_on
        bool is_active
    }
    charge_line {
        int8 charge_id PK
        int8 reservation_id
        charge_type charge_type
        text description
        numeric amount
        timestamptz created_at
    }
    customer {
        int4 customer_id PK
        text first_name
        text last_name
        text email
        text phone
        date date_of_birth
        text licence_number
        date licence_expiry
        bpchar home_province
        text loyalty_tier
        timestamptz created_at
    }
    damage_report {
        int8 damage_id PK
        int8 reservation_id
        int4 vehicle_id
        timestamptz reported_at
        text severity
        text description
        numeric repair_cost
        numeric charged_to_customer
    }
    employee {
        int4 employee_id PK
        int2 branch_id
        text full_name
        text job_role
        text db_username
    }
    extra {
        text extra_code PK
        text name
        numeric daily_price
        numeric max_charge
    }
    maintenance {
        int8 maintenance_id PK
        int4 vehicle_id
        int2 branch_id
        text kind
        text reason
        int4 odometer_km
        timestamptz started_at
        timestamptz completed_at
        numeric cost
    }
    payment {
        int8 payment_id PK
        int8 reservation_id
        payment_kind kind
        payment_method method
        numeric amount
        timestamptz paid_at
    }
    province {
        bpchar province_code PK
        text name
    }
    rate {
        text category_code PK
        date valid_from PK
        date valid_to
        numeric daily_rate
        int2 km_allowance_day
        numeric excess_km_rate
    }
    rental {
        int8 reservation_id PK
        int4 vehicle_id
        timestamptz picked_up_at
        int4 odometer_out
        int2 fuel_out_pct
        bool was_upgraded
        timestamptz returned_at
        int4 odometer_in
        int2 fuel_in_pct
    }
    reservation {
        int8 reservation_id PK
        text reference
        int4 customer_id
        text category_code
        int4 vehicle_id
        int2 pickup_branch_id
        int2 return_branch_id
        timestamptz pickup_at
        timestamptz return_at
        reservation_status status
        numeric quoted_total
        timestamptz created_at
        int4 created_by
        timestamptz cancelled_at
        text cancellation_reason
        tstzrange period
    }
    reservation_extra {
        int8 reservation_id PK
        text extra_code PK
        int2 quantity
    }
    season {
        int4 season_id PK
        text name
        date starts_on
        date ends_on
        numeric multiplier
    }
    setting {
        text key PK
        numeric value
        text note
    }
    vehicle {
        int4 vehicle_id PK
        text registration
        bpchar vin
        int4 model_id
        int2 model_year
        int2 home_branch_id
        int2 current_branch_id
        date acquired_on
        int4 odometer_km
        int4 last_service_km
        int4 service_interval_km
        vehicle_status status
    }
    vehicle_category {
        text category_code PK
        text name
        int2 seats
        text transmission
        numeric deposit_amount
        text upgrade_to
        int2 sort_order
    }
    vehicle_model {
        int4 model_id PK
        text make
        text model
        text category_code
        text fuel_type
        int2 tank_litres
    }
    vehicle_transfer {
        int8 transfer_id PK
        int4 vehicle_id
        int2 from_branch_id
        int2 to_branch_id
        timestamptz departed_at
        numeric cost
    }
```
