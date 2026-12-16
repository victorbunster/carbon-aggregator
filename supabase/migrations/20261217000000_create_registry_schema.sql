-- =============================================================================
-- Carbon Aggregator: Australian Construction Embodied Carbon Registry
-- Migration 1 of 3: tables, keys, constraints, indexes and the read view.
--
-- PostgreSQL 15+ (Supabase). Implements the Stage 1 data model
-- (docs/data-model.md). Table groups:
--
--   Reference  source_type, geography, lifecycle_module, gwp_indicator
--   Materials  material_category, material, manufacturer, product
--   Sources    data_source, source_document
--   Datasets   carbon_coefficient, carbon_coefficient_module
--
-- Identifiers are text. Reference rows and materials use stable,
-- human-readable slugs (public API identifiers). Documents and coefficients
-- should use UUIDv7 in production; the sample data uses short readable ids.
-- =============================================================================

-- Keeps updated_at current on tables that have it.
CREATE FUNCTION public.set_updated_at() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END
$$;

-- -----------------------------------------------------------------------------
-- Reference tables
-- -----------------------------------------------------------------------------

-- Kinds of source, with the registry's preference order (1 = most preferred).
-- The order is stored for later use; no selection logic is implemented here.
CREATE TABLE source_type (
    code           text PRIMARY KEY CHECK (code ~ '^[A-Z][A-Z0-9_]*$'),  -- 'EPD', 'PCF', 'NABERS', 'AUSLCI', 'CUSTOM'
    name           text NOT NULL CHECK (btrim(name) <> ''),
    priority_rank  smallint NOT NULL UNIQUE CHECK (priority_rank > 0),
    description    text
);

-- Geographic scope a coefficient applies to: Australia, its states and
-- territories (ISO 3166-2), and the LCA conventions 'GLO' and 'RoW' for
-- international fallback data.
CREATE TABLE geography (
    code           text PRIMARY KEY CHECK (code ~ '^([A-Z]{2}(-[A-Z]{1,3})?|GLO|RoW)$'),
    name           text NOT NULL CHECK (btrim(name) <> ''),
    parent_code    text REFERENCES geography (code),
    is_australian  boolean NOT NULL,
    CONSTRAINT ck_geography_is_australian CHECK (is_australian = (code = 'AU' OR code LIKE 'AU-%'))
);
CREATE INDEX ix_geography_parent ON geography (parent_code);

-- EN 15804 / ISO 21930 life-cycle modules.
CREATE TABLE lifecycle_module (
    code        text PRIMARY KEY CHECK (code ~ '^([ABC][0-9]|D)$'),  -- 'A1' .. 'C4', 'D'
    stage       text NOT NULL,
    name        text NOT NULL,
    sort_order  smallint NOT NULL UNIQUE
);

-- GWP indicator variants. Values for different indicators are not comparable.
CREATE TABLE gwp_indicator (
    code               text PRIMARY KEY,         -- 'GWP-total', 'GWP-fossil', 'GWP-GHG', 'GWP', ...
    name               text NOT NULL CHECK (btrim(name) <> ''),
    includes_biogenic  boolean,                  -- NULL = depends on the PCR (EN 15804+A1 'GWP')
    description        text
);

-- -----------------------------------------------------------------------------
-- Materials
-- -----------------------------------------------------------------------------

-- Registry-owned classification tree, e.g. concrete > concrete.ready-mix.
CREATE TABLE material_category (
    id           text PRIMARY KEY CHECK (id ~ '^[a-z0-9-]+(\.[a-z0-9-]+)*$'),
    parent_id    text REFERENCES material_category (id),
    name         text NOT NULL CHECK (btrim(name) <> ''),
    description  text,
    CHECK (parent_id IS NULL OR parent_id <> id),
    UNIQUE NULLS NOT DISTINCT (parent_id, name)  -- no two siblings with the same name
);
CREATE INDEX ix_material_category_parent ON material_category (parent_id);

-- A generic material: what a carbon calculator or BIM object maps to.
-- functional_unit fixes the unit that every coefficient of this material is
-- normalised to, so all coefficients for one material are comparable.
CREATE TABLE material (
    id               text PRIMARY KEY CHECK (id ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),  -- 'concrete-ready-mix-32mpa'
    name             text NOT NULL CHECK (btrim(name) <> ''),
    category_id      text NOT NULL REFERENCES material_category (id),
    functional_unit  text NOT NULL CHECK (functional_unit IN ('kg', 'm3', 'm2')),
    description      text,
    created_at       timestamptz NOT NULL DEFAULT now(),
    updated_at       timestamptz NOT NULL DEFAULT now(),
    UNIQUE (id, functional_unit)                 -- target of a composite foreign key
);
CREATE UNIQUE INDEX ux_material_name ON material (lower(name));  -- no duplicate names, any case
CREATE INDEX ix_material_category ON material (category_id);
CREATE INDEX ix_material_search ON material
    USING gin (to_tsvector('english', name || ' ' || coalesce(description, '')));
