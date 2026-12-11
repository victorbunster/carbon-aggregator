-- =============================================================================
-- Australian Construction Embodied Carbon Registry
-- Minimum viable data model — PostgreSQL 15+
--
-- Three groups of tables:
--   1. Reference / lookup  : source_type, geography, lifecycle_module, gwp_indicator
--   2. Material identity   : material_category, material, manufacturer, product
--   3. Provenance + data   : data_source, source_document, carbon_coefficient,
--                            carbon_coefficient_module
--
-- Identifiers are text. Reference rows and materials use stable, human-readable
-- slugs (they are public API identifiers). Record rows (documents,
-- coefficients) are expected to use UUIDv7 in production; the sample data uses
-- short readable ids for clarity.
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- 1. Reference / lookup tables
-- -----------------------------------------------------------------------------

-- Kinds of source, with the registry's preference order (1 = most preferred).
CREATE TABLE source_type (
    code           text PRIMARY KEY,            -- 'EPD', 'PCF', 'NABERS', 'AUSLCI', 'ECOINVENT'
    name           text NOT NULL,
    priority_rank  smallint NOT NULL UNIQUE CHECK (priority_rank > 0),
    description    text
);

-- Geographic scope a coefficient represents. ISO 3166-1 / 3166-2 codes plus
-- the LCA conventions 'GLO' (global) and 'RoW' (rest of world).
CREATE TABLE geography (
    code           text PRIMARY KEY,            -- 'AU', 'AU-NSW', 'GLO', 'RoW'
    name           text NOT NULL,
    parent_code    text REFERENCES geography (code),
    is_australian  boolean NOT NULL
);

-- EN 15804 / ISO 21930 life-cycle modules.
CREATE TABLE lifecycle_module (
    code        text PRIMARY KEY,               -- 'A1' .. 'C4', 'D'
    stage       text NOT NULL,                  -- 'Product', 'Construction', 'Use', 'End of life', 'Beyond system boundary'
    name        text NOT NULL,
    sort_order  smallint NOT NULL UNIQUE
);

-- GWP indicator variants. Values for different indicators are NOT comparable.
CREATE TABLE gwp_indicator (
    code          text PRIMARY KEY,             -- 'GWP-total', 'GWP-fossil', 'GWP-biogenic', 'GWP-luluc', 'GWP-GHG', 'GWP'
    name          text NOT NULL,
    includes_biogenic boolean,                  -- NULL = depends on the PCR (EN 15804+A1 'GWP')
    description   text
);

-- -----------------------------------------------------------------------------
-- 2. Material identity (independent of any dataset)
-- -----------------------------------------------------------------------------

-- Registry-owned classification tree, e.g. concrete > ready-mix concrete.
CREATE TABLE material_category (
    id           text PRIMARY KEY,              -- 'concrete', 'concrete.ready-mix'
    parent_id    text REFERENCES material_category (id),
    name         text NOT NULL,
    description  text,
    CHECK (parent_id IS NULL OR parent_id <> id)
);

-- A generic material: the thing a carbon calculator or BIM object maps to.
-- functional_unit fixes the unit every coefficient of this material is
-- normalised to, so all coefficients for one material are directly comparable.
CREATE TABLE material (
    id               text PRIMARY KEY,          -- 'concrete-ready-mix-32mpa'
    name             text NOT NULL,
    category_id      text NOT NULL REFERENCES material_category (id),
    functional_unit  text NOT NULL CHECK (functional_unit IN ('kg', 'm3', 'm2')),
    description      text,
    created_at       timestamptz NOT NULL DEFAULT now(),
    updated_at       timestamptz NOT NULL DEFAULT now(),
    UNIQUE (id, functional_unit)                -- target of the composite FK below
);

CREATE TABLE manufacturer (
    id            text PRIMARY KEY,
    name          text NOT NULL,
    abn           char(11) UNIQUE,              -- Australian Business Number, where known
    country_code  char(2) NOT NULL DEFAULT 'AU',
    website       text
);

-- A specific commercial product (or concrete mix, or product family covered by
-- one EPD). Each product is an instance of exactly one generic material.
CREATE TABLE product (
    id               text PRIMARY KEY,
    material_id      text NOT NULL REFERENCES material (id),
    manufacturer_id  text NOT NULL REFERENCES manufacturer (id),
    name             text NOT NULL,
    product_code     text,                      -- manufacturer's code, SKU or mix id
    description      text,
    UNIQUE (manufacturer_id, name),
    UNIQUE (id, material_id)                    -- target of the composite FK below
);

