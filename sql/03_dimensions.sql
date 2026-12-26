BEGIN;

CREATE TABLE dim_products (
    product_id BIGINT PRIMARY KEY,
    category_id BIGINT,
    category_code TEXT,
    category_l1 TEXT,
    category_l2 TEXT,
    category_l3 TEXT,
    category_l4 TEXT,
    brand TEXT
);

INSERT INTO dim_products (
    product_id,
    category_id,
    category_code,
    category_l1,
    category_l2,
    category_l3,
    category_l4,
    brand
)
SELECT DISTINCT
    product_id,
    category_id,
    NULLIF(category_code, '') AS category_code,
    NULLIF(SPLIT_PART(category_code, '.', 1), '') AS category_l1,
    NULLIF(SPLIT_PART(category_code, '.', 2), '') AS category_l2,
    NULLIF(SPLIT_PART(category_code, '.', 3), '') AS category_l3,
    NULLIF(SPLIT_PART(category_code, '.', 4), '') AS category_l4,
    NULLIF(brand, '') AS brand
FROM raw_events;

-- Дата первого события по всей истории, включая неполный сентябрь.
CREATE TABLE dim_users (
    user_id BIGINT PRIMARY KEY,
    first_seen TIMESTAMPTZ
);

INSERT INTO dim_users (user_id, first_seen)
SELECT user_id, MIN(event_time)
FROM raw_events
GROUP BY user_id;

COMMIT;
