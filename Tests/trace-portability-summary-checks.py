#!/usr/bin/env python3
"""The cross-platform summary comparison: a host without the recording
agent's file counts recording-overhead samples under the agent's ordinary
frames, so exactly those samples may move; anything else must match."""
import copy
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('trace_portability', ROOT/'Tests/trace-portability.py')
portability = importlib.util.module_from_spec(spec)
spec.loader.exec_module(portability)


def row(image, symbol, self, total):
    return {'image': image, 'symbol': symbol, 'self': self, 'total': total}


# The recording host: one overhead sample, read with the marker.
MARKED = {'cpuSamples': 907, 'topFunctions': [
    row('worker', 'hot_inner', 906, 906), row('worker', 'main', 0, 604),
    row('libgsperf-agent.so', portability.OVERHEAD, 1, 1)]}
# Another host: the same sample under the agent's frames, inside main.
UNMARKED = {'cpuSamples': 907, 'topFunctions': [
    row('worker', 'hot_inner', 906, 906), row('worker', 'main', 0, 605),
    row('libc.so.6', 'sigprocmask', 1, 1), row('libc.so.6', '_IO_printf', 0, 1)]}


class Summary(unittest.TestCase):
    def test_identical_summaries_move_nothing(self):
        self.assertEqual(portability.summary_equivalent(MARKED, copy.deepcopy(MARKED)), 0)
        self.assertEqual(portability.summary_equivalent(UNMARKED, copy.deepcopy(UNMARKED)), 0)

    def test_overhead_read_without_the_marker_matches_both_ways(self):
        self.assertEqual(portability.summary_equivalent(MARKED, UNMARKED), 1)
        self.assertEqual(portability.summary_equivalent(UNMARKED, MARKED), 1)

    def test_more_moved_than_the_overhead_fails(self):
        other = copy.deepcopy(UNMARKED)
        other['topFunctions'][0]['self'] = 905
        other['topFunctions'][2]['self'] = 2
        with self.assertRaises(AssertionError):
            portability.summary_equivalent(MARKED, other)

    def test_a_one_sided_row_above_the_overhead_fails(self):
        other = copy.deepcopy(UNMARKED)
        other['topFunctions'][3]['total'] = 2
        with self.assertRaises(AssertionError):
            portability.summary_equivalent(MARKED, other)

    def test_other_fields_still_match_exactly(self):
        other = copy.deepcopy(UNMARKED)
        other['cpuSamples'] = 908
        with self.assertRaises(AssertionError):
            portability.summary_equivalent(MARKED, other)

    def test_without_overhead_on_either_side_rows_must_match(self):
        other = copy.deepcopy(UNMARKED)
        other['topFunctions'][1]['total'] = 606
        with self.assertRaises(AssertionError):
            portability.summary_equivalent(UNMARKED, other)


if __name__ == '__main__':
    unittest.main(verbosity=2)
