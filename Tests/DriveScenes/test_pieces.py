#!/usr/bin/python3
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from pieces import closed_pictures, pieces, unclear


def video(count, first, last="-1000000.000", page="3"):
    return ["VIDEO", "local", "1000.0", "1060.0", str(count), first, last, page]


class Pieces(unittest.TestCase):
    def state(self, *words):
        found = pieces([video(*words)])
        return found[0]["state"], unclear(found)

    def test_a_picture_that_only_differs_by_rounding_is_fine(self):
        for first in ("0.000", "-0.119", "-0.238", "0.119"):
            self.assertEqual(self.state(1, first), ("read", 0), first)

    def test_half_a_millisecond_is_the_edge(self):
        self.assertEqual(self.state(1, "-500.000"), ("read", 0))
        self.assertEqual(self.state(1, "-500.001"), ("off", 1))
        self.assertEqual(self.state(1, "0.000", "500.000"), ("read", 0))
        self.assertEqual(self.state(1, "0.000", "500.001"), ("off", 1))

    def test_a_picture_one_millisecond_off_is_unclear(self):
        self.assertEqual(self.state(1, "-1000.000"), ("off", 1))
        self.assertEqual(self.state(4, "-1000.000"), ("off", 1))
        self.assertEqual(self.state(4, "0.000", "1000.000"), ("off", 1))

    def test_a_piece_without_pictures_is_unclear(self):
        found = pieces([video(0, "none", "none", "2")])
        self.assertEqual((found[0]["state"], found[0]["page"], unclear(found)), ("unread", "2", 1))

    def test_one_bad_piece_among_good_ones_counts(self):
        rows = [video(3, "0.000"), video(3, "-1000.000"), ["PICTURE", "local", "1000.0"], video(1, "-0.119")]
        self.assertEqual(unclear(pieces(rows)), 1)

    def test_a_closed_picture_keeps_its_reason(self):
        rows = [
            ["COLOR", "local", "1000.0", "0.40", "0.000"],
            ["COLOR", "local", "1005.0", "closed", "-0.119", "read", "not_verified"],
        ]
        self.assertEqual(closed_pictures(rows), [{"kind": "local", "at": 1005.0, "from_start": "-0.119", "file": "read", "error": "not_verified"}])


if __name__ == "__main__":
    unittest.main()