CREATE TRIGGER trg_material_updated_at BEFORE UPDATE ON material
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE manufacturer (
    id            text PRIMARY KEY,
    name          text NOT NULL CHECK (btrim(name) <> ''),
    abn           text UNIQUE CHECK (abn ~ '^[0-9]{11}$'),  -- Australian Business Number, where known
    country_code  text NOT NULL DEFAULT 'AU' CHECK (country_code ~ '^[A-Z]{2}$'),
    website       text CHECK (website ~ '^https?://'),
    UNIQUE (name, country_code)
);

-- A specific commercial product, concrete mix, or product family covered by
-- one EPD. Each product is an instance of exactly one generic material.
CREATE TABLE product (
    id               text PRIMARY KEY,
    material_id      text NOT NULL REFERENCES material (id),
    manufacturer_id  text NOT NULL REFERENCES manufacturer (id),
    name             text NOT NULL CHECK (btrim(name) <> ''),
    product_code     text,                       -- manufacturer's code, SKU or mix id
    description      text,
    UNIQUE (manufacturer_id, name),
    UNIQUE (id, material_id)                     -- target of a composite foreign key
);
CREATE INDEX ix_product_material ON product (material_id);

-- -----------------------------------------------------------------------------
-- Sources
-- -----------------------------------------------------------------------------

-- A publisher or channel: an EPD programme operator, an LCI database, NABERS,
-- a manufacturer publishing PCFs, or the registry's own custom fallback set.
CREATE TABLE data_source (
    id              text PRIMARY KEY,
    source_type     text NOT NULL REFERENCES source_type (code),
    name            text NOT NULL UNIQUE CHECK (btrim(name) <> ''),
    publisher       text NOT NULL CHECK (btrim(publisher) <> ''),
    url             text CHECK (url ~ '^https?://'),
    licence         text,
    redistribution  text NOT NULL DEFAULT 'unknown'
                    CHECK (redistribution IN ('allowed', 'restricted', 'unknown')),
    notes           text
);
CREATE INDEX ix_data_source_type ON data_source (source_type);

-- One published, versioned item: an EPD, a PCF report, or a database release.
CREATE TABLE source_document (
    id                    text PRIMARY KEY,
    data_source_id        text NOT NULL REFERENCES data_source (id),
    external_id           text NOT NULL CHECK (btrim(external_id) <> ''),  -- EPD registration no., report no., release id
    title                 text NOT NULL CHECK (btrim(title) <> ''),
    version               text NOT NULL CHECK (btrim(version) <> ''),      -- dataset / document version
    standard              text,                  -- 'EN 15804:2012+A2:2019', 'ISO 14067:2018', ...
    pcr                   text,                  -- product category rules, where applicable
    third_party_verified  boolean,
    publication_date      date,
    valid_from            date,
    valid_until           date,                  -- NULL = no stated expiry
    url                   text CHECK (url ~ '^https?://'),  -- original source URL
    retrieved_at          timestamptz,           -- when the registry captured it
    source_attributes     jsonb NOT NULL DEFAULT '{}'::jsonb,  -- source-specific fields, verbatim
    notes                 text,
    UNIQUE (data_source_id, external_id, version),  -- one row per document version
    CONSTRAINT ck_source_document_validity CHECK (valid_until IS NULL OR valid_from IS NULL OR valid_until >= valid_from),
    CHECK (jsonb_typeof(source_attributes) = 'object')
);
CREATE INDEX ix_source_document_external_id ON source_document (external_id);
CREATE INDEX ix_source_document_valid_until ON source_document (valid_until);

-- -----------------------------------------------------------------------------
-- Datasets: carbon coefficient records
-- -----------------------------------------------------------------------------

