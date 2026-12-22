-- Migration: Meta-Share-Weighted Expected Value (EV) Function
-- Required by: /winrates matrix page (#146, #149)
--
-- Adds get_commander_meta_ev(top_n, days_back, min_triple_obs), returning a
-- single sortable "good in *this* meta" number per top-N commander:
--
--   EV(deck) = sum over observed 3-opponent pod compositions of
--              P(composition | deck) * winrate(deck | composition)
--
-- This depends on get_winrate_matrix (20261222000000): the pairwise cells it
-- returns are reused directly (via get_winrate_matrix(...) itself) as the
-- fallback estimator below, rather than re-deriving pairwise matchup SQL.
--
-- Meta assumption (documented per #149's acceptance criteria):
-- composition probability is EMPIRICAL and PER-DECK -- for each top-N
-- commander, we look at the actual 3-opponent compositions (restricted to
-- other top-N commanders) it has really faced in the window, weighted by
-- how often it really faced each one. We deliberately do NOT model
-- opponent presence as independent random draws from the overall metashare
-- (an i.i.d./"multinomial" model): real pods are correlated by swiss
-- pairings, regional metas and bracket seeding, so a theoretical
-- independence assumption would misrepresent which compositions a deck
-- actually sees.
--
-- Where this differs from plain OVERALL winrate (get_winrate_matrix's
-- deck_b_commander_id IS NULL row) is the SPARSITY FALLBACK: a specific
-- opponent-triple with fewer than `min_triple_obs` (default 10)
-- observations is too noisy to trust on its own, so its contribution is
-- replaced with the mean of the deck's three pairwise point_winrates
-- (against each opponent in that triple, from get_winrate_matrix) instead
-- of its raw small-sample win rate. This denoises exactly the failure mode
-- #149 describes: a deck that got lucky in a handful of games against a
-- rare trio no longer has that luck inflate its headline number.
--
-- composition_coverage = fraction of a deck's EV-eligible pods whose
-- 3-opponent composition cleared `min_triple_obs` on its own (i.e. did NOT
-- need the fallback). The UI can warn when this is low.
--
-- Model limitation: a pod only contributes to a deck's EV sample when all
-- 3 of its opponents are also in the top-N field (so the 3-opponent
-- identity is fully known within the matrix's scope). Pods with one or more
-- opponents outside the top-N are excluded from the EV computation for that
-- deck; this mirrors get_winrate_matrix's own top-N x top-N scope.

CREATE OR REPLACE FUNCTION get_commander_meta_ev(
    p_top_n INT DEFAULT 30,
    p_days_back INT DEFAULT 180,
    p_min_triple_obs INT DEFAULT 10
)
RETURNS TABLE (
    commander_id UUID,
    meta_ev NUMERIC,
    meta_ev_ci_low NUMERIC,
    meta_ev_ci_high NUMERIC,
    composition_coverage NUMERIC
) AS $$
BEGIN
    RETURN QUERY
    WITH top_commanders AS MATERIALIZED (
        SELECT * FROM top_commanders_by_metashare(p_top_n, p_days_back)
    ),
    pairwise AS MATERIALIZED (
        SELECT
            gwm.deck_a_commander_id,
            gwm.deck_b_commander_id,
            gwm.point_winrate,
            gwm.ci_low,
            gwm.ci_high
        FROM get_winrate_matrix(p_top_n, p_days_back) gwm
        WHERE gwm.deck_b_commander_id IS NOT NULL
          AND gwm.deck_a_commander_id != gwm.deck_b_commander_id
    ),
    -- Every top-N commander's pod occurrences in the window, tagged with the
    -- sorted triple of its (exactly 3) co-participant commanders, when all
    -- three of those co-participants are also in the top-N field.
    pod_occurrences AS (
        SELECT
            gp.id AS participant_id,
            te.commander_id AS deck_id,
            gp.result,
            (
                SELECT array_agg(opp_te.commander_id ORDER BY opp_te.commander_id)
                FROM game_participants opp_gp
                JOIN tournament_entries opp_te ON opp_gp.entry_id = opp_te.id
                WHERE opp_gp.game_id = gp.game_id
                  AND opp_gp.id != gp.id
                  AND opp_gp.result != 'bye'
                  AND opp_te.commander_id IN (SELECT tc.commander_id FROM top_commanders tc)
            ) AS opponent_triple
        FROM game_participants gp
        JOIN tournament_entries te ON gp.entry_id = te.id
        JOIN games g ON gp.game_id = g.id
        JOIN tournaments t ON g.tournament_id = t.id
        WHERE gp.result != 'bye'
          AND t.start_date >= now() - make_interval(days => p_days_back)
          AND te.commander_id IN (SELECT tc.commander_id FROM top_commanders tc)
    ),
    valid_pods AS (
        SELECT *
        FROM pod_occurrences
        WHERE opponent_triple IS NOT NULL AND array_length(opponent_triple, 1) = 3
    ),
    triple_stats AS (
        SELECT
            deck_id,
            opponent_triple,
            COUNT(*)::BIGINT AS games_played,
            COUNT(*) FILTER (WHERE result = 'win')::BIGINT AS wins
        FROM valid_pods
        GROUP BY deck_id, opponent_triple
    ),
    -- Fallback estimate for sparse triples: mean of the deck's pairwise
    -- point_winrate / CI bounds against each of the 3 opponents in the triple.
    triple_fallback AS (
        SELECT
            ts.deck_id,
            ts.opponent_triple,
            ts.games_played,
            ts.wins,
            AVG(pw.point_winrate) AS fallback_rate,
            AVG(pw.ci_low) AS fallback_ci_low,
            AVG(pw.ci_high) AS fallback_ci_high
        FROM triple_stats ts
        CROSS JOIN LATERAL unnest(ts.opponent_triple) AS opponent_id
        JOIN pairwise pw ON pw.deck_a_commander_id = ts.deck_id AND pw.deck_b_commander_id = opponent_id
        GROUP BY ts.deck_id, ts.opponent_triple, ts.games_played, ts.wins
    ),
    triple_estimates AS (
        SELECT
            deck_id,
            games_played,
            (games_played >= p_min_triple_obs) AS is_reliable,
            CASE
                WHEN games_played >= p_min_triple_obs THEN ROUND(wins::NUMERIC / games_played, 4)
                ELSE ROUND(fallback_rate, 4)
            END AS rate,
            CASE WHEN games_played >= p_min_triple_obs THEN
                (SELECT ci_low FROM wilson_confidence_interval(wins, games_played))
            ELSE fallback_ci_low END AS ci_low,
            CASE WHEN games_played >= p_min_triple_obs THEN
                (SELECT ci_high FROM wilson_confidence_interval(wins, games_played))
            ELSE fallback_ci_high END AS ci_high
        FROM triple_fallback
    ),
    deck_ev AS (
        SELECT
            te.deck_id,
            SUM(te.games_played) AS ev_sample_size,
            SUM(te.games_played * te.rate) / NULLIF(SUM(te.games_played), 0) AS meta_ev,
            SUM(te.games_played * te.ci_low) / NULLIF(SUM(te.games_played), 0) AS meta_ev_ci_low,
            SUM(te.games_played * te.ci_high) / NULLIF(SUM(te.games_played), 0) AS meta_ev_ci_high,
            SUM(te.games_played) FILTER (WHERE te.is_reliable)::NUMERIC
                / NULLIF(SUM(te.games_played), 0) AS composition_coverage
        FROM triple_estimates te
        GROUP BY te.deck_id
    )
    SELECT
        tc.commander_id,
        ROUND(de.meta_ev, 4) AS meta_ev,
        ROUND(de.meta_ev_ci_low, 4) AS meta_ev_ci_low,
        ROUND(de.meta_ev_ci_high, 4) AS meta_ev_ci_high,
        ROUND(de.composition_coverage, 4) AS composition_coverage
    FROM top_commanders tc
    JOIN deck_ev de ON de.deck_id = tc.commander_id
    ORDER BY tc.commander_id;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION get_commander_meta_ev(INT, INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_commander_meta_ev(INT, INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_commander_meta_ev(INT, INT, INT) TO service_role;
