import unittest

import settled

HEADER = ["      cpu    load average\n", " us sy id   1m   5m   15m\n"]


class SecondsUntilSettledTest(unittest.TestCase):
    def test_counts_until_the_last_seconds_are_idle_enough(self):
        self.assertEqual(settled.seconds_until_settled([0, 0, 60, 30, 60, 90], average=50, over=3), 5)

    def test_a_short_pause_is_not_settled(self):
        self.assertIsNone(settled.seconds_until_settled([0, 90, 0, 0, 90, 0], average=50, over=3))

    def test_one_idle_second_at_the_start_is_not_enough(self):
        self.assertIsNone(settled.seconds_until_settled([100], average=50, over=3))

    def test_stops_reading_as_soon_as_it_is_settled(self):
        readings = iter([80, 80, 1])
        settled.seconds_until_settled(readings, average=50, over=2)
        self.assertEqual(list(readings), [1])


class IdleReadingsTest(unittest.TestCase):
    def test_leaves_out_the_average_since_the_start_and_the_headers(self):
        printed = [*HEADER, " 25 13 62  3.06 2.84 1.81\n", " 58 34  8  3.06 2.84 1.81\n", *HEADER, "  0  0100  2.90 2.81 1.80\n"]
        self.assertEqual(list(settled.idle_readings(printed)), [8, 100])


if __name__ == "__main__":
    unittest.main()
