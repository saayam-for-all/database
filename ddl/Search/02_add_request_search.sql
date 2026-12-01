-- Request search.
-- Prerequisite: run 01_enable_fuzzy_search.sql.
-- Set search_path to the target schema before running.

-- Request-local full-text vector.
ALTER TABLE request
ADD COLUMN IF NOT EXISTS search_vector tsvector
GENERATED ALWAYS AS (
    setweight(to_tsvector('english', coalesce(req_subj, '')), 'A') ||
    setweight(to_tsvector('english', coalesce(req_desc, '')), 'B') ||
    setweight(to_tsvector('english', coalesce(req_loc, '')), 'C')
) STORED;

-- Request indexes.
CREATE INDEX IF NOT EXISTS idx_request_search_vector
ON request USING GIN (search_vector);

CREATE INDEX IF NOT EXISTS idx_request_subj_trgm
ON request USING GIN (req_subj gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_request_desc_trgm
ON request USING GIN (req_desc gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_request_loc_trgm
ON request USING GIN (req_loc gin_trgm_ops);

-- Category lookup by request search.
CREATE INDEX IF NOT EXISTS idx_request_cat_id
ON request (req_cat_id);

-- Category indexes. cat_name is a string key (e.g. FOOD_ASSISTANCE), so it is
-- matched with underscores replaced by spaces; the FTS index uses that same expression.
DROP INDEX IF EXISTS idx_help_categories_name_fts;
CREATE INDEX IF NOT EXISTS idx_help_categories_name_fts
ON help_categories
USING GIN (to_tsvector('english', replace(coalesce(cat_name, ''), '_', ' ')));

CREATE INDEX IF NOT EXISTS idx_help_categories_name_trgm
ON help_categories USING GIN (cat_name gin_trgm_ops);

-- Request search entry point.
-- Matching categories are resolved first (help_categories is small). Requests are
-- then matched with one index-backed branch per predicate (UNION):
--   search_vector @@ query, req_subj/req_desc/req_loc % query,
--   query <% req_subj/req_desc, req_cat_id = ANY(matching categories).
-- pg_trgm.word_similarity_threshold = 0.45 keeps the original word-match cutoff.
CREATE OR REPLACE FUNCTION search_requests(
    query_text TEXT,
    limit_results INT DEFAULT 20,
    requester_user_id VARCHAR(255) DEFAULT NULL,
    requester_access_level SMALLINT DEFAULT NULL,
    allowed_request_owner_ids VARCHAR(255)[] DEFAULT NULL
)
RETURNS TABLE (
    req_id VARCHAR(255),
    req_cat_id VARCHAR(50),
    cat_name VARCHAR(100),
    req_subj VARCHAR(125),
    req_desc VARCHAR(255),
    req_loc VARCHAR(125),
    req_status_id INT,
    req_priority_id INT,
    submission_date TIMESTAMP,
    relevance_score REAL
)
LANGUAGE plpgsql
SET search_path FROM CURRENT
SET pg_trgm.word_similarity_threshold = 0.45
AS $$
DECLARE
    ts_query tsquery;
    matching_cat_ids VARCHAR(50)[];
BEGIN
    IF query_text IS NULL OR btrim(query_text) = '' THEN
        RETURN;
    END IF;

    ts_query := plainto_tsquery('english', query_text);

    SELECT coalesce(array_agg(hc.cat_id), '{}')
    INTO matching_cat_ids
    FROM help_categories hc
    WHERE to_tsvector('english', replace(coalesce(hc.cat_name, ''), '_', ' ')) @@ ts_query
       OR replace(coalesce(hc.cat_name, ''), '_', ' ') % query_text
       OR query_text <% replace(coalesce(hc.cat_name, ''), '_', ' ');

    RETURN QUERY
    WITH matched AS (
        -- One branch per index; a single OR across these makes the planner fall
        -- back to a sequential scan.
        SELECT r.req_id FROM request r WHERE r.search_vector @@ ts_query
        UNION
        SELECT r.req_id FROM request r WHERE r.req_subj % query_text
        UNION
        SELECT r.req_id FROM request r WHERE r.req_desc % query_text
        UNION
        SELECT r.req_id FROM request r WHERE r.req_loc % query_text
        UNION
        SELECT r.req_id FROM request r WHERE query_text <% r.req_subj
        UNION
        SELECT r.req_id FROM request r WHERE query_text <% r.req_desc
        UNION
        SELECT r.req_id FROM request r WHERE r.req_cat_id = ANY(matching_cat_ids)
    ),
    candidates AS (
        SELECT r.*
        FROM matched m
        JOIN request r
          ON r.req_id = m.req_id
        WHERE
            coalesce(requester_access_level, 0) >= 4
            OR (
                requester_user_id IS NOT NULL
                AND r.req_user_id = requester_user_id
            )
            OR (
                allowed_request_owner_ids IS NOT NULL
                AND r.req_user_id = ANY(allowed_request_owner_ids)
            )
    ),
    ranked AS (
        SELECT
            c.req_id,
            c.req_cat_id,
            hc.cat_name,
            c.req_subj,
            c.req_desc,
            c.req_loc,
            c.req_status_id,
            c.req_priority_id,
            c.submission_date,
            ts_rank_cd(
                setweight(
                    to_tsvector('english', replace(coalesce(hc.cat_name, ''), '_', ' ')),
                    'A'
                ) ||
                c.search_vector,
                ts_query
            ) AS fts_score,
            GREATEST(
                similarity(replace(coalesce(hc.cat_name, ''), '_', ' '), query_text),
                word_similarity(query_text, replace(coalesce(hc.cat_name, ''), '_', ' ')),
                similarity(coalesce(c.req_subj, ''), query_text),
                word_similarity(query_text, coalesce(c.req_subj, '')),
                similarity(coalesce(c.req_desc, ''), query_text),
                word_similarity(query_text, coalesce(c.req_desc, '')),
                similarity(coalesce(c.req_loc, ''), query_text)
            ) AS fuzzy_score
        FROM candidates c
        JOIN help_categories hc
          ON hc.cat_id = c.req_cat_id
    )
    SELECT
        ranked.req_id,
        ranked.req_cat_id,
        ranked.cat_name,
        ranked.req_subj,
        ranked.req_desc,
        ranked.req_loc,
        ranked.req_status_id,
        ranked.req_priority_id,
        ranked.submission_date,
        (ranked.fts_score * 0.70 + ranked.fuzzy_score * 0.30)::REAL AS relevance_score
    FROM ranked
    ORDER BY relevance_score DESC, submission_date DESC NULLS LAST
    LIMIT GREATEST(limit_results, 1);
END;
$$;

-- Example usage:
-- SELECT * FROM search_requests('emergency medical');
