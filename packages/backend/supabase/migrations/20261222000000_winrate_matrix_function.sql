-- Migration: Winrate Matrix Function
-- Required by: /winrates matrix page (#146, #147)
--
-- Adds three reusable pieces of SQL that back the cEDH winrate explorer:
--
--   1. wilson_confidence_interval(successes, trials, z) -- shared Wilson
--      95% CI helper (also reused by get_pod_metrics in #148 and
--      get_commander_meta_ev in #149 -- do not duplicate this math).
--   2. top_commanders_by_metashare(top_n, days_back) -- shared "who's in the
--      matrix" helper (also reused by #148/#149 so all three RPCs agree on
--      the same top-N cutoff for a given window).
--   3. get_winrate_matrix(top_n, days_back) -- the top-N x top-N pairwise
--      matchup matrix, mtgdecks.net-style, with a per-deck OVERALL row.
--
-- Data model note: the `commander_matchups` table (initial_schema.sql) is
-- not populated by the ingestion pipeline (see src/ingest.py) -- the
-- existing get_commander_matchups() RPC (20260121200000) derives matchups
-- directly from game_participants/tournament_entries/games instead. This
-- migration follows that same convention so get_winrate_matrix's OVERALL
-- rows reconcile with get_commander_matchups.

-- ============================================================================
-- Wilson 95% confidence interval helper
-- ============================================================================

CREATE OR REPLACE FUNCTION wilson_confidence_interval(
    p_successes NUMERIC,
    p_trials NUMERIC,
    p_z NUMERIC DEFAULT 1.959963985
)
RETURNS TABLE (
    ci_low NUMERIC,
    ci_high NUMERIC
) AS $$
DECLARE
    v_p_hat NUMERIC;
    v_denom NUMERIC;
    v_center NUMERIC;
    v_margin NUMERIC;
BEGIN
    IF p_trials IS NULL OR p_trials <= 0 THEN
        RETURN QUERY SELECT NULL::NUMERIC, NULL::NUMERIC;
        RETURN;
    END IF;

    v_p_hat := p_successes / p_trials;
    v_denom := 1 + (p_z ^ 2) / p_trials;
    v_center := (v_p_hat + (p_z ^ 2) / (2 * p_trials)) / v_denom;
    v_margin := (p_z / v_denom) * sqrt(
        (v_p_hat * (1 - v_p_hat) / p_trials) + (p_z ^ 2) / (4 * p_trials ^ 2)
    );

    RETURN QUERY SELECT
        GREATEST(0, ROUND(v_center - v_margin, 4)),
        LEAST(1, ROUND(v_center + v_margin, 4));
END;
$$ LANGUAGE plpgsql IMMUTABLE;

GRANT EXECUTE ON FUNCTION wilson_confidence_interval(NUMERIC, NUMERIC, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION wilson_confidence_interval(NUMERIC, NUMERIC, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION wilson_confidence_interval(NUMERIC, NUMERIC, NUMERIC) TO service_role;

-- ============================================================================
-- Shared "top-N commanders by metashare" helper
-- ============================================================================

-- Metashare is approximated by participation volume (non-bye game_participants
-- rows) within the window, matching the sample `get_commander_matchups` is
-- already built from. This is the single source of truth for "who's in the
-- matrix" -- get_pod_metrics (#148) and get_commander_meta_ev (#149) call
-- this same function so all three RPCs agree on the cutoff.
CREATE OR REPLACE FUNCTION top_commanders_by_metashare(
    p_top_n INT DEFAULT 30,
    p_days_back INT DEFAULT 180
)
RETURNS TABLE (
    commander_id UUID,
    games_played BIGINT,
    wins BIGINT,
    losses BIGINT,
    draws BIGINT
) AS $$
BEGIN
    RETURN QUERY
    SELECT
        te.commander_id,
        COUNT(*)::BIGINT AS games_played,
        COUNT(*) FILTER (WHERE gp.result = 'win')::BIGINT AS wins,
        COUNT(*) FILTER (WHERE gp.result = 'loss')::BIGINT AS losses,
        COUNT(*) FILTER (WHERE gp.result = 'draw')::BIGINT AS draws
    FROM game_participants gp
    JOIN tournament_entries te ON gp.entry_id = te.id
    JOIN games g ON gp.game_id = g.id
    JOIN tournaments t ON g.tournament_id = t.id
    WHERE gp.result != 'bye'
      AND t.start_date >= now() - make_interval(days => p_days_back)
    GROUP BY te.commander_id
    ORDER BY games_played DESC, te.commander_id
    LIMIT p_top_n;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO service_role;

-- ============================================================================
-- get_winrate_matrix: top-N x top-N pairwise matchup matrix
-- ============================================================================

CREATE OR REPLACE FUNCTION get_winrate_matrix(
    p_top_n INT DEFAULT 30,
    p_days_back INT DEFAULT 180
)
RETURNS TABLE (
    deck_a_commander_id UUID,
    deck_b_commander_id UUID,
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
    WITH top_commanders AS MATERIALIZED (
        SELECT * FROM top_commanders_by_metashare(p_top_n, p_days_back)
    ),
    -- Pairwise cells: marginal win/loss/draw record of deck_a specifically in
    -- pods where deck_b was also present (same convention as
    -- get_commander_matchups -- a single pod win credits deck_a's record
    -- against every opponent commander that was at that table).
    pairwise_cells AS (
        SELECT
            te.commander_id AS deck_a_commander_id,
            opp_te.commander_id AS deck_b_commander_id,
            COUNT(*)::BIGINT AS games_played,
            COUNT(*) FILTER (WHERE gp.result = 'win')::BIGINT AS wins,
            COUNT(*) FILTER (WHERE gp.result = 'loss')::BIGINT AS losses,
            COUNT(*) FILTER (WHERE gp.result = 'draw')::BIGINT AS draws
        FROM game_participants gp
        JOIN tournament_entries te ON gp.entry_id = te.id
        JOIN games g ON gp.game_id = g.id
        JOIN tournaments t ON g.tournament_id = t.id
        JOIN game_participants opp_gp ON opp_gp.game_id = g.id AND opp_gp.id != gp.id
        JOIN tournament_entries opp_te ON opp_gp.entry_id = opp_te.id
        WHERE gp.result != 'bye'
          AND opp_gp.result != 'bye'
          AND t.start_date >= now() - make_interval(days => p_days_back)
          AND te.commander_id != opp_te.commander_id
          AND te.commander_id IN (SELECT tc.commander_id FROM top_commanders tc)
          AND opp_te.commander_id IN (SELECT tc.commander_id FROM top_commanders tc)
        GROUP BY te.commander_id, opp_te.commander_id
    )
    -- Off-diagonal pairwise cells.
    SELECT
        pc.deck_a_commander_id,
        pc.deck_b_commander_id,
        pc.games_played,
        pc.wins,
        pc.losses,
        pc.draws,
        ROUND(pc.wins::NUMERIC / pc.games_played, 4) AS point_winrate,
        wci.ci_low,
        wci.ci_high
    FROM pairwise_cells pc
    CROSS JOIN LATERAL wilson_confidence_interval(pc.wins, pc.games_played) AS wci

    UNION ALL

    -- Mirror cells: a commander vs itself is fixed at exactly 50% by
    -- convention (mtgdecks.net), using the deck's full sample size rather
    -- than the (rare, noisy) literal same-commander-mirror games.
    SELECT
        tc.commander_id AS deck_a_commander_id,
        tc.commander_id AS deck_b_commander_id,
        tc.games_played,
        (tc.games_played / 2) AS wins,
        (tc.games_played - tc.games_played / 2) AS losses,
        0::BIGINT AS draws,
        0.5::NUMERIC AS point_winrate,
        wci.ci_low,
        wci.ci_high
    FROM top_commanders tc
    CROSS JOIN LATERAL wilson_confidence_interval(tc.games_played / 2, tc.games_played) AS wci

    UNION ALL

    -- OVERALL rows: deck_b_commander_id IS NULL, aggregated across every
    -- opponent the deck faced in the window (not just other top-N decks),
    -- so this reconciles with get_commander_matchups' aggregate winrate for
    -- the same deck/window.
    SELECT
        tc.commander_id AS deck_a_commander_id,
        NULL::UUID AS deck_b_commander_id,
        tc.games_played,
        tc.wins,
        tc.losses,
        tc.draws,
        ROUND(tc.wins::NUMERIC / tc.games_played, 4) AS point_winrate,
        wci.ci_low,
        wci.ci_high
    FROM top_commanders tc
    CROSS JOIN LATERAL wilson_confidence_interval(tc.wins, tc.games_played) AS wci

    ORDER BY deck_a_commander_id, deck_b_commander_id NULLS FIRST;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO service_role;
