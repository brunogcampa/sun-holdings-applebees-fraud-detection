-- Pipeline libraries: Lakeflow resolves these dependencies from the dataset names.
-- The Gold population contains valid, in-scope checks only. Raw/quarantine counts remain visible.
CREATE OR REFRESH MATERIALIZED VIEW gold_coverage AS
SELECT count(*) AS tickets, count(DISTINCT LocationId) AS locations,
 count(DISTINCT business_date) AS observed_days, min(business_date) AS start_date, max(business_date) AS end_date,
 count_if(has_discount) AS discounted_tickets,
 100.0 * count_if(has_discount) / nullif(count(*),0) AS global_discounted_ticket_pct,
 count_if(payment_count = 0) AS empty_payment_lists,
 count_if(payments_null) AS null_payment_lists,
 count_if(tip_available) AS tickets_with_tip_data
FROM silver_checks;

CREATE OR REFRESH MATERIALIZED VIEW gold_daily_metrics AS
SELECT business_date, count(*) AS tickets, count_if(has_discount) AS discounted_tickets,
 100.0 * count_if(has_discount) / count(*) AS discounted_ticket_pct,
 avg(abs(gratuity_raw)) AS mean_tip_magnitude_legacy_all_checks,
 avg(CASE WHEN tip_available THEN abs(gratuity_raw) END) AS mean_tip_magnitude_available
FROM silver_checks GROUP BY business_date;

CREATE OR REFRESH MATERIALIZED VIEW gold_location_metrics AS
SELECT LocationId, location_name, count(*) AS tickets, count_if(has_discount) AS discounted_tickets,
 100.0 * count_if(has_discount) / count(*) AS discounted_ticket_pct,
 count_if(payment_count = 0) AS empty_payment_lists,
 100.0 * count_if(payment_count = 0) / count(*) AS empty_payment_pct_within_location
FROM silver_checks GROUP BY LocationId, location_name;

CREATE OR REFRESH MATERIALIZED VIEW gold_channel_metrics AS
SELECT RevenueCenterId, channel_name, count(*) AS tickets,
 sum(payment_amount_raw) AS payment_amount_signed,
 sum(gratuity_raw) AS tip_amount_signed,
 count_if(has_discount) AS discounted_tickets,
 100.0 * count_if(has_discount) / count(*) AS discounted_ticket_pct
FROM silver_checks GROUP BY RevenueCenterId, channel_name;

CREATE OR REFRESH MATERIALIZED VIEW gold_tip_distribution AS
SELECT CASE WHEN gratuity_raw < 0 THEN 'negative' WHEN gratuity_raw > 0 THEN 'positive' ELSE 'zero' END AS tip_sign,
 count(*) AS tickets, 100.0 * count(*) / sum(count(*)) OVER () AS pct_of_all_checks,
 count_if(NOT tip_available) AS tickets_without_observed_tip_data
FROM silver_checks GROUP BY CASE WHEN gratuity_raw < 0 THEN 'negative' WHEN gratuity_raw > 0 THEN 'positive' ELSE 'zero' END;

CREATE OR REFRESH MATERIALIZED VIEW gold_tip_statistics AS
WITH stats AS (
 SELECT avg(abs(gratuity_raw)) AS mean_tip, percentile(abs(gratuity_raw),0.5) AS median_tip FROM silver_checks
)
SELECT s.mean_tip, s.median_tip,
 100.0 * count_if(abs(c.gratuity_raw) > s.mean_tip) / count(*) AS pct_above_mean_magnitude,
 100.0 * count_if(abs(c.gratuity_raw) > s.median_tip) / count(*) AS pct_above_median_magnitude
FROM silver_checks c CROSS JOIN stats s GROUP BY s.mean_tip, s.median_tip;

CREATE OR REFRESH MATERIALIZED VIEW gold_tip_comparison AS
SELECT has_discount, count(*) AS tickets,
 avg(abs(gratuity_raw)) AS mean_tip_magnitude, percentile(abs(gratuity_raw),0.5) AS median_tip_magnitude
FROM silver_checks WHERE tip_available GROUP BY has_discount;

CREATE OR REFRESH MATERIALIZED VIEW gold_discount_catalog AS
WITH counts AS (
 SELECT discount_level, DiscountName, count(*) AS events, sum(Amount) AS amount_signed,
 avg(abs(Amount)) AS mean_amount_magnitude FROM silver_discount_events GROUP BY discount_level, DiscountName
)
SELECT *, 100.0 * events / sum(events) OVER (PARTITION BY discount_level) AS pct_of_level_events FROM counts;