-- -----------------------------------------------------------------------------
-- 3. Provenance and coefficient records
-- -----------------------------------------------------------------------------

-- A publisher or channel: an EPD programme operator, an LCI database,
-- NABERS, or a manufacturer publishing PCFs.
CREATE TABLE data_source (
    id                      text PRIMARY KEY,   -- 'epd-australasia', 'auslci', 'ecoinvent'
    source_type             text NOT NULL REFERENCES source_type (code),
    name                    text NOT NULL,
    publisher               text NOT NULL,
    url                     text,
    licence                 text,               -- licence terms of the data as published
    redistribution          text NOT NULL DEFAULT 'unknown'
                            CHECK (redistribution IN ('allowed', 'restricted', 'unknown')),
    notes                   text
);

-- A specific published, versioned item from a data source: one EPD, one PCF
-- report, one release of an LCI database, one release of the NABERS dataset.
CREATE TABLE source_document (
    id                    text PRIMARY KEY,
    data_source_id        text NOT NULL REFERENCES data_source (id),
    external_id           text NOT NULL,        -- EPD registration no., report no., release id
    title                 text NOT NULL,
    version               text NOT NULL,        -- dataset / document version
    standard              text,                 -- 'EN 15804:2012+A2:2019', 'ISO 14067:2018', ...
    pcr                   text,                 -- product category rules, where applicable
    third_party_verified  boolean,
    publication_date      date,
    valid_from            date,
    valid_until           date,                 -- NULL = no stated expiry (e.g. database release)
    url                   text,                 -- original source URL
    retrieved_at          timestamptz,          -- when the registry captured it
    source_attributes     jsonb NOT NULL DEFAULT '{}'::jsonb,  -- source-specific fields kept verbatim
    notes                 text,
    UNIQUE (data_source_id, external_id, version),
    CHECK (valid_until IS NULL OR valid_from IS NULL OR valid_until >= valid_from)
);

-- One GWP figure, for one material (and optionally one product), from one
-- source document, for one indicator, geography and set of modules.
CREATE TABLE carbon_coefficient (
    id                       text PRIMARY KEY,
    material_id              text NOT NULL,
    product_id               text,              -- NULL for generic / average data
    source_document_id       text NOT NULL REFERENCES source_document (id),

    -- where the value sits inside the source
    source_record_id         text,              -- e.g. LCI process UUID, NABERS material id, EPD table/row
    source_record_name       text,              -- name exactly as published
    source_url               text,              -- deep link, if more specific than the document URL

    -- what the value means
    geography_code           text NOT NULL REFERENCES geography (code),
    gwp_indicator            text NOT NULL REFERENCES gwp_indicator (code),
    characterisation_method  text NOT NULL,     -- e.g. 'EF 3.1 (EN 15804+A2)', 'IPCC AR5 GWP100'
    system_boundary          text NOT NULL CHECK (system_boundary IN
                               ('cradle-to-gate', 'cradle-to-gate-with-options',
                                'cradle-to-grave', 'cradle-to-cradle')),
    data_specificity         text NOT NULL CHECK (data_specificity IN
                               ('product', 'manufacturer-average', 'industry-average', 'generic')),

    -- value exactly as declared by the source
    declared_value           numeric NOT NULL,
    declared_value_unit      text NOT NULL DEFAULT 'kgCO2e' CHECK (declared_value_unit IN ('kgCO2e', 'tCO2e')),
    declared_quantity        numeric NOT NULL CHECK (declared_quantity > 0),
    declared_unit            text NOT NULL,     -- 'kg', 't', 'm3', 'm2', 'piece', ...

    -- value normalised by the registry: kgCO2e per 1 <unit>
    gwp_value                numeric NOT NULL,
    unit                     text NOT NULL CHECK (unit IN ('kg', 'm3', 'm2')),
    normalisation_factor     numeric NOT NULL DEFAULT 1 CHECK (normalisation_factor > 0),
                             -- declared units per 1 normalised unit (t -> kg = 0.001)
    normalisation_note       text,              -- e.g. 'density 2,400 kg/m3 from EPD section 3'

    status                   text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'superseded', 'withdrawn')),
    source_attributes        jsonb NOT NULL DEFAULT '{}'::jsonb,  -- source-specific fields kept verbatim
    created_at               timestamptz NOT NULL DEFAULT now(),
    updated_at               timestamptz NOT NULL DEFAULT now(),

    -- the normalised unit must be the material's functional unit
    FOREIGN KEY (material_id, unit) REFERENCES material (id, functional_unit),

    -- a product-specific coefficient must sit under the product's own material
    FOREIGN KEY (product_id, material_id) REFERENCES product (id, material_id),

    -- the normalised value must follow from the declared value
    -- (CASE guards the division; a zero quantity is rejected by its own CHECK)
    CONSTRAINT ck_coefficient_normalisation CHECK (
        CASE WHEN declared_quantity > 0 THEN
            abs(
                gwp_value
                - declared_value
                  * CASE declared_value_unit WHEN 'tCO2e' THEN 1000 ELSE 1 END
                  / declared_quantity
                  * normalisation_factor
            ) <= 1e-6 * greatest(abs(gwp_value), 1)
        ELSE true END
    )
);

