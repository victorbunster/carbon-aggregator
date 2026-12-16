-- =============================================================================
-- Carbon Aggregator: example queries
--
-- Material and dataset retrieval against the seeded database. Run them in the
-- Supabase SQL editor, or with psql. They only read data.
--
-- Examples 1-12 retrieve data and choose nothing: where several datasets
-- exist they are all returned. Examples 13-15 call the selection engine,
-- which chooses one dataset for a project (docs/selection-rules.md).
-- =============================================================================


-- 1. Search materials by keyword (uses the full-text index ix_material_search)
SELECT id, name, functional_unit
FROM material
WHERE to_tsvector('english', name || ' ' || coalesce(description, ''))
      @@ websearch_to_tsquery('english', 'steel')
ORDER BY name;


-- 2. Browse the material classification: categories with their materials
SELECT coalesce(parent.name || ' > ', '') || cat.name AS category,
       m.id AS material_id,
       m.name AS material_name,
       m.functional_unit
FROM material m
JOIN material_category cat ON cat.id = m.category_id
LEFT JOIN material_category parent ON parent.id = cat.parent_id
ORDER BY category, material_name;


-- 3. Every dataset for one material, with its provenance
--    (multiple datasets per material are all listed)
SELECT coefficient_id, gwp_value, gwp_unit, gwp_indicator, modules,
       geography_code, source_type, source_identifier, dataset_version,
       product_name, manufacturer_name
FROM v_coefficient
WHERE material_id = 'concrete-ready-mix-32mpa'
ORDER BY coefficient_id;


-- 4. How many datasets each material has, and from which kinds of source
SELECT material_id, material_name,
       count(*) AS datasets,
       string_agg(DISTINCT source_type, ', ') AS source_types
FROM v_coefficient
GROUP BY material_id, material_name
ORDER BY datasets DESC, material_id;


-- 5. Australian datasets only (national, state or territory)
SELECT c.id, c.material_id, c.gwp_value, 'kgCO2e/' || c.unit AS gwp_unit,
       g.code AS geography, g.name AS applies_to
FROM carbon_coefficient c
JOIN geography g ON g.code = c.geography_code
WHERE g.is_australian
ORDER BY g.code, c.material_id;


-- 6. Datasets that apply in Victoria: Victorian data plus national (AU) data
SELECT c.id, c.material_id, c.gwp_value, c.geography_code
FROM carbon_coefficient c
WHERE c.geography_code IN ('AU-VIC', 'AU')
ORDER BY c.material_id, c.geography_code DESC;


-- 7. Product-specific datasets with manufacturer
SELECT p.name AS product, mf.name AS manufacturer, m.name AS material,
       c.gwp_value, 'kgCO2e/' || c.unit AS gwp_unit, c.gwp_indicator
FROM carbon_coefficient c
JOIN product p       ON p.id = c.product_id
JOIN manufacturer mf ON mf.id = p.manufacturer_id
JOIN material m      ON m.id = c.material_id
ORDER BY mf.name, p.name;


-- 8. Find a source document by its identifier (e.g. an EPD registration
--    number) and list the datasets it provides
SELECT d.external_id, d.title, d.version, d.publication_date, d.valid_until, d.url,
       c.id AS coefficient_id, c.material_id, c.source_record_id, c.gwp_value
FROM source_document d
JOIN carbon_coefficient c ON c.source_document_id = d.id
WHERE d.external_id = 'EPD-EXAMPLE-0001';


-- 9. Datasets whose source document is valid on a given date
SELECT coefficient_id, material_id, source_identifier, valid_from, valid_until
FROM v_coefficient
WHERE (valid_from IS NULL OR valid_from <= DATE '2026-12-31')
  AND (valid_until IS NULL OR valid_until >= DATE '2026-12-31')
ORDER BY valid_until NULLS LAST;


-- 10. Original source values next to the normalised values
SELECT coefficient_id, material_name,
       declared_value || ' ' || declared_value_unit || ' per '
         || declared_quantity || ' ' || declared_unit AS as_declared,
       gwp_value || ' ' || gwp_unit AS normalised
FROM v_coefficient
ORDER BY coefficient_id;


-- 11. Datasets covering a given life-cycle module (uses ix_coefficient_module_code)
SELECT cm.module_code, c.id, c.material_id
FROM carbon_coefficient_module cm
JOIN carbon_coefficient c ON c.id = cm.coefficient_id
WHERE cm.module_code = 'A3'
ORDER BY c.material_id;


-- 12. Source-specific attributes kept verbatim (jsonb)
SELECT id, material_id, source_attributes
FROM carbon_coefficient
WHERE source_attributes <> '{}'::jsonb;


-- 13. The selected coefficient for a project, with the reason
--     (the same function serves GET /rest/v1/rpc/material_factor)
SELECT f ->> 'status'                      AS status,
       f -> 'selected' ->> 'coefficient_id' AS coefficient_id,
       f -> 'selected' ->> 'gwp_value'      AS gwp_value,
       f -> 'selected' ->> 'gwp_unit'       AS gwp_unit,
       f -> 'reason' ->> 'summary'          AS reason
FROM api_v1.material_factor('concrete-ready-mix-32mpa', location => 'AU-VIC',
                            assessment_date => DATE '2026-12-31') f;


-- 14. Every dataset of a material, checked and ranked for a project
--     (why each one is or is not eligible)
SELECT coefficient_id, geography_code, source_type, gwp_value,
       is_eligible, exclusion_reasons, rank, is_default_selection
FROM selection.candidates('concrete-ready-mix-32mpa', p_location => 'AU-NSW',
                          p_assessment_date => DATE '2026-12-31')
ORDER BY rank NULLS LAST, coefficient_id;


-- 15. The selected coefficient for every material in one project context
SELECT m.id AS material_id,
       f ->> 'status'                       AS status,
       f -> 'selected' ->> 'coefficient_id' AS coefficient_id,
       f -> 'selected' ->> 'gwp_value'      AS gwp_value,
       f -> 'selected' ->> 'gwp_unit'       AS gwp_unit,
       f -> 'reason' ->> 'decided_by'       AS decided_by
FROM material m
CROSS JOIN LATERAL api_v1.material_factor(m.id, location => 'AU-VIC',
                                          assessment_date => DATE '2026-12-31') f
ORDER BY m.id;
