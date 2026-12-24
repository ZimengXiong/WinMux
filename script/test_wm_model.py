from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent / "sim"))

import fuzz
import refresh_queue
import wm_model
from wm_model import InvariantViolation, Monitor, World, load_scenarios, replay

CAPABILITIES = {"forced-repair", "visible-focus", "ax-timeout", "light-requeue"}
ONE = [{"x": 0, "main": True}]
TWO = [{"x": 0, "main": True}, {"x": 1920}]
SEEDS = range(8)


def world(monitors=ONE, legacy=False):
    return World([Monitor.parse(raw) for raw in monitors], legacy=legacy)


class ScenarioTest(unittest.TestCase):
    def test_every_scenario_holds_for_any_dictionary_order(self):
        for scenario in load_scenarios():
            for seed in SEEDS:
                with self.subTest(scenario["name"], seed=seed):
                    replay(scenario, seed)

    def test_ungated_scenarios_hold_without_repairs(self):
        for scenario in load_scenarios():
            if "requires" not in scenario:
                with self.subTest(scenario["name"]):
                    replay(scenario, legacy=True)

    def test_gated_scenarios_fail_without_repairs(self):
        for scenario in load_scenarios():
            if "requires" in scenario:
                for seed in SEEDS:
                    with self.subTest(scenario["name"], seed=seed), self.assertRaises(InvariantViolation):
                        replay(scenario, seed, legacy=True)

    def test_scenarios_are_well_formed(self):
        scenarios = load_scenarios()
        names = [scenario["name"] for scenario in scenarios]
        self.assertEqual(len(names), len(set(names)))
        used = set()
        for scenario in scenarios:
            with self.subTest(scenario["name"]):
                self.assertLessEqual(set(scenario.get("requires", [])), CAPABILITIES)
                self.assertEqual(sum(m.get("main", False) for m in scenario["monitors"]), 1)
                self.assertTrue(any(step["op"] == "expect" for step in scenario["steps"]))
                for step in scenario["steps"]:
                    used.add(step["op"])
                    if "focus" in step:
                        self.assertEqual(set(step["focus"]), {"window", "workspace"})
        supported = {name[3:] for name in dir(World) if name.startswith("do_")} | {"expect"}
        self.assertEqual(supported - used, set())

    def test_failed_expectation_names_the_step(self):
        trace = {"monitors": ONE, "steps": [{"op": "expect", "focus": {"window": 9, "workspace": "start"}}]}
        with self.assertRaisesRegex(InvariantViolation, "step 0 .*expected focus"):
            replay(trace)


class InvariantTest(unittest.TestCase):
    def test_unguarded_write_back_poisons_the_cache(self):
        steps = [
            {"op": "open", "window": 1},
            {"op": "observe", "window": 1, "settle": False},
            {"op": "native", "window": 1, "state": "minimized"},
        ]
        replay({"monitors": ONE, "steps": steps + [{"op": "observed", "window": 1}]})
        with self.assertRaisesRegex(InvariantViolation, "cached 'normal' while it is 'minimized'"):
            replay({"monitors": ONE, "steps": steps + [{"op": "observed", "window": 1, "unguarded": True}]})

    def test_a_wake_that_is_never_settled_is_reported(self):
        simulated = world()
        simulated.apply({"op": "open", "window": 1})
        simulated.apply({"op": "focus_workspace", "workspace": "2"})
        with mock.patch.object(World, "layout", lambda self: None):
            with self.assertRaisesRegex(InvariantViolation, "stayed where the wake left them"):
                simulated.apply({"op": "wake"})

    def test_a_window_with_two_parents_is_reported(self):
        simulated = world()
        simulated.apply({"op": "open", "window": 1})
        other = simulated.get("2").root
        other.children.append(simulated.windows[1])
        other.recent.append(simulated.windows[1])
        with self.assertRaisesRegex(InvariantViolation, "isn't its parent"):
            simulated.check()

    def test_closing_an_unfocused_window_may_not_move_focus(self):
        simulated = world()
        for window in (1, 2):
            simulated.apply({"op": "open", "window": window, "app": window})
        stolen = lambda self, closing, workspace, snapshot: (None, self.get("2"))
        with mock.patch.object(World, "focus_after_closure", stolen):
            with self.assertRaisesRegex(InvariantViolation, "closing unfocused window 1 moved focus"):
                simulated.apply({"op": "close", "window": 1})

    def test_overlapping_frames_are_reported(self):
        simulated = world()
        frames = {1: (0, 0, 100, 100), 2: (50, 0, 100, 100)}
        with mock.patch.object(World, "frames", lambda self: frames):
            with self.assertRaisesRegex(InvariantViolation, "windows 1 and 2 overlap"):
                simulated.check()

    def test_tiled_windows_share_their_display(self):
        simulated = world(TWO)
        for window in (1, 2):
            simulated.apply({"op": "open", "window": window})
        self.assertEqual(simulated.frames(), {1: (0, 0, 960, 1080), 2: (960, 0, 960, 1080)})


