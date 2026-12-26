BEGIN;
CREATE SCHEMA IF NOT EXISTS bi;

CREATE OR REPLACE VIEW bi.mart_monthly_metrics AS
-- 1. Показатели магазина. Одна строка на месяц.
-- Покупателем считаем любого пользователя с purchase в этом месяце.
WITH monthly_metrics AS (
    SELECT
        DATE_TRUNC('month', event_time AT TIME ZONE 'UTC')::date AS month,
        COUNT(DISTINCT user_id) AS mau,
        COUNT(DISTINCT user_id) FILTER (WHERE event_type = 'purchase') AS paying_users,
        COALESCE(SUM(price) FILTER (WHERE event_type = 'purchase'), 0) AS gmv,
        COALESCE(SUM(price) FILTER (
            WHERE event_type = 'purchase'
              AND category_code = 'computers.components.videocards'
        ), 0) AS gpu_gmv
    FROM raw_events
    WHERE event_time >= TIMESTAMPTZ '2020-10-01 00:00:00+00'
      AND event_time <  TIMESTAMPTZ '2021-03-01 00:00:00+00'
    GROUP BY 1
)
SELECT
    month, mau, paying_users, gmv,
    ROUND(100.0 * paying_users / NULLIF(mau, 0), 2) AS cr_to_purchase,
    ROUND(gmv / NULLIF(mau, 0), 2) AS arpu,
    ROUND(gmv / NULLIF(paying_users, 0), 2) AS arppu,
    ROUND((gmv / NULLIF(LAG(gmv) OVER (ORDER BY month), 0) - 1) * 100, 2) AS gmv_mom,
    ROUND(gmv / ((month + INTERVAL '1 month')::date - month), 2) AS gmv_per_day,
    gpu_gmv,
    gmv - gpu_gmv AS gmv_excl_gpu,
    ROUND(100.0 * gpu_gmv / NULLIF(gmv, 0), 2) AS gpu_share_pct
FROM monthly_metrics
ORDER BY month;

-- 2. Уникальные пользователи со строгим порядком view < cart < purchase за месяц.
-- Товары и сессии могут меняться. Февраль включён для сопоставимости с GMV.
CREATE OR REPLACE VIEW bi.mart_monthly_funnel AS
WITH user_steps AS (
    SELECT
        DATE_TRUNC('month', event_time AT TIME ZONE 'UTC')::date AS month,
        user_id,
        MIN(CASE WHEN event_type = 'view' THEN event_time END) OVER w AS view_ts,
        CASE WHEN event_type = 'cart' THEN event_time END AS cart_ts,
        MAX(CASE WHEN event_type = 'purchase' THEN event_time END) OVER w AS last_purchase_ts
    FROM raw_events
    WHERE event_time >= TIMESTAMPTZ '2020-10-01 00:00:00+00'
      AND event_time <  TIMESTAMPTZ '2021-03-01 00:00:00+00'
    WINDOW w AS (
        PARTITION BY user_id, DATE_TRUNC('month', event_time AT TIME ZONE 'UTC')
    )
),
counts AS (
    SELECT
        month,
        COUNT(DISTINCT user_id) AS total_users,
        COUNT(DISTINCT user_id) FILTER (WHERE view_ts IS NOT NULL) AS view_users,
        COUNT(DISTINCT user_id) FILTER (WHERE cart_ts > view_ts) AS cart_users,
        COUNT(DISTINCT user_id) FILTER (
            WHERE cart_ts > view_ts AND last_purchase_ts > cart_ts
        ) AS purchase_users
    FROM user_steps
    GROUP BY month
)
SELECT
    month, total_users, view_users, cart_users, purchase_users,
    ROUND(100.0 * cart_users / NULLIF(view_users, 0), 2) AS view_to_cart_cr,
    ROUND(100.0 * purchase_users / NULLIF(cart_users, 0), 2) AS cart_to_purchase_cr,
    ROUND(100.0 * purchase_users / NULLIF(view_users, 0), 2) AS view_to_purchase_cr,
    view_users - cart_users AS lost_after_view,
    cart_users - purchase_users AS lost_after_cart
FROM counts
ORDER BY month;

-- 3. Когорты по месяцу первого события в доступной истории.
CREATE OR REPLACE VIEW bi.mart_retention AS
-- Какая доля пользователей возвращается через 1, 2 и 3 календарных месяца?
-- Когорта определяется по первому событию за всю историю в dim_users.
-- Активность в любом месяце учитывается независимо от предыдущих месяцев.