CREATE OR REFRESH MATERIALIZED VIEW gold_discount_location_top5 AS
WITH counts AS (
 SELECT discount_level, DiscountName, LocationId, count(*) AS events
 FROM silver_discount_events GROUP BY discount_level, DiscountName, LocationId
), ranked AS (
 SELECT *, 100.0 * events / sum(events) OVER (PARTITION BY discount_level, DiscountName) AS pct_of_category_events,
 row_number() OVER (PARTITION BY discount_level, DiscountName ORDER BY events DESC, LocationId) AS ranking FROM counts
)
SELECT * FROM ranked WHERE ranking <= 5;

CREATE OR REFRESH MATERIALIZED VIEW gold_missing_payment_locations AS
SELECT LocationId, location_name, tickets, empty_payment_lists,
 100.0 * empty_payment_lists / nullif(sum(empty_payment_lists) OVER (),0) AS pct_of_all_missing_payment_checks,
 empty_payment_pct_within_location FROM gold_location_metrics;

CREATE OR REFRESH MATERIALIZED VIEW gold_tip_outliers AS
WITH q AS (
 SELECT percentile(abs(gratuity_raw),0.25) AS q1, percentile(abs(gratuity_raw),0.75) AS q3
 FROM silver_checks WHERE tip_available
)
SELECT c.business_date, c.LocationId, c.check_id, c.RevenueCenterId, c.gratuity_raw,
 q.q1, q.q3, q.q3-q.q1 AS iqr, q.q3+1.5*(q.q3-q.q1) AS upper_threshold, c.source_file
FROM silver_checks c CROSS JOIN q
WHERE c.tip_available AND abs(c.gratuity_raw) > q.q3+1.5*(q.q3-q.q1);

CREATE OR REFRESH MATERIALIZED VIEW gold_positive_tip_evidence AS
SELECT p.* FROM silver_payments p
INNER JOIN silver_checks c USING(business_date,LocationId,check_id)
WHERE c.gratuity_raw > 0;

-- IDs stay in private Databricks tables, never in exported public evidence.
CREATE OR REFRESH MATERIALIZED VIEW gold_employee_discount_activity AS
WITH counts AS (
 SELECT EmployeeId, LocationId, count(*) AS events FROM silver_discount_events GROUP BY EmployeeId, LocationId
), shares AS (
 SELECT *, 100.0*events/sum(events) OVER () AS pct_of_all_events,
 100.0*events/sum(events) OVER (PARTITION BY LocationId) AS pct_of_location_events FROM counts
)
SELECT * FROM shares WHERE EmployeeId IS NOT NULL AND EmployeeId > 0;

CREATE OR REFRESH MATERIALIZED VIEW gold_manager_discount_activity AS
WITH counts AS (
 SELECT ManagerId, LocationId, count(*) AS events FROM silver_discount_events GROUP BY ManagerId, LocationId
), shares AS (
 SELECT *,100.0*events/sum(events) OVER () AS pct_of_all_events FROM counts
)
SELECT * FROM shares WHERE ManagerId IS NOT NULL AND ManagerId > 0;

-- ============================================================================
-- LookFirst review queue (Phase 4). Review candidates, never fraud verdicts.
-- Actor = most frequent payment EmployeeId on the check (99% of discounts are
-- applied by a payment actor of the same check). Dashboards show aliases only.
-- ============================================================================
CREATE OR REFRESH MATERIALIZED VIEW gold_check_actor AS
WITH actor AS (
 SELECT business_date, LocationId, check_id, mode(EmployeeId) AS employee_id
 FROM silver_payments WHERE EmployeeId IS NOT NULL AND EmployeeId > 0
 GROUP BY business_date, LocationId, check_id
)
SELECT c.business_date, c.LocationId, c.location_name, c.check_id, a.employee_id,
 coalesce(j.primary_job_id, -1) AS job_id, c.has_discount,
 abs(c.payment_amount_raw) AS payment_amount, abs(c.gratuity_raw) AS tip_amount,
 CASE WHEN abs(c.payment_amount_raw) > 0 THEN abs(c.gratuity_raw) / abs(c.payment_amount_raw) END AS tip_ratio,
 c.void_record_count > 0 AS has_void
FROM silver_checks c
INNER JOIN actor a ON a.business_date = c.business_date AND a.LocationId = c.LocationId AND a.check_id = c.check_id
LEFT JOIN silver_employee_jobs j ON j.Id = a.employee_id
WHERE c.payment_count > 0;

