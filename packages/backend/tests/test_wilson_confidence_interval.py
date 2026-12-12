"""Unit tests for the Wilson 95% confidence interval math shared by
get_winrate_matrix (#147) and get_pod_metrics (#148).

This is a pure-Python mirror of the `wilson_confidence_interval()` SQL
function defined in
packages/backend/supabase/migrations/20261212000000_winrate_matrix_function.sql
(see that file -- the formula here is written to match it term for term).
It needs no database and always runs, giving fast, deterministic coverage of
the one piece of math both RPCs are not allowed to duplicate.

The real SQL function is additionally exercised end-to-end (not just this
Python mirror) by the live-Postgres integration tests in
test_winrate_matrix_migration.py and test_pod_metrics_migration.py.
"""

from __future__ import annotations

import math
import unittest

Z_95 = 1.959963985


def wilson_confidence_interval(successes: float, trials: float, z: float = Z_95) -> tuple[float | None, float | None]:
    """Pure-Python mirror of wilson_confidence_interval(p_successes,
    p_trials, p_z) from 20261212000000_winrate_matrix_function.sql."""
    if not trials or trials <= 0:
        return (None, None)

    phat = successes / trials
    n = trials
    z2 = z * z

    center = phat + z2 / (2 * n)
    margin = z * math.sqrt((phat * (1 - phat) + z2 / (4 * n)) / n)
    denominator = 1 + z2 / n

    low = (center - margin) / denominator
    high = (center + margin) / denominator

    low = max(0.0, min(1.0, round(low, 4)))
    high = max(0.0, min(1.0, round(high, 4)))
    return (low, high)


class WilsonConfidenceIntervalTests(unittest.TestCase):
    def test_matches_reference_values_from_the_issue_acceptance_criteria(self) -> None:
        # wins=50, games=100 -> ~40.4%, 59.6% (#147 / #148 acceptance criteria)
        low, high = wilson_confidence_interval(50, 100)
        self.assertAlmostEqual(low, 0.404, places=2)
        self.assertAlmostEqual(high, 0.596, places=2)

    def test_is_symmetric_around_fifty_percent_for_an_even_split(self) -> None:
        low, high = wilson_confidence_interval(50, 100)
        self.assertAlmostEqual(low + high, 1.0, places=4)

    def test_zero_trials_returns_no_interval(self) -> None:
        self.assertEqual(wilson_confidence_interval(0, 0), (None, None))

    def test_negative_trials_returns_no_interval(self) -> None:
        self.assertEqual(wilson_confidence_interval(0, -5), (None, None))

    def test_all_wins_stays_within_zero_and_one(self) -> None:
        low, high = wilson_confidence_interval(10, 10)
        self.assertGreaterEqual(low, 0.0)
        self.assertLessEqual(high, 1.0)
        # A small perfect sample still has real uncertainty -- the interval
        # must not collapse to a point at 100%.
        self.assertLess(low, 1.0)

    def test_all_losses_stays_within_zero_and_one(self) -> None:
        low, high = wilson_confidence_interval(0, 10)
        self.assertGreaterEqual(low, 0.0)
        self.assertLessEqual(high, 1.0)
        self.assertGreater(high, 0.0)

    def test_wider_interval_for_smaller_sample_at_same_point_estimate(self) -> None:
        small_low, small_high = wilson_confidence_interval(5, 10)
        large_low, large_high = wilson_confidence_interval(500, 1000)
        # Same 50% point estimate, 100x the sample -> the interval narrows
        # in from both sides.
        self.assertGreater(large_low, small_low)
        self.assertLess(large_high, small_high)
        self.assertLess(large_high - large_low, small_high - small_low)

    def test_mirror_cell_convention_uses_half_of_games_played_as_successes(self) -> None:
        # get_winrate_matrix forces self-matchup cells to exactly 50% by
        # calling wilson_confidence_interval(games_played / 2.0, games_played)
        # -- confirm that always yields a CI centered on 0.5.
        for games_played in (10, 11, 30, 101):
            low, high = wilson_confidence_interval(games_played / 2.0, games_played)
            self.assertAlmostEqual(low + high, 1.0, places=4)
            self.assertLess(low, 0.5)
            self.assertGreater(high, 0.5)


if __name__ == "__main__":
    unittest.main()
