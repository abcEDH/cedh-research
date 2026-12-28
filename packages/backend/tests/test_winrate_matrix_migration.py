import math
import unittest
from pathlib import Path

MIGRATIONS_DIR = Path(__file__).resolve().parents[1] / "supabase" / "migrations"
WINRATE_MATRIX_MIGRATION = MIGRATIONS_DIR / "20260919000000_winrate_matrix_rpc.sql"


def wilson_score_interval(successes: int, trials: int, z: float = 1.9599639845400545) -> tuple[float, float]:
    """Python mirror of the `wilson_score_interval` SQL function.

    Kept in lockstep with the SQL so the reference values in issue #147
    ("wins=50, games=100 -> ~40.4%, 59.6%") are covered by a fast unit test
    that doesn't require a live Postgres instance.
    """
    if trials <= 0:
        raise ValueError("trials must be positive")

    phat = successes / trials
    denom = 1 + (z**2) / trials
    center = phat + (z**2) / (2 * trials)
    adj = z * math.sqrt((phat * (1 - phat) + (z**2) / (4 * trials)) / trials)

    return (max(0.0, (center - adj) / denom), min(1.0, (center + adj) / denom))


class WilsonScoreIntervalTests(unittest.TestCase):
    def test_matches_reference_values_from_issue_147(self) -> None:
        ci_low, ci_high = wilson_score_interval(50, 100)

        self.assertAlmostEqual(ci_low, 0.4038, places=3)
        self.assertAlmostEqual(ci_high, 0.5962, places=3)

    def test_small_sample_has_wider_interval_than_large_sample_at_same_winrate(self) -> None:
        small_low, small_high = wilson_score_interval(5, 10)
        large_low, large_high = wilson_score_interval(500, 1000)

        self.assertLess(small_low, large_low)
        self.assertGreater(small_high, large_high)

    def test_interval_stays_within_unit_bounds(self) -> None:
        ci_low, ci_high = wilson_score_interval(10, 10)

        self.assertGreaterEqual(ci_low, 0.0)
        self.assertLessEqual(ci_high, 1.0)


class WinrateMatrixMigrationTests(unittest.TestCase):
    def test_migration_defines_shared_wilson_helper_and_rpc(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        self.assertIn("CREATE OR REPLACE FUNCTION wilson_score_interval(", sql)
        self.assertIn("RETURNS TABLE (ci_low NUMERIC, ci_high NUMERIC)", sql)
        self.assertIn("CREATE OR REPLACE FUNCTION get_winrate_matrix(", sql)
        self.assertIn("p_top_n INT DEFAULT 30", sql)
        self.assertIn("p_days_back INT DEFAULT 180", sql)

    def test_rpc_grants_execute_to_all_postgrest_roles(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        for role in ("anon", "authenticated", "service_role"):
            self.assertIn(f"GRANT EXECUTE ON FUNCTION get_winrate_matrix(INT, INT) TO {role};", sql)
            self.assertIn(f"GRANT EXECUTE ON FUNCTION wilson_score_interval(BIGINT, BIGINT, NUMERIC) TO {role};", sql)

    def test_mirror_cells_are_hardcoded_to_fifty_percent(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        self.assertIn("WHEN s.is_mirror THEN 0.5::NUMERIC", sql)

    def test_overall_rows_use_null_deck_b(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        self.assertIn("NULL::UUID AS deck_b_id", sql)

    def test_bye_results_are_excluded_from_the_metashare_window(self) -> None:
        sql = WINRATE_MATRIX_MIGRATION.read_text()

        self.assertIn("gp.result != 'bye'", sql)


if __name__ == "__main__":
    unittest.main()
