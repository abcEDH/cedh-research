-- Migration: Winrate Matrix and Pod Metrics Functions
-- Part of #146 (winrates explorer). Implements #147 (get_winrate_matrix) and
-- #148 (get_pod_metrics).
--
-- Data note: `commander_matchups` (see 20260110000001_initial_schema.sql) is never
-- populated by the ingestion pipeline (no INSERT into it anywhere in
-- packages/backend/src) and `pod_composition` (see
-- 20260110190000_add_pod_tracking_views.sql) has no commander_id column to join
-- on. The existing `get_commander_matchups` RPC (20260121200000_...) therefore
-- computes matchups live from `game_participants` + `tournament_entries` +
-- `games` + `tournaments` instead of reading those objects. This migration
-- follows the same live-computation convention so the new RPCs return real
-- data rather than querying an empty table.
--
-- Placement note: `game_participants.result` is one of
-- ('win', 'loss', 'draw', 'bye') — there is no recorded 1st/2nd/3rd/4th finish
-- order for a pod. "Survivability" (P(top-2 finish)) is therefore approximated
-- as "did not outright lose" (result IN ('win', 'draw')), which is the closest
-- available proxy given the schema. This is called out again below and in the
-- PR description.

-- ============================================================================
-- PART 1: Shared statistics helpers (Wilson CI + significance + windowed totals)
-- ============================================================================

-- Wilson score interval lower bound for a binomial proportion.
-- p_z defaults to 1.959964 (~1.96), the z-score for a 95% confidence level.
-- Returns NULL when there are no trials.
CREATE OR REPLACE FUNCTION wilson_ci_lower(
    p_successes BIGINT,
    p_trials BIGINT,
    p_z NUMERIC DEFAULT 1.959964
) RETURNS NUMERIC
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_trials IS NULL OR p_trials <= 0 THEN NULL
        ELSE ROUND(
            (
                (p_successes::NUMERIC / p_trials::NUMERIC) + (p_z * p_z) / (2 * p_trials::NUMERIC)
                - p_z * SQRT(
                    ((p_successes::NUMERIC / p_trials::NUMERIC) * (1 - (p_successes::NUMERIC / p_trials::NUMERIC)) / p_trials::NUMERIC)
                    + (p_z * p_z) / (4 * p_trials::NUMERIC * p_trials::NUMERIC)
                )
            ) / (1 + (p_z * p_z) / p_trials::NUMERIC),
            4
        )
    END;
$$;

-- Wilson score interval upper bound. See wilson_ci_lower() for parameters.
CREATE OR REPLACE FUNCTION wilson_ci_upper(
    p_successes BIGINT,
    p_trials BIGINT,
    p_z NUMERIC DEFAULT 1.959964
) RETURNS NUMERIC
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_trials IS NULL OR p_trials <= 0 THEN NULL
        ELSE ROUND(
            (
                (p_successes::NUMERIC / p_trials::NUMERIC) + (p_z * p_z) / (2 * p_trials::NUMERIC)
                + p_z * SQRT(
                    ((p_successes::NUMERIC / p_trials::NUMERIC) * (1 - (p_successes::NUMERIC / p_trials::NUMERIC)) / p_trials::NUMERIC)
                    + (p_z * p_z) / (4 * p_trials::NUMERIC * p_trials::NUMERIC)
                )
            ) / (1 + (p_z * p_z) / p_trials::NUMERIC),
            4
        )
    END;
$$;

-- Statistical significance heuristic for a rate vs. an expected baseline.
-- Mirrors the tiered convention already used by get_commander_matchups
-- (20260121200000_topdeck_handle_and_matchup_enhancements.sql) so all
-- matchup/pod RPCs agree on what counts as "significant":
--   >= 30 trials  : always significant (Law of Large Numbers)
--   20-29 trials  : significant if the rate deviates > 10% from expected
--   10-19 trials  : significant only for extreme outliers (deviation > 15%)
--   < 10 trials   : never significant (insufficient data)
CREATE OR REPLACE FUNCTION is_statistically_significant_rate(
    p_successes BIGINT,
    p_trials BIGINT,
    p_expected_rate NUMERIC DEFAULT 0.25
) RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_trials IS NULL OR p_trials <= 0 THEN FALSE
        WHEN p_trials >= 30 THEN TRUE
        WHEN p_trials >= 20 AND ABS((p_successes::NUMERIC / p_trials) - p_expected_rate) > 0.10 THEN TRUE
        WHEN p_trials >= 10 AND ABS((p_successes::NUMERIC / p_trials) - p_expected_rate) > 0.15 THEN TRUE
        ELSE FALSE
    END;
$$;

