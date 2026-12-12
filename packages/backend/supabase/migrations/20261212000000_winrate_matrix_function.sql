-- Migration: Winrate Matrix Function (#147)
-- Required by: Frontend /winrates matrix page (#146, #149-#151)
--
-- Adds:
--   1. wilson_confidence_interval(successes, trials, z) -- shared Wilson score
--      interval helper. This is the single source of truth for the 95% CI
--      math used by get_winrate_matrix() here and by get_pod_metrics() in
--      the following migration (#148) -- see that migration's header for
--      why it is not reimplemented there.
--   2. top_commanders_by_metashare(top_n, days_back) -- shared "who's in the
--      top-N by metashare" helper, so get_winrate_matrix() and
--      get_pod_metrics() always agree on which commanders are included.
--   3. get_winrate_matrix(top_n, days_back) -- the pairwise matchup matrix
--      RPC for the top-N commanders by metashare, plus a per-deck OVERALL
--      aggregate row (deck_b_commander_id = NULL).

-- ============================================================================
-- PART 1: Wilson 95% confidence interval helper (shared across RPCs)
-- ============================================================================

-- Standard Wilson score interval for a binomial proportion. p_z defaults to
-- the two-sided 95% critical value (1.959963985...). Returns (NULL, NULL)
-- when there is no sample to speak of (p_trials is NULL, zero, or negative).
--
-- Reference check (see tests/test_wilson_confidence_interval.py and the
-- SQL-level check in this migration's integration test):
--   wilson_confidence_interval(50, 100) ~= (0.4039, 0.5962)
CREATE OR REPLACE FUNCTION wilson_confidence_interval(
    p_successes NUMERIC,
    p_trials NUMERIC,
    p_z NUMERIC DEFAULT 1.959963985
)
RETURNS TABLE (ci_low NUMERIC, ci_high NUMERIC)
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    WITH params AS (
        SELECT
            p_successes::NUMERIC / NULLIF(p_trials, 0) AS phat,
            NULLIF(p_trials, 0)::NUMERIC AS n,
            p_z * p_z AS z2
    ),
    bounds AS (
        SELECT
            n,
            ((phat + z2 / (2 * n) - p_z * SQRT((phat * (1 - phat) + z2 / (4 * n)) / n)) / (1 + z2 / n)) AS low_raw,
            ((phat + z2 / (2 * n) + p_z * SQRT((phat * (1 - phat) + z2 / (4 * n)) / n)) / (1 + z2 / n)) AS high_raw
        FROM params
    )
    SELECT
        CASE WHEN n IS NULL THEN NULL ELSE GREATEST(0::NUMERIC, LEAST(1::NUMERIC, ROUND(low_raw, 4))) END,
        CASE WHEN n IS NULL THEN NULL ELSE GREATEST(0::NUMERIC, LEAST(1::NUMERIC, ROUND(high_raw, 4))) END
    FROM bounds;
$$;

GRANT EXECUTE ON FUNCTION wilson_confidence_interval(NUMERIC, NUMERIC, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION wilson_confidence_interval(NUMERIC, NUMERIC, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION wilson_confidence_interval(NUMERIC, NUMERIC, NUMERIC) TO service_role;

-- ============================================================================
-- PART 2: Shared top-N-by-metashare helper (shared across RPCs)
-- ============================================================================

-- Metashare is measured the same way get_winrate_matrix and get_pod_metrics
-- both need it: games_played (non-bye game_participants rows) per commander,
-- within the trailing days_back window, ranked descending. Both RPCs call
-- this so they always agree on "who's in the matrix" (see #148's acceptance
-- criteria).
CREATE OR REPLACE FUNCTION top_commanders_by_metashare(
    top_n INT DEFAULT 30,
    days_back INT DEFAULT 180
)
RETURNS TABLE (commander_id UUID, games_played BIGINT)
LANGUAGE sql
STABLE
AS $$
    SELECT
        te.commander_id,
        COUNT(*) AS games_played
    FROM game_participants gp
    JOIN tournament_entries te ON gp.entry_id = te.id
    JOIN games g ON gp.game_id = g.id
    JOIN tournaments t ON g.tournament_id = t.id
    WHERE gp.result <> 'bye'
      AND g.status = 'Completed'
      AND te.commander_id IS NOT NULL
      AND t.start_date >= (NOW() - make_interval(days => days_back))
    GROUP BY te.commander_id
    ORDER BY COUNT(*) DESC, te.commander_id
    LIMIT top_n;
$$;

GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION top_commanders_by_metashare(INT, INT) TO service_role;

-- ============================================================================
-- PART 3: get_winrate_matrix(top_n, days_back)
-- ============================================================================

-- Returns one row per (deck_a, deck_b) pair among the top-N commanders by
-- metashare, plus one per-deck OVERALL row (deck_b_commander_id = NULL,
-- mtgdecks.net convention -- a sortable headline winrate column).
--
-- Self-matchup cells (deck_a = deck_b, i.e. a mirror match between two
-- players piloting the same commander in the same pod) are forced to an
-- exact 50% point_winrate, with the Wilson CI computed against the full
-- cell sample size split evenly (games_played / 2 "successes"), per the
-- mtgdecks.net convention and this RPC's acceptance criteria.
--
-- Column/alias names used in intermediate CTEs below (mc_*, cs_*, lo/hi)
-- deliberately avoid colliding with this function's own OUT parameter names
-- (deck_a_commander_id, deck_b_commander_id, games_played, wins, losses,
-- draws, point_winrate, ci_low, ci_high) -- see
-- 20260121200000_topdeck_handle_and_matchup_enhancements.sql for the same
-- pattern (total_games/total_wins there) and why: PL/pgSQL raises an
-- ambiguous-column error when a bare identifier inside the function body
-- matches both a table/CTE column and one of the function's own OUT
-- parameters.
CREATE OR REPLACE FUNCTION get_winrate_matrix(
    top_n INT DEFAULT 30,
    days_back INT DEFAULT 180
)
RETURNS TABLE (
    deck_a_commander_id UUID,
    deck_b_commander_id UUID,
    games_played INT,
    wins INT,
    losses INT,
    draws INT,
    point_winrate NUMERIC,
    ci_low NUMERIC,
    ci_high NUMERIC
)
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
    RETURN QUERY
    WITH ranked_commanders AS (
        SELECT
            tc.commander_id AS rc_commander_id,
            tc.games_played AS rc_games_played
        FROM top_commanders_by_metashare(top_n, days_back) tc
    ),
    commander_summary AS (
        SELECT
            rc.rc_commander_id AS cs_commander_id,
            rc.rc_games_played AS cs_games_played,
            COALESCE(SUM(CASE WHEN gp.result = 'win' THEN 1 ELSE 0 END), 0) AS cs_wins,
            COALESCE(SUM(CASE WHEN gp.result = 'loss' THEN 1 ELSE 0 END), 0) AS cs_losses,
            COALESCE(SUM(CASE WHEN gp.result = 'draw' THEN 1 ELSE 0 END), 0) AS cs_draws
        FROM ranked_commanders rc
        JOIN tournament_entries te ON te.commander_id = rc.rc_commander_id
        JOIN game_participants gp ON gp.entry_id = te.id
        JOIN games g ON gp.game_id = g.id
        JOIN tournaments t ON g.tournament_id = t.id
        WHERE gp.result <> 'bye'
          AND g.status = 'Completed'
          AND t.start_date >= (NOW() - make_interval(days => days_back))
        GROUP BY rc.rc_commander_id, rc.rc_games_played
    ),
    -- DISTINCT on (gp.id, opp_te.commander_id): a pod can seat more than one
    -- pilot of the same opposing commander (e.g. two players both on
    -- Kinnan), and the opponent self-join below produces one row per
    -- opposing *seat*, not per opposing *commander*. Without this dedup, a
    -- single focal-player outcome would be counted once per same-commander
    -- opponent seat, inflating mc_games (and narrowing the Wilson CI) with
    -- non-independent repeats of the same game. Collapsing to one row per
    -- (focal participant, opponent commander) first makes each focal
    -- outcome count exactly once per distinct opposing commander present.
    matchup_pairs AS (
        SELECT DISTINCT
            gp.id AS mp_gp_id,
            te.commander_id AS mp_deck_a,
            gp.result AS mp_result,
            opp_te.commander_id AS mp_deck_b
        FROM game_participants gp
        JOIN tournament_entries te ON gp.entry_id = te.id
        JOIN games g ON gp.game_id = g.id
        JOIN tournaments t ON g.tournament_id = t.id
        JOIN game_participants opp_gp ON g.id = opp_gp.game_id AND opp_gp.id <> gp.id
        JOIN tournament_entries opp_te ON opp_gp.entry_id = opp_te.id
        WHERE gp.result <> 'bye'
          AND opp_gp.result <> 'bye'
          AND g.status = 'Completed'
          AND t.start_date >= (NOW() - make_interval(days => days_back))
          AND te.commander_id IN (SELECT rc_commander_id FROM ranked_commanders)
          AND opp_te.commander_id IN (SELECT rc_commander_id FROM ranked_commanders)
    ),
    matchup_cells AS (
        SELECT
            mp_deck_a AS mc_deck_a,
            mp_deck_b AS mc_deck_b,
            COUNT(*) AS mc_games,
            COUNT(*) FILTER (WHERE mp_result = 'win') AS mc_wins,
            COUNT(*) FILTER (WHERE mp_result = 'loss') AS mc_losses,
            COUNT(*) FILTER (WHERE mp_result = 'draw') AS mc_draws
        FROM matchup_pairs
        GROUP BY mp_deck_a, mp_deck_b
    ),
    matchup_cells_calc AS (
        SELECT
            mc.mc_deck_a,
            mc.mc_deck_b,
            mc.mc_games,
            mc.mc_wins,
            mc.mc_losses,
            mc.mc_draws,
            CASE
                WHEN mc.mc_deck_a = mc.mc_deck_b THEN 0.5::NUMERIC
                ELSE ROUND(mc.mc_wins::NUMERIC / NULLIF(mc.mc_games, 0), 4)
            END AS mc_point_winrate,
            CASE
                WHEN mc.mc_deck_a = mc.mc_deck_b THEN mc.mc_games / 2.0
                ELSE mc.mc_wins::NUMERIC
            END AS mc_ci_successes
        FROM matchup_cells mc
    )
    SELECT
        mcc.mc_deck_a,
        mcc.mc_deck_b,
        mcc.mc_games::INT,
        mcc.mc_wins::INT,
        mcc.mc_losses::INT,
        mcc.mc_draws::INT,
        mcc.mc_point_winrate,
        cell_ci.lo,
        cell_ci.hi
    FROM matchup_cells_calc mcc
    CROSS JOIN LATERAL wilson_confidence_interval(mcc.mc_ci_successes, mcc.mc_games) AS cell_ci(lo, hi)

    UNION ALL

    SELECT
        cs.cs_commander_id,
        NULL::UUID,
        cs.cs_games_played::INT,
        cs.cs_wins::INT,
        cs.cs_losses::INT,
        cs.cs_draws::INT,
        ROUND(cs.cs_wins::NUMERIC / NULLIF(cs.cs_games_played, 0), 4),
        overall_ci.lo,
        overall_ci.hi
    FROM commander_summary cs
    CROSS JOIN LATERAL wilson_confidence_interval(cs.cs_wins::NUMERIC, cs.cs_games_played) AS overall_ci(lo, hi)

    ORDER BY 1, 2 NULLS FIRST;
END;
$$;

GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO service_role;
