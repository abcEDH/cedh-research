-- Migration: Pod Metrics Function (#148)
-- Required by: Frontend /winrates explorer (#146, #149-#151)
--
-- Adds get_pod_metrics(top_n, days_back): per-commander "threat score"
-- (P(win | at table)) and "survivability" (P(top-2 finish | at table)) for
-- the top-N commanders by metashare, each with sample size and a Wilson 95%
-- CI. Reuses wilson_confidence_interval() and top_commanders_by_metashare()
-- from 20261212000000_winrate_matrix_function.sql (#147) rather than
-- reimplementing either -- see that migration's header.
--
-- -----------------------------------------------------------------------
-- IMPORTANT DATA-MODEL CAVEAT -- "top two" is approximated, not exact
-- -----------------------------------------------------------------------
-- game_participants.result is constrained to ('win', 'loss', 'draw', 'bye')
-- (20260110000001_initial_schema.sql) and games.is_draw documents that a
-- 'draw' result means *all four* players at the table drew -- there is no
-- column anywhere in this schema that records a finer finish/placement
-- (1st/2nd/3rd/4th) for the players who did not win. In other words: the
-- ingested data cannot distinguish "lost in 2nd" from "lost in 4th".
--
-- Given that constraint, this migration defines a pod's "top two" finish as
-- `result IN ('win', 'draw')`, i.e. "did not take an outright loss". This
-- is the closest derivable proxy available from game_participants.result,
-- and keeps survivability >= threat_score by construction (a win always
-- counts toward both). It is *not* a true top-2-of-4 placement, since an
-- ordinary 4-player pod only ever produces one winner and three losers (no
-- 2nd/3rd/4th distinction) -- draws are the only way more than one seat
-- avoids an outright loss in the current data model. Teams that want a true
-- top-2 metric need an ingestion/schema change to record per-seat placement
-- (tracked as a follow-up, out of scope here), not something a read-only
-- RPC can recover after the fact.
CREATE OR REPLACE FUNCTION get_pod_metrics(
    top_n INT DEFAULT 30,
    days_back INT DEFAULT 180
)
RETURNS TABLE (
    commander_id UUID,
    pods_present INT,
    wins INT,
    top_two INT,
    threat_score NUMERIC,
    threat_ci_low NUMERIC,
    threat_ci_high NUMERIC,
    survivability NUMERIC,
    survivability_ci_low NUMERIC,
    survivability_ci_high NUMERIC,
    is_statistically_significant BOOLEAN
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
    -- A pod can seat more than one pilot of the same commander (e.g. two
    -- players both on Kinnan). Grouping by (commander_id, game_id) first
    -- collapses those seats into one row per pod per commander *before*
    -- counting presence/wins/top-two, so pods_present measures distinct
    -- pods rather than seats, and a commander "wins"/"survives" a pod if
    -- any of its pilots there did (MAX, not SUM, across seats in that pod).
    pod_rows AS (
        SELECT
            rc.rc_commander_id AS pr_commander_id,
            g.id AS pr_game_id,
            MAX(CASE WHEN gp.result = 'win' THEN 1 ELSE 0 END) AS pr_win,
            MAX(CASE WHEN gp.result IN ('win', 'draw') THEN 1 ELSE 0 END) AS pr_top_two
        FROM ranked_commanders rc
        JOIN tournament_entries te ON te.commander_id = rc.rc_commander_id
        JOIN game_participants gp ON gp.entry_id = te.id
        JOIN games g ON gp.game_id = g.id
        JOIN tournaments t ON g.tournament_id = t.id
        WHERE gp.result <> 'bye'
          AND g.status = 'Completed'
          AND t.start_date >= (NOW() - make_interval(days => days_back))
        GROUP BY rc.rc_commander_id, g.id
    ),
    pod_stats AS (
        SELECT
            pr_commander_id AS ps_commander_id,
            COUNT(*) AS ps_pods_present,
            COALESCE(SUM(pr_win), 0) AS ps_wins,
            COALESCE(SUM(pr_top_two), 0) AS ps_top_two
        FROM pod_rows
        GROUP BY pr_commander_id
    )
    SELECT
        ps.ps_commander_id,
        ps.ps_pods_present::INT,
        ps.ps_wins::INT,
        ps.ps_top_two::INT,
        ROUND(ps.ps_wins::NUMERIC / NULLIF(ps.ps_pods_present, 0), 4) AS threat_score,
        threat_ci.lo,
        threat_ci.hi,
        ROUND(ps.ps_top_two::NUMERIC / NULLIF(ps.ps_pods_present, 0), 4) AS survivability,
        survivability_ci.lo,
        survivability_ci.hi,
        -- Significance convention mirrors get_commander_matchups
        -- (20260121200000_topdeck_handle_and_matchup_enhancements.sql):
        --   >= 30 pods  : always significant
        --   20-29 pods  : significant if threat_score deviates > 10% from
        --                 the 4-player-pod expected win rate (25%)
        --   10-19 pods  : significant only for extreme outliers (> 15%)
        --   <  10 pods  : never significant
        -- threat_score (not survivability) drives this flag, since it is
        -- the direct analog of get_commander_matchups' win_rate and that
        -- RPC only ever had one expected baseline (0.25) to key off.
        CASE
            WHEN ps.ps_pods_present >= 30 THEN TRUE
            WHEN ps.ps_pods_present >= 20
                AND ABS(ps.ps_wins::NUMERIC / NULLIF(ps.ps_pods_present, 0) - 0.25) > 0.10 THEN TRUE
            WHEN ps.ps_pods_present >= 10
                AND ABS(ps.ps_wins::NUMERIC / NULLIF(ps.ps_pods_present, 0) - 0.25) > 0.15 THEN TRUE
            ELSE FALSE
        END AS is_statistically_significant
    FROM pod_stats ps
    CROSS JOIN LATERAL wilson_confidence_interval(ps.ps_wins::NUMERIC, ps.ps_pods_present) AS threat_ci(lo, hi)
    CROSS JOIN LATERAL wilson_confidence_interval(ps.ps_top_two::NUMERIC, ps.ps_pods_present) AS survivability_ci(lo, hi)
    ORDER BY ps.ps_pods_present DESC, ps.ps_commander_id;
END;
$$;

GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO anon;
GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO authenticated;
GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO service_role;