-- Per-commander pod totals within a trailing window, excluding byes and
-- incomplete games. Shared by both get_winrate_matrix (OVERALL rows) and
-- get_pod_metrics (threat/survivability), and underlies the top-N-by-metashare
-- cutoff, so both RPCs agree on "who's in the matrix" and on raw counts.
--
-- `top_two` approximates a top-2-of-4 finish as "did not outright lose" (see
-- the placement note at the top of this file) since no granular finish order
-- is recorded per pod.
CREATE OR REPLACE FUNCTION commander_pod_totals(p_days_back INT DEFAULT 180)
RETURNS TABLE (
    commander_id UUID,
    games_played BIGINT,
    wins BIGINT,
    losses BIGINT,
    draws BIGINT,
    top_two BIGINT
)
LANGUAGE sql
STABLE
AS $$
    SELECT
        te.commander_id,
        COUNT(*) AS games_played,
        COUNT(*) FILTER (WHERE gp.result = 'win') AS wins,
        COUNT(*) FILTER (WHERE gp.result = 'loss') AS losses,
        COUNT(*) FILTER (WHERE gp.result = 'draw') AS draws,
        COUNT(*) FILTER (WHERE gp.result IN ('win', 'draw')) AS top_two
    FROM game_participants gp
    JOIN tournament_entries te ON gp.entry_id = te.id
    JOIN games g ON gp.game_id = g.id
    JOIN tournaments t ON g.tournament_id = t.id
    WHERE g.status = 'Completed'
      AND gp.result != 'bye'
      AND t.start_date >= NOW() - make_interval(days => p_days_back)
    GROUP BY te.commander_id;
$$;

-- Top-N commanders by metashare (games played) within the trailing window.
-- Mirrors mtgdecks's top-N inclusion-threshold convention referenced in #146.
CREATE OR REPLACE FUNCTION top_commanders_by_metashare(
    p_top_n INT DEFAULT 30,
    p_days_back INT DEFAULT 180
)
RETURNS TABLE (
    commander_id UUID,
    games_played BIGINT
)
LANGUAGE sql
STABLE
AS $$
    SELECT commander_id, games_played
    FROM commander_pod_totals(p_days_back)
    ORDER BY games_played DESC, commander_id
    LIMIT p_top_n;
$$;

