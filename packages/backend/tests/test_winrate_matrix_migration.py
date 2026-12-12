"""Tests for get_winrate_matrix (#147).

Two layers, matching this repo's existing migration-testing convention (see
test_supabase_migration_integrity.py):

  * WinrateMatrixMigrationStaticTests -- static assertions against the
    migration SQL text. No database needed; always runs.
  * WinrateMatrixIntegrationTests -- seeds a small fixture into a live
    Postgres and calls the real RPC. Requires the local Supabase stack this
    repo's CI already starts before running unit tests (see
    .github/workflows/ci-backend.yml); skips cleanly otherwise.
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
WINRATE_MATRIX_MIGRATION = MIGRATIONS_DIR / "20261212000000_winrate_matrix_function.sql"


class WinrateMatrixMigrationStaticTests(unittest.TestCase):
    def setUp(self) -> None:
        self.sql = WINRATE_MATRIX_MIGRATION.read_text()

    def test_defines_wilson_confidence_interval_helper(self) -> None:
        self.assertIn("CREATE OR REPLACE FUNCTION wilson_confidence_interval(", self.sql)
        self.assertIn("RETURNS TABLE (ci_low NUMERIC, ci_high NUMERIC)", self.sql)

    def test_defines_shared_top_n_by_metashare_helper(self) -> None:
        self.assertIn("CREATE OR REPLACE FUNCTION top_commanders_by_metashare(", self.sql)
        self.assertIn("top_n INT DEFAULT 30", self.sql)
        self.assertIn("days_back INT DEFAULT 180", self.sql)

    def test_defines_get_winrate_matrix_with_documented_signature(self) -> None:
        self.assertIn(
            "CREATE OR REPLACE FUNCTION get_winrate_matrix(\n"
            "    top_n INT DEFAULT 30,\n"
            "    days_back INT DEFAULT 180\n"
            ")",
            self.sql,
        )
        for column in (
            "deck_a_commander_id UUID",
            "deck_b_commander_id UUID",
            "games_played INT",
            "wins INT",
            "losses INT",
            "draws INT",
            "point_winrate NUMERIC",
            "ci_low NUMERIC",
            "ci_high NUMERIC",
        ):
            self.assertIn(column, self.sql)

    def test_get_winrate_matrix_reuses_wilson_helper_without_duplicating_math(self) -> None:
        rpc_start = self.sql.index("CREATE OR REPLACE FUNCTION get_winrate_matrix(")
        rpc_body = self.sql[rpc_start:]
        self.assertIn("wilson_confidence_interval(mcc.mc_ci_successes, mcc.mc_games)", rpc_body)
        self.assertIn("wilson_confidence_interval(cs.cs_wins::NUMERIC, cs.cs_games_played)", rpc_body)
        # The Wilson formula itself (the sqrt term) must not be reimplemented
        # inline in the RPC -- it must only ever appear inside the shared
        # wilson_confidence_interval() helper, defined earlier in this file.
        self.assertNotIn("SQRT(", rpc_body)

    def test_self_matchup_cells_are_forced_to_exactly_fifty_percent(self) -> None:
        self.assertIn("WHEN mc.mc_deck_a = mc.mc_deck_b THEN 0.5::NUMERIC", self.sql)
        self.assertIn("WHEN mc.mc_deck_a = mc.mc_deck_b THEN mc.mc_games / 2.0", self.sql)

    def test_excludes_bye_results_from_both_sides_of_a_matchup(self) -> None:
        self.assertIn("gp.result <> 'bye'", self.sql)
        self.assertIn("opp_gp.result <> 'bye'", self.sql)

    def test_excludes_unfinished_games_everywhere_status_is_checked(self) -> None:
        # An ongoing tournament's in-progress pod still gets game_participants
        # rows written by ingestion (see is_draw_winner_id() in ingest.py), so
        # gp.result <> 'bye' alone doesn't exclude it -- g.status = 'Completed'
        # must gate every aggregation and the shared ranking helper.
        self.assertEqual(self.sql.count("g.status = 'Completed'"), 3)

    def test_overall_rows_have_null_deck_b(self) -> None:
        self.assertIn("NULL::UUID,", self.sql)

    def test_grants_execute_to_standard_roles(self) -> None:
        for fn in (
            "wilson_confidence_interval(NUMERIC, NUMERIC, NUMERIC)",
            "top_commanders_by_metashare(INT, INT)",
            "get_winrate_matrix(INT, INT)",
        ):
            for role in ("anon", "authenticated", "service_role"):
                self.assertIn(f"GRANT EXECUTE ON FUNCTION {fn} TO {role};", self.sql)


class WinrateMatrixIntegrationTests(unittest.TestCase):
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
        self.conn.rollback()  # discard every fixture write; nothing persists

    def _rows_by_pair(self, top_n: int = 30, days_back: int = 180) -> dict:
        self.cur.execute("SELECT * FROM get_winrate_matrix(%s, %s)", (top_n, days_back))
        columns = [d.name for d in self.cur.description]
        return {
            (row[columns.index("deck_a_commander_id")], row[columns.index("deck_b_commander_id")]): dict(
                zip(columns, row, strict=True)
            )
            for row in self.cur.fetchall()
        }

    def test_pairwise_cells_match_hand_computed_values(self) -> None:
        rows = self._rows_by_pair()
        for (deck_a, deck_b), expected in self.fixture["expected_cells"].items():
            row = rows[(deck_a, deck_b)]
            self.assertEqual(row["games_played"], expected["games"])
            self.assertEqual(row["wins"], expected["wins"])
            self.assertEqual(row["losses"], expected["losses"])
            self.assertEqual(row["draws"], expected["draws"])
            self.assertAlmostEqual(float(row["point_winrate"]), expected["winrate"], places=4)

    def test_overall_rows_match_hand_computed_aggregates(self) -> None:
        rows = self._rows_by_pair()
        for commander_id, expected in self.fixture["expected_overall"].items():
            row = rows[(commander_id, None)]
            self.assertEqual(row["games_played"], expected["games"])
            self.assertEqual(row["wins"], expected["wins"])
            self.assertEqual(row["losses"], expected["losses"])
            self.assertEqual(row["draws"], expected["draws"])
            self.assertAlmostEqual(float(row["point_winrate"]), expected["winrate"], places=4)

    def test_self_matchup_cell_is_exactly_fifty_percent_despite_uneven_raw_tally(self) -> None:
        rows = self._rows_by_pair()
        commander_a = self.fixture["commander_a"]
        mirror_row = rows[(commander_a, commander_a)]
        # Raw tally is 4 wins / 4 losses / 2 draws out of 10 -- 40%, not 50% --
        # but the mirror-cell convention forces the reported rate to 50%.
        self.assertEqual(float(mirror_row["point_winrate"]), 0.5)
        self.assertEqual(mirror_row["games_played"], 10)
        self.assertEqual(mirror_row["wins"], 4)
        self.assertEqual(mirror_row["losses"], 4)
        self.assertEqual(mirror_row["draws"], 2)
        # CI should straddle 0.5 symmetrically.
        self.assertLess(float(mirror_row["ci_low"]), 0.5)
        self.assertGreater(float(mirror_row["ci_high"]), 0.5)

    def test_empty_cells_are_omitted_not_returned_as_null(self) -> None:
        rows = self._rows_by_pair()
        for pair in self.fixture["no_cells_for"]:
            self.assertNotIn(pair, rows)

    def test_row_count_is_bounded_by_n_times_n_plus_one(self) -> None:
        self.cur.execute("SELECT * FROM get_winrate_matrix(3, 180)")
        # 3 commanders in the fixture -> at most 3 * (3 + 1) = 12 rows.
        self.assertLessEqual(len(self.cur.fetchall()), 12)

    def test_overall_rows_reconcile_with_get_commander_matchups(self) -> None:
        commander_a = self.fixture["commander_a"]
        self.cur.execute(
            "SELECT games_played, wins FROM get_commander_matchups(%s, 50, 0, 0)",
            (commander_a,),
        )
        total_games = 0
        total_wins = 0
        for games_played, wins in self.cur.fetchall():
            total_games += games_played
            total_wins += wins

        rows = self._rows_by_pair()
        overall = rows[(commander_a, None)]
        self.assertEqual(total_games, overall["games_played"])
        self.assertEqual(total_wins, overall["wins"])


class WinrateMatrixDuplicateCommanderPilotRegressionTests(unittest.TestCase):
    """Regression coverage for the Codex-reported bug on PR #395: a pod
    seating more than one pilot of the same commander must not inflate a
    matchup cell's games_played by double-counting the focal player's own
    single outcome once per same-commander opponent seat."""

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

    def test_duplicate_opponent_commander_in_one_pod_is_not_double_counted(self) -> None:
        self.cur.execute("SELECT * FROM get_winrate_matrix(10, 180)")
        columns = [d.name for d in self.cur.description]
        rows = {
            (row[columns.index("deck_a_commander_id")], row[columns.index("deck_b_commander_id")]): dict(
                zip(columns, row, strict=True)
            )
            for row in self.cur.fetchall()
        }
        for (deck_a, deck_b), expected in self.fixture["expected_cells"].items():
            row = rows[(deck_a, deck_b)]
            self.assertEqual(row["games_played"], expected["games"])
            self.assertEqual(row["wins"], expected["wins"])
            self.assertEqual(row["losses"], expected["losses"])
            self.assertAlmostEqual(float(row["point_winrate"]), expected["winrate"], places=4)


class WinrateMatrixUnfinishedGameRegressionTests(unittest.TestCase):
    """Regression coverage for the Codex-reported bug on PR #395: an
    unfinished (non-'Completed') pod must not affect commander selection or
    any reported matchup outcome."""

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

    def test_unfinished_pod_is_excluded_from_the_matchup_cell(self) -> None:
        self.cur.execute("SELECT * FROM get_winrate_matrix(10, 180)")
        columns = [d.name for d in self.cur.description]
        rows = {
            (row[columns.index("deck_a_commander_id")], row[columns.index("deck_b_commander_id")]): dict(
                zip(columns, row, strict=True)
            )
            for row in self.cur.fetchall()
        }
        for (deck_a, deck_b), expected in self.fixture["expected_cells"].items():
            row = rows[(deck_a, deck_b)]
            self.assertEqual(row["games_played"], expected["games"])
            self.assertEqual(row["wins"], expected["wins"])
            self.assertEqual(row["losses"], expected["losses"])
            self.assertEqual(row["draws"], expected["draws"])


if __name__ == "__main__":
    unittest.main()