-- Life-cycle modules a coefficient covers (A1-A3 = three rows).
CREATE TABLE carbon_coefficient_module (
    coefficient_id  text NOT NULL REFERENCES carbon_coefficient (id) ON DELETE CASCADE,
    module_code     text NOT NULL REFERENCES lifecycle_module (code),
    PRIMARY KEY (coefficient_id, module_code)
);

CREATE INDEX ix_coefficient_material  ON carbon_coefficient (material_id);
CREATE INDEX ix_coefficient_product   ON carbon_coefficient (product_id);
CREATE INDEX ix_coefficient_document  ON carbon_coefficient (source_document_id);
CREATE INDEX ix_coefficient_geography ON carbon_coefficient (geography_code);
CREATE INDEX ix_product_material      ON product (material_id);
CREATE INDEX ix_material_category     ON material (category_id);

-- -----------------------------------------------------------------------------
-- Flat read view: one row per coefficient with everything an API consumer
-- needs. Contains no selection policy; it only joins and derives.
-- -----------------------------------------------------------------------------
CREATE VIEW v_coefficient AS
SELECT
    c.id                         AS coefficient_id,
    m.id                         AS material_id,
    m.name                       AS material_name,
    m.category_id,
    p.id                         AS product_id,
    p.name                       AS product_name,
    mf.id                        AS manufacturer_id,
    mf.name                      AS manufacturer_name,
    c.gwp_value,
    c.unit,
    'kgCO2e/' || c.unit          AS gwp_unit,
    c.declared_value,
    c.declared_value_unit,
    c.declared_quantity,
    c.declared_unit,
    c.gwp_indicator,
    c.characterisation_method,
    d.standard,
    c.system_boundary,
    mods.modules,
    c.geography_code,
    g.is_australian,
    c.data_specificity,
    st.code                      AS source_type,
    st.priority_rank             AS source_priority,
    ds.id                        AS data_source_id,
    ds.name                      AS data_source_name,
    d.id                         AS source_document_id,
    d.external_id                AS source_identifier,
    c.source_record_id,
    d.version                    AS dataset_version,
    d.publication_date,
    d.valid_from,
    d.valid_until,
    (d.valid_until IS NULL OR d.valid_until >= current_date) AS is_within_validity,
    coalesce(c.source_url, d.url) AS source_url,
    ds.licence,
    ds.redistribution,
    c.status
FROM carbon_coefficient c
JOIN material          m  ON m.id  = c.material_id
LEFT JOIN product      p  ON p.id  = c.product_id
LEFT JOIN manufacturer mf ON mf.id = p.manufacturer_id
JOIN source_document   d  ON d.id  = c.source_document_id
JOIN data_source       ds ON ds.id = d.data_source_id
JOIN source_type       st ON st.code = ds.source_type
JOIN geography         g  ON g.code = c.geography_code
LEFT JOIN LATERAL (
    SELECT array_agg(cm.module_code ORDER BY lm.sort_order) AS modules
    FROM carbon_coefficient_module cm
    JOIN lifecycle_module lm ON lm.code = cm.module_code
    WHERE cm.coefficient_id = c.id
) mods ON true;

COMMIT;
