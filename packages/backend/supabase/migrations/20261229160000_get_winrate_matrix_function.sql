-- Migration: Winrate Matrix RPC
-- Required by: /winrates matrix page (#146); this RPC is #147 in that chain.
--
-- Returns pairwise matchup rows across the top-N commanders by metashare in
-- a trailing window, plus one OVERALL row per commander (opponent id NULL)
-- aggregating that commander's results against the full field. Every row's
-- games_played counts distinct games, not opponent encounters, so a pod
-- with multiple players on the same commander (mirror or otherwise) never
-- turns one real game into several independent-looking trials. Each row
-- carries a Wilson 95% confidence interval on its point winrate so sparse
-- cells self-flag in the UI instead of needing a separate "low sample" flag.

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
DECLARE
    v_z NUMERIC := 1.959963985;  -- z for a 95% two-sided Wilson interval
BEGIN
    RETURN QUERY
    WITH windowed_entries AS (
        -- Upper-bounded at CURRENT_DATE to match the guard
        -- 20260815000000_exclude_future_dated_tournaments.sql added to
        -- commander_stats/commander_weekly_trends/commander_monthly_trends:
        -- a known future-dated practice event (start_date 2030-10-26, 32
        -- entries) is still in the database by design (schema-only fix, no
        -- data deleted), and a lower-bound-only window would let it into
        -- the top-N ranking and win-rate math here too.
        SELECT te.id, te.commander_id
        FROM tournament_entries te
        JOIN tournaments t ON t.id = te.tournament_id
        WHERE t.start_date >= NOW() - (p_days_back || ' days')::INTERVAL
          AND t.start_date::date <= CURRENT_DATE
    ),
    top_commanders AS (
        SELECT we.commander_id, c.name AS commander_name
        FROM windowed_entries we
        JOIN commanders c ON c.id = we.commander_id
        GROUP BY we.commander_id, c.name
        ORDER BY COUNT(*) DESC
        LIMIT p_top_n
    ),
    my_games AS (
        -- One row per (my entry, game) the entry actually played, regardless
        -- of pod size or how many opponents it had. This is the basis for
        -- OVERALL below: joining straight to opponents would give each game
        -- as many rows as it has opponents (3 in a 4-player pod), inflating
        -- the apparent sample size the Wilson interval treats as independent
        -- trials, and would silently drop mirror pods from the full-field
        -- rollup (see cell_stats' same-commander exclusion, which only
        -- applies to the matrix cells, not to this per-game aggregate).
        SELECT
            te.id AS entry_id,
            te.commander_id AS deck_a_id,
            gp.game_id,
            gp.result AS my_result
        FROM windowed_entries we
        JOIN tournament_entries te ON te.id = we.id
        JOIN game_participants gp ON gp.entry_id = te.id
        JOIN games g ON g.id = gp.game_id
        WHERE g.status = 'Completed'
          AND gp.result != 'bye'
          AND te.commander_id IN (SELECT commander_id FROM top_commanders)
    ),
    pairwise AS (
        -- One row per (my entry, game, opponent commander) within a
        -- completed game, deduplicated with DISTINCT: a pod can seat two
        -- players on the same opponent commander, and without the dedupe
        -- that single game would contribute two independent-looking trials
        -- to the A-vs-B cell (same bug as my_games fixes for OVERALL, just
        -- scoped to one opponent commander instead of all of them).
        SELECT DISTINCT
            mg.deck_a_id,
            mg.game_id,
            mg.entry_id,
            opp_te.commander_id AS deck_b_id,
            mg.my_result
        FROM my_games mg
        JOIN game_participants opp_gp ON opp_gp.game_id = mg.game_id AND opp_gp.entry_id != mg.entry_id
        JOIN tournament_entries opp_te ON opp_te.id = opp_gp.entry_id
        WHERE opp_gp.result != 'bye'
          AND opp_te.commander_id != mg.deck_a_id
    ),
    cell_stats AS (
        -- Row x column cells: both decks in the top-N.
        SELECT
            deck_a_id,
            deck_b_id,
            COUNT(*)::BIGINT AS games_played,
            COUNT(*) FILTER (WHERE my_result = 'win')::BIGINT AS wins,
            COUNT(*) FILTER (WHERE my_result = 'loss')::BIGINT AS losses,
            COUNT(*) FILTER (WHERE my_result = 'draw')::BIGINT AS draws
        FROM pairwise
        WHERE deck_b_id IN (SELECT commander_id FROM top_commanders)
        GROUP BY deck_a_id, deck_b_id
    ),
    overall_stats AS (
        -- OVERALL row: each top-N deck's real per-game record against the
        -- full field (including mirror pods), counting every game once.
        SELECT
            deck_a_id,
            NULL::UUID AS deck_b_id,
            COUNT(*)::BIGINT AS games_played,
            COUNT(*) FILTER (WHERE my_result = 'win')::BIGINT AS wins,
            COUNT(*) FILTER (WHERE my_result = 'loss')::BIGINT AS losses,
            COUNT(*) FILTER (WHERE my_result = 'draw')::BIGINT AS draws
        FROM my_games
        GROUP BY deck_a_id
    ),
    combined AS (
        SELECT * FROM cell_stats
        UNION ALL
        SELECT * FROM overall_stats
    ),
    scored AS (
        SELECT
            combined.*,
            combined.games_played::NUMERIC AS n,
            combined.wins::NUMERIC / combined.games_played AS phat,
            v_z * v_z AS z2
        FROM combined
    )
    SELECT
        scored.deck_a_id AS deck_a_commander_id,
        a.commander_name AS deck_a_commander_name,
        scored.deck_b_id AS deck_b_commander_id,
        b.commander_name AS deck_b_commander_name,
        scored.games_played,
        scored.wins,
        scored.losses,
        scored.draws,
        ROUND(scored.phat, 4) AS point_winrate,
        -- Wilson score interval; every term here is NUMERIC (never `^` on an
        -- int/bigint operand, which Postgres resolves to double precision
        -- and breaks the numeric ROUND(..., 4) below).
        ROUND(GREATEST(0, (
            scored.phat + scored.z2 / (2 * scored.n)
            - v_z * SQRT(scored.phat * (1 - scored.phat) / scored.n + scored.z2 / (4 * scored.n * scored.n))
        ) / (1 + scored.z2 / scored.n)), 4) AS ci_low,
        ROUND(LEAST(1, (
            scored.phat + scored.z2 / (2 * scored.n)
            + v_z * SQRT(scored.phat * (1 - scored.phat) / scored.n + scored.z2 / (4 * scored.n * scored.n))
        ) / (1 + scored.z2 / scored.n)), 4) AS ci_high
    FROM scored
    JOIN top_commanders a ON a.commander_id = scored.deck_a_id
    LEFT JOIN top_commanders b ON b.commander_id = scored.deck_b_id
    ORDER BY scored.deck_a_id, scored.deck_b_id NULLS FIRST;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO service_role;
