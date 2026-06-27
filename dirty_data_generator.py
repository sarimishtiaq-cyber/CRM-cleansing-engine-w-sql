"""
dirty_data_generator.py
========================
HubSpot CRM Cleansing & Deduplication Engine
---------------------------------------------
Purpose:
    Simulates real-world CRM data decay by intentionally contaminating a
    clean 'contacts.csv' export. This mimics the kind of mess that
    accumulates in production HubSpot/Salesforce instances after years of:
        - Manual data entry errors (casing, whitespace)
        - Broken or partial third-party sync jobs (Zapier, Outreach, etc.)
        - Sales reps re-creating contacts instead of searching for them
        - Inconsistent phone number formatting across regions/forms

Input:
    contacts.csv  (clean, relational source-of-truth file)

Output:
    contacts_raw_messy.csv  (contaminated file, used as the raw landing
    zone input for the SQL cleansing engine -> staging_contacts_raw)

Author: BizTech / RevOps Data Engineering Portfolio Project
"""

import pandas as pd
import numpy as np
import random
import string
import logging
from pathlib import Path

# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s | %(levelname)s | %(message)s",
)
logger = logging.getLogger(__name__)

INPUT_FILE = "contacts.csv"
OUTPUT_FILE = "contacts_raw_messy.csv"

# Volume of contamination to inject. These are MINIMUMS per the spec;
# actual counts may run slightly higher due to random sampling with overlap
# protection (a record will not be selected for more than one contamination
# type at once, to keep each test case isolated and verifiable).
NUM_EXACT_DUPES = 40       # uppercase email + random leading/trailing whitespace
NUM_FUZZY_DUPES = 15       # same email, first name reduced to initial
PHONE_CONTAMINATION_RATE = 0.50  # 50% of ALL rows get messy phone formatting

RANDOM_SEED = 42  # deterministic output for reproducible portfolio demos


def set_seed(seed: int = RANDOM_SEED) -> None:
    """Pin random + numpy seeds so the generated mess is reproducible."""
    random.seed(seed)
    np.random.seed(seed)


def load_clean_contacts(path: str) -> pd.DataFrame:
    """Load the clean source contacts file and validate required columns."""
    file_path = Path(path)
    if not file_path.exists():
        raise FileNotFoundError(
            f"Could not find '{path}'. Run this script from the same "
            f"directory as your generated CSVs, or update INPUT_FILE."
        )

    df = pd.read_csv(file_path, dtype=str)  # read everything as str to preserve formatting

    required_cols = {"contact_id", "first_name", "last_name", "email", "phone"}
    missing = required_cols - set(df.columns)
    if missing:
        raise ValueError(f"Source file is missing expected columns: {missing}")

    logger.info(f"Loaded {len(df)} clean contact records from '{path}'.")
    return df


# --------------------------------------------------------------------------
# Contamination injectors
# --------------------------------------------------------------------------
def inject_whitespace_and_case_dupes(df: pd.DataFrame, n: int) -> pd.DataFrame:
    """
    Create exact-duplicate rows where the email is UPPERCASED and padded
    with random leading/trailing whitespace. Mimics a CSV import or a
    rep manually re-typing a contact's email.
    """
    sample = df.sample(n=min(n, len(df)), random_state=RANDOM_SEED).copy()

    def mangle_email(email: str) -> str:
        email = str(email).upper()
        leading = " " * random.randint(0, 3)
        trailing = " " * random.randint(0, 3)
        return f"{leading}{email}{trailing}"

    sample["email"] = sample["email"].apply(mangle_email)
    sample["contact_id"] = sample["contact_id"].astype(str) + "_DUPE_WS"
    sample["_contamination_type"] = "exact_dupe_whitespace_case"

    logger.info(f"Injected {len(sample)} uppercase/whitespace duplicate rows.")
    return sample


def inject_fuzzy_initial_dupes(df: pd.DataFrame, n: int, exclude_ids: set) -> pd.DataFrame:
    """
    Create fuzzy-duplicate rows: same email as an existing contact, but the
    first name is collapsed to a single initial (e.g. "Janet" -> "J").
    Mimics a sales rep quickly re-entering a contact from memory/business card.
    """
    eligible = df[~df["contact_id"].isin(exclude_ids)]
    sample = eligible.sample(n=min(n, len(eligible)), random_state=RANDOM_SEED + 1).copy()

    sample["first_name"] = sample["first_name"].astype(str).str[0]
    sample["contact_id"] = sample["contact_id"].astype(str) + "_DUPE_FUZZY"
    sample["_contamination_type"] = "fuzzy_dupe_initial_only"

    logger.info(f"Injected {len(sample)} fuzzy (first-initial-only) duplicate rows.")
    return sample


