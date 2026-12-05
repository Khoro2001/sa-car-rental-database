-- =====================================================================================
-- Reference data for a fictional South African car-rental company
-- =====================================================================================
SET search_path = rental, public;

INSERT INTO province VALUES
  ('GP', 'Gauteng'), ('WC', 'Western Cape'), ('KZ', 'KwaZulu-Natal'), ('EC', 'Eastern Cape'), ('FS', 'Free State');

INSERT INTO branch (code, name, city, province_code, branch_type, opened_on) VALUES
  ('JNB', 'OR Tambo International Airport', 'Johannesburg', 'GP', 'airport', '2018-03-01'),
  ('SDT', 'Sandton City',                    'Johannesburg', 'GP', 'city',    '2019-07-01'),
  ('PTA', 'Pretoria Menlyn',                 'Pretoria',     'GP', 'city',    '2020-02-01'),
  ('CPT', 'Cape Town International Airport', 'Cape Town',    'WC', 'airport', '2018-03-01'),
  ('CBD', 'Cape Town Foreshore',             'Cape Town',    'WC', 'city',    '2021-05-01'),
  ('GRJ', 'George Airport',                  'George',       'WC', 'airport', '2022-09-01'),
  ('DUR', 'King Shaka International Airport','Durban',       'KZ', 'airport', '2018-11-01'),
  ('UMH', 'Umhlanga Ridge',                  'Durban',       'KZ', 'city',    '2023-03-01'),
  ('PLZ', 'Chief Dawid Stuurman Airport',    'Gqeberha',     'EC', 'airport', '2021-10-01'),
  ('BFN', 'Bram Fischer Airport',            'Bloemfontein', 'FS', 'airport', '2022-04-01');

INSERT INTO vehicle_category (category_code, name, seats, transmission, deposit_amount, sort_order) VALUES
  ('ECON',  'Economy (manual)',        5, 'manual',    2500, 1),
  ('COMP',  'Compact (automatic)',     5, 'automatic', 3000, 2),
  ('MID',   'Midsize sedan',           5, 'automatic', 3500, 3),
  ('SUV',   'SUV',                     5, 'automatic', 5000, 4),
  ('BAKKIE','Double-cab bakkie',       5, 'manual',    5000, 5),
  ('PREM',  'Premium',                 5, 'automatic', 8000, 6),
  ('VAN',   'People carrier (9-seat)', 9, 'manual',    6000, 7);
UPDATE vehicle_category SET upgrade_to = CASE category_code
  WHEN 'ECON' THEN 'COMP' WHEN 'COMP' THEN 'MID' WHEN 'MID' THEN 'SUV' WHEN 'SUV' THEN 'PREM' END;

INSERT INTO vehicle_model (make, model, category_code, fuel_type, tank_litres) VALUES
  ('Suzuki', 'Swift', 'ECON', 'petrol', 37), ('Volkswagen', 'Polo Vivo', 'ECON', 'petrol', 45), ('Toyota', 'Starlet', 'ECON', 'petrol', 37),
  ('Volkswagen', 'Polo', 'COMP', 'petrol', 40), ('Hyundai', 'i20', 'COMP', 'petrol', 40),
  ('Toyota', 'Corolla', 'MID', 'hybrid', 43), ('Mazda', '3', 'MID', 'petrol', 51),
  ('Toyota', 'RAV4', 'SUV', 'petrol', 55), ('Hyundai', 'Tucson', 'SUV', 'petrol', 54), ('Volkswagen', 'Tiguan', 'SUV', 'petrol', 58),
  ('Toyota', 'Hilux', 'BAKKIE', 'diesel', 80), ('Ford', 'Ranger', 'BAKKIE', 'diesel', 80),
  ('BMW', '320i', 'PREM', 'petrol', 59), ('Mercedes-Benz', 'C200', 'PREM', 'petrol', 66),
  ('Toyota', 'Quantum', 'VAN', 'diesel', 70), ('Hyundai', 'Staria', 'VAN', 'diesel', 75);

