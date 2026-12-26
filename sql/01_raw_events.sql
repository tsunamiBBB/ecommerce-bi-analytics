CREATE TABLE raw_events (
    event_time TIMESTAMPTZ,
    event_type TEXT,
    product_id BIGINT,
    category_id BIGINT,
    category_code TEXT,
    brand TEXT,
    price NUMERIC(10,2),
    user_id BIGINT,
    user_session TEXT
);
