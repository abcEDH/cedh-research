"""Shared helpers for the get_winrate_matrix (#147) / get_pod_metrics (#148)
integration tests.

Not a test module itself (no `Test*` classes, filename doesn't match the
`test_*.py` discovery pattern) -- imported by test_winrate_matrix_migration.py
and test_pod_metrics_migration.py so the seeded fixture and its hand-computed
expected values live in exactly one place.

These tests need a live local Postgres with the full migration set applied
(the CI job already provides this via `supabase start` + `supabase db reset
--local` before `python -m unittest discover` runs -- see
.github/workflows/ci-backend.yml). When no such database is reachable (e.g.
a plain `python -m unittest` run on a laptop without the Supabase CLI /
Docker), get_connection() raises unittest.SkipTest so these tests skip
cleanly instead of failing the whole suite.
"""

from __future__ import annotations

import os
import unittest

DEFAULT_LOCAL_SUPABASE_DB_URL = "postgresql://postgres:postgres@127.0.0.1:54322/postgres"


def get_connection():
    """Return a psycopg2 connection to a locally reachable Postgres, or
    raise unittest.SkipTest if none is available.

    A couple of sibling test modules (test_rebuild_player_commander_profiles.py,
    test_import_topdeck_player_elos.py) stub `sys.modules["psycopg2"] = None`
    at import time to exercise this repo's "psycopg2 unavailable, fall back
    to REST" code paths, and don't restore it afterwards. Since
    `unittest discover` imports every test module up front, that stub can
    still be sitting in `sys.modules` by the time this function runs,
    regardless of test file order. Drop the stale `None` sentinel so the
    real, installed psycopg2-binary package gets imported fresh instead of
    this whole suite incorrectly skipping.
    """
    import sys

    if sys.modules.get("psycopg2") is None:
        sys.modules.pop("psycopg2", None)

    try:
        import psycopg2
    except ImportError as exc:  # pragma: no cover - psycopg2-binary is a declared dependency
        raise unittest.SkipTest(f"psycopg2 is not installed: {exc}") from exc

    db_url = os.environ.get("SUPABASE_DB_URL", DEFAULT_LOCAL_SUPABASE_DB_URL)
    try:
        conn = psycopg2.connect(db_url, connect_timeout=3)
    except Exception as exc:  # noqa: BLE001 - any connection failure means "skip"
        raise unittest.SkipTest(
            f"no local Postgres reachable at {db_url!r} to run the RPC integration test against ({exc})"
        ) from exc
    conn.autocommit = False
    return conn


