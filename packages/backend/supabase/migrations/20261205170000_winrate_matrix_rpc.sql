-- Migration: Winrate matrix RPC (#147, part of the #146 winrates explorer epic)
-- Adds get_winrate_matrix: top-N x top-N pairwise commander matchup matrix,
-- plus a per-deck OVERALL row, with Wilson 95% confidence intervals.

-- Reusable Wilson score interval helper. Always returns exactly one row
-- (ci_low/ci_high NULL when trials <= 0) so it composes safely via
-- CROSS JOIN LATERAL without dropping rows for untested cells.
CREATE OR REPLACE FUNCTION public.wilson_score_interval(
    successes INT,
    trials INT,
    z NUMERIC DEFAULT 1.959963984540054
)
RETURNS TABLE (
    ci_low NUMERIC,
    ci_high NUMERIC
)
LANGUAGE sql
IMMUTABLE
AS $$
    WITH params AS (
        SELECT
            successes::numeric / NULLIF(trials, 0) AS p_hat,
            trials::numeric AS n,
            z * z AS z_sq
    ),
    bounds AS (
        SELECT
            (p_hat + z_sq / (2 * n)) / (1 + z_sq / n) AS center,
            (z / (1 + z_sq / n))
                * sqrt(GREATEST(p_hat * (1 - p_hat), 0) / n + z_sq / (4 * n * n)) AS margin
        FROM params
    )
    SELECT
        GREATEST(0, center - margin)::numeric AS ci_low,
        LEAST(1, center + margin)::numeric AS ci_high
    FROM bounds
$$;

-- Top-N x top-N pairwise matchup matrix for the winrates explorer (#146).
-- Top-N is by metashare (encounter count) within days_back. Each deck also
-- gets an OVERALL row (deck_b_commander_id NULL) aggregating its cells in
-- this matrix, matching the mtgdecks.net headline-column convention.
CREATE OR REPLACE FUNCTION public.get_winrate_matrix(
    p_top_n INT DEFAULT 30,
    p_days_back INT DEFAULT 180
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
LANGUAGE sql
STABLE
SET search_path = public
AS $$
    WITH window_matchups AS (
        SELECT
            cm.commander_id,
            cm.opponent_commander_id,
            cm.won_against,
            g.is_draw
        FROM public.commander_matchups cm
        JOIN public.tournaments t ON t.id = cm.tournament_id
        JOIN public.games g ON g.id = cm.game_id
        WHERE t.start_date >= now() - (GREATEST(p_days_back, 0) || ' days')::interval
    ),
    top_commanders AS (
        SELECT commander_id
        FROM window_matchups
        GROUP BY commander_id
        ORDER BY COUNT(*) DESC
        LIMIT GREATEST(p_top_n, 0)
    ),
    pair_cells AS (
        SELECT
            wm.commander_id AS deck_a_commander_id,
            wm.opponent_commander_id AS deck_b_commander_id,
            COUNT(*)::int AS games_played,
            COUNT(*) FILTER (WHERE NOT wm.is_draw AND wm.won_against)::int AS wins,
            COUNT(*) FILTER (WHERE NOT wm.is_draw AND NOT wm.won_against)::int AS losses,
            COUNT(*) FILTER (WHERE wm.is_draw)::int AS draws
        FROM window_matchups wm
        WHERE wm.commander_id IN (SELECT commander_id FROM top_commanders)
          AND wm.opponent_commander_id IN (SELECT commander_id FROM top_commanders)
        GROUP BY wm.commander_id, wm.opponent_commander_id
    ),
    overall_cells AS (
        SELECT
            deck_a_commander_id,
            NULL::uuid AS deck_b_commander_id,
            SUM(games_played)::int AS games_played,
            SUM(wins)::int AS wins,
            SUM(losses)::int AS losses,
            SUM(draws)::int AS draws
        FROM pair_cells
        GROUP BY deck_a_commander_id
    ),
    all_cells AS (
        SELECT * FROM pair_cells
        UNION ALL
        SELECT * FROM overall_cells
    )
    SELECT
        ac.deck_a_commander_id,
        ac.deck_b_commander_id,
        ac.games_played,
        ac.wins,
        ac.losses,
        ac.draws,
        ROUND(ac.wins::numeric / NULLIF(ac.games_played, 0), 4) AS point_winrate,
        ROUND(wci.ci_low, 4) AS ci_low,
        ROUND(wci.ci_high, 4) AS ci_high
    FROM all_cells ac
    CROSS JOIN LATERAL public.wilson_score_interval(ac.wins, ac.games_played) AS wci
    ORDER BY ac.deck_a_commander_id, ac.deck_b_commander_id NULLS FIRST
$$;

GRANT EXECUTE ON FUNCTION public.wilson_score_interval(INT, INT, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION public.wilson_score_interval(INT, INT, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION public.wilson_score_interval(INT, INT, NUMERIC) TO service_role;

GRANT EXECUTE ON FUNCTION public.get_winrate_matrix(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION public.get_winrate_matrix(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_winrate_matrix(INT, INT) TO service_role;
