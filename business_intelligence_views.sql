-- =============================================================================
-- business_intelligence_views.sql
-- HubSpot CRM Cleansing & Deduplication Engine
-- -----------------------------------------------------------------------------
-- Purpose:
--   The reporting/semantic layer sitting on top of the cleansed data model.
--   Exposes a single, RevOps-friendly view — view_revops_pipeline_health —
--   that joins the Golden Record contacts table with companies, deals, and
--   tickets to answer the question every RevOps leader asks in a QBR:
--
--       "Per account, how healthy is the relationship — contacts engaged,
--        revenue won, pipeline at risk, and support load?"
--
-- Prerequisites:
--   1. schema_setup.sql and crm_cleansing_engine.sql have been run
--      (dim_companies + fct_contacts_master are populated).
--   2. Raw deals.csv and tickets.csv have been loaded into staging tables
--      and/or directly into query-able tables named `deals` and `tickets`
--      matching the source CSV schema:
--
--         deals    (deal_id, deal_name, amount, stage, close_date,
--                    company_id, contact_id)
--         tickets  (ticket_id, subject, status, priority, createdate,
--                    closed_date, associated_contact_id, associated_company_id)
--
--      Example load commands:
--         CREATE TABLE deals (
--             deal_id INTEGER PRIMARY KEY, deal_name VARCHAR(255),
--             amount NUMERIC(12,2), stage VARCHAR(50), close_date DATE,
--             company_id INTEGER, contact_id INTEGER
--         );
--         \copy deals FROM 'deals.csv' WITH (FORMAT csv, HEADER true);
--
--         CREATE TABLE tickets (
--             ticket_id INTEGER PRIMARY KEY, subject VARCHAR(255),
--             status VARCHAR(50), priority VARCHAR(20),
--             createdate DATE, closed_date DATE,
--             associated_contact_id INTEGER, associated_company_id INTEGER
--         );
--         \copy tickets FROM 'tickets.csv' WITH (FORMAT csv, HEADER true);
--
-- Dialect: PostgreSQL
-- =============================================================================

DROP VIEW IF EXISTS view_revops_pipeline_health;

CREATE VIEW view_revops_pipeline_health AS

WITH

-- -----------------------------------------------------------------------------
-- contact_metrics: one row per company, counting only DEDUPLICATED
-- (Golden Record) contacts. This is the entire point of running contacts
-- through the cleansing engine first — without it, this count would be
-- inflated by every duplicate sync artifact.
-- -----------------------------------------------------------------------------
contact_metrics AS (
    SELECT
        company_id,
        COUNT(*) AS total_active_contacts
    FROM fct_contacts_master
    WHERE company_id IS NOT NULL
    GROUP BY company_id
),

-- -----------------------------------------------------------------------------
-- deal_metrics: per-company revenue won and open pipeline value.
-- NOTE on stage values: this source dataset uses human-readable stage labels
-- ('Closed Won', 'Closed Lost', 'Negotiation', 'Demo Scheduled',
-- 'Prospecting') rather than HubSpot's internal API enum values
-- ('closedwon'/'closedlost'). The filters below match the ACTUAL values
-- present in deals.csv. If you re-point this view at a live HubSpot API
-- export, update these string literals to the internal stage IDs instead.
-- -----------------------------------------------------------------------------
deal_metrics AS (
    SELECT
        company_id,
        SUM(amount) FILTER (WHERE stage = 'Closed Won')                      AS total_won_revenue,
        SUM(amount) FILTER (WHERE stage NOT IN ('Closed Won', 'Closed Lost')) AS open_pipeline_value,
        COUNT(*)    FILTER (WHERE stage = 'Closed Won')                      AS deals_won_count,
        COUNT(*)    FILTER (WHERE stage NOT IN ('Closed Won', 'Closed Lost')) AS open_deals_count
    FROM deals
    GROUP BY company_id
),

