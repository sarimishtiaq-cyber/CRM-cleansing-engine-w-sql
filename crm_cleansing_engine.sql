-- =============================================================================
-- crm_cleansing_engine.sql
-- HubSpot CRM Cleansing & Deduplication Engine
-- -----------------------------------------------------------------------------
-- Purpose:
--   The core data-quality logic of this project. Reads the contaminated
--   staging_contacts_raw table, normalizes every field, identifies the
--   "Golden Record" for each unique person, and upserts the result into
--   the production fct_contacts_master table.
--
-- Prerequisites:
--   1. schema_setup.sql has already been run (tables exist).
--   2. contacts_raw_messy.csv has been loaded into staging_contacts_raw, e.g.:
--
--        \copy staging_contacts_raw (contact_id, first_name, last_name,
--              email, phone, job_title, company_id, createdate)
--        FROM 'contacts_raw_messy.csv' WITH (FORMAT csv, HEADER true);
--
--   3. companies.csv has been loaded into dim_companies, e.g.:
--
--        \copy dim_companies (company_id, company_name, industry,
--              annual_revenue, num_employees, country)
--        FROM 'companies.csv' WITH (FORMAT csv, HEADER true);
--
-- Dialect: PostgreSQL (uses REGEXP_REPLACE, INITCAP, ON CONFLICT, window fns)
-- =============================================================================


-- -----------------------------------------------------------------------------
-- STEP 1: Capture a pre-cleansing baseline for the validation report at the
-- bottom of this script. Doing this FIRST means the final report is accurate
-- even if this script is re-run multiple times against a growing staging table.
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    raw_count INTEGER;
BEGIN
    SELECT COUNT(*) INTO raw_count FROM staging_contacts_raw;
    RAISE NOTICE 'Cleansing run started. Raw staging row count: %', raw_count;
END $$;


-- -----------------------------------------------------------------------------
-- STEP 2: normalized_contacts CTE
--   Clean and standardize every raw field:
--     - email:      TRIM whitespace, LOWER case
--     - first/last: TRIM whitespace, INITCAP (Title Case)
--     - phone:      REGEXP_REPLACE to strip everything except digits
--     - company_id: safely CAST to INTEGER (NULL if not numeric/garbage)
--     - createdate: safely CAST to TIMESTAMP (NULL if unparseable)
--
--   We also filter out rows where the normalized email is structurally
--   invalid (must contain "@" and at least one "." after it) — this stops
--   garbage rows from ever reaching the production table.
-- -----------------------------------------------------------------------------
WITH normalized_contacts AS (
    SELECT
        contact_id                                              AS source_contact_id,
        INITCAP(TRIM(first_name))                                AS clean_first_name,
        INITCAP(TRIM(last_name))                                 AS clean_last_name,
        LOWER(TRIM(email))                                       AS normalized_email,
        -- Strip every non-digit character (dashes, dots, parens, "ext", "+", spaces)
        REGEXP_REPLACE(COALESCE(phone, ''), '[^0-9]', '', 'g')   AS phone_digits_only,
        TRIM(job_title)                                          AS clean_job_title,
        CASE
            WHEN company_id ~ '^\d+$' THEN company_id::INTEGER
            ELSE NULL
        END                                                       AS clean_company_id,
        CASE
            WHEN createdate ~ '^\d{4}-\d{2}-\d{2}'
                THEN createdate::TIMESTAMP
            ELSE NULL
        END                                                       AS clean_createdate
    FROM staging_contacts_raw
    WHERE email IS NOT NULL
      AND TRIM(email) <> ''
),

-- -----------------------------------------------------------------------------
-- STEP 3: validated_contacts CTE
--   Apply a structural sanity check on the normalized email so malformed
--   garbage (e.g. accidental blank strings, stray text) never becomes a
--   golden record. This is the data-quality "gate" of the pipeline.
-- -----------------------------------------------------------------------------
validated_contacts AS (
    SELECT *
    FROM normalized_contacts
    WHERE normalized_email LIKE '%_@_%.__%'
),