GRANT EXECUTE ON FUNCTION wilson_ci_lower(BIGINT, BIGINT, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION wilson_ci_lower(BIGINT, BIGINT, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION wilson_ci_lower(BIGINT, BIGINT, NUMERIC) TO service_role;

GRANT EXECUTE ON FUNCTION wilson_ci_upper(BIGINT, BIGINT, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION wilson_ci_upper(BIGINT, BIGINT, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION wilson_ci_upper(BIGINT, BIGINT, NUMERIC) TO service_role;

GRANT EXECUTE ON FUNCTION is_statistically_significant_rate(BIGINT, BIGINT, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION is_statistically_significant_rate(BIGINT, BIGINT, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION is_statistically_significant_rate(BIGINT, BIGINT, NUMERIC) TO service_role;

GRANT EXECUTE ON FUNCTION commander_pod_totals(INT) TO anon;
GRANT EXECUTE ON FUNCTION commander_pod_totals(INT) TO authenticated;
GRANT EXECUTE ON FUNCTION commander_pod_totals(INT) TO service_role;

GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO service_role;

-- ============================================================================
-- PART 2: get_winrate_matrix — #147
-- ============================================================================

-- Pairwise matchup matrix across the top-N commanders by metashare, plus a
-- per-deck OVERALL row (deck_b_commander_id IS NULL), mirroring mtgdecks's
-- matrix + headline-winrate-column convention. Diagonal (mirror) cells are
-- forced to exactly 50% over the deck's full sample size, since a self-vs-self
-- cell isn't a meaningful observed matchup (mtgdecks convention, see #147
-- acceptance criteria) rather than the (rare, noisy) count of literal
-- same-commander-vs-same-commander games.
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
    WITH top_decks AS (
        SELECT * FROM top_commanders_by_metashare(p_top_n, p_days_back)
    ),
    pairwise AS (
        SELECT
            te.commander_id AS a_id,
            opp_te.commander_id AS b_id,
            COUNT(*) AS n,
            COUNT(*) FILTER (WHERE gp.result = 'win') AS w,
            COUNT(*) FILTER (WHERE gp.result = 'loss') AS l,
            COUNT(*) FILTER (WHERE gp.result = 'draw') AS d
        FROM game_participants gp
        JOIN tournament_entries te ON gp.entry_id = te.id
        JOIN games g ON gp.game_id = g.id
        JOIN tournaments t ON g.tournament_id = t.id
        JOIN game_participants opp_gp ON opp_gp.game_id = g.id AND opp_gp.id != gp.id
        JOIN tournament_entries opp_te ON opp_gp.entry_id = opp_te.id
        WHERE g.status = 'Completed'
          AND gp.result != 'bye'
          AND opp_gp.result != 'bye'
          AND t.start_date >= NOW() - make_interval(days => p_days_back)
          AND te.commander_id != opp_te.commander_id
          AND te.commander_id IN (SELECT commander_id FROM top_decks)
          AND opp_te.commander_id IN (SELECT commander_id FROM top_decks)
        GROUP BY te.commander_id, opp_te.commander_id
    )
    -- Off-diagonal pairwise cells
    SELECT
        p.a_id,
        ca.name,
        p.b_id,
        cb.name,
        p.n,
        p.w,
        p.l,
        p.d,
        ROUND(p.w::NUMERIC / p.n, 4),
        wilson_ci_lower(p.w, p.n),
        wilson_ci_upper(p.w, p.n)
    FROM pairwise p
    JOIN commanders ca ON ca.id = p.a_id
    JOIN commanders cb ON cb.id = p.b_id

    UNION ALL

    -- Diagonal (mirror) cells: hardcoded 50% over the deck's full sample size
    SELECT
        td.commander_id,
        c.name,
        td.commander_id,
        c.name,
        td.games_played,
        FLOOR(td.games_played / 2.0)::BIGINT,
        td.games_played - FLOOR(td.games_played / 2.0)::BIGINT,
        0::BIGINT,
        0.5000::NUMERIC,
        wilson_ci_lower(FLOOR(td.games_played / 2.0)::BIGINT, td.games_played),
        wilson_ci_upper(FLOOR(td.games_played / 2.0)::BIGINT, td.games_played)
    FROM top_decks td
    JOIN commanders c ON c.id = td.commander_id
    WHERE td.games_played > 0

    UNION ALL

    -- OVERALL row per deck (deck_b = NULL)
    SELECT
        td.commander_id,
        c.name,
        NULL::UUID,
        NULL::TEXT,
        cpt.games_played,
        cpt.wins,
        cpt.losses,
        cpt.draws,
        ROUND(cpt.wins::NUMERIC / cpt.games_played, 4),
        wilson_ci_lower(cpt.wins, cpt.games_played),
        wilson_ci_upper(cpt.wins, cpt.games_played)
    FROM top_decks td
    JOIN commanders c ON c.id = td.commander_id
    JOIN commander_pod_totals(p_days_back) cpt ON cpt.commander_id = td.commander_id
    WHERE cpt.games_played > 0

    ORDER BY 1, 3 NULLS FIRST;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO service_role;

-- ============================================================================
-- PART 3: get_pod_metrics — #148
-- ============================================================================

-- Per-commander pod-aware metrics for the same top-N-by-metashare set as
-- get_winrate_matrix: threat score (P(win | at table)) and survivability
-- (P(top-2 finish | at table), approximated as "did not outright lose" — see
-- the placement note at the top of this file), each with Wilson 95% CI.
CREATE OR REPLACE FUNCTION get_pod_metrics(
    p_top_n INT DEFAULT 30,
    p_days_back INT DEFAULT 180
)
RETURNS TABLE (
    commander_id UUID,
    commander_name TEXT,
    pods_present BIGINT,
    wins BIGINT,
    top_two BIGINT,
    threat_score NUMERIC,
    threat_ci_low NUMERIC,
    threat_ci_high NUMERIC,
    survivability NUMERIC,
    survivability_ci_low NUMERIC,
    survivability_ci_high NUMERIC,
    is_statistically_significant BOOLEAN
) AS $$
BEGIN
    RETURN QUERY
    SELECT
        cpt.commander_id,
        c.name,
        cpt.games_played,
        cpt.wins,
        cpt.top_two,
        ROUND(cpt.wins::NUMERIC / cpt.games_played, 4),
        wilson_ci_lower(cpt.wins, cpt.games_played),
        wilson_ci_upper(cpt.wins, cpt.games_played),
        ROUND(cpt.top_two::NUMERIC / cpt.games_played, 4),
        wilson_ci_lower(cpt.top_two, cpt.games_played),
        wilson_ci_upper(cpt.top_two, cpt.games_played),
        (
            is_statistically_significant_rate(cpt.wins, cpt.games_played, 0.25)
            OR is_statistically_significant_rate(cpt.top_two, cpt.games_played, 0.25)
        )
    FROM top_commanders_by_metashare(p_top_n, p_days_back) td
    JOIN commander_pod_totals(p_days_back) cpt ON cpt.commander_id = td.commander_id
    JOIN commanders c ON c.id = cpt.commander_id
    WHERE cpt.games_played > 0
    ORDER BY cpt.games_played DESC, (cpt.wins::NUMERIC / cpt.games_played) DESC;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO service_role;
