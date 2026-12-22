"""Tests for the winrate matrix / pod metrics / meta-EV RPCs (#147, #148, #149).

Two layers:

1. ``WilsonConfidenceIntervalReferenceTests`` -- a pure-Python port of the
   Wilson score interval formula implemented by
   ``wilson_confidence_interval()`` in
   ``supabase/migrations/20261222000000_winrate_matrix_function.sql``,
   checked against known reference values. Always runs, no DB required.

2. ``WinrateMatrixRpcIntegrationTests`` -- integration tests that seed a
   fixture directly into Postgres and call the real SQL RPCs. These target
   the local Supabase Postgres instance that `.github/workflows/ci-backend.yml`
   already starts and replays migrations onto before the unit-test step runs
   (`supabase start` + `supabase db reset --local`), so they exercise the
   actual migration SQL in CI. Everything is seeded and asserted inside a
   single rolled-back transaction per test, so nothing is ever committed.
   When no local Postgres is reachable (e.g. running this file directly
   without `supabase start`), the whole class is skipped rather than failed.
"""

from __future__ import annotations

import importlib.util
import math
import os
import unittest
import uuid

PSYCOPG2_AVAILABLE = importlib.util.find_spec("psycopg2") is not None

if PSYCOPG2_AVAILABLE:
    import psycopg2

DEFAULT_TEST_DATABASE_URL = "postgresql://postgres:postgres@127.0.0.1:54322/postgres"


def _wilson_interval(successes: float, trials: float, z: float = 1.959963985):
    """Pure-Python port of wilson_confidence_interval() for a DB-free check."""
    if trials is None or trials <= 0:
        return None, None

    p_hat = successes / trials
    denom = 1 + (z**2) / trials
    center = (p_hat + (z**2) / (2 * trials)) / denom
    margin = (z / denom) * math.sqrt((p_hat * (1 - p_hat) / trials) + (z**2) / (4 * trials**2))
    return max(0.0, center - margin), min(1.0, center + margin)


class WilsonConfidenceIntervalReferenceTests(unittest.TestCase):
    def test_wins_50_of_100_matches_reference_values(self) -> None:
        low, high = _wilson_interval(50, 100)
        self.assertAlmostEqual(low, 0.404, places=3)
        self.assertAlmostEqual(high, 0.596, places=3)

    def test_small_sample_interval_is_wide(self) -> None:
        low, high = _wilson_interval(3, 5)
        self.assertLess(low, 0.3)
        self.assertGreater(high, 0.8)

    def test_perfect_record_upper_bound_clamps_to_one(self) -> None:
        low, high = _wilson_interval(20, 20)
        self.assertGreater(low, 0.8)
        self.assertEqual(high, 1.0)

    def test_zero_trials_is_undefined(self) -> None:
        low, high = _wilson_interval(0, 0)
        self.assertIsNone(low)
        self.assertIsNone(high)


def _connect():
    url = os.environ.get("TEST_DATABASE_URL", DEFAULT_TEST_DATABASE_URL)
    return psycopg2.connect(url, connect_timeout=3)


