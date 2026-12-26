-- ============================================================
-- 02_data_quality.sql
-- Аудит качества данных интернет-магазина электроники
-- Источник данных — raw_events (885 129 событий)
-- ============================================================


-- ============================================================
-- 1. Проверка полных дубликатов событий
-- ============================================================

-- Оцениваем количество повторяющихся записей и их возможное
-- влияние на продуктовые метрики. Доли считаем от всех событий.

WITH duplicates AS (
    SELECT
        event_type,
        COUNT(*) AS count_rows,
        COUNT(*) - 1 AS extra_rows
    FROM raw_events
    GROUP BY
        event_time,
        event_type,
        product_id,
        category_id,
        category_code,
        brand,
        price,
        user_id,
        user_session
    HAVING COUNT(*) > 1
)
SELECT
    COALESCE(event_type, 'total') AS event_type,
    COUNT(*) AS duplicated_groups,
    SUM(count_rows) AS count_rows,
    SUM(extra_rows) AS count_extra_rows,
    MAX(count_rows) AS max_count_rows,
    ROUND(
        SUM(extra_rows) * 100.0 / (SELECT COUNT(*) FROM raw_events),
        4
    ) AS pct_extra_rows
FROM duplicates
GROUP BY ROLLUP(event_type)
ORDER BY GROUPING(event_type), duplicated_groups DESC;

/*
Результат
    В 629 группах полных дубликатов обнаружено 1 284 записи.
    Если оставить по одной записи в группе, будет исключено
    655 строк (0,0740% исходных данных).

    Распределение повторов по типам событий
    - view     — 649
    - cart     — 3
    - purchase — 3

Решение
    Все витрины используют исходный журнал. В нём нет уникального
    идентификатора события, поэтому причину совпадений установить нельзя.
    Повторные строки purchase входят в GMV. На число уникальных
    пользователей и прохождение этапов воронки полные повторы не влияют.
*/


-- ============================================================
-- 2. Анализ пропусков идентификаторов сессий
-- ============================================================

-- Оцениваем полноту данных для построения сессионной воронки.
-- Долю пропусков считаем внутри каждого типа событий.

SELECT
    event_type,
    COUNT(*) AS total_events,
    COUNT(*) FILTER (WHERE user_session IS NULL) AS missing_sessions,
    ROUND(
        COUNT(*) FILTER (WHERE user_session IS NULL) * 100.0 / COUNT(*),
        4
    ) AS pct_missing_sessions,
    COUNT(DISTINCT user_id) FILTER (WHERE user_session IS NULL) AS affected_users
FROM raw_events
GROUP BY event_type
ORDER BY event_type DESC;

/*
Результат
    Обнаружено 165 событий без идентификатора сессии
    (0,0186% исходных данных).

    Распределение пропусков по типам событий
    - view     — 159
    - cart     — 6
    - purchase — 0

Решение
    Учитывать эти события в пользовательских метриках.
    Для анализа сессий использовать записи с заполненным user_session.
*/


-- ============================================================
-- 3. Проверка уникальности идентификаторов сессий
-- ============================================================

-- Проверяем, встречается ли один user_session у разных пользователей.

WITH sessions AS (
    SELECT
        user_session,
        COUNT(DISTINCT user_id) AS count_users
    FROM raw_events
    WHERE user_session IS NOT NULL
    GROUP BY user_session
)
SELECT
    COUNT(*) AS total_sessions,
    COUNT(*) FILTER (WHERE count_users > 1) AS multi_user_sessions,
    ROUND(
        COUNT(*) FILTER (WHERE count_users > 1) * 100.0 / COUNT(*),
        4
    ) AS pct_multi_user_sessions,
    MAX(count_users) AS max_users_per_session
FROM sessions;


-- Оцениваем изменение количества сессий при использовании
-- составного ключа (user_id, user_session).

SELECT
    COUNT(DISTINCT user_session) AS unique_sessions,
    COUNT(DISTINCT (user_id, user_session)) AS unique_combos,
    COUNT(DISTINCT (user_id, user_session))
        - COUNT(DISTINCT user_session) AS difference