-- Whole-period ranking. Peers = employees in the same restaurant and primary job
-- with at least 100 checks; a peer group needs 3+ members to be compared.
CREATE OR REFRESH MATERIALIZED VIEW gold_employee_risk AS
WITH emp AS (
 SELECT employee_id, LocationId, any_value(location_name) AS location_name, job_id,
  count(*) AS checks, count_if(has_discount) AS discounted_checks,
  count_if(has_discount) / count(*) AS discount_rate,
  avg(CASE WHEN has_discount THEN tip_ratio END) AS tip_pct_discounted,
  avg(CASE WHEN NOT has_discount THEN tip_ratio END) AS tip_pct_regular,
  count_if(has_void) / count(*) AS void_rate
 FROM gold_check_actor GROUP BY employee_id, LocationId, job_id
), eligible AS (
 SELECT * FROM emp WHERE checks >= 100
), peers AS (
 SELECT LocationId, job_id, count(*) AS peer_count,
  percentile(discount_rate, 0.5) AS peer_discount_rate, percentile(void_rate, 0.5) AS peer_void_rate
 FROM eligible GROUP BY LocationId, job_id
), scored AS (
 SELECT e.*, p.peer_count, p.peer_discount_rate, p.peer_void_rate,
  e.discount_rate / nullif(p.peer_discount_rate, 0) AS discount_vs_peers,
  e.tip_pct_discounted / nullif(e.tip_pct_regular, 0) AS tip_lift,
  e.void_rate / nullif(p.peer_void_rate, 0) AS void_vs_peers
 FROM eligible e INNER JOIN peers p ON p.LocationId = e.LocationId AND p.job_id = e.job_id
 WHERE p.peer_count >= 3
), flagged AS (
 SELECT *,
  coalesce(discount_vs_peers >= 2, false) AS flag_discount,
  coalesce(tip_lift >= 1.5 AND discounted_checks >= 10, false) AS flag_tip,
  coalesce(void_vs_peers >= 2 AND void_rate >= 0.02, false) AS flag_void
 FROM scored
), final AS (
 SELECT *,
  40 * cast(flag_discount AS INT) + 40 * cast(flag_tip AS INT) + 20 * cast(flag_void AS INT) AS risk_score
 FROM flagged
)
SELECT
 row_number() OVER (ORDER BY risk_score DESC, coalesce(discount_vs_peers, 0) * coalesce(tip_lift, 0) DESC, employee_id) AS review_rank,
 concat('EMP-', upper(substr(sha2(cast(employee_id AS STRING), 256), 1, 6))) AS employee_alias,
 employee_id, LocationId, location_name, job_id, checks, discounted_checks,
 round(100 * discount_rate, 1) AS discount_rate_pct, round(100 * peer_discount_rate, 1) AS peer_discount_rate_pct,
 round(discount_vs_peers, 2) AS discount_vs_peers,
 round(100 * tip_pct_discounted, 1) AS tip_pct_on_discounted, round(100 * tip_pct_regular, 1) AS tip_pct_on_regular,
 round(tip_lift, 2) AS tip_lift, round(100 * void_rate, 1) AS void_rate_pct, round(void_vs_peers, 2) AS void_vs_peers,
 peer_count, flag_discount, flag_tip, flag_void, risk_score,
 CASE WHEN flag_discount AND flag_tip THEN 'Review first'
      WHEN flag_discount OR flag_tip OR flag_void THEN 'Monitor' ELSE 'Normal' END AS review_priority,
 concat_ws('; ',
  CASE WHEN flag_discount THEN format_string('Discounts %.1fx more often than peers in the same restaurant and job', cast(discount_vs_peers AS DOUBLE)) END,
  CASE WHEN flag_tip THEN format_string('Tip %% is %.1fx higher on the checks they discount', cast(tip_lift AS DOUBLE)) END,
  CASE WHEN flag_void THEN format_string('Voids %.1fx more often than peers', cast(void_vs_peers AS DOUBLE)) END) AS review_reason
FROM final;

