-- LookFirst dashboard datasets (Databricks AI/BI Dashboard).
-- Create one dataset per block below in the dashboard "Data" tab.
-- All queries are read-only and read the Gold layer of workspace.applebees_phase2.
-- The review queue shows employee aliases only; raw IDs stay in the private table.

-- ---------------------------------------------------------------------------
-- Dataset 1: kpis  (Counter widgets)
-- ---------------------------------------------------------------------------
SELECT c.tickets AS checks,
       c.locations AS restaurants,
       c.observed_days AS days,
       c.discounted_tickets,
       round(c.global_discounted_ticket_pct, 1) AS discounted_pct,
       c.empty_payment_lists,
       r.review_first_employees,
       r.monitor_employees
FROM workspace.applebees_phase2.gold_coverage c
CROSS JOIN (
  SELECT count_if(review_priority = 'Review first') AS review_first_employees,
         count_if(review_priority = 'Monitor') AS monitor_employees
  FROM workspace.applebees_phase2.gold_employee_risk
) r;

-- ---------------------------------------------------------------------------
-- Dataset 2: review_queue  (Table widget: "Who to review first, and why")
-- ---------------------------------------------------------------------------
SELECT review_rank,
       employee_alias,
       location_name,
       review_priority,
       risk_score,
       discount_rate_pct,
       peer_discount_rate_pct,
       tip_pct_on_discounted,
       tip_pct_on_regular,
       checks,
       review_reason
FROM workspace.applebees_phase2.gold_employee_risk
WHERE review_priority <> 'Normal'
ORDER BY review_rank;

-- ---------------------------------------------------------------------------
-- Dataset 3: location_risk  (Bar chart + table: "Where to send auditors")
-- ---------------------------------------------------------------------------
SELECT review_rank,
       location_name,
       concat(location_name, ' (', LocationId, ')') AS restaurant,
       location_risk_score,
       discounted_ticket_pct,
       chain_discount_pct,
       empty_payment_pct,
       chain_empty_payment_pct,
       employees_review_first,
       review_reason
FROM workspace.applebees_phase2.gold_location_risk
ORDER BY review_rank;

-- ---------------------------------------------------------------------------
-- Dataset 4: daily_funnel  (Bar chart; add a date parameter :business_date,
-- type Date, default 2026-08-18)
-- ---------------------------------------------------------------------------
SELECT stage, sort_order, value
FROM (
  SELECT stack(4,
    '1. All checks with a payment', 1, checks_with_payments,
    '2. Enough activity to compare', 2, eligible_employees,
    '3. Discount 2x more than peers', 3, discount_outliers,
    '4. Also ~2x higher tips', 4, review_candidates
  ) AS (stage, sort_order, value)
  FROM workspace.applebees_phase2.gold_review_funnel_daily
  WHERE business_date = :business_date
)
ORDER BY sort_order;

-- ---------------------------------------------------------------------------
-- Dataset 5: daily_trend  (Line chart: discounts and review candidates per day)
-- ---------------------------------------------------------------------------
SELECT m.business_date,
       m.tickets,
       m.discounted_tickets,
       round(m.discounted_ticket_pct, 2) AS discounted_pct,
       f.review_candidates
FROM workspace.applebees_phase2.gold_daily_metrics m
LEFT JOIN workspace.applebees_phase2.gold_review_funnel_daily f USING (business_date)
ORDER BY m.business_date;

-- ---------------------------------------------------------------------------
-- Dataset 6: tip_comparison  (Bar chart: tips with and without discount)
-- ---------------------------------------------------------------------------
SELECT CASE WHEN has_discount THEN 'With discount' ELSE 'No discount' END AS segment,
       tickets,
       round(mean_tip_magnitude, 2) AS mean_tip,
       round(median_tip_magnitude, 2) AS median_tip
FROM workspace.applebees_phase2.gold_tip_comparison;

-- ---------------------------------------------------------------------------
-- Dataset 7: pipeline_trust  (Counters: data quality and last validation run)
-- ---------------------------------------------------------------------------
SELECT q.assessed_rows,
       q.published_rows,
       q.quarantined_rows,
       v.audits_passed,
       v.audits_total,
       v.recorded_at AS last_validated_at
FROM workspace.applebees_phase2.gold_data_quality q
CROSS JOIN (
  SELECT recorded_at,
         count_if(passed) AS audits_passed,
         count(*) AS audits_total
  FROM workspace.applebees_phase2.pipeline_validation_runs
  WHERE run_id = (SELECT max_by(run_id, recorded_at) FROM workspace.applebees_phase2.pipeline_validation_runs)
  GROUP BY recorded_at
  ORDER BY recorded_at DESC
  LIMIT 1
) v;
