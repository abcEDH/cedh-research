import math
import unittest
from pathlib import Path

MIGRATIONS_DIR = Path(__file__).resolve().parents[1] / "supabase" / "migrations"
WINRATE_MATRIX_MIGRATION = MIGRATIONS_DIR / "20261220000000_winrate_matrix_rpc.sql"


def wilson_score_interval(wins: float, n: float, z: float = 1.959963985) -> tuple[float, float]:
    """Python port of the `wilson_score_interval` SQL function, for reference-value testing.

    No local Postgres is available in this environment, so this mirrors the migration's
    formula to pin its correctness; it does not execute the SQL itself.
    """
    if n <= 0:
        return (None, None)

    phat = wins / n
    denominator = 1 + (z**2) / n
    center = phat + (z**2) / (2 * n)
    margin = z * math.sqrt((phat * (1 - phat) / n) + (z**2) / (4 * n**2))

    return (max(0.0, (center - margin) / denominator), min(1.0, (center + margin) / denominator))


class WilsonScoreIntervalTests(unittest.TestCase):
    def test_matches_known_reference_values(self) -> None:
        low, high = wilson_score_interval(50, 100)

        self.assertAlmostEqual(low, 0.404, places=3)
        self.assertAlmostEqual(high, 0.596, places=3)

    def test_is_bounded_to_unit_interval_at_small_samples(self) -> None:
        low, high = wilson_score_interval(1, 1)

        self.assertGreaterEqual(low, 0.0)
        self.assertLessEqual(high, 1.0)

    def test_widens_as_sample_size_shrinks(self) -> None:
        _, high_small_n = wilson_score_interval(5, 10)
        _, high_large_n = wilson_score_interval(50, 100)

        self.assertGreater(high_small_n - 0.5, high_large_n - 0.5)


class WinrateMatrixMigrationIntegrityTests(unittest.TestCase):
    def test_defines_wilson_score_interval_and_matrix_rpc(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        self.assertIn("CREATE OR REPLACE FUNCTION wilson_score_interval(", sql)
        self.assertIn("CREATE OR REPLACE FUNCTION get_winrate_matrix(", sql)
        self.assertIn("p_top_n INT DEFAULT 30", sql)
        self.assertIn("p_days_back INT DEFAULT 180", sql)

    def test_matrix_rpc_returns_documented_columns(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        for column in (
            "deck_a_commander_id UUID",
            "deck_b_commander_id UUID",
            "games_played BIGINT",
            "wins BIGINT",
            "losses BIGINT",
            "draws BIGINT",
            "point_winrate NUMERIC",
            "ci_low NUMERIC",
            "ci_high NUMERIC",
        ):
            self.assertIn(column, sql)

    def test_mirror_cells_are_forced_to_fifty_percent(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        self.assertIn("ROUND(tc.games_played / 2.0)::BIGINT AS wins", sql)
        self.assertIn("tc.commander_id AS deck_a_commander_id,\n            tc.commander_id AS deck_b_commander_id", sql)

        # The integer wins/losses split above rounds for odd sample sizes
        # (e.g. 3 games -> 2/1), which must NOT leak into the reported
        # point_winrate/CI: those have to stay exactly 0.5 regardless of
        # parity. Guard the decoupling, not just the display split.
        self.assertIn("TRUE AS is_mirror", sql)
        self.assertIn("WHEN combined.is_mirror THEN 0.5", sql)

    def test_top_commanders_qualifies_games_played_to_avoid_plpgsql_ambiguity(self) -> None:
        # `games_played` is both a RETURNS TABLE output column on
        # get_winrate_matrix and a column of the commander_games CTE; under
        # the default plpgsql.variable_conflict=error, a bare reference here
        # raises "column reference \"games_played\" is ambiguous" at call
        # time (the migration still applies fine - only invoking the RPC
        # fails). Every reference in this CTE must stay qualified.
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        top_commanders_cte = sql.split("top_commanders AS (", 1)[1].split("pairwise AS (", 1)[0]

        self.assertNotIn("SELECT commander_id, games_played", top_commanders_cte)
        self.assertIn("SELECT cg.commander_id, cg.games_played", top_commanders_cte)
        self.assertIn("ORDER BY cg.games_played DESC, cg.commander_id", top_commanders_cte)

    def test_wilson_score_interval_takes_a_proportion_not_a_wins_count(self) -> None:
        # Signature must accept the proportion directly (not wins/n) so the
        # mirror CASE above can hand it a synthetic phat=0.5 without first
        # rounding to an integer wins count.
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        self.assertIn("p_phat NUMERIC,", sql)
        self.assertIn("wilson_score_interval(c.phat, c.games_played)", sql)
        self.assertNotIn("p_wins", sql)

    def test_excludes_byes_and_uses_tournament_start_date_window(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        self.assertIn("gp.result != 'bye'", sql)
        self.assertIn("t.start_date >= NOW() - (p_days_back || ' days')::INTERVAL", sql)

    def test_grants_execute_to_standard_roles(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        for role in ("anon", "authenticated", "service_role"):
            self.assertIn(f"GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO {role};", sql)


if __name__ == "__main__":
    unittest.main()