-- One GWP value for one material (and optionally one product), from one source
-- document, for one indicator, geography and set of life-cycle modules.
CREATE TABLE carbon_coefficient (
    id                       text PRIMARY KEY,
    material_id              text NOT NULL,
    product_id               text,               -- NULL for generic / average data
    source_document_id       text NOT NULL REFERENCES source_document (id),

    -- where the value sits inside the source
    source_record_id         text NOT NULL CHECK (btrim(source_record_id) <> ''),  -- e.g. LCI process id, EPD table/row
    source_record_name       text,               -- name exactly as published
    source_url               text CHECK (source_url ~ '^https?://'),  -- deep link, if more specific than the document URL

    -- what the value means
    geography_code           text NOT NULL REFERENCES geography (code),
    gwp_indicator            text NOT NULL REFERENCES gwp_indicator (code),
    characterisation_method  text NOT NULL CHECK (btrim(characterisation_method) <> ''),
    system_boundary          text NOT NULL CHECK (system_boundary IN
                               ('cradle-to-gate', 'cradle-to-gate-with-options',
                                'cradle-to-grave', 'cradle-to-cradle')),
    data_specificity         text NOT NULL CHECK (data_specificity IN
                               ('product', 'manufacturer-average', 'industry-average', 'generic')),

    -- value exactly as declared by the source
    declared_value           numeric NOT NULL,
    declared_value_unit      text NOT NULL DEFAULT 'kgCO2e' CHECK (declared_value_unit IN ('kgCO2e', 'tCO2e')),
    declared_quantity        numeric NOT NULL CHECK (declared_quantity > 0),
    declared_unit            text NOT NULL CHECK (btrim(declared_unit) <> ''),  -- 'kg', 't', 'm3', 'm2', 'piece', ...

    -- value normalised by the registry: kgCO2e per 1 <unit>
    gwp_value                numeric NOT NULL,
    unit                     text NOT NULL CHECK (unit IN ('kg', 'm3', 'm2')),
    normalisation_factor     numeric NOT NULL DEFAULT 1 CHECK (normalisation_factor > 0),
                             -- declared units per 1 normalised unit (t -> kg = 0.001)
    normalisation_note       text,

    status                   text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'superseded', 'withdrawn')),
    source_attributes        jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(source_attributes) = 'object'),
    created_at               timestamptz NOT NULL DEFAULT now(),
    updated_at               timestamptz NOT NULL DEFAULT now(),

    -- the same source record and indicator cannot be imported twice
    CONSTRAINT uq_coefficient_source_record UNIQUE (source_document_id, source_record_id, gwp_indicator),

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
CREATE INDEX ix_coefficient_material  ON carbon_coefficient (material_id);
CREATE INDEX ix_coefficient_product   ON carbon_coefficient (product_id);
CREATE INDEX ix_coefficient_geography ON carbon_coefficient (geography_code);
CREATE INDEX ix_coefficient_indicator ON carbon_coefficient (gwp_indicator);
CREATE TRIGGER trg_carbon_coefficient_updated_at BEFORE UPDATE ON carbon_coefficient
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Life-cycle modules a coefficient covers (A1-A3 = three rows).
CREATE TABLE carbon_coefficient_module (
    coefficient_id  text NOT NULL REFERENCES carbon_coefficient (id) ON DELETE CASCADE,
    module_code     text NOT NULL REFERENCES lifecycle_module (code),
    PRIMARY KEY (coefficient_id, module_code)
);
CREATE INDEX ix_coefficient_module_code ON carbon_coefficient_module (module_code);

-- -----------------------------------------------------------------------------
-- Read view: one flat row per coefficient with its material, product, source
-- and validity. Joins and derives only; it applies no selection policy.
-- security_invoker makes the view respect the callers' row-level security.
-- -----------------------------------------------------------------------------
CREATE VIEW v_coefficient WITH (security_invoker = true) AS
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

-- -----------------------------------------------------------------------------
-- Descriptions (shown in the Supabase dashboard and API docs)
-- -----------------------------------------------------------------------------
COMMENT ON TABLE source_type IS 'Kinds of source (EPD, PCF, NABERS, AusLCI, custom) with their preference rank.';
COMMENT ON TABLE geography IS 'Geographic scope of a coefficient: Australia, its states and territories, or international (GLO, RoW).';
COMMENT ON TABLE lifecycle_module IS 'EN 15804 life-cycle modules A1 to D.';
COMMENT ON TABLE gwp_indicator IS 'GWP indicator variants. Values for different indicators are not comparable.';
COMMENT ON TABLE material_category IS 'Registry classification tree for materials.';
COMMENT ON TABLE material IS 'Generic construction materials. Each has one functional unit that all its coefficients are normalised to.';
COMMENT ON TABLE manufacturer IS 'Companies that make products.';
COMMENT ON TABLE product IS 'Specific commercial products; each is an instance of one material.';
COMMENT ON TABLE data_source IS 'Publishers and channels: EPD programmes, LCI databases, NABERS, PCF publishers, custom fallback data.';
COMMENT ON TABLE source_document IS 'Versioned publications (an EPD, a PCF report, a database release) with identifier, URL and validity.';
COMMENT ON TABLE carbon_coefficient IS 'Carbon datasets: one GWP value each, stored as declared by the source and normalised to the material unit.';
COMMENT ON TABLE carbon_coefficient_module IS 'Life-cycle modules each coefficient covers.';
COMMENT ON VIEW v_coefficient IS 'One flat row per coefficient with material, product, source and validity. No selection policy.';