-- One-day funnel (Phase 3 proof of concept), available for every business date.
-- Daily peers = employees with 20+ checks in the same restaurant that day.
CREATE OR REFRESH MATERIALIZED VIEW gold_review_funnel_daily AS
WITH daily AS (
 SELECT business_date, employee_id, LocationId, count(*) AS checks,
  count_if(has_discount) AS discounted_checks, count_if(has_discount) / count(*) AS discount_rate,
  avg(CASE WHEN has_discount THEN tip_ratio END) AS tip_pct_discounted,
  avg(CASE WHEN NOT has_discount THEN tip_ratio END) AS tip_pct_regular
 FROM gold_check_actor GROUP BY business_date, employee_id, LocationId
), eligible AS (
 SELECT * FROM daily WHERE checks >= 20
), peers AS (
 SELECT business_date, LocationId, count(*) AS peer_count, percentile(discount_rate, 0.5) AS peer_discount_rate
 FROM eligible GROUP BY business_date, LocationId
), flagged AS (
 SELECT e.business_date,
  (p.peer_count >= 3 AND p.peer_discount_rate > 0 AND e.discount_rate >= 2 * p.peer_discount_rate) AS discount_outlier,
  (e.discounted_checks >= 3 AND e.tip_pct_regular > 0 AND e.tip_pct_discounted >= 1.5 * e.tip_pct_regular) AS tip_lift
 FROM eligible e INNER JOIN peers p ON p.business_date = e.business_date AND p.LocationId = e.LocationId
), checks AS (
 SELECT business_date, count(*) AS checks_with_payments FROM gold_check_actor GROUP BY business_date
)
SELECT c.business_date, c.checks_with_payments,
 count(f.business_date) AS eligible_employees,
 count_if(f.discount_outlier) AS discount_outliers,
 count_if(f.discount_outlier AND f.tip_lift) AS review_candidates
FROM checks c LEFT JOIN flagged f ON f.business_date = c.business_date
GROUP BY c.business_date, c.checks_with_payments;

-- Restaurant view: where to send auditors first.
CREATE OR REFRESH MATERIALIZED VIEW gold_location_risk AS
WITH chain AS (
 SELECT percentile(discounted_ticket_pct, 0.5) AS chain_discount_pct,
  percentile(empty_payment_pct_within_location, 0.5) AS chain_empty_payment_pct
 FROM gold_location_metrics
), people AS (
 SELECT LocationId, count_if(review_priority = 'Review first') AS employees_review_first,
  count_if(review_priority = 'Monitor') AS employees_monitor
 FROM gold_employee_risk GROUP BY LocationId
), flagged AS (
 SELECT l.LocationId, l.location_name, l.tickets, l.discounted_ticket_pct, c.chain_discount_pct,
  l.empty_payment_lists, l.empty_payment_pct_within_location, c.chain_empty_payment_pct,
  coalesce(p.employees_review_first, 0) AS employees_review_first, coalesce(p.employees_monitor, 0) AS employees_monitor,
  l.discounted_ticket_pct >= 1.5 * c.chain_discount_pct AS flag_high_discounts,
  l.empty_payment_pct_within_location >= greatest(3 * c.chain_empty_payment_pct, 1.0) AS flag_missing_payments,
  coalesce(p.employees_review_first, 0) > 0 AS flag_review_candidates
 FROM gold_location_metrics l CROSS JOIN chain c LEFT JOIN people p ON p.LocationId = l.LocationId
)
SELECT
 row_number() OVER (ORDER BY 35 * cast(flag_high_discounts AS INT) + 35 * cast(flag_missing_payments AS INT)
  + 30 * cast(flag_review_candidates AS INT) DESC, employees_review_first DESC, empty_payment_pct_within_location DESC, LocationId) AS review_rank,
 LocationId, location_name, tickets,
 round(discounted_ticket_pct, 1) AS discounted_ticket_pct, round(chain_discount_pct, 1) AS chain_discount_pct,
 empty_payment_lists, round(empty_payment_pct_within_location, 2) AS empty_payment_pct,
 round(chain_empty_payment_pct, 2) AS chain_empty_payment_pct,
 employees_review_first, employees_monitor,
 flag_high_discounts, flag_missing_payments, flag_review_candidates,
 35 * cast(flag_high_discounts AS INT) + 35 * cast(flag_missing_payments AS INT) + 30 * cast(flag_review_candidates AS INT) AS location_risk_score,
 concat_ws('; ',
  CASE WHEN flag_high_discounts THEN format_string('Discount rate %.1f%% vs chain median %.1f%%', cast(discounted_ticket_pct AS DOUBLE), cast(chain_discount_pct AS DOUBLE)) END,
  CASE WHEN flag_missing_payments THEN format_string('%.1f%% of checks have no payment recorded vs chain median %.2f%%', cast(empty_payment_pct_within_location AS DOUBLE), cast(chain_empty_payment_pct AS DOUBLE)) END,
  CASE WHEN flag_review_candidates THEN format_string('%d employee(s) marked Review first', cast(employees_review_first AS BIGINT)) END) AS review_reason
FROM flagged;