WITH activity AS (
    SELECT
        DATE_TRUNC('month', u.first_seen AT TIME ZONE 'UTC')::date AS cohort_month,
        DATE_TRUNC('month', e.event_time AT TIME ZONE 'UTC')::date AS activity_month,
        COUNT(DISTINCT e.user_id) AS active_users
    FROM dim_users u
    JOIN raw_events e ON e.user_id = u.user_id
    WHERE u.first_seen >= TIMESTAMPTZ '2020-10-01 00:00:00+00'
      AND u.first_seen <  TIMESTAMPTZ '2021-02-01 00:00:00+00'
      AND e.event_type IN ('view', 'cart', 'purchase')
    GROUP BY 1, 2
),
retention AS (
    SELECT
        c.cohort_month,
        c.active_users AS cohort_size,
        g.month_num,
        ROUND(100.0 * COALESCE(a.active_users, 0) / c.active_users, 2) AS retention_pct
    FROM activity c
    CROSS JOIN GENERATE_SERIES(0, 3) AS g(month_num)
    LEFT JOIN activity a
        ON a.cohort_month = c.cohort_month
       AND a.activity_month = c.cohort_month + g.month_num * INTERVAL '1 month'
    -- Размер когорты равен числу активных пользователей в M0.
    WHERE c.activity_month = c.cohort_month
      AND c.cohort_month + g.month_num * INTERVAL '1 month' < DATE '2021-03-01'
)
SELECT
    cohort_month,
    cohort_size,
    MAX(retention_pct) FILTER (WHERE month_num = 0) AS m0,
    MAX(retention_pct) FILTER (WHERE month_num = 1) AS m1,
    MAX(retention_pct) FILTER (WHERE month_num = 2) AS m2,
    MAX(retention_pct) FILTER (WHERE month_num = 3) AS m3
FROM retention
GROUP BY cohort_month, cohort_size
ORDER BY cohort_month;

-- 4. Месяц и категория. В исходных данных у всех 15 категорий есть события во всех 5 месяцах.
CREATE OR REPLACE VIEW bi.mart_monthly_categories AS

WITH monthly_metrics AS (
    SELECT
        DATE_TRUNC('month', e.event_time AT TIME ZONE 'UTC')::date AS month,
        COALESCE(dp.category_l1, 'unknown') AS category_l1,
        COUNT(DISTINCT e.user_id) AS mau,
        COUNT(DISTINCT e.user_id) FILTER (
            WHERE e.event_type = 'purchase'
        ) AS paying_users,
        COALESCE(SUM(e.price) FILTER (
            WHERE e.event_type = 'purchase'
        ), 0) AS gmv
    FROM raw_events e
    LEFT JOIN dim_products dp ON e.product_id = dp.product_id
    WHERE e.event_time >= TIMESTAMPTZ '2020-10-01 00:00:00+00'
      AND e.event_time < TIMESTAMPTZ '2021-03-01 00:00:00+00'
    GROUP BY 1, 2
)

SELECT
    month,
    category_l1,
    mau,
    paying_users,
    gmv,
    ROUND(paying_users * 100.0 / mau, 2) AS cr_to_purchase,
    ROUND(gmv / mau, 2) AS arpu,
    ROUND(gmv / NULLIF(paying_users, 0), 2) AS arppu,

    -- Доля категории в GMV магазина за месяц
    ROUND(gmv * 100.0 / NULLIF(
        SUM(gmv) OVER (PARTITION BY month), 0
    ), 2) AS gmv_share,

    -- Абсолютный прирост GMV
    gmv - LAG(gmv) OVER (
        PARTITION BY category_l1 ORDER BY month
    ) AS gmv_growth_abs,

    -- Относительный прирост GMV
    ROUND((gmv / NULLIF(LAG(gmv) OVER (
        PARTITION BY category_l1 ORDER BY month
    ), 0) - 1) * 100, 2) AS gmv_growth_pct

FROM monthly_metrics
ORDER BY month, gmv_growth_abs DESC NULLS LAST, gmv DESC;

-- 5. Месяц и подкатегория computers. Доля рассчитана от GMV всего магазина.
CREATE OR REPLACE VIEW bi.mart_computers_metrics AS
WITH monthly_metrics AS (
    SELECT
        DATE_TRUNC('month', e.event_time AT TIME ZONE 'UTC')::date AS month,
        dp.category_l1,
        dp.category_code,
        COUNT(*) FILTER (WHERE e.event_type = 'purchase') AS purchase_events,
        AVG(e.price) FILTER (WHERE e.event_type = 'purchase') AS avg_price,
        COALESCE(SUM(e.price) FILTER (WHERE e.event_type = 'purchase'), 0) AS gmv
    FROM raw_events e
    LEFT JOIN dim_products dp ON e.product_id = dp.product_id
    WHERE e.event_time >= TIMESTAMPTZ '2020-10-01 00:00:00+00'
      AND e.event_time <  TIMESTAMPTZ '2021-03-01 00:00:00+00'
    GROUP BY 1, 2, 3
),
-- Считаем GMV всего магазина до фильтра по computers
monthly_comparison AS (
    SELECT
        *,
        SUM(gmv) OVER (PARTITION BY month) AS store_gmv,
        LAG(gmv) OVER (PARTITION BY category_code ORDER BY month) AS prev_gmv
    FROM monthly_metrics
)
SELECT
    month,
    category_code,
    purchase_events,
    ROUND(avg_price, 2) AS avg_price,
    gmv,
    ROUND(gmv * 100.0 / NULLIF(store_gmv, 0), 2) AS gmv_share,
    gmv - prev_gmv AS gmv_growth_abs,
    ROUND((gmv / NULLIF(prev_gmv, 0) - 1) * 100, 2) AS gmv_growth_pct
FROM monthly_comparison
WHERE category_l1 = 'computers'
ORDER BY month, gmv_growth_abs DESC NULLS LAST, gmv DESC;

COMMIT;