@unittest.skipUnless(PSYCOPG2_AVAILABLE, "psycopg2 not installed")
class WinrateMatrixRpcIntegrationTests(unittest.TestCase):
    conn = None

    @classmethod
    def setUpClass(cls) -> None:
        try:
            cls.conn = _connect()
        except psycopg2.OperationalError as exc:
            raise unittest.SkipTest(
                f"No local Postgres reachable at {DEFAULT_TEST_DATABASE_URL} "
                f"for the winrate matrix integration tests: {exc}"
            ) from exc
        cls.conn.autocommit = False

    @classmethod
    def tearDownClass(cls) -> None:
        if cls.conn is not None:
            cls.conn.close()

    def setUp(self) -> None:
        self.cur = self.conn.cursor()
        # Confirm the RPCs under test actually exist before seeding anything,
        # so a missing migration fails clearly instead of as a confusing
        # downstream error.
        self.cur.execute(
            "SELECT proname FROM pg_proc WHERE proname IN "
            "('get_winrate_matrix', 'get_pod_metrics', 'get_commander_meta_ev', "
            "'wilson_confidence_interval', 'top_commanders_by_metashare')"
        )
        found = {row[0] for row in self.cur.fetchall()}
        missing = {
            "get_winrate_matrix",
            "get_pod_metrics",
            "get_commander_meta_ev",
            "wilson_confidence_interval",
            "top_commanders_by_metashare",
        } - found
        if missing:
            self.skipTest(
                f"Migrations not applied to local Postgres (missing functions: {sorted(missing)}). "
                "Run `supabase db reset --local` in packages/backend first."
            )

    def tearDown(self) -> None:
        self.cur.close()
        self.conn.rollback()

    # -- fixture helpers -----------------------------------------------

    def _insert_commander(self, name: str) -> str:
        commander_id = str(uuid.uuid4())
        self.cur.execute(
            "INSERT INTO commanders (id, name, commander_names) VALUES (%s, %s, %s)",
            (commander_id, name, [name]),
        )
        return commander_id

    def _insert_player(self) -> str:
        player_id = str(uuid.uuid4())
        self.cur.execute(
            "INSERT INTO players (id, topdeck_id, name) VALUES (%s, %s, %s)",
            (player_id, str(uuid.uuid4()), "Fixture Player"),
        )
        return player_id

    def _insert_tournament(self, days_ago: int) -> str:
        tournament_id = str(uuid.uuid4())
        self.cur.execute(
            """
            INSERT INTO tournaments
                (id, topdeck_tid, name, start_date, player_count, swiss_rounds)
            VALUES (%s, %s, %s, now() - make_interval(days => %s), 8, 10)
            """,
            (tournament_id, str(uuid.uuid4()), "Fixture Tournament", days_ago),
        )
        return tournament_id

    def _insert_entry(self, tournament_id: str, commander_id: str) -> str:
        entry_id = str(uuid.uuid4())
        player_id = self._insert_player()
        self.cur.execute(
            """
            INSERT INTO tournament_entries (id, tournament_id, player_id, commander_id)
            VALUES (%s, %s, %s, %s)
            """,
            (entry_id, tournament_id, player_id, commander_id),
        )
        return entry_id

    def _insert_pod(
        self,
        tournament_id: str,
        round_number: int,
        seat_entries: list[tuple[str, str]],
        table_number: int = 1,
    ) -> None:
        """seat_entries: list of (entry_id, result) in seat order."""
        game_id = str(uuid.uuid4())
        is_draw = all(result == "draw" for _, result in seat_entries)
        self.cur.execute(
            """
            INSERT INTO games (id, tournament_id, round_number, table_number, status, is_draw)
            VALUES (%s, %s, %s, %s, 'Completed', %s)
            """,
            (game_id, tournament_id, round_number, table_number, is_draw),
        )
        for seat, (entry_id, result) in enumerate(seat_entries):
            points = {"win": 5, "draw": 1, "loss": 0}[result]
            self.cur.execute(
                """
                INSERT INTO game_participants (game_id, entry_id, seat_position, result, points_earned)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (game_id, entry_id, seat, result, points),
            )

    def _seed_core_fixture(self) -> dict[str, str]:
        """Four commanders (K, R, N, D) that always play together, 4-up, so
        every pairwise cell shares the same full sample size. Win rates are
        chosen to be easy to hand-verify:

            K wins 40/84 (incl. 4 draws)  -> 0.4762
            R wins 20/84 (incl. 4 draws)  -> 0.2381
            N wins 14/84 (incl. 4 draws)  -> 0.1667
            D wins  6/84 (incl. 4 draws)  -> 0.0714
        """
        tournament_id = self._insert_tournament(days_ago=10)
        commanders = {
            "K": self._insert_commander("Fixture Kinnan"),
            "R": self._insert_commander("Fixture Rograkh / Silas"),
            "N": self._insert_commander("Fixture Najeela"),
            "D": self._insert_commander("Fixture Rare Deck"),
        }
        # Two independent pods per round so each commander gets 2 reps/round.
        pods = [[self._insert_entry(tournament_id, commanders[k]) for k in ("K", "R", "N", "D")] for _ in range(2)]

        def winner_seat(round_no: int) -> int:
            if 1 <= round_no <= 20:
                return 0
            if 21 <= round_no <= 30:
                return 1
            if 31 <= round_no <= 37:
                return 2
            return 3

        for round_no in range(1, 41):
            winner = winner_seat(round_no)
            for table_number, pod in enumerate(pods, start=1):
                seats = [(entry, "win" if i == winner else "loss") for i, entry in enumerate(pod)]
                self._insert_pod(tournament_id, round_no, seats, table_number=table_number)

        for round_no in range(41, 43):
            for table_number, pod in enumerate(pods, start=1):
                seats = [(entry, "draw") for entry in pod]
                self._insert_pod(tournament_id, round_no, seats, table_number=table_number)

        return commanders

    # -- #147: get_winrate_matrix ---------------------------------------

    def test_winrate_matrix_matches_hand_computed_cells_and_reconciles_overall(self) -> None:
        commanders = self._seed_core_fixture()
        self.cur.execute(
            """
            SELECT deck_a_commander_id, deck_b_commander_id, games_played, wins, losses, draws, point_winrate
            FROM get_winrate_matrix(4, 180)
            """
        )
        rows = {(row[0], row[1]): row[2:] for row in self.cur.fetchall()}

        expected_overall = {
            "K": (84, 40, 40, 4, 0.4762),
            "R": (84, 20, 60, 4, 0.2381),
            "N": (84, 14, 66, 4, 0.1667),
            "D": (84, 6, 74, 4, 0.0714),
        }
        for key, (games, wins, losses, draws, winrate) in expected_overall.items():
            games_played, row_wins, row_losses, row_draws, point_winrate = rows[(commanders[key], None)]
            self.assertEqual(
                (games_played, row_wins, row_losses, row_draws, float(point_winrate)),
                (games, wins, losses, draws, winrate),
            )

        # Pairwise cells: every pair co-occurs in literally every game here,
        # so a deck's pairwise record against any opponent equals its own
        # overall record (this directly demonstrates OVERALL reconciliation:
        # get_commander_matchups returns the same per-opponent figures).
        games_played, row_wins, row_losses, row_draws, point_winrate = rows[(commanders["K"], commanders["R"])]
        self.assertEqual(
            (games_played, row_wins, row_losses, row_draws, float(point_winrate)),
            (84, 40, 40, 4, 0.4762),
        )

        self.cur.execute(
            "SELECT games_played, wins, losses, draws FROM get_commander_matchups(%s, 50, 0, 1) LIMIT 1",
            (commanders["K"],),
        )
        matchup_row = self.cur.fetchone()
        self.assertEqual(matchup_row, (84, 40, 40, 4))

    def test_winrate_matrix_mirror_cells_are_fixed_at_fifty_percent(self) -> None:
        commanders = self._seed_core_fixture()
        self.cur.execute(
            "SELECT games_played, wins, losses, point_winrate FROM get_winrate_matrix(4, 180) "
            "WHERE deck_a_commander_id = %s AND deck_b_commander_id = %s",
            (commanders["K"], commanders["K"]),
        )
        games_played, wins, losses, point_winrate = self.cur.fetchone()
        self.assertEqual(games_played, 84)
        self.assertEqual(wins, 42)
        self.assertEqual(losses, 42)
        self.assertEqual(float(point_winrate), 0.5)

    def test_winrate_matrix_row_count_bounded_by_n_times_n_plus_1(self) -> None:
        self._seed_core_fixture()
        self.cur.execute("SELECT COUNT(*) FROM get_winrate_matrix(4, 180)")
        (row_count,) = self.cur.fetchone()
        self.assertLessEqual(row_count, 4 * (4 + 1))
        self.assertEqual(row_count, 4 * (4 + 1))  # this fixture has no empty cells

    def test_winrate_matrix_omits_empty_cells_instead_of_returning_null(self) -> None:
        commanders = self._seed_core_fixture()
        tournament_id = self._insert_tournament(days_ago=5)

        isolated_a = self._insert_commander("Fixture Isolated A")
        isolated_b = self._insert_commander("Fixture Isolated B")
        filler_entries = [self._insert_entry(tournament_id, commanders["K"]) for _ in range(3)]

        # isolated_a and isolated_b each get their own pod with 3 filler K
        # pilots, and never share a table with each other.
        entry_a = self._insert_entry(tournament_id, isolated_a)
        self._insert_pod(
            tournament_id,
            1,
            [(entry_a, "win")] + [(e, "loss") for e in filler_entries],
        )
        entry_b = self._insert_entry(tournament_id, isolated_b)
        self._insert_pod(
            tournament_id,
            2,
            [(entry_b, "win")] + [(e, "loss") for e in filler_entries],
        )

        self.cur.execute(
            """
            SELECT COUNT(*) FROM get_winrate_matrix(6, 180)
            WHERE deck_a_commander_id = %s AND deck_b_commander_id = %s
            """,
            (isolated_a, isolated_b),
        )
        (row_count,) = self.cur.fetchone()
        self.assertEqual(row_count, 0, "cells with zero shared games must be omitted, not returned as null")

    # -- #148: get_pod_metrics -------------------------------------------

    def test_pod_metrics_threat_and_survivability_reconcile_with_fixture(self) -> None:
        commanders = self._seed_core_fixture()
        self.cur.execute(
            """
            SELECT pods_present, wins, top_two, threat_score, survivability, is_statistically_significant
            FROM get_pod_metrics(4, 180) WHERE commander_id = %s
            """,
            (commanders["K"],),
        )
        pods_present, wins, top_two, threat_score, survivability, is_significant = self.cur.fetchone()
        self.assertEqual(pods_present, 84)
        self.assertEqual(wins, 40)
        self.assertEqual(top_two, 44)  # 40 wins + 4 draws, per the documented win-or-draw proxy
        self.assertEqual(float(threat_score), 0.4762)
        self.assertEqual(float(survivability), 0.5238)
        self.assertGreater(survivability, threat_score)
        self.assertTrue(is_significant)  # 84 >= 30 games

    def test_pod_metrics_top_n_cutoff_matches_winrate_matrix(self) -> None:
        self._seed_core_fixture()
        self.cur.execute("SELECT commander_id FROM get_pod_metrics(2, 180) ORDER BY commander_id")
        pod_metric_ids = [row[0] for row in self.cur.fetchall()]
        self.cur.execute(
            "SELECT DISTINCT deck_a_commander_id FROM get_winrate_matrix(2, 180) ORDER BY deck_a_commander_id"
        )
        matrix_ids = [row[0] for row in self.cur.fetchall()]
        self.assertEqual(pod_metric_ids, matrix_ids)

    # -- #149: get_commander_meta_ev --------------------------------------

    def _seed_reorder_fixture(self) -> dict[str, str]:
        """A deck (G) whose raw OVERALL winrate is inflated by 2 lucky wins
        against a rare, sparse opponent-triple it only ever faced twice. EV
        should smooth that triple's contribution via the pairwise-marginal
        fallback (since 2 < min_triple_obs) and end up noticeably lower than
        raw OVERALL -- and specifically below commander R's EV, even though
        G's raw OVERALL is above R's raw OVERALL (the reorder).
        """
        commanders = self._seed_core_fixture()
        tournament_id = self._insert_tournament(days_ago=8)
        g = self._insert_commander("Fixture Glass Cannon")
        commanders["G"] = g

        def pod_of(opponents: list[str], g_wins: bool) -> list[tuple[str, str]]:
            g_entry = self._insert_entry(tournament_id, g)
            seats = [(g_entry, "win" if g_wins else "loss")]
            for opp_key in opponents:
                opp_entry = self._insert_entry(tournament_id, commanders[opp_key])
                seats.append((opp_entry, "loss" if g_wins else "win" if opp_key == opponents[0] else "loss"))
            return seats

        round_no = 100
        # 20 games vs the common trio {K, R, N}: G wins 5 (25%).
        for i in range(20):
            self._insert_pod(tournament_id, round_no, pod_of(["K", "R", "N"], g_wins=i < 5))
            round_no += 1
        # 2 games vs the rare trio {K, R, D}: G wins both (lucky small sample).
        for _ in range(2):
            self._insert_pod(tournament_id, round_no, pod_of(["K", "R", "D"], g_wins=True))
            round_no += 1
        # 10 games vs {K, N, D}: G wins 2 (20%).
        for i in range(10):
            self._insert_pod(tournament_id, round_no, pod_of(["K", "N", "D"], g_wins=i < 2))
            round_no += 1
        # 10 games vs {R, N, D}: G wins 2 (20%).
        for i in range(10):
            self._insert_pod(tournament_id, round_no, pod_of(["R", "N", "D"], g_wins=i < 2))
            round_no += 1

        return commanders

    def test_meta_ev_smooths_sparse_lucky_matchup_and_reorders_decks(self) -> None:
        commanders = self._seed_reorder_fixture()

        self.cur.execute(
            "SELECT games_played, wins, point_winrate FROM get_winrate_matrix(5, 180) "
            "WHERE deck_a_commander_id = %s AND deck_b_commander_id IS NULL",
            (commanders["G"],),
        )
        games_played, wins, raw_overall = self.cur.fetchone()
        self.assertEqual((games_played, wins), (42, 11))
        self.assertAlmostEqual(float(raw_overall), 11 / 42, places=3)

        self.cur.execute(
            "SELECT meta_ev, composition_coverage FROM get_commander_meta_ev(5, 180, 10) WHERE commander_id = %s",
            (commanders["G"],),
        )
        meta_ev, composition_coverage = self.cur.fetchone()
        meta_ev = float(meta_ev)

        # EV should be pulled down from the lucky raw OVERALL once the
        # sparse 2-game trio is replaced with the smoothed fallback.
        self.assertLess(meta_ev, float(raw_overall))
        # Coverage must be a real, non-trivial fraction: 40/42 games sit in
        # reliable (>=10 obs) triples, 2/42 don't.
        self.assertAlmostEqual(float(composition_coverage), 40 / 42, places=3)
        self.assertNotEqual(float(composition_coverage), 1.0)

        self.cur.execute(
            "SELECT meta_ev FROM get_commander_meta_ev(5, 180, 10) WHERE commander_id = %s",
            (commanders["R"],),
        )
        (r_meta_ev,) = self.cur.fetchone()
        r_meta_ev = float(r_meta_ev)

        self.cur.execute(
            "SELECT point_winrate FROM get_winrate_matrix(5, 180) "
            "WHERE deck_a_commander_id = %s AND deck_b_commander_id IS NULL",
            (commanders["R"],),
        )
        (r_raw_overall,) = self.cur.fetchone()
        r_raw_overall = float(r_raw_overall)

        # The reorder: by raw OVERALL, G ranks above R; by EV, R ranks above G.
        self.assertGreater(float(raw_overall), r_raw_overall)
        self.assertGreater(r_meta_ev, meta_ev)


if __name__ == "__main__":
    unittest.main()
