import unittest

import settled

HEADER = ["      cpu    load average\n", " us sy id   1m   5m   15m\n"]


class SecondsUntilTest(unittest.TestCase):
    idle = settled.Idle(percent=50, seconds=3)

    def test_counts_until_the_last_seconds_are_idle_enough(self):
        self.assertEqual(settled.seconds_until(self.idle, [0, 0, 60, 30, 60, 90]), 5)

    def test_a_short_pause_is_not_enough(self):
        self.assertIsNone(settled.seconds_until(self.idle, [0, 90, 0, 0, 90, 0]))

    def test_the_first_seconds_alone_are_not_enough(self):
        self.assertIsNone(settled.seconds_until(self.idle, [100, 100]))

    def test_does_not_wait_any_longer_than_needed(self):
        readings = iter([80, 80, 80, 1])
        settled.seconds_until(self.idle, readings)
        self.assertEqual(list(readings), [1])


class IdleReadingsTest(unittest.TestCase):
    def test_leaves_out_the_headers_and_the_average_since_the_start(self):
        printed = [*HEADER, " 25 13 62  3.06 2.84 1.81\n", " 58 34  8  3.06 2.84 1.81\n", *HEADER, "  0  0100  2.90 2.81 1.80\n"]
        self.assertEqual(list(settled.idle_readings(printed)), [8, 100])


if __name__ == "__main__":
    unittest.main()