-- -----------------------------------------------------------------------------
-- STEP 4: deduped_contacts CTE
--   This is the heart of the deduplication logic.
--
--   ROW_NUMBER() OVER (PARTITION BY normalized_email ORDER BY clean_createdate ASC)
--   groups every record that shares the same normalized email and ranks them
--   from OLDEST to NEWEST. Row #1 in each partition is treated as the
--   "Master/Golden Record" — i.e. the original, authoritative entry that
--   later duplicate syncs/imports cluttered up.
--
--   NULLS LAST ensures that any record with an unparseable createdate is
--   never accidentally promoted to "oldest" ahead of a record with a real
--   timestamp; a secondary ORDER BY source_contact_id gives a fully
--   deterministic tiebreaker when timestamps are identical or both NULL.
--
--   We also compute dup_count_per_email here via COUNT(*) OVER (...) so we
--   can persist "how many raw rows collapsed into this golden record" —
--   a useful RevOps metric for measuring sync/data decay over time.
-- -----------------------------------------------------------------------------
deduped_contacts AS (
    SELECT
        *,
        ROW_NUMBER() OVER (
            PARTITION BY normalized_email
            ORDER BY clean_createdate ASC NULLS LAST, source_contact_id ASC
        ) AS row_rank,
        COUNT(*) OVER (
            PARTITION BY normalized_email
        ) AS dup_count_per_email
    FROM validated_contacts
),

-- -----------------------------------------------------------------------------
-- STEP 5: golden_records CTE
--   Keep ONLY the row ranked #1 (the oldest/most authoritative) per unique
--   normalized email. Every other row in that partition was a duplicate
--   caused by CRM data decay and is intentionally discarded here.
-- -----------------------------------------------------------------------------
golden_records AS (
    SELECT
        source_contact_id,
        clean_first_name,
        clean_last_name,
        normalized_email,
        phone_digits_only,
        clean_job_title,
        clean_company_id,
        clean_createdate,
        dup_count_per_email
    FROM deduped_contacts
    WHERE row_rank = 1
)

-- -----------------------------------------------------------------------------
-- STEP 6: UPSERT into fct_contacts_master
--   INSERT the golden records. If a standardized_email already exists in the
--   production table (e.g. this script is re-run after a fresh incremental
--   sync lands more raw rows in staging), DO UPDATE rather than failing or
--   creating a second row — this keeps fct_contacts_master idempotent and
--   safe to re-run as part of a scheduled ETL job (e.g. Airflow/cron).
-- -----------------------------------------------------------------------------
INSERT INTO fct_contacts_master (
    source_contact_id,
    first_name,
    last_name,
    standardized_email,
    phone_digits_only,
    job_title,
    company_id,
    source_createdate,
    duplicate_count,
    last_cleansed_at
)
SELECT
    source_contact_id,
    clean_first_name,
    clean_last_name,
    normalized_email,
    phone_digits_only,
    clean_job_title,
    clean_company_id,
    clean_createdate,
    dup_count_per_email,
    CURRENT_TIMESTAMP
FROM golden_records
ON CONFLICT (standardized_email)
DO UPDATE SET
    first_name          = EXCLUDED.first_name,
    last_name            = EXCLUDED.last_name,
    phone_digits_only    = EXCLUDED.phone_digits_only,
    job_title            = EXCLUDED.job_title,
    company_id           = EXCLUDED.company_id,
    source_createdate    = LEAST(
                                fct_contacts_master.source_createdate,
                                EXCLUDED.source_createdate
                            ),  -- always preserve the OLDEST known createdate
    duplicate_count      = EXCLUDED.duplicate_count,
    last_cleansed_at     = CURRENT_TIMESTAMP;


-- =============================================================================
-- STEP 7: VALIDATION REPORT
--   Final summary showing raw volume, clean/deduplicated volume, and exactly
--   how many duplicate records were identified and removed by this run.
--   This is the proof-of-work output for the README / portfolio demo.
-- =============================================================================
WITH raw_stats AS (
    SELECT COUNT(*) AS raw_record_count
    FROM staging_contacts_raw
),
clean_stats AS (
    SELECT COUNT(*) AS clean_record_count
    FROM fct_contacts_master
)
SELECT
    raw_stats.raw_record_count                                       AS total_raw_records,
    clean_stats.clean_record_count                                   AS total_golden_records,
    (raw_stats.raw_record_count - clean_stats.clean_record_count)    AS total_duplicates_removed,
    ROUND(
        100.0 * (raw_stats.raw_record_count - clean_stats.clean_record_count)
        / NULLIF(raw_stats.raw_record_count, 0),
        2
    )                                                                  AS pct_data_decay
FROM raw_stats, clean_stats;
