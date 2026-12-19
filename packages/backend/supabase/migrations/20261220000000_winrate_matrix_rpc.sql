-- Migration: Winrate Matrix RPC
-- Part of the winrates explorer (#146). Backs the top-N pairwise matchup
-- matrix requested in #147: a single round-trip cross join across the
-- top-N commanders by games played in a trailing window, with Wilson 95%
-- confidence intervals per cell.

-- ============================================================================
-- Wilson score interval helper
-- ============================================================================
-- Returns the 95% Wilson score confidence interval for an observed
-- proportion `p_phat` (successes / trials) over `p_n` trials. Takes the
-- proportion directly rather than a wins count so callers can pass a
-- synthetic proportion (e.g. the mirror-match convention below, which must
-- stay exactly 0.5 regardless of how an odd sample size rounds as a display
-- integer).
CREATE OR REPLACE FUNCTION wilson_score_interval(
    p_phat NUMERIC,
    p_n NUMERIC,
    p_z NUMERIC DEFAULT 1.959963985
)
RETURNS TABLE (ci_low NUMERIC, ci_high NUMERIC) AS $$
DECLARE
    v_center NUMERIC;
    v_margin NUMERIC;
    v_denominator NUMERIC;
BEGIN
    IF p_n IS NULL OR p_n <= 0 OR p_phat IS NULL THEN
        RETURN QUERY SELECT NULL::NUMERIC, NULL::NUMERIC;
        RETURN;
    END IF;

    v_denominator := 1 + (p_z ^ 2) / p_n;
    v_center := p_phat + (p_z ^ 2) / (2 * p_n);
    v_margin := p_z * SQRT((p_phat * (1 - p_phat) / p_n) + (p_z ^ 2) / (4 * p_n ^ 2));

    RETURN QUERY SELECT
        GREATEST(0::NUMERIC, (v_center - v_margin) / v_denominator),
        LEAST(1::NUMERIC, (v_center + v_margin) / v_denominator);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ============================================================================
-- get_winrate_matrix
-- ============================================================================
-- Top-N x top-N pairwise matchup matrix, plus one OVERALL row per commander
-- (deck_b_commander_id IS NULL) and one mirror row per commander
-- (deck_a_commander_id = deck_b_commander_id, forced to exactly 50% per the
-- mtgdecks.net convention that a deck can't have a real matchup against
-- itself).
--
-- Top-N selection and win/loss/draw counting intentionally mirror
-- get_commander_matchups (20260121200000_topdeck_handle_and_matchup_enhancements.sql):
-- same game_participants/tournament_entries/games join, same bye exclusion,
-- so this RPC's OVERALL rows reconcile with that RPC's aggregate winrate.
-- commander_matchups is not used as the source here because it is not kept
-- in sync by ingestion (nothing in packages/backend/src writes to it); the
-- live join is the source of truth for get_commander_matchups and is kept
-- that way here too.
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
    WITH window_games AS (
        SELECT
            gp.id AS participant_id,
            gp.game_id,
            gp.result,
            te.commander_id
        FROM game_participants gp
        JOIN tournament_entries te ON gp.entry_id = te.id
        JOIN games g ON gp.game_id = g.id
        JOIN tournaments t ON g.tournament_id = t.id
        WHERE gp.result != 'bye'
          AND g.status = 'Completed'
          AND t.start_date >= NOW() - (p_days_back || ' days')::INTERVAL
    ),
    commander_games AS (
        SELECT
            commander_id,
            COUNT(*) AS games_played
        FROM window_games
        GROUP BY commander_id
    ),
    top_commanders AS (
        -- Explicitly qualified: `games_played` is also a RETURNS TABLE
        -- output column on this function, and the default
        -- plpgsql.variable_conflict=error setting raises "column reference
        -- \"games_played\" is ambiguous" for an unqualified reference here.
        SELECT cg.commander_id, cg.games_played
        FROM commander_games cg
        ORDER BY cg.games_played DESC, cg.commander_id
        LIMIT p_top_n
    ),
    pairwise AS (
        -- Cross join of each participant against the other participants in
        -- the same game, restricted to the diagonal-excluded top-N x top-N
        -- cells (the mirror cell is synthesized separately below).
        SELECT
            wg.commander_id AS deck_a_commander_id,
            opp_wg.commander_id AS deck_b_commander_id,
            COUNT(*) AS games_played,
            COUNT(*) FILTER (WHERE wg.result = 'win') AS wins,
            COUNT(*) FILTER (WHERE wg.result = 'loss') AS losses,
            COUNT(*) FILTER (WHERE wg.result = 'draw') AS draws,
            FALSE AS is_mirror
        FROM window_games wg
        JOIN window_games opp_wg
            ON wg.game_id = opp_wg.game_id
           AND wg.participant_id != opp_wg.participant_id
        WHERE wg.commander_id IN (SELECT commander_id FROM top_commanders)
          AND opp_wg.commander_id IN (SELECT commander_id FROM top_commanders)
          AND wg.commander_id != opp_wg.commander_id
        GROUP BY wg.commander_id, opp_wg.commander_id
    ),
    overall AS (
        SELECT
            wg.commander_id AS deck_a_commander_id,
            NULL::UUID AS deck_b_commander_id,
            COUNT(*) AS games_played,
            COUNT(*) FILTER (WHERE wg.result = 'win') AS wins,
            COUNT(*) FILTER (WHERE wg.result = 'loss') AS losses,
            COUNT(*) FILTER (WHERE wg.result = 'draw') AS draws,
            FALSE AS is_mirror
        FROM window_games wg
        WHERE wg.commander_id IN (SELECT commander_id FROM top_commanders)
        GROUP BY wg.commander_id
    ),
    mirror AS (
        -- Mirror match convention (mtgdecks.net): a deck's matchup against
        -- itself is defined as exactly 50%, over its full in-window sample
        -- size, rather than the (usually tiny or nonexistent) count of
        -- actual mirror games. `wins`/`losses` here are only an integer
        -- display split (so an odd games_played still sums to the total);
        -- `is_mirror` is what forces the actual point_winrate/CI to exactly
        -- 0.5 below, independent of how that split rounds.
        SELECT
            tc.commander_id AS deck_a_commander_id,
            tc.commander_id AS deck_b_commander_id,
            tc.games_played AS games_played,
            ROUND(tc.games_played / 2.0)::BIGINT AS wins,
            tc.games_played - ROUND(tc.games_played / 2.0)::BIGINT AS losses,
            0::BIGINT AS draws,
            TRUE AS is_mirror
        FROM top_commanders tc
    ),
    combined AS (
        SELECT * FROM pairwise
        UNION ALL
        SELECT * FROM overall
        UNION ALL
        SELECT * FROM mirror
    )
    SELECT
        c.deck_a_commander_id,
        c.deck_b_commander_id,
        c.games_played,
        c.wins,
        c.losses,
        c.draws,
        ROUND(c.phat, 4) AS point_winrate,
        ROUND(wci.ci_low, 4) AS ci_low,
        ROUND(wci.ci_high, 4) AS ci_high
    FROM (
        SELECT
            combined.*,
            CASE
                WHEN combined.is_mirror THEN 0.5
                ELSE combined.wins::NUMERIC / NULLIF(combined.games_played, 0)
            END AS phat
        FROM combined
    ) c
    CROSS JOIN LATERAL wilson_score_interval(c.phat, c.games_played) wci
    WHERE c.games_played > 0
    ORDER BY c.deck_a_commander_id, c.deck_b_commander_id NULLS FIRST;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION wilson_score_interval(NUMERIC, NUMERIC, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION wilson_score_interval(NUMERIC, NUMERIC, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION wilson_score_interval(NUMERIC, NUMERIC, NUMERIC) TO service_role;

GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO service_role;