class RefreshQueueTest(unittest.TestCase):
    def test_every_reachable_state_serves_what_it_owes(self):
        result = refresh_queue.explore()
        self.assertEqual(result.violations, {})
        self.assertGreater(result.states, 1000)

    def test_every_reachable_state_drains(self):
        self.assertEqual([s for s in refresh_queue.reachable() if not refresh_queue.drains(s)], [])

    def test_exploration_visits_every_reachable_state(self):
        self.assertEqual(refresh_queue.explore().states, len(refresh_queue.reachable()))

    def test_the_old_queue_loses_a_cancelled_barrier(self):
        violations = refresh_queue.explore(legacy=True).violations
        self.assertIn("idle while barrier is still owed", violations)
        self.assertIn("idle while layout is still owed", violations)
        self.assertEqual(
            violations["idle while barrier is still owed"],
            (("event", "created"), ("begin", "light"), ("finish", "skip")),
        )

    def test_wake_outranks_everything_it_merges_with(self):
        for kind in refresh_queue.ARRIVALS + ("hotkey",):
            self.assertEqual(refresh_queue.merge("wake", kind), "wake")
            self.assertEqual(refresh_queue.merge(kind, "wake"), "wake")


class FuzzTest(unittest.TestCase):
    def test_seeded_runs_keep_every_invariant(self):
        for seed in range(80):
            failure = fuzz.run_seed(seed, 40)
            self.assertIsNone(failure, failure and f"{failure.message} {failure.trace}")

    def test_runs_are_reproducible(self):
        first = fuzz.run_seed(1, 40, legacy=True)
        second = fuzz.run_seed(1, 40, legacy=True)
        self.assertIsNotNone(first)
        self.assertEqual(first, second)

    def test_shrunk_traces_export_and_replay(self):
        failure = fuzz.run_seed(1, 40, legacy=True)
        shrunk = fuzz.shrink(failure, legacy=True)
        self.assertLess(len(shrunk.trace["steps"]), len(failure.trace["steps"]))
        self.assertEqual(fuzz.failure_of(shrunk.trace, legacy=True), shrunk.message)
        for index in range(len(shrunk.trace["steps"])):
            steps = shrunk.trace["steps"][:index] + shrunk.trace["steps"][index + 1:]
            message = fuzz.failure_of({**shrunk.trace, "steps": steps}, legacy=True)
            self.assertTrue(message is None or fuzz.category(message) != fuzz.category(shrunk.message))
        with tempfile.TemporaryDirectory() as directory:
            path = fuzz.export(shrunk, Path(directory))
            self.assertEqual(wm_model.load_scenarios(path), [shrunk.trace])

    def test_the_old_repair_is_caught(self):
        categories = set()
        for seed in range(60):
            failure = fuzz.run_seed(seed, 40, legacy=True)
            if failure is not None:
                categories.add(fuzz.category(failure.message))
        self.assertIn("viewport", categories)
        self.assertIn("generated incompatible fallback workspace", categories)
        self.assertIn("result depends on dictionary order", categories)


if __name__ == "__main__":
    unittest.main()
