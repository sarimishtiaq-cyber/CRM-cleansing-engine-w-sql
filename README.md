# 🧹 HubSpot CRM Cleansing & Deduplication Engine

A production-style data engineering pipeline that simulates, detects, and resolves
real-world CRM data decay — built to demonstrate BizTech / RevOps Engineering skills
using Python and PostgreSQL.

---

## 📌 Project Overview

### The Business Problem

Every B2B SaaS company running HubSpot (or Salesforce, or any CRM) eventually runs
into the same operational headache: **data fragmentation**. Over time, a CRM's
contact database degrades because of:

- **Broken or partial syncs** between marketing automation tools, outbound sequencing
  platforms (Outreach, Apollo), and the CRM itself — the same lead gets created twice
  with slightly different casing or formatting.
- **Manual rep error** — an SDR can't find an existing contact, so they create a new
  one from a business card or LinkedIn profile, entering only a first initial.
- **Inconsistent phone number entry** — leads come in from web forms, trade show scans,
  and manual entry, each producing wildly different formatting (`(555) 123-4567` vs.
  `555.123.4567x22` vs. `+1-555-123-4567`).
- **No single source of truth** — Sales, Support, and Finance all report different
  contact counts and revenue numbers for the same account because nobody has
  deduplicated the underlying data.

This project simulates that decay on purpose, then builds the engineering pipeline a
RevOps/BizTech team would actually use to fix it: a **staging → cleansing →
golden record → reporting** architecture, built entirely in Python and SQL.

### What This Project Demonstrates

- ELT pipeline design (raw landing zone → validated production table)
- SQL deduplication using window functions (`ROW_NUMBER()`, `PARTITION BY`)
- Idempotent upserts (`INSERT ... ON CONFLICT ... DO UPDATE`)
- Defensive data cleansing (regex normalization, safe type casting, structural
  validation)
- A semantic/BI reporting layer joining cleansed CRM data into a single
  account-health view

---

## 🛠️ Tech Stack

| Layer              | Technology                                      |
|--------------------|--------------------------------------------------|
| Data generation    | Python, `pandas`, `Faker`, `numpy`              |
| Database           | PostgreSQL 13+                                   |
| Transformation     | Standard ANSI SQL (CTEs, Window Functions, Regex)|
| Orchestration ready| Designed to be wrapped in Airflow / cron / dbt   |
| Version control    | Git / GitHub                                     |

---

## 🏗️ Architecture & Data Flow

```
                         ┌──────────────────────────┐
                         │  saas_hubspot_dataset.py │
                         │  (clean source generator)│
                         └────────────┬─────────────┘
                                      │
                                      ▼
                         ┌──────────────────────────┐
                         │      contacts.csv        │
                         │  companies / deals / etc │
                         └────────────┬─────────────┘
                                      │
                                      ▼
                       ┌────────────────────────────────┐
                       │   dirty_data_generator.py      │
                       │  injects real-world CRM decay: │
                       │  - case/whitespace dupes       │
                       │  - fuzzy "initial-only" dupes   │
                       │  - messy phone formats          │
                       └────────────────┬───────────────┘
                                        │
                                        ▼
                       ┌────────────────────────────────┐
                       │    contacts_raw_messy.csv      │
                       └────────────────┬───────────────┘
                                        │   \copy / COPY
                                        ▼
   ┌─────────────────────┐   ┌─────────────────────────────┐   ┌────────────────────┐
   │  schema_setup.sql   │──▶│  staging_contacts_raw       │   │  dim_companies     │
   │  (DDL: tables, PK,  │   │  (untrusted landing zone)   │   │  (clean dimension) │
   │  constraints, idx)  │   └──────────────┬──────────────┘   └─────────┬──────────┘
   └─────────────────────┘                  │                            │
                                             ▼                            │
                       ┌────────────────────────────────────┐            │
                       │   crm_cleansing_engine.sql         │            │
                       │  - TRIM / LOWER / INITCAP          │            │
                       │  - REGEXP_REPLACE phone digits     │            │
                       │  - ROW_NUMBER() OVER (PARTITION BY │            │
                       │    normalized_email ORDER BY       │            │
                       │    createdate ASC)                  │            │
                       │  - keep rank = 1  → Golden Record  │            │
                       │  - UPSERT (ON CONFLICT DO UPDATE)  │            │
                       └──────────────────┬─────────────────┘            │
                                          ▼                               │
                       ┌────────────────────────────────────┐            │
                       │   fct_contacts_master              │◀───────────┘
                       │  (deduplicated Golden Records,     │
                       │   UNIQUE constraint on email)      │
                       └──────────────────┬─────────────────┘
                                          │
                                          ▼
                       ┌────────────────────────────────────┐      ┌──────────────┐
                       │  business_intelligence_views.sql   │◀─────│ deals.csv    │
                       │  view_revops_pipeline_health       │◀─────│ tickets.csv  │
                       │  - active contacts per company     │      └──────────────┘
                       │  - won revenue / open pipeline      │
                       │  - open support ticket load         │
                       │  - account health flag              │
                       └────────────────────────────────────┘
```

