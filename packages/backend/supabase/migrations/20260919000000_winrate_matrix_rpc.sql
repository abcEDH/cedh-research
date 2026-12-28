-- Migration: Winrate Matrix RPC
-- Required by: Frontend /winrates matrix page (#150)
-- Parent issue: #146. See #147 for the full spec.
--
-- Adds a shared Wilson 95% score-interval helper (reused by #148's threat /
-- survivability RPC so the CI math isn't duplicated), and get_winrate_matrix,
-- a single-round-trip top-N pairwise matchup matrix RPC.

-- ============================================================================
-- PART 1: Shared Wilson score interval helper
-- ============================================================================

-- Wilson 95% confidence interval for a binomial proportion. Shared helper so
-- #148 (threat + survivability RPC) does not need to re-derive the formula.
-- Reference check: successes=50, trials=100 -> (~0.4038, ~0.5962).
CREATE OR REPLACE FUNCTION wilson_score_interval(
    p_successes BIGINT,
    p_trials BIGINT,
    p_z NUMERIC DEFAULT 1.9599639845400545 -- z for a two-sided 95% interval
)
RETURNS TABLE (ci_low NUMERIC, ci_high NUMERIC) AS $$
DECLARE
    v_phat NUMERIC;
    v_denom NUMERIC;
    v_center NUMERIC;
    v_adj NUMERIC;
BEGIN
    IF p_trials IS NULL OR p_trials <= 0 OR p_successes IS NULL THEN
        RETURN QUERY SELECT NULL::NUMERIC, NULL::NUMERIC;
        RETURN;
    END IF;

    v_phat := p_successes::NUMERIC / p_trials;
    v_denom := 1 + (p_z ^ 2) / p_trials;
    v_center := v_phat + (p_z ^ 2) / (2 * p_trials);
    v_adj := p_z * sqrt((v_phat * (1 - v_phat) + (p_z ^ 2) / (4 * p_trials)) / p_trials);

    RETURN QUERY SELECT
        GREATEST(0::NUMERIC, (v_center - v_adj) / v_denom),
        LEAST(1::NUMERIC, (v_center + v_adj) / v_denom);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

GRANT EXECUTE ON FUNCTION wilson_score_interval(BIGINT, BIGINT, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION wilson_score_interval(BIGINT, BIGINT, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION wilson_score_interval(BIGINT, BIGINT, NUMERIC) TO service_role;

-- ============================================================================
-- PART 2: Top-N pairwise matchup matrix RPC
-- ============================================================================

-- Flat top-N x top-N pairwise matchup matrix, plus one OVERALL row per deck
-- (deck_b_commander_id IS NULL), for the /winrates matrix page. Top-N is by
-- metashare (games_played) within days_back, computed once so both the
-- matrix cells and the OVERALL rows agree on "who's in the matrix".
CREATE OR REPLACE FUNCTION get_winrate_matrix(
    p_top_n INT DEFAULT 30,
    p_days_back INT DEFAULT 180
)
RETURNS TABLE (
    deck_a_commander_id UUID,
    deck_a_commander_name TEXT,
    deck_b_commander_id UUID,
    deck_b_commander_name TEXT,
    games_played BIGINT,
    wins BIGINT,
    losses BIGINT,
    draws BIGINT,
    point_winrate NUMERIC,
    ci_low NUMERIC,
    ci_high NUMERIC
) AS $$
BEGIN
    RETURN QUERY
    WITH window_games AS (
        SELECT
            gp.id,
            gp.game_id,
            gp.result,
            te.commander_id
        FROM game_participants gp
        JOIN tournament_entries te ON gp.entry_id = te.id
        JOIN games g ON gp.game_id = g.id
        JOIN tournaments t ON g.tournament_id = t.id
        WHERE gp.result != 'bye'
          AND te.commander_id IS NOT NULL
          AND t.start_date >= NOW() - (p_days_back || ' days')::INTERVAL
    ),
    metashare AS (
        SELECT commander_id, COUNT(*) AS commander_games
        FROM window_games
        GROUP BY commander_id
        ORDER BY COUNT(*) DESC
        LIMIT p_top_n
    ),
    pairwise AS (
        SELECT
            wg.commander_id AS deck_a_id,
            opp.commander_id AS deck_b_id,
            COUNT(*) AS games_played,
            COUNT(*) FILTER (WHERE wg.result = 'win') AS wins,
            COUNT(*) FILTER (WHERE wg.result = 'loss') AS losses,
            COUNT(*) FILTER (WHERE wg.result = 'draw') AS draws
        FROM window_games wg
        JOIN window_games opp ON opp.game_id = wg.game_id AND opp.id != wg.id
        WHERE wg.commander_id IN (SELECT commander_id FROM metashare)
          AND opp.commander_id IN (SELECT commander_id FROM metashare)
        GROUP BY wg.commander_id, opp.commander_id
    ),
    overall AS (
        SELECT
            wg.commander_id AS deck_a_id,
            NULL::UUID AS deck_b_id,
            COUNT(*) AS games_played,
            COUNT(*) FILTER (WHERE wg.result = 'win') AS wins,
            COUNT(*) FILTER (WHERE wg.result = 'loss') AS losses,
            COUNT(*) FILTER (WHERE wg.result = 'draw') AS draws
        FROM window_games wg
        WHERE wg.commander_id IN (SELECT commander_id FROM metashare)
        GROUP BY wg.commander_id
    ),
    combined AS (
        SELECT * FROM pairwise
        UNION ALL
        SELECT * FROM overall
    ),
    scored AS (
        SELECT
            c.*,
            (c.deck_b_id IS NOT NULL AND c.deck_b_id = c.deck_a_id) AS is_mirror,
            CASE
                WHEN c.deck_b_id IS NOT NULL AND c.deck_b_id = c.deck_a_id
                    THEN FLOOR(c.games_played / 2.0)::BIGINT
                ELSE c.wins
            END AS ci_successes
        FROM combined c
    )
    SELECT
        s.deck_a_id,
        ca.name,
        s.deck_b_id,
        cb.name,
        s.games_played,
        s.wins,
        s.losses,
        s.draws,
        CASE
            WHEN s.is_mirror THEN 0.5::NUMERIC
            ELSE ROUND(s.wins::NUMERIC / NULLIF(s.games_played, 0), 4)
        END AS point_winrate,
        wci.ci_low,
        wci.ci_high
    FROM scored s
    JOIN commanders ca ON ca.id = s.deck_a_id
    LEFT JOIN commanders cb ON cb.id = s.deck_b_id
    CROSS JOIN LATERAL wilson_score_interval(s.ci_successes, s.games_played) wci
    ORDER BY s.deck_a_id, (s.deck_b_id IS NULL) DESC, s.games_played DESC;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO service_role;
