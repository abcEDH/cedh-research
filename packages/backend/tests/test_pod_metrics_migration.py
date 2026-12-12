"""Tests for get_pod_metrics (#148).

Same two-layer structure as test_winrate_matrix_migration.py (#147): static
SQL-text assertions that always run, plus a live-Postgres integration suite
that skips cleanly when no local Supabase stack is reachable.
"""

from __future__ import annotations

import unittest
from pathlib import Path

from _winrate_rpc_fixtures import (
    get_connection,
    seed_duplicate_commander_pilots_fixture,
    seed_three_commander_fixture,
    seed_unfinished_game_fixture,
)

MIGRATIONS_DIR = Path(__file__).resolve().parents[1] / "supabase" / "migrations"
POD_METRICS_MIGRATION = MIGRATIONS_DIR / "20261212000100_pod_metrics_function.sql"


class PodMetricsMigrationStaticTests(unittest.TestCase):
    def setUp(self) -> None:
        self.sql = POD_METRICS_MIGRATION.read_text()

    def test_defines_get_pod_metrics_with_documented_signature(self) -> None:
        self.assertIn(
            "CREATE OR REPLACE FUNCTION get_pod_metrics(\n    top_n INT DEFAULT 30,\n    days_back INT DEFAULT 180\n)",
            self.sql,
        )
        for column in (
            "commander_id UUID",
            "pods_present INT",
            "wins INT",
            "top_two INT",
            "threat_score NUMERIC",
            "threat_ci_low NUMERIC",
            "threat_ci_high NUMERIC",
            "survivability NUMERIC",
            "survivability_ci_low NUMERIC",
            "survivability_ci_high NUMERIC",
            "is_statistically_significant BOOLEAN",
        ):
            self.assertIn(column, self.sql)

    def test_reuses_shared_helpers_instead_of_redefining_them(self) -> None:
        # #148's acceptance criteria: "Wilson CI helper is shared with #147
        # (don't duplicate the math)". This migration must call the helpers
        # from 20261212000000_winrate_matrix_function.sql, not redefine them.
        self.assertNotIn("CREATE OR REPLACE FUNCTION wilson_confidence_interval(", self.sql)
        self.assertNotIn("CREATE OR REPLACE FUNCTION top_commanders_by_metashare(", self.sql)
        self.assertIn("top_commanders_by_metashare(top_n, days_back)", self.sql)
        self.assertIn("wilson_confidence_interval(ps.ps_wins::NUMERIC, ps.ps_pods_present)", self.sql)
        self.assertIn("wilson_confidence_interval(ps.ps_top_two::NUMERIC, ps.ps_pods_present)", self.sql)
        self.assertNotIn("SQRT(", self.sql)

    def test_significance_thresholds_match_get_commander_matchups_convention(self) -> None:
        # Mirrors the tiered heuristic in
        # 20260121200000_topdeck_handle_and_matchup_enhancements.sql:
        # >=30 always significant; 20-29 needs >10% deviation from the 25%
        # 4-player-pod expected win rate; 10-19 needs >15% deviation; else no.
        self.assertIn("WHEN ps.ps_pods_present >= 30 THEN TRUE", self.sql)
        self.assertIn("WHEN ps.ps_pods_present >= 20", self.sql)
        self.assertIn("> 0.10 THEN TRUE", self.sql)
        self.assertIn("WHEN ps.ps_pods_present >= 10", self.sql)
        self.assertIn("> 0.15 THEN TRUE", self.sql)
        self.assertIn("- 0.25)", self.sql)

    def test_top_two_is_derived_from_win_or_draw_result(self) -> None:
        self.assertIn("gp.result IN ('win', 'draw')", self.sql)

    def test_excludes_unfinished_games(self) -> None:
        # Same rationale as the sibling check in
        # test_winrate_matrix_migration.py: an in-progress pod still gets
        # game_participants rows written by ingestion, so this must be an
        # explicit status filter, not inferred from gp.result.
        self.assertIn("g.status = 'Completed'", self.sql)

    def test_documents_the_top_two_data_model_caveat(self) -> None:
        # This is a real, load-bearing limitation (game_participants.result
        # has no 1st/2nd/3rd/4th placement), not just a style choice --
        # make sure the migration keeps explaining it for future readers.
        self.assertIn("IMPORTANT DATA-MODEL CAVEAT", self.sql)

    def test_grants_execute_to_standard_roles(self) -> None:
        for role in ("anon", "authenticated", "service_role"):
            self.assertIn(f"GRANT EXECUTE ON FUNCTION get_pod_metrics(INT, INT) TO {role};", self.sql)


