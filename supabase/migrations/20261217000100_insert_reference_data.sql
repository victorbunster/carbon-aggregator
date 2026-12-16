-- =============================================================================
-- Carbon Aggregator
-- Migration 2 of 3: reference data the registry needs to work:
-- source types and their preference rank, geographies (Australia, states and
-- territories, international), EN 15804 life-cycle modules and GWP indicators.
--
-- Do not edit after it has been applied. Change reference data in a new migration.
-- =============================================================================

INSERT INTO source_type (code, name, priority_rank, description) VALUES
    ('EPD', 'Environmental Product Declaration', 1, 'Verified product declaration to ISO 14025 and EN 15804 / ISO 21930, e.g. registered with EPD Australasia.'),
    ('PCF', 'Product Carbon Footprint', 2, 'Product carbon footprint to ISO 14067 or the GHG Protocol Product Standard; verification varies.'),
    ('NABERS', 'NABERS embodied emissions data', 3, 'Australian material emission factors published by NABERS for embodied emissions assessment.'),
    ('AUSLCI', 'AusLCI', 4, 'Australian national life cycle inventory database, maintained by ALCAS.'),
    ('CUSTOM', 'Custom fallback data', 5, 'Values curated by the registry maintainers where no EPD, PCF, NABERS or AusLCI value exists, e.g. from published literature. Fallback only; each value must record its basis.');

INSERT INTO geography (code, name, parent_code, is_australian) VALUES
    ('GLO', 'Global', NULL, false),
    ('RoW', 'Rest of World', NULL, false),
    ('AU', 'Australia', NULL, true),
    ('AU-ACT', 'Australian Capital Territory', 'AU', true),
    ('AU-NSW', 'New South Wales', 'AU', true),
    ('AU-NT', 'Northern Territory', 'AU', true),
    ('AU-QLD', 'Queensland', 'AU', true),
    ('AU-SA', 'South Australia', 'AU', true),
    ('AU-TAS', 'Tasmania', 'AU', true),
    ('AU-VIC', 'Victoria', 'AU', true),
    ('AU-WA', 'Western Australia', 'AU', true);

INSERT INTO lifecycle_module (code, stage, name, sort_order) VALUES
    ('A1', 'Product', 'Raw material supply', 1),
    ('A2', 'Product', 'Transport to manufacturer', 2),
    ('A3', 'Product', 'Manufacturing', 3),
    ('A4', 'Construction', 'Transport to site', 4),
    ('A5', 'Construction', 'Construction and installation', 5),
    ('B1', 'Use', 'Use', 6),
    ('B2', 'Use', 'Maintenance', 7),
    ('B3', 'Use', 'Repair', 8),
    ('B4', 'Use', 'Replacement', 9),
    ('B5', 'Use', 'Refurbishment', 10),
    ('B6', 'Use', 'Operational energy use', 11),
    ('B7', 'Use', 'Operational water use', 12),
    ('C1', 'End of life', 'Deconstruction and demolition', 13),
    ('C2', 'End of life', 'Transport to waste processing', 14),
    ('C3', 'End of life', 'Waste processing', 15),
    ('C4', 'End of life', 'Disposal', 16),
    ('D', 'Beyond system boundary', 'Reuse, recovery and recycling potential', 17);

INSERT INTO gwp_indicator (code, name, includes_biogenic, description) VALUES
    ('GWP-total', 'Global warming potential, total', true, 'EN 15804+A2: sum of GWP-fossil, GWP-biogenic and GWP-luluc.'),
    ('GWP-fossil', 'Global warming potential, fossil', false, 'EN 15804+A2: fossil fuel and other fossil sources only.'),
    ('GWP-biogenic', 'Global warming potential, biogenic', true, 'EN 15804+A2: biogenic carbon uptake and release only.'),
    ('GWP-luluc', 'Global warming potential, land use and land use change', false, 'EN 15804+A2: land use and land use change only.'),
    ('GWP-GHG', 'Global warming potential, GHG (biogenic CO2 excluded)', false, 'IPCC GWP100 with biogenic CO2 characterised as zero. Typical of PCFs and LCI database results.'),
    ('GWP', 'Global warming potential (EN 15804+A1)', NULL, 'Single indicator of EN 15804+A1 EPDs; biogenic carbon treatment depends on the PCR.');
