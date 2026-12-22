-- Migration: Pod Metrics Function (threat score + survivability)
-- Required by: /winrates matrix page + /commanders/[id] badges (#146, #148)
--
-- Adds get_pod_metrics(top_n, days_back), returning per-commander:
--   threat_score   = P(wins the pod | at the table)
--   survivability  = P(makes "top two" | at the table)
--
-- Both use the Wilson 95% CI helper from 20261222000000 and the same
-- top_commanders_by_metashare() cutoff as get_winrate_matrix, so #147/#148
-- agree on "who's in the matrix" for a given (top_n, days_back).
--
-- Known data-model limitation (documented per #148's instructions): the
-- schema (game_participants.result) only records 'win' / 'loss' / 'draw' /
-- 'bye' per pod -- there is no 2nd/3rd/4th finishing-position column, and
-- the TopDeck.gg source data itself does not report one (ingest.py derives
-- result_text from a single winner_id / "Draw" sentinel -- see
-- src/ingest.py). A literal "did this deck finish exactly 2nd" therefore
-- cannot be derived from this data.
--
-- survivability is implemented as the "won-or-drew" rate: P(result IN
-- ('win','draw') | at the table). A whole-pod draw (games.is_draw) means
-- every remaining player was still alive when the round timed out, which is
-- a reasonable proxy for "survived to the end" even though it can't
-- distinguish 2nd/3rd/4th among them. This still differentiates control/stax
-- decks (which go to time more often) from decks that win or die cleanly,
-- which is the behavior #148 is trying to surface -- but it is an
-- approximation of "top two" rather than a literal one, and should be
-- revisited if finishing-position data ever becomes available upstream.

CREATE OR REPLACE FUNCTION get_pod_metrics(
    p_top_n INT DEFAULT 30,
    p_days_back INT DEFAULT 180
)
RETURNS TABLE (
    commander_id UUID,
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
    WITH top_commanders AS MATERIALIZED (
        SELECT * FROM top_commanders_by_metashare(p_top_n, p_days_back)
    ),
    pod_stats AS (
        SELECT
            tc.commander_id,
            tc.games_played AS pods_present,
            tc.wins,
            -- "top two" proxy: won or drew (see leading comment).
            (tc.wins + tc.draws) AS top_two
        FROM top_commanders tc
    )
    SELECT
        ps.commander_id,
        ps.pods_present,
        ps.wins,
        ps.top_two,
        ROUND(ps.wins::NUMERIC / ps.pods_present, 4) AS threat_score,
        threat_wci.ci_low AS threat_ci_low,
        threat_wci.ci_high AS threat_ci_high,
        ROUND(ps.top_two::NUMERIC / ps.pods_present, 4) AS survivability,
        surv_wci.ci_low AS survivability_ci_low,
        surv_wci.ci_high AS survivability_ci_high,
        -- Same tiered sample-size heuristic as get_commander_matchups
        -- (20260121200000), evaluated against threat_score vs the 4-player
        -- random baseline of 0.25, so the flag is consistent across RPCs.
        CASE
            WHEN ps.pods_present >= 30 THEN TRUE
            WHEN ps.pods_present >= 20 AND ABS(ps.wins::NUMERIC / ps.pods_present - 0.25) > 0.10 THEN TRUE
            WHEN ps.pods_present >= 10 AND ABS(ps.wins::NUMERIC / ps.pods_present - 0.25) > 0.15 THEN TRUE
            ELSE FALSE
        END AS is_statistically_significant
    FROM pod_stats ps
    CROSS JOIN LATERAL wilson_confidence_interval(ps.wins, ps.pods_present) AS threat_wci
    CROSS JOIN LATERAL wilson_confidence_interval(ps.top_two, ps.pods_present) AS surv_wci
    ORDER BY ps.commander_id;
END;
$$ LANGUAGE plpgsql STABLE;

GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO service_role;