class PodMetricsIntegrationTests(unittest.TestCase):
    conn = None

    @classmethod
    def setUpClass(cls) -> None:
        cls.conn = get_connection()

    @classmethod
    def tearDownClass(cls) -> None:
        if cls.conn is not None:
            cls.conn.close()

    def setUp(self) -> None:
        self.conn.rollback()
        self.cur = self.conn.cursor()
        self.fixture = seed_three_commander_fixture(self.cur)

    def tearDown(self) -> None:
        self.cur.close()
        self.conn.rollback()

    def _rows_by_commander(self, top_n: int = 30, days_back: int = 180) -> dict:
        self.cur.execute("SELECT * FROM get_pod_metrics(%s, %s)", (top_n, days_back))
        columns = [d.name for d in self.cur.description]
        return {row[columns.index("commander_id")]: dict(zip(columns, row, strict=True)) for row in self.cur.fetchall()}

    def test_values_match_hand_computed_sample(self) -> None:
        rows = self._rows_by_commander()
        for commander_id, expected in self.fixture["expected_pod_metrics"].items():
            row = rows[commander_id]
            self.assertEqual(row["pods_present"], expected["pods_present"])
            self.assertEqual(row["wins"], expected["wins"])
            self.assertEqual(row["top_two"], expected["top_two"])
            self.assertAlmostEqual(float(row["threat_score"]), expected["threat_score"], places=4)
            self.assertAlmostEqual(float(row["survivability"]), expected["survivability"], places=4)
            self.assertEqual(
                row["is_statistically_significant"],
                expected["is_statistically_significant"],
            )

    def test_survivability_is_never_below_threat_score(self) -> None:
        # top_two includes every win (win implies "not an outright loss"),
        # so survivability >= threat_score must hold for every commander.
        rows = self._rows_by_commander()
        for row in rows.values():
            self.assertGreaterEqual(float(row["survivability"]), float(row["threat_score"]))

    def test_top_n_selection_matches_get_winrate_matrix(self) -> None:
        # #148's acceptance criteria: both RPCs must agree on "who's in the
        # matrix". Confirm they select the exact same commander_id set for
        # the same (top_n, days_back).
        pod_metrics_ids = set(self._rows_by_commander(top_n=2).keys())

        self.cur.execute("SELECT DISTINCT deck_a_commander_id FROM get_winrate_matrix(2, 180)")
        winrate_matrix_ids = {row[0] for row in self.cur.fetchall()}

        self.assertEqual(pod_metrics_ids, winrate_matrix_ids)
        self.assertEqual(len(pod_metrics_ids), 2)


class PodMetricsDuplicateCommanderPilotRegressionTests(unittest.TestCase):
    """Regression coverage for the Codex-reported bug on PR #395: two pilots
    of the same commander seated in the same pod must count as one
    pods_present, not two, and the commander's win/top-two indicators for
    that pod must be the MAX across its seats there, not a per-seat SUM."""

    conn = None

    @classmethod
    def setUpClass(cls) -> None:
        cls.conn = get_connection()

    @classmethod
    def tearDownClass(cls) -> None:
        if cls.conn is not None:
            cls.conn.close()

    def setUp(self) -> None:
        self.conn.rollback()
        self.cur = self.conn.cursor()
        self.fixture = seed_duplicate_commander_pilots_fixture(self.cur)

    def tearDown(self) -> None:
        self.cur.close()
        self.conn.rollback()

    def test_commander_with_two_pilots_in_one_pod_counts_as_one_pod(self) -> None:
        self.cur.execute("SELECT * FROM get_pod_metrics(10, 180)")
        columns = [d.name for d in self.cur.description]
        rows = {row[columns.index("commander_id")]: dict(zip(columns, row, strict=True)) for row in self.cur.fetchall()}
        for commander_id, expected in self.fixture["expected_pod_metrics"].items():
            row = rows[commander_id]
            self.assertEqual(row["pods_present"], expected["pods_present"])
            self.assertEqual(row["wins"], expected["wins"])
            self.assertEqual(row["top_two"], expected["top_two"])


class PodMetricsUnfinishedGameRegressionTests(unittest.TestCase):
    """Regression coverage for the Codex-reported bug on PR #395: an
    unfinished pod must not count toward pods_present/wins/top_two."""

    conn = None

    @classmethod
    def setUpClass(cls) -> None:
        cls.conn = get_connection()

    @classmethod
    def tearDownClass(cls) -> None:
        if cls.conn is not None:
            cls.conn.close()

    def setUp(self) -> None:
        self.conn.rollback()
        self.cur = self.conn.cursor()
        self.fixture = seed_unfinished_game_fixture(self.cur)

    def tearDown(self) -> None:
        self.cur.close()
        self.conn.rollback()

    def test_unfinished_pod_does_not_count_toward_pod_metrics(self) -> None:
        self.cur.execute("SELECT * FROM get_pod_metrics(10, 180)")
        columns = [d.name for d in self.cur.description]
        rows = {row[columns.index("commander_id")]: dict(zip(columns, row, strict=True)) for row in self.cur.fetchall()}
        for commander_id, expected in self.fixture["expected_pod_metrics"].items():
            row = rows[commander_id]
            self.assertEqual(row["pods_present"], expected["pods_present"])
            self.assertEqual(row["wins"], expected["wins"])
            self.assertEqual(row["top_two"], expected["top_two"])


if __name__ == "__main__":
    unittest.main()
