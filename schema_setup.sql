-- =============================================================================
-- schema_setup.sql
-- HubSpot CRM Cleansing & Deduplication Engine
-- -----------------------------------------------------------------------------
-- Purpose:
--   Defines the full database schema for the cleansing pipeline:
--     1. staging_contacts_raw   -> raw, untrusted landing zone (1:1 with the
--                                  contaminated contacts_raw_messy.csv)
--     2. dim_companies          -> clean dimension table for company data
--     3. fct_contacts_master    -> the production "Golden Record" table,
--                                  fully constrained and deduplicated
--
-- Dialect: PostgreSQL (uses SERIAL, TIMESTAMP, ON CONFLICT-compatible DDL)
-- Run order: This script must be run BEFORE crm_cleansing_engine.sql and
--            business_intelligence_views.sql
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. CLEAN SLATE
--    Drop in dependency order (children/views before parents) so this script
--    is safely re-runnable in a CI pipeline or local dev environment.
-- -----------------------------------------------------------------------------
DROP VIEW IF EXISTS view_revops_pipeline_health;
DROP TABLE IF EXISTS fct_contacts_master CASCADE;
DROP TABLE IF EXISTS staging_contacts_raw CASCADE;
DROP TABLE IF EXISTS dim_companies CASCADE;
DROP TABLE IF EXISTS staging_deals_raw CASCADE;
DROP TABLE IF EXISTS staging_tickets_raw CASCADE;

-- -----------------------------------------------------------------------------
-- 1. STAGING LAYER — staging_contacts_raw
--    This is the untrusted "landing zone" table. It intentionally uses loose,
--    permissive data types (mostly TEXT) because raw HubSpot exports/syncs
--    are frequently malformed. We DO NOT enforce uniqueness, NOT NULL, or
--    strict types here — that validation happens downstream in the
--    cleansing engine. Loading raw data should never fail on a constraint.
-- -----------------------------------------------------------------------------
CREATE TABLE staging_contacts_raw (
    contact_id        TEXT,             -- loose: source IDs may include suffixes (e.g. "12_DUPE_WS")
    first_name        TEXT,
    last_name         TEXT,
    email             TEXT,             -- loose: may contain casing/whitespace noise
    phone             TEXT,             -- loose: wildly inconsistent formatting
    job_title         TEXT,
    company_id        TEXT,             -- loose: cast to INT only after validation
    createdate        TEXT,             -- loose: raw source may send non-ISO date strings
    _ingested_at       TIMESTAMP DEFAULT CURRENT_TIMESTAMP   -- pipeline audit column
);

COMMENT ON TABLE staging_contacts_raw IS
    'Raw, unvalidated landing zone for contact data ingested directly from contacts_raw_messy.csv. No constraints enforced by design.';

-- -----------------------------------------------------------------------------
-- 2. STAGING LAYER — supporting raw tables for deals & tickets
--    Needed downstream by business_intelligence_views.sql. Kept intentionally
--    light-touch since deals.csv / tickets.csv are already clean in this
--    project, but staging them keeps the architecture consistent and
--    extensible (e.g. if a real HubSpot deals sync introduced its own decay).
-- -----------------------------------------------------------------------------
CREATE TABLE staging_deals_raw (
    deal_id       TEXT,
    deal_name     TEXT,
    amount        TEXT,
    stage         TEXT,
    close_date    TEXT,
    company_id    TEXT,
    contact_id    TEXT,
    _ingested_at  TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE staging_tickets_raw (
    ticket_id                TEXT,
    subject                  TEXT,
    status                   TEXT,
    priority                 TEXT,
    createdate                TEXT,
    closed_date               TEXT,
    associated_contact_id     TEXT,
    associated_company_id     TEXT,
    _ingested_at              TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- -----------------------------------------------------------------------------
-- 3. DIMENSION LAYER — dim_companies
--    Clean, strongly-typed dimension table. companies.csv in this project is
--    already well-formed, so we load it directly with proper constraints
--    rather than routing it through a staging/cleansing step.
-- -----------------------------------------------------------------------------
CREATE TABLE dim_companies (
    company_id        INTEGER PRIMARY KEY,
    company_name      VARCHAR(255) NOT NULL,
    industry          VARCHAR(100),
    annual_revenue    NUMERIC(15, 2) CHECK (annual_revenue >= 0),
    num_employees     INTEGER CHECK (num_employees >= 0),
    country           VARCHAR(100),
    loaded_at         TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

COMMENT ON TABLE dim_companies IS
    'Clean dimension table holding one row per company. Source of truth for company-level attributes used in reporting joins.';

-- -----------------------------------------------------------------------------
-- 4. PRODUCTION LAYER — fct_contacts_master ("Golden Record" table)
--    This is the deduplicated, validated, production-grade contacts table.
--    Only the cleansing engine (crm_cleansing_engine.sql) writes here, via
--    an INSERT ... ON CONFLICT upsert. Application/reporting layers should
--    ONLY ever read from this table, never from staging_contacts_raw.
-- -----------------------------------------------------------------------------
CREATE TABLE fct_contacts_master (
    master_contact_id     SERIAL PRIMARY KEY,             -- internal surrogate key
    source_contact_id     TEXT NOT NULL,                  -- original contact_id from source system
    first_name            VARCHAR(100) NOT NULL,
    last_name             VARCHAR(100),
    standardized_email    VARCHAR(255) NOT NULL,
    phone_digits_only     VARCHAR(20),                    -- normalized, digits-only phone
    job_title             VARCHAR(150),
    company_id            INTEGER REFERENCES dim_companies(company_id),
    source_createdate     TIMESTAMP,                       -- earliest known createdate for this golden record
    duplicate_count       INTEGER NOT NULL DEFAULT 1,       -- how many raw rows were merged into this record
    last_cleansed_at      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- The core data-quality guarantee of this entire project: no two golden
    -- records may share the same normalized email address.
    CONSTRAINT uq_fct_contacts_master_email UNIQUE (standardized_email),
    CONSTRAINT chk_email_format CHECK (standardized_email LIKE '%_@_%.__%')
);

COMMENT ON TABLE fct_contacts_master IS
    'Production master table of deduplicated "Golden Record" contacts. One row per unique standardized_email. Populated exclusively via UPSERT from crm_cleansing_engine.sql.';

COMMENT ON COLUMN fct_contacts_master.duplicate_count IS
    'Number of raw staging rows (across all sync/import noise) that were collapsed into this single golden record.';

-- -----------------------------------------------------------------------------
-- 5. INDEXES — support fast lookups on the columns RevOps tooling queries most
-- -----------------------------------------------------------------------------
CREATE INDEX idx_fct_contacts_master_company_id ON fct_contacts_master (company_id);
CREATE INDEX idx_fct_contacts_master_email ON fct_contacts_master (standardized_email);
CREATE INDEX idx_staging_contacts_raw_email ON staging_contacts_raw (email);

-- -----------------------------------------------------------------------------
-- Sanity check: confirm all tables were created
-- -----------------------------------------------------------------------------
SELECT table_name
FROM information_schema.tables
WHERE table_schema = 'public'
  AND table_name IN (
      'staging_contacts_raw',
      'staging_deals_raw',
      'staging_tickets_raw',
      'dim_companies',
      'fct_contacts_master'
  )
ORDER BY table_name;