def seed_three_commander_fixture(cur) -> dict:
    """Seed a small, fully hand-computable fixture directly on `cur`'s
    transaction (the caller is expected to roll the transaction back when
    done, so nothing persists).

    Commander A plays:
      - 10 games vs Commander B: wins 7, loses 3
      - 10 games vs Commander C: wins 2, loses 8
      - 5 mirror games vs a second Commander-A pilot: wins 3, loses 1, draws 1
    Commander B plays:
      - 5 games vs Commander C: wins 3, loses 2
    (plus the above vs A)

    Returns a dict with the commander ids and the independently
    hand-computed expected aggregate/matchup/pod-metric values, so test
    assertions never re-derive the same arithmetic the RPC is being checked
    against.
    """
    cur.execute(
        "INSERT INTO commanders (name, commander_names) VALUES (%s, %s) RETURNING id",
        ("Fixture Commander A", ["Fixture Commander A"]),
    )
    commander_a = cur.fetchone()[0]
    cur.execute(
        "INSERT INTO commanders (name, commander_names) VALUES (%s, %s) RETURNING id",
        ("Fixture Commander B", ["Fixture Commander B"]),
    )
    commander_b = cur.fetchone()[0]
    cur.execute(
        "INSERT INTO commanders (name, commander_names) VALUES (%s, %s) RETURNING id",
        ("Fixture Commander C", ["Fixture Commander C"]),
    )
    commander_c = cur.fetchone()[0]

    def mk_player(topdeck_id: str) -> str:
        cur.execute(
            "INSERT INTO players (topdeck_id, name) VALUES (%s, %s) RETURNING id",
            (topdeck_id, topdeck_id),
        )
        return cur.fetchone()[0]

    player_a1 = mk_player("fixture-rpc-player-a1")
    player_a2 = mk_player("fixture-rpc-player-a2")
    player_b1 = mk_player("fixture-rpc-player-b1")
    player_c1 = mk_player("fixture-rpc-player-c1")

    cur.execute(
        """
        INSERT INTO tournaments (topdeck_tid, name, start_date, player_count, swiss_rounds)
        VALUES (%s, %s, NOW() - INTERVAL '10 days', 4, 30)
        RETURNING id
        """,
        ("fixture-rpc-winrate-matrix-cup", "Fixture RPC Winrate Matrix Cup"),
    )
    tournament_id = cur.fetchone()[0]

    def mk_entry(player_id: str, commander_id: str, standing: int) -> str:
        cur.execute(
            """
            INSERT INTO tournament_entries
                (tournament_id, player_id, commander_id, final_standing, wins, losses, draws)
            VALUES (%s, %s, %s, %s, 0, 0, 0)
            RETURNING id
            """,
            (tournament_id, player_id, commander_id, standing),
        )
        return cur.fetchone()[0]

    entry_a1 = mk_entry(player_a1, commander_a, 1)
    entry_a2 = mk_entry(player_a2, commander_a, 2)
    entry_b1 = mk_entry(player_b1, commander_b, 3)
    entry_c1 = mk_entry(player_c1, commander_c, 4)

    round_counter = {"n": 0}

    def play_game(entry_1: str, result_1: str, entry_2: str, result_2: str) -> None:
        round_counter["n"] += 1
        cur.execute(
            """
            INSERT INTO games (tournament_id, round_number, table_number, status, is_draw)
            VALUES (%s, %s, 1, 'Completed', %s)
            RETURNING id
            """,
            (tournament_id, round_counter["n"], result_1 == "draw"),
        )
        game_id = cur.fetchone()[0]
        points = {"win": 5, "draw": 1, "loss": 0}
        cur.execute(
            """
            INSERT INTO game_participants (game_id, entry_id, seat_position, result, points_earned)
            VALUES (%s, %s, 0, %s, %s), (%s, %s, 1, %s, %s)
            """,
            (
                game_id,
                entry_1,
                result_1,
                points[result_1],
                game_id,
                entry_2,
                result_2,
                points[result_2],
            ),
        )

    for _ in range(7):
        play_game(entry_a1, "win", entry_b1, "loss")
    for _ in range(3):
        play_game(entry_a1, "loss", entry_b1, "win")

    for _ in range(2):
        play_game(entry_a1, "win", entry_c1, "loss")
    for _ in range(8):
        play_game(entry_a1, "loss", entry_c1, "win")

    for _ in range(3):
        play_game(entry_b1, "win", entry_c1, "loss")
    for _ in range(2):
        play_game(entry_b1, "loss", entry_c1, "win")

    for _ in range(3):
        play_game(entry_a1, "win", entry_a2, "loss")
    play_game(entry_a1, "loss", entry_a2, "win")
    play_game(entry_a1, "draw", entry_a2, "draw")

    return {
        "commander_a": commander_a,
        "commander_b": commander_b,
        "commander_c": commander_c,
        # Hand-computed expectations -- see this function's docstring for the
        # raw game log these are derived from.
        "expected_cells": {
            (commander_a, commander_b): {"games": 10, "wins": 7, "losses": 3, "draws": 0, "winrate": 0.7},
            (commander_a, commander_c): {"games": 10, "wins": 2, "losses": 8, "draws": 0, "winrate": 0.2},
            (commander_b, commander_a): {"games": 10, "wins": 3, "losses": 7, "draws": 0, "winrate": 0.3},
            (commander_b, commander_c): {"games": 5, "wins": 3, "losses": 2, "draws": 0, "winrate": 0.6},
            (commander_c, commander_a): {"games": 10, "wins": 8, "losses": 2, "draws": 0, "winrate": 0.8},
            (commander_c, commander_b): {"games": 5, "wins": 2, "losses": 3, "draws": 0, "winrate": 0.4},
            # Mirror cell: raw tally is 4 wins / 4 losses / 2 draws (40%),
            # but the RPC must force this to exactly 50%.
            (commander_a, commander_a): {"games": 10, "wins": 4, "losses": 4, "draws": 2, "winrate": 0.5},
        },
        "expected_overall": {
            commander_a: {"games": 30, "wins": 13, "losses": 15, "draws": 2, "winrate": 0.4333},
            commander_b: {"games": 15, "wins": 6, "losses": 9, "draws": 0, "winrate": 0.4},
            commander_c: {"games": 15, "wins": 10, "losses": 5, "draws": 0, "winrate": 0.6667},
        },
        "expected_pod_metrics": {
            # threat_score == overall win rate; top_two == wins + draws
            # (see the data-model caveat documented in
            # 20261212000100_pod_metrics_function.sql). commander_a is the
            # one exception: its 5 "mirror" games each seat *two* separate
            # commander_a pilots (entry_a1 and entry_a2), so pods_present
            # counts those 5 games once each (not once per seat), and
            # wins/top_two take the MAX across the two pilots' outcomes in
            # each shared pod rather than summing both seats -- see
            # seed_duplicate_commander_pilots_fixture for a fixture that
            # isolates this behavior on its own. Pods: 10 (vs B) + 10 (vs C)
            # + 5 (mirror) = 25. Of the 5 mirror pods, commander_a wins 3+0+1
            # = 4 (the 1-draw pod has no winner) and reaches top_two in
            # 3+1+1 = 5 (both pilots drawing in the 1 draw pod still counts
            # as a single top_two pod, not two).
            commander_a: {
                "pods_present": 25,
                "wins": 13,
                "top_two": 14,
                "threat_score": 0.52,
                "survivability": 0.56,
                # pods_present is 20-29: needs > 10% deviation from the 25%
                # baseline. |0.52 - 0.25| = 0.27 > 0.10 -> significant.
                "is_statistically_significant": True,
            },
            commander_b: {
                "pods_present": 15,
                "wins": 6,
                "top_two": 6,
                "threat_score": 0.4,
                "survivability": 0.4,
                # |0.4 - 0.25| = 0.15, not strictly > 0.15 -> not significant
                "is_statistically_significant": False,
            },
            commander_c: {
                "pods_present": 15,
                "wins": 10,
                "top_two": 10,
                "threat_score": 0.6667,
                "survivability": 0.6667,
                # |0.6667 - 0.25| > 0.15 -> significant
                "is_statistically_significant": True,
            },
        },
        "no_cells_for": [
            (commander_b, commander_b),
            (commander_c, commander_c),
        ],
    }


