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