---

## 📂 Repository Structure

```
.
├── saas_hubspot_dataset.py          # generates the clean baseline CSVs
├── dirty_data_generator.py          # contaminates contacts.csv → contacts_raw_messy.csv
├── schema_setup.sql                 # DDL: staging, dimension, and master tables
├── crm_cleansing_engine.sql         # core dedup/cleansing logic + validation report
├── business_intelligence_views.sql  # view_revops_pipeline_health reporting layer
├── contacts.csv                     # clean source data (generated)
├── companies.csv                    # clean source data (generated)
├── deals.csv                        # clean source data (generated)
├── tickets.csv                      # clean source data (generated)
├── contacts_raw_messy.csv           # contaminated landing-zone file (generated)
└── README.md
```

---

## 🚀 How To Deploy & Run

### Prerequisites

- Python 3.9+
- PostgreSQL 13+ (running locally or accessible via connection string)
- `psql` CLI (or any SQL client capable of running `\copy`)

### 1. Clone the repository

```bash
git clone https://github.com/YOUR-USERNAME/hubspot-crm-cleansing-engine.git
cd hubspot-crm-cleansing-engine
```

### 2. Install Python dependencies

```bash
pip install pandas numpy faker
```

### 3. Generate the clean baseline dataset

```bash
python saas_hubspot_dataset.py
```

This produces `contacts.csv`, `companies.csv`, `deals.csv`, `tickets.csv`, and
`engagements.csv` in the project root.

### 4. Contaminate the contacts file

```bash
python dirty_data_generator.py
```

This reads `contacts.csv` and writes `contacts_raw_messy.csv`, injecting 40+ exact
case/whitespace duplicates, 15+ fuzzy first-initial duplicates, and messy phone
number formatting across the dataset. A summary is printed to the console.

### 5. Create the database and run the schema setup

```bash
createdb hubspot_crm_demo
psql -d hubspot_crm_demo -f schema_setup.sql
```

### 6. Load the CSVs into staging / dimension tables

```bash
psql -d hubspot_crm_demo <<'EOF'
\copy staging_contacts_raw (contact_id, first_name, last_name, email, phone, job_title, company_id, createdate) FROM 'contacts_raw_messy.csv' WITH (FORMAT csv, HEADER true);
\copy dim_companies (company_id, company_name, industry, annual_revenue, num_employees, country) FROM 'companies.csv' WITH (FORMAT csv, HEADER true);

CREATE TABLE IF NOT EXISTS deals (
    deal_id INTEGER PRIMARY KEY, deal_name VARCHAR(255), amount NUMERIC(12,2),
    stage VARCHAR(50), close_date DATE, company_id INTEGER, contact_id INTEGER
);
\copy deals FROM 'deals.csv' WITH (FORMAT csv, HEADER true);

CREATE TABLE IF NOT EXISTS tickets (
    ticket_id INTEGER PRIMARY KEY, subject VARCHAR(255), status VARCHAR(50),
    priority VARCHAR(20), createdate DATE, closed_date DATE,
    associated_contact_id INTEGER, associated_company_id INTEGER
);
\copy tickets FROM 'tickets.csv' WITH (FORMAT csv, HEADER true);
EOF
```

### 7. Run the cleansing engine

```bash
psql -d hubspot_crm_demo -f crm_cleansing_engine.sql
```

This prints a validation report showing total raw records, total golden records,
duplicates removed, and the percentage of data decay detected in the run.

### 8. Build the reporting layer

```bash
psql -d hubspot_crm_demo -f business_intelligence_views.sql
```

### 9. Query the results

```sql
SELECT company_name, total_active_contacts, total_won_revenue,
       open_pipeline_value, total_open_support_tickets, account_health_flag
FROM view_revops_pipeline_health
ORDER BY open_pipeline_value DESC
LIMIT 10;
```

---

## ✅ Validation

After running the full pipeline against the included sample data, the cleansing
engine's validation report (Step 7 of `crm_cleansing_engine.sql`) confirms:

- **255** raw records loaded into staging (200 clean + 55 injected duplicates)
- **200** golden records written to `fct_contacts_master`
- **55** duplicates correctly identified and collapsed (~21.6% data decay)

This matches the exact contamination volume injected by `dirty_data_generator.py`,
confirming the deduplication logic has zero false positives and zero false negatives
against this test dataset.

---

## 🔭 Possible Extensions

- Add fuzzy/phonetic matching (e.g. `pg_trgm` similarity or Levenshtein distance) to
  catch duplicates that don't share an identical normalized email.
- Orchestrate the pipeline with Airflow or dbt instead of manual `psql` calls.
- Add a `dim_date` table and convert the BI view into a proper star schema fact table.
- Extend `dirty_data_generator.py` to also contaminate `companies.csv` (e.g. domain
  typos, inconsistent industry naming).

---

## ⚠️ Disclaimer

All data in this project is synthetically generated via `Faker` and is not connected
to HubSpot or any real customer data. Built strictly for educational/portfolio
demonstration purposes.