def seed_duplicate_commander_pilots_fixture(cur) -> dict:
    """Regression fixture for a double-counting bug a Codex review caught on
    PR #395: a pod can seat more than one pilot of the same commander (e.g.
    two players both on Kinnan). Without dedup, that showed up two ways:

      * get_winrate_matrix: the focal player's single outcome got counted
        once per same-commander opponent *seat* instead of once per
        opposing commander, inflating games_played with non-independent
        repeats of the same game and narrowing the Wilson CI.
      * get_pod_metrics: a commander with two pilots in the same pod counted
        as two pods_present instead of one.

    Fixture (two pods):
      Pod 1 (3 seats): Commander X wins; two separate Commander Y pilots
        both lose.
      Pod 2 (2 seats): Commander X loses to Commander Z.

    Hand-computed expectations:
      get_winrate_matrix:
        (X, Y): 1 game, 1 win -- X's single pod-1 outcome must be counted
          once despite facing two Y-piloted opponents, not duplicated to 2.
        (Y, X): 2 games, 0 wins -- *not* deduped in this direction: the two
          Y-piloted entries are genuinely distinct focal participants, each
          with its own real outcome against X.
        (X, Z): 1 game, 0 wins.
      get_pod_metrics:
        X: pods_present=2 (pod 1 + pod 2), wins=1, top_two=1.
        Y: pods_present=1 (both Y seats are in the *same* pod), wins=0,
           top_two=0 (neither Y seat won or drew).
        Z: pods_present=1, wins=1, top_two=1.
    """
    cur.execute(
        "INSERT INTO commanders (name, commander_names) VALUES (%s, %s) RETURNING id",
        ("Fixture Commander X", ["Fixture Commander X"]),
    )
    commander_x = cur.fetchone()[0]
    cur.execute(
        "INSERT INTO commanders (name, commander_names) VALUES (%s, %s) RETURNING id",
        ("Fixture Commander Y", ["Fixture Commander Y"]),
    )
    commander_y = cur.fetchone()[0]
    cur.execute(
        "INSERT INTO commanders (name, commander_names) VALUES (%s, %s) RETURNING id",
        ("Fixture Commander Z", ["Fixture Commander Z"]),
    )
    commander_z = cur.fetchone()[0]

    def mk_player(topdeck_id: str) -> str:
        cur.execute(
            "INSERT INTO players (topdeck_id, name) VALUES (%s, %s) RETURNING id",
            (topdeck_id, topdeck_id),
        )
        return cur.fetchone()[0]

    player_x = mk_player("fixture-dup-pod-x")
    player_y1 = mk_player("fixture-dup-pod-y1")
    player_y2 = mk_player("fixture-dup-pod-y2")
    player_z = mk_player("fixture-dup-pod-z")

    cur.execute(
        """
        INSERT INTO tournaments (topdeck_tid, name, start_date, player_count, swiss_rounds)
        VALUES (%s, %s, NOW() - INTERVAL '10 days', 4, 30)
        RETURNING id
        """,
        ("fixture-dup-pod-cup", "Fixture Duplicate-Commander-Pod Cup"),
    )
    tournament_id = cur.fetchone()[0]

    def mk_entry(player_id: str, commander_id: str, standing: int) -> str:
        cur.execute(
            """
            INSERT INTO tournament_entries
                (tournament_id, player_id, commander_id, final_standing, wins, losses, draws)
            VALUES (%s, %s, %s, %s, 0, 0, 0)
            RETURNING id
            """,
            (tournament_id, player_id, commander_id, standing),
        )
        return cur.fetchone()[0]

    entry_x = mk_entry(player_x, commander_x, 1)
    entry_y1 = mk_entry(player_y1, commander_y, 2)
    entry_y2 = mk_entry(player_y2, commander_y, 3)
    entry_z = mk_entry(player_z, commander_z, 4)

    points = {"win": 5, "loss": 0, "draw": 1}

    def mk_game(round_number: int, seats: list[tuple[str, str]]) -> None:
        cur.execute(
            """
            INSERT INTO games (tournament_id, round_number, table_number, status, is_draw)
            VALUES (%s, %s, 1, 'Completed', FALSE)
            RETURNING id
            """,
            (tournament_id, round_number),
        )
        game_id = cur.fetchone()[0]
        for seat_position, (entry_id, result) in enumerate(seats):
            cur.execute(
                """
                INSERT INTO game_participants (game_id, entry_id, seat_position, result, points_earned)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (game_id, entry_id, seat_position, result, points[result]),
            )

    # Pod 1: X beats two separate Y pilots at the same table.
    mk_game(1, [(entry_x, "win"), (entry_y1, "loss"), (entry_y2, "loss")])
    # Pod 2: an ordinary two-seat pod, X loses to Z.
    mk_game(2, [(entry_x, "loss"), (entry_z, "win")])

    return {
        "commander_x": commander_x,
        "commander_y": commander_y,
        "commander_z": commander_z,
        "expected_cells": {
            (commander_x, commander_y): {"games": 1, "wins": 1, "losses": 0, "draws": 0, "winrate": 1.0},
            (commander_y, commander_x): {"games": 2, "wins": 0, "losses": 2, "draws": 0, "winrate": 0.0},
            (commander_x, commander_z): {"games": 1, "wins": 0, "losses": 1, "draws": 0, "winrate": 0.0},
            (commander_z, commander_x): {"games": 1, "wins": 1, "losses": 0, "draws": 0, "winrate": 1.0},
        },
        "expected_pod_metrics": {
            commander_x: {"pods_present": 2, "wins": 1, "top_two": 1},
            commander_y: {"pods_present": 1, "wins": 0, "top_two": 0},
            commander_z: {"pods_present": 1, "wins": 1, "top_two": 1},
        },
    }


def seed_unfinished_game_fixture(cur) -> dict:
    """Regression fixture for a Codex review finding on PR #395: an ongoing
    tournament's in-progress pod (`games.status` 'Active'/'Pending') still
    gets `game_participants` rows written by the v2 ingestion path (a
    missing `winner_id` is ingested as a draw for every seat -- see
    `is_draw_winner_id()` / `ingest.py`), so `gp.result <> 'bye'` alone does
    not exclude it. Both RPCs must additionally filter `g.status =
    'Completed'` so an unfinished pod cannot affect commander selection
    (metashare ranking) or reported outcomes.

    Fixture:
      Commander W beats Commander V in one *Completed* pod.
      The same two commanders are also seated in one *Active* (unfinished)
      pod, ingested as a draw for both seats per the v2 ingestion
      convention -- this pod must be invisible to both RPCs.

    Hand-computed expectations (the Active pod contributes nothing):
      get_winrate_matrix (W, V): 1 game, 1 win, 0 losses, 0 draws.
      get_pod_metrics: W pods_present=1 wins=1 top_two=1;
                       V pods_present=1 wins=0 top_two=0.
    """
    cur.execute(
        "INSERT INTO commanders (name, commander_names) VALUES (%s, %s) RETURNING id",
        ("Fixture Commander W", ["Fixture Commander W"]),
    )
    commander_w = cur.fetchone()[0]
    cur.execute(
        "INSERT INTO commanders (name, commander_names) VALUES (%s, %s) RETURNING id",
        ("Fixture Commander V", ["Fixture Commander V"]),
    )
    commander_v = cur.fetchone()[0]

    def mk_player(topdeck_id: str) -> str:
        cur.execute(
            "INSERT INTO players (topdeck_id, name) VALUES (%s, %s) RETURNING id",
            (topdeck_id, topdeck_id),
        )
        return cur.fetchone()[0]

    player_w = mk_player("fixture-unfinished-w")
    player_v = mk_player("fixture-unfinished-v")

    cur.execute(
        """
        INSERT INTO tournaments (topdeck_tid, name, start_date, player_count, swiss_rounds)
        VALUES (%s, %s, NOW() - INTERVAL '10 days', 4, 30)
        RETURNING id
        """,
        ("fixture-unfinished-cup", "Fixture Unfinished-Game Cup"),
    )
    tournament_id = cur.fetchone()[0]

    def mk_entry(player_id: str, commander_id: str, standing: int) -> str:
        cur.execute(
            """
            INSERT INTO tournament_entries
                (tournament_id, player_id, commander_id, final_standing, wins, losses, draws)
            VALUES (%s, %s, %s, %s, 0, 0, 0)
            RETURNING id
            """,
            (tournament_id, player_id, commander_id, standing),
        )
        return cur.fetchone()[0]

    entry_w = mk_entry(player_w, commander_w, 1)
    entry_v = mk_entry(player_v, commander_v, 2)

    points = {"win": 5, "loss": 0, "draw": 1}

    def mk_game(round_number: int, status: str, seats: list[tuple[str, str]]) -> None:
        is_draw = all(result == "draw" for _, result in seats)
        cur.execute(
            """
            INSERT INTO games (tournament_id, round_number, table_number, status, is_draw)
            VALUES (%s, %s, 1, %s, %s)
            RETURNING id
            """,
            (tournament_id, round_number, status, is_draw),
        )
        game_id = cur.fetchone()[0]
        for seat_position, (entry_id, result) in enumerate(seats):
            cur.execute(
                """
                INSERT INTO game_participants (game_id, entry_id, seat_position, result, points_earned)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (game_id, entry_id, seat_position, result, points[result]),
            )

    # Completed pod: W beats V.
    mk_game(1, "Completed", [(entry_w, "win"), (entry_v, "loss")])
    # Active (unfinished) pod, ingested per is_draw_winner_id()'s convention
    # for a missing winner_id -- must not affect either RPC's output.
    mk_game(2, "Active", [(entry_w, "draw"), (entry_v, "draw")])

    return {
        "commander_w": commander_w,
        "commander_v": commander_v,
        "expected_cells": {
            (commander_w, commander_v): {"games": 1, "wins": 1, "losses": 0, "draws": 0, "winrate": 1.0},
        },
        "expected_pod_metrics": {
            commander_w: {"pods_present": 1, "wins": 1, "top_two": 1},
            commander_v: {"pods_present": 1, "wins": 0, "top_two": 0},
        },
    }