-- Price list. Prices rose 6% on 1 January 2026, so bookings are priced on the rate valid on each day.
INSERT INTO rate (category_code, valid_from, valid_to, daily_rate, km_allowance_day, excess_km_rate) VALUES
  ('ECON',  '2024-01-01', '2026-01-01',  399, 200, 2.50), ('ECON',  '2026-01-01', NULL,  423, 200, 2.65),
  ('COMP',  '2024-01-01', '2026-01-01',  499, 200, 2.80), ('COMP',  '2026-01-01', NULL,  529, 200, 2.95),
  ('MID',   '2024-01-01', '2026-01-01',  649, 200, 3.20), ('MID',   '2026-01-01', NULL,  688, 200, 3.40),
  ('SUV',   '2024-01-01', '2026-01-01',  899, 250, 3.90), ('SUV',   '2026-01-01', NULL,  953, 250, 4.10),
  ('BAKKIE','2024-01-01', '2026-01-01',  849, 250, 3.90), ('BAKKIE','2026-01-01', NULL,  900, 250, 4.10),
  ('PREM',  '2024-01-01', '2026-01-01', 1399, 200, 5.50), ('PREM',  '2026-01-01', NULL, 1483, 200, 5.85),
  ('VAN',   '2024-01-01', '2026-01-01', 1199, 250, 4.50), ('VAN',   '2026-01-01', NULL, 1271, 250, 4.75);

-- Seasonal pricing (days outside a season are priced at 1.00)
INSERT INTO season (name, starts_on, ends_on, multiplier) VALUES
  ('Summer holidays 2024/25', '2024-12-01', '2025-01-15', 1.35),
  ('Easter 2025',             '2025-04-17', '2025-04-28', 1.20),
  ('Winter school holidays 2025', '2025-06-27', '2025-07-21', 1.10),
  ('Spring holidays 2025',    '2025-10-03', '2025-10-13', 1.10),
  ('Summer holidays 2025/26', '2025-12-01', '2026-01-15', 1.35),
  ('Easter 2026',             '2026-04-02', '2026-04-13', 1.20),
  ('Winter school holidays 2026', '2026-06-26', '2026-07-20', 1.10),
  ('Spring holidays 2026',    '2026-10-02', '2026-10-12', 1.10),
  ('Summer holidays 2026/27', '2026-12-01', '2027-01-15', 1.35),
  ('Easter 2027',             '2027-03-25', '2027-04-05', 1.20);

INSERT INTO extra (extra_code, name, daily_price, max_charge) VALUES
  ('GPS',        'GPS navigator',      60, 600),
  ('CHILD_SEAT', 'Child seat',         80, 700),
  ('ADD_DRIVER', 'Additional driver',  50, 500),
  ('WIFI',       'Portable Wi-Fi',     70, 700);

INSERT INTO setting (key, value, note) VALUES
  ('min_driver_age',          21,   'Youngest age allowed to rent, on the pickup date'),
  ('late_grace_minutes',      59,   'Returns within this many minutes of the agreed time are not late'),
  ('late_day_multiplier',     1.25, 'Each late day (or part day) costs this many times the daily rate'),
  ('one_way_fee_same_prov',   450,  'Fee for returning to another branch in the same province'),
  ('one_way_fee_other_prov',  1850, 'Fee for returning to a branch in another province'),
  ('fuel_price_per_litre',    24.50,'Price charged per litre of missing fuel'),
  ('refuel_service_fee',      150,  'Flat fee added when the car comes back with less fuel'),
  ('free_cancel_hours',       24,   'Cancelling at least this many hours before pickup is free'),
  ('no_show_after_hours',     24,   'A booking not collected this long after pickup time becomes a no-show'),
  ('transfer_cost_same_prov', 380,  'Cost of driving a car to another branch in the same province'),
  ('transfer_cost_other_prov',2600, 'Cost of moving a car to a branch in another province');