FROM raw_events
WHERE user_session IS NOT NULL;

/*
Результат
    Из 490 398 уникальных идентификаторов сессий 214 (0,0436%)
    связаны с несколькими пользователями. Максимум — 12 пользователей
    на один идентификатор сессии.

    Составной ключ увеличивает количество выделенных сессий
    до 490 633 (+235).

Решение
    Для расчёта сессионных метрик использовать составной ключ
    (user_id, user_session), чтобы избежать объединения действий
    разных пользователей при построении воронки.
*/


-- ============================================================
-- 4. Анализ цен и выбросов
-- ============================================================

-- Сравниваем распределение цен по типам событий.
-- Отдельно проверяем нулевые, отрицательные и пропущенные значения.

SELECT
    event_type,
    COUNT(*) AS total_events,
    ROUND(MIN(price), 2) AS min_price,
    ROUND(MAX(price), 2) AS max_price,
    ROUND(AVG(price), 2) AS avg_price,
    ROUND(
        (PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY price))::NUMERIC,
        2
    ) AS median_price,
    ROUND(
        (PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY price))::NUMERIC,
        2
    ) AS p95_price,
    ROUND(
        (PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY price))::NUMERIC,
        2
    ) AS p99_price,
    COUNT(*) FILTER (WHERE price = 0) AS zero_prices,
    COUNT(*) FILTER (WHERE price < 0) AS negative_prices,
    COUNT(*) FILTER (WHERE price IS NULL) AS missing_prices
FROM raw_events
GROUP BY event_type;

/*
Результат
    Пропуски, нулевые и отрицательные цены отсутствуют.

    Для всех типов событий наблюдается правосторонняя асимметрия
    распределения цен. Среднее превышает медиану в 1,92–2,25 раза.

    Медианная цена купленных товаров на 22,3% ниже медианной цены
    товаров, добавленных в корзину.

    Максимальная цена среди просмотров составляет 64 771,06
    при 99-м перцентиле 897,79.

Решение
    Сохранить исходные значения цен. Оснований для автоматического
    исключения выбросов недостаточно. Для характеристики типичной
    цены в событиях использовать медиану.

Продуктовая гипотеза
    Конверсия из корзины в покупку снижается с увеличением
    стоимости товара. Гипотеза требует дополнительной проверки.
*/


-- ============================================================
-- 5. Анализ продолжительности сессий
-- ============================================================

-- Измеряем интервал между первым и последним событием в минутах.
-- Округляем только итоговые показатели.

WITH session_time AS (
    SELECT
        user_id,
        user_session,
        MIN(event_time) AS session_start,
        MAX(event_time) AS session_end,
        EXTRACT(EPOCH FROM MAX(event_time) - MIN(event_time)) / 60 AS duration_minutes,
        COUNT(*) AS events_count
    FROM raw_events
    WHERE user_session IS NOT NULL
    GROUP BY user_id, user_session
)
SELECT
    COUNT(*) AS total_sessions,
    ROUND(MIN(duration_minutes), 2) AS min_duration,
    ROUND(MAX(duration_minutes), 2) AS max_duration,
    ROUND(AVG(duration_minutes), 2) AS avg_duration,
    ROUND(
        (PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY duration_minutes))::NUMERIC,
        2
    ) AS median_duration,
    ROUND(
        (PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY duration_minutes))::NUMERIC,
        2
    ) AS p95_duration,
    ROUND(
        (PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY duration_minutes))::NUMERIC,
        2
    ) AS p99_duration,
    COUNT(*) FILTER (WHERE duration_minutes > 1440) AS sessions_over_24h,
    COUNT(*) FILTER (WHERE events_count = 1) AS single_event_sessions,
    ROUND(
        COUNT(*) FILTER (WHERE events_count = 1) * 100.0 / COUNT(*),
        2
    ) AS pct_single_event_sessions
FROM session_time;