-- -----------------------------------------------------------------------------
-- ticket_metrics: per-company open support load. "Open" is defined as any
-- status other than 'Closed' — i.e. New, Open, In Progress, and On Hold all
-- count as outstanding support burden on the account.
-- -----------------------------------------------------------------------------
ticket_metrics AS (
    SELECT
        associated_company_id AS company_id,
        COUNT(*) FILTER (WHERE status <> 'Closed') AS total_open_tickets,
        COUNT(*) FILTER (WHERE status = 'Closed')   AS total_closed_tickets,
        COUNT(*) FILTER (WHERE priority = 'High' AND status <> 'Closed') AS open_high_priority_tickets
    FROM tickets
    GROUP BY associated_company_id
)

-- -----------------------------------------------------------------------------
-- Final assembly: LEFT JOIN everything onto dim_companies so that companies
-- with zero contacts, zero deals, or zero tickets still appear in the report
-- with 0 / NULL metrics rather than being silently dropped (a common BI bug
-- when INNER JOINs are used by mistake).
-- -----------------------------------------------------------------------------
SELECT
    c.company_id,
    c.company_name,
    c.industry,
    c.country,
    c.annual_revenue,
    c.num_employees,

    COALESCE(cm.total_active_contacts, 0)        AS total_active_contacts,
    COALESCE(dm.total_won_revenue, 0)             AS total_won_revenue,
    COALESCE(dm.open_pipeline_value, 0)           AS open_pipeline_value,
    COALESCE(dm.deals_won_count, 0)               AS deals_won_count,
    COALESCE(dm.open_deals_count, 0)              AS open_deals_count,
    COALESCE(tm.total_open_tickets, 0)            AS total_open_support_tickets,
    COALESCE(tm.total_closed_tickets, 0)          AS total_closed_support_tickets,
    COALESCE(tm.open_high_priority_tickets, 0)    AS open_high_priority_tickets,

    -- A simple, explainable "account health flag" RevOps can act on directly:
    -- flags accounts that have real open pipeline/revenue but are also
    -- carrying a heavy unresolved support burden.
    CASE
        WHEN COALESCE(tm.open_high_priority_tickets, 0) >= 3
             AND COALESCE(dm.open_pipeline_value, 0) > 0
            THEN 'AT_RISK'
        WHEN COALESCE(dm.total_won_revenue, 0) > 0
             AND COALESCE(tm.total_open_tickets, 0) = 0
            THEN 'HEALTHY'
        ELSE 'NEEDS_REVIEW'
    END AS account_health_flag

FROM dim_companies c
LEFT JOIN contact_metrics cm ON cm.company_id = c.company_id
LEFT JOIN deal_metrics dm    ON dm.company_id = c.company_id
LEFT JOIN ticket_metrics tm  ON tm.company_id = c.company_id;

COMMENT ON VIEW view_revops_pipeline_health IS
    'RevOps reporting layer: one row per company combining deduplicated contact counts, won revenue, open pipeline value, and open support ticket load. Built on top of the cleansed fct_contacts_master Golden Record table.';

-- -----------------------------------------------------------------------------
-- Example usage queries (commented out — uncomment to run ad hoc):
-- -----------------------------------------------------------------------------

-- Top 10 accounts by open pipeline value:
-- SELECT company_name, open_pipeline_value, total_open_support_tickets
-- FROM view_revops_pipeline_health
-- ORDER BY open_pipeline_value DESC
-- LIMIT 10;

-- Accounts flagged AT_RISK (heavy support load + open revenue on the line):
-- SELECT company_name, open_pipeline_value, open_high_priority_tickets
-- FROM view_revops_pipeline_health
-- WHERE account_health_flag = 'AT_RISK'
-- ORDER BY open_pipeline_value DESC;

-- Overall portfolio summary:
-- SELECT
--     COUNT(*) AS total_companies,
--     SUM(total_won_revenue) AS portfolio_won_revenue,
--     SUM(open_pipeline_value) AS portfolio_open_pipeline,
--     SUM(total_open_support_tickets) AS portfolio_open_tickets
-- FROM view_revops_pipeline_health;