def mangle_phone_number(phone: str) -> str:
    """
    Randomly reformat a phone number using one of several "real world"
    messy patterns: stripped digits, extra dashes, extensions, country
    codes, or parentheses. Returns the phone unchanged ~ keeps variety high.
    """
    if pd.isna(phone) or str(phone).strip() == "":
        return phone

    digits = "".join(ch for ch in str(phone) if ch.isdigit())
    if len(digits) < 7:
        return phone  # not enough digits to safely reformat

    # Use the last 10 digits as the "core" US-style number when possible
    core = digits[-10:] if len(digits) >= 10 else digits

    pattern = random.choice(
        ["strip_all", "dashes", "parens", "country_code", "extension", "dots_and_ext"]
    )

    if pattern == "strip_all":
        # Just raw digits, no formatting at all
        return digits

    elif pattern == "dashes":
        if len(core) == 10:
            return f"{core[0:3]}-{core[3:6]}-{core[6:10]}"
        return f"{core[:-4]}-{core[-4:]}"

    elif pattern == "parens":
        if len(core) == 10:
            return f"({core[0:3]}) {core[3:6]}-{core[6:10]}"
        return f"({core[:3]}) {core[3:]}"

    elif pattern == "country_code":
        cc = random.choice(["+1", "+44", "001", "1-"])
        return f"{cc}{core}"

    elif pattern == "extension":
        ext = random.randint(100, 9999)
        return f"{core} ext.{ext}"

    elif pattern == "dots_and_ext":
        if len(core) == 10:
            base = f"{core[0:3]}.{core[3:6]}.{core[6:10]}"
        else:
            base = core
        if random.random() < 0.4:
            ext = random.randint(10, 99999)
            base = f"{base}x{ext}"
        return base

    return phone


def inject_phone_messiness(df: pd.DataFrame, rate: float) -> pd.DataFrame:
    """Apply random messy formatting to a subset of phone numbers in-place."""
    df = df.copy()
    mask = np.random.rand(len(df)) < rate
    df.loc[mask, "phone"] = df.loc[mask, "phone"].apply(mangle_phone_number)
    logger.info(f"Applied messy phone formatting to {mask.sum()} of {len(df)} rows.")
    return df


# --------------------------------------------------------------------------
# Main pipeline
# --------------------------------------------------------------------------
def main():
    set_seed()
    logger.info("Starting CRM data contamination pipeline...")

    clean_df = load_clean_contacts(INPUT_FILE)
    clean_df["_contamination_type"] = "clean_baseline"

    # 1. Exact whitespace/case duplicates (40+)
    exact_dupes = inject_whitespace_and_case_dupes(clean_df, NUM_EXACT_DUPES)

    # 2. Fuzzy first-initial duplicates (15+), drawn from a non-overlapping pool
    fuzzy_dupes = inject_fuzzy_initial_dupes(
        clean_df, NUM_FUZZY_DUPES, exclude_ids=set(exact_dupes["contact_id"].str.replace("_DUPE_WS", "", regex=False))
    )

    # 3. Combine baseline + injected duplicate rows into one raw landing file
    messy_df = pd.concat([clean_df, exact_dupes, fuzzy_dupes], ignore_index=True)

    # 4. Apply messy phone formatting across the ENTIRE combined dataset
    messy_df = inject_phone_messiness(messy_df, PHONE_CONTAMINATION_RATE)

    # 5. Shuffle rows so duplicates aren't suspiciously clustered at the bottom
    #    (mimics how a real incremental sync would interleave records)
    messy_df = messy_df.sample(frac=1, random_state=RANDOM_SEED).reset_index(drop=True)

    # 6. Re-derive a synthetic "createdate" field for staging, since the
    #    source contacts.csv has no timestamp. The cleansing engine uses
    #    this (or contact_id ordering) to determine the "golden" record.
    #    Dupes are stamped LATER than their originals to simulate sync lag.
    base_dates = pd.date_range(end=pd.Timestamp.today(), periods=len(clean_df), freq="h")
    date_lookup = dict(zip(clean_df["contact_id"], base_dates.astype(str)))

    def resolve_createdate(contact_id: str) -> str:
        original_id = contact_id.split("_DUPE_")[0]
        base = pd.to_datetime(date_lookup.get(original_id, pd.Timestamp.today()))
        if "_DUPE_" in contact_id:
            # Duplicates land in the system "later" than the original record
            base = base + pd.Timedelta(days=random.randint(1, 90))
        return str(base)

    messy_df["createdate"] = messy_df["contact_id"].apply(resolve_createdate)

    # Drop the helper column before export — it's a generator-only artifact.
    # (Comment it out if you want to keep it for debugging/QA purposes.)
    messy_df = messy_df.drop(columns=["_contamination_type"])

    messy_df.to_csv(OUTPUT_FILE, index=False)

    # --------------------------------------------------------------------
    # Summary report
    # --------------------------------------------------------------------
    logger.info("=" * 60)
    logger.info("CONTAMINATION SUMMARY")
    logger.info("=" * 60)
    logger.info(f"Clean baseline records:        {len(clean_df)}")
    logger.info(f"Exact case/whitespace dupes:    {len(exact_dupes)}")
    logger.info(f"Fuzzy initial-only dupes:       {len(fuzzy_dupes)}")
    logger.info(f"Total rows in messy output:     {len(messy_df)}")
    logger.info(f"Output written to:              {OUTPUT_FILE}")
    logger.info("=" * 60)
    print(f"✅ Done. '{OUTPUT_FILE}' is ready to load into staging_contacts_raw.")


if __name__ == "__main__":
    main()
