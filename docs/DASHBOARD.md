# LookFirst: dashboard and review queue

LookFirst turns the Gold layer into one short daily list: which employees and
restaurants an auditor should review first, and why. It ranks **review candidates**.
It never labels anyone as fraudulent; people make the final call.

## Where it lives

| Component | Location |
|---|---|
| Gold tables | `workspace.applebees_phase2.gold_check_actor`, `gold_employee_risk`, `gold_review_funnel_daily`, `gold_location_risk` (defined in [`mv_executive_kpis.sql`](../src/transformations/gold/mv_executive_kpis.sql)) |
| Job lookup | `silver_employee_jobs` (defined in [`mv_checks_cleaned.py`](../src/transformations/silver/mv_checks_cleaned.py)): employee ID and primary job only |
| Dashboard datasets | [`src/queries/dashboard_lookfirst.sql`](../src/queries/dashboard_lookfirst.sql) |
| Dashboard | Databricks AI/BI Dashboard "LookFirst"; exported definition in [`src/dashboards/LookFirst.lvdash.json`](../src/dashboards/LookFirst.lvdash.json) (import it from **Dashboards > Create > Import dashboard from file**) |

## How the ranking works

1. **Who handled the check.** For each valid check with payments, the actor is the
   most frequent payment `EmployeeId`. In 99% of discounts the employee who applied the
   discount is also a payment actor on the same check, so discounts can be tied to tips.
2. **Fair comparison.** Each employee is compared only with peers in the **same
   restaurant and primary job** who have at least 100 checks. A peer group needs at least
   3 members; otherwise the employee is not scored.
3. **Several signals, not one.**

   | Signal | Rule | Points |
   |---|---|---|
   | Discounts | Discount rate is at least 2x the peer median | 40 |
   | Tip lift | Average tip % on own discounted checks is at least 1.5x own regular checks (10+ discounted checks) | 40 |
   | Voids | Void rate is at least 2x the peer median and at least 2% | 20 |

4. **Priority.** `Review first` = discount and tip signals together. `Monitor` = any
   single signal. `Normal` = none.
5. **Explained.** Every row carries `review_reason`, a plain-English sentence built from
   the signals that fired.

Restaurants are ranked in `gold_location_risk` with three flags: discount rate at least
1.5x the chain median (35 points), checks with no payment recorded at least 3x the chain
median and at least 1% (35 points), and at least one `Review first` employee (30 points).

`gold_review_funnel_daily` reproduces the Phase 3 one-day test for every business date
(employees with 20+ checks that day, peers in the same restaurant).

## Privacy

- `employees.json` is read with an explicit two-column schema (`Id`, `PrimaryJobID`).
  Names, birth dates and minor flags are never parsed or stored.
- Dashboards and exports show `employee_alias` (`EMP-` + first 6 characters of a SHA-256
  of the ID). The raw ID stays in the private Gold table for authorized follow-up.

## Build the dashboard (about 45 minutes)

1. Databricks sidebar: **Dashboards > Create dashboard**. Name it `LookFirst`.
2. **Data** tab: add one dataset per block in `dashboard_lookfirst.sql`
   (`kpis`, `review_queue`, `location_risk`, `daily_funnel`, `daily_trend`,
   `tip_comparison`, `pipeline_trust`). For `daily_funnel`, add a Date parameter
   `business_date` with default `2026-08-18`.
3. **Canvas**, suggested layout:
   - Row 1, counters from `kpis`: checks, restaurants, discounted %, review-first employees.
   - Row 2: bar chart `daily_funnel` (x = stage, y = value) and line chart `daily_trend`.
   - Row 3: bar chart `location_risk` (top 10 restaurants by `location_risk_score`) and
     table `review_queue` with `review_reason` visible.
   - Row 4: bar chart `tip_comparison` and counters from `pipeline_trust`.
4. Filters: **Day to review** (date picker on the `daily_funnel` parameter), **Restaurant**
   (multi-select on `location_name` in `review_queue` and `location_risk`) and **Priority**
   (single select on `review_priority`). The ranking uses the full period so nobody is flagged
   for one bad day; the date picker zooms the funnel into any single day.
5. **Publish**. Optional: schedule a refresh after the daily job.

## Optional: AI assistant (Genie)

If Genie is available in the workspace: **Genie > New**, add `gold_employee_risk`,
`gold_location_risk`, `gold_review_funnel_daily` and `gold_daily_metrics`, and paste these
instructions:

> You help restaurant auditors decide where to look first. Results are review
> candidates, not proof of fraud. Always show employee_alias, never employee_id.
> "Review first" means discount and tip signals together. Explain answers with
> review_reason.

Sample questions: "Which restaurants should I audit this week?", "Show the top 10
employees marked Review first and why", "How many review candidates were there on
August 18, 2026?"
