from __future__ import annotations

import argparse
import json
import random
import sys
import time
from collections import Counter
from pathlib import Path
from typing import Any, Callable, Dict, List, NamedTuple, Optional

from wm_model import DEFAULT_PROJECT, InvariantViolation, Monitor, Step, World

LAYOUTS = [
    [{"x": 0, "main": True}],
    [{"x": 0, "main": True}, {"x": 1920}],
    [{"x": 0}, {"x": 1920, "main": True}],
    [{"x": 0, "main": True}, {"x": -1920}],
    [{"x": 0, "main": True}, {"x": 1920}, {"x": -1920}],
    [{"x": 0, "main": True}, {"x": 0, "y": -1440, "w": 2560, "h": 1440}],
    [{"x": 0, "w": 1512, "h": 982, "main": True}, {"x": 1512, "w": 3840, "h": 2160}],
]
NAMES = ["1", "2", "3", "4", "5", "mail", "web"]
FORCE_NAMES = ["1", "2", "3", "mail"]
TARGETS: List[Any] = ["main", "secondary", 1, 2, 3]
WEIGHTS = {
    "open": 9,
    "close": 6,
    "native": 5,
    "activate": 3,
    "focus_window": 4,
    "focus_workspace": 8,
    "move_window": 5,
    "blank": 2,
    "rename": 1,
    "delete_workspace": 2,
    "move_workspace": 4,
    "new_project": 1,
    "switch_project": 2,
    "delete_project": 1,
    "persistent": 2,
    "force": 3,
    "displays": 4,
    "wake": 2,
    "observe": 3,
    "observed": 3,
    "idle": 1,
}


class Failure(NamedTuple):
    message: str
    trace: Dict[str, Any]


def pick_window(world: World, rng: random.Random, wanted: Callable[[Any], bool]) -> Optional[int]:
    found = sorted(w.id for w in world.windows.values() if w not in world.dead and wanted(w))
    return rng.choice(found) if found else None


def generate(world: World, rng: random.Random) -> Step:
    while True:
        op = rng.choices(list(WEIGHTS), weights=list(WEIGHTS.values()))[0]
        step = GENERATORS[op](world, rng)
        if step is not None:
            if step["op"] in ("wake", "displays", "native") and rng.random() < 0.25:
                step["settle"] = False
            return step


def generate_open(world: World, rng: random.Random) -> Optional[Step]:
    if len(world.windows) >= 9:
        return None
    window = max([0, *world.windows]) + 1
    step = {"op": "open", "window": window, "app": rng.randint(1, 3)}
    kind = rng.choices(["tiling", "floating", "popup"], weights=[7, 2, 1])[0]
    if kind != "tiling":
        step["kind"] = kind
    if kind != "popup" and rng.random() < 0.2:
        step["focused"] = False
    return step


def generate_native(world: World, rng: random.Random) -> Optional[Step]:
    window = pick_window(world, rng, lambda w: w.parent is not world.popups)
    if window is None:
        return None
    current = world.windows[window].native
    state = "normal" if current != "normal" else rng.choice(["fullscreen", "minimized"])
    step = {"op": "native", "window": window, "state": state}
    if rng.random() < 0.15:
        step["stalled"] = [window]
    return step


def generate_focus_window(world: World, rng: random.Random) -> Optional[Step]:
    window = pick_window(world, rng, lambda w: w.focusable)
    return None if window is None else {"op": "focus_window", "window": window}


def generate_activate(world: World, rng: random.Random) -> Optional[Step]:
    if rng.random() < 0.2:
        return {"op": "activate"}
    window = pick_window(world, rng, lambda w: w.native != "minimized" and w.workspace() is not None)
    return None if window is None else {"op": "activate", "window": window}


def generate_move_window(world: World, rng: random.Random) -> Optional[Step]:
    window = pick_window(world, rng, lambda w: w.focusable)
    return None if window is None else {"op": "move_window", "window": window, "workspace": rng.choice(NAMES)}


def generate_close(world: World, rng: random.Random) -> Optional[Step]:
    window = pick_window(world, rng, lambda w: True)
    return None if window is None else {"op": "close", "window": window}


def generate_observe(world: World, rng: random.Random) -> Optional[Step]:
    window = pick_window(world, rng, lambda w: w.id not in world.observations)
    return None if window is None else {"op": "observe", "window": window, "settle": False}


def generate_observed(world: World, rng: random.Random) -> Optional[Step]:
    if not world.observations:
        return None
    step = {"op": "observed", "window": rng.choice(sorted(world.observations))}
    if rng.random() < 0.3:
        step["timeout"] = True
    return step


def workspace_name(world: World, rng: random.Random) -> str:
    return rng.choice([w.name for w in world.all()])


def generate_project(op: str) -> Callable[[World, random.Random], Optional[Step]]:
    def build(world: World, rng: random.Random) -> Optional[Step]:
        projects = sorted(p for p in world.projects if op != "delete_project" or p != DEFAULT_PROJECT)
        return {"op": op, "project": rng.choice(projects)} if projects else None

    return build


GENERATORS: Dict[str, Callable[[World, random.Random], Optional[Step]]] = {
    "open": generate_open,
    "close": generate_close,
    "native": generate_native,
    "activate": generate_activate,
    "focus_window": generate_focus_window,
    "focus_workspace": lambda world, rng: {"op": "focus_workspace", "workspace": rng.choice(NAMES)},
    "move_window": generate_move_window,
    "blank": lambda world, rng: {"op": "blank"},
    "rename": lambda world, rng: {"op": "rename", "workspace": workspace_name(world, rng), "label": rng.choice(["Code", "Chat"])},
    "delete_workspace": lambda world, rng: {"op": "delete_workspace", "workspace": workspace_name(world, rng)},
    "move_workspace": lambda world, rng: {
        "op": "move_workspace",
        "workspace": workspace_name(world, rng),
        "to": list(rng.choice(world.monitors).point),
    },
    "new_project": lambda world, rng: {"op": "new_project"} if len(world.projects) < 4 else None,
    "switch_project": generate_project("switch_project"),
    "delete_project": generate_project("delete_project"),
    "persistent": lambda world, rng: {"op": "config", "persistent": sorted(rng.sample(NAMES, rng.randint(0, 3)))},
    "force": lambda world, rng: {
        "op": "config",
        "force": {name: rng.sample(TARGETS, rng.randint(1, 2)) for name in sorted(rng.sample(FORCE_NAMES, rng.randint(0, 3)))},
    },
    "displays": lambda world, rng: {"op": "displays", "monitors": rng.choice(LAYOUTS)},
    "wake": lambda world, rng: {"op": "wake"},
    "observe": generate_observe,
    "observed": generate_observed,
    "idle": lambda world, rng: {"op": "idle"},
}


def applicable(world: World, step: Step) -> bool:
    op = step["op"]
    window = world.windows.get(step["window"]) if "window" in step else None
    if op == "open":
        return window is None
    if op == "observed":
        return step["window"] in world.observations
    if "window" in step and window is None:
        return False
    if op == "native":
        return window.parent is not world.popups and (window.native == "normal") != (step["state"] == "normal")
    if op in ("focus_window", "move_window"):
        return window.focusable
    if op == "activate":
        return window is None or window.native != "minimized" and window.workspace() is not None
    if op == "move_workspace":
        return any(list(m.point) == list(step["to"]) for m in world.monitors)
    return True


class Lockstep:
    def __init__(self, monitors: List[Dict[str, Any]], seed: int, legacy: bool):
        self.worlds = [World([Monitor.parse(raw) for raw in monitors], seed + salt, legacy) for salt in (0, 1_000_003)]

    @property
    def world(self) -> World:
        return self.worlds[0]

    def apply(self, step: Step) -> None:
        for world in self.worlds:
            world.apply(step)
        first, second = (world.snapshot() for world in self.worlds)
        if first != second:
            changed = ", ".join(key for key in first if first[key] != second[key])
            raise InvariantViolation(f"result depends on dictionary order ({changed})")


def run_seed(seed: int, steps: int, legacy: bool = False, counts: Optional[Counter] = None) -> Optional[Failure]:
    rng = random.Random(seed)
    trace: Dict[str, Any] = {"name": f"seed {seed}", "seed": seed, "monitors": rng.choice(LAYOUTS), "steps": []}
    try:
        lockstep = Lockstep(trace["monitors"], seed, legacy)
        for _ in range(steps):
            step = generate(lockstep.world, rng)
            trace["steps"].append(step)
            if counts is not None:
                counts[step["op"]] += 1
            lockstep.apply(step)
    except InvariantViolation as error:
        return Failure(str(error), trace)
    return None


def failure_of(trace: Dict[str, Any], legacy: bool) -> Optional[str]:
    try:
        lockstep = Lockstep(trace["monitors"], trace["seed"], legacy)
        for step in trace["steps"]:
            if applicable(lockstep.world, step):
                lockstep.apply(step)
    except InvariantViolation as error:
        return str(error)
    return None


def category(message: str) -> str:
    return "".join("#" if c.isdigit() else c for c in message.split("'")[0].split("(")[0]).strip()


def shrink(failure: Failure, legacy: bool = False) -> Failure:
    wanted = category(failure.message)
    best = failure

    def attempt(changes: Dict[str, Any]) -> bool:
        nonlocal best
        trace = {**best.trace, **changes}
        message = failure_of(trace, legacy)
        if message is None or category(message) != wanted:
            return False
        best = Failure(message, trace)
        return True

    chunk = max(len(best.trace["steps"]) // 2, 1)
    while True:
        index = 0
        removed = False
        while index < len(best.trace["steps"]):
            steps = best.trace["steps"]
            if attempt({"steps": steps[:index] + steps[index + chunk:]}):
                removed = True
            else:
                index += chunk
        if chunk > 1:
            chunk //= 2
        elif not removed:
            break
    for layout in LAYOUTS:
        if len(layout) < len(best.trace["monitors"]) and attempt({"monitors": layout}):
            break
    for index in range(len(best.trace["steps"])):
        for key in ("settle", "stalled", "kind", "focused", "app"):
            step = best.trace["steps"][index]
            if key in step:
                simpler = {k: v for k, v in step.items() if k != key}
                attempt({"steps": best.trace["steps"][:index] + [simpler] + best.trace["steps"][index + 1:]})
    return best


def export(failure: Failure, directory: Path) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"seed-{failure.trace['seed']}.json"
    path.write_text(json.dumps({"version": 1, "failure": failure.message, "scenarios": [failure.trace]}, indent=2) + "\n")
    return path


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--seeds", type=int, default=500)
    parser.add_argument("--start", type=int, default=0)
    parser.add_argument("--steps", type=int, default=40)
    parser.add_argument("--legacy", action="store_true", help="model the workspace repair as it was in 0.5.7")
    parser.add_argument("--export", type=Path, help="write each shrunk failing trace into this directory")
    parser.add_argument("--replay", type=Path, help="replay an exported trace instead of fuzzing")
    arguments = parser.parse_args()

    if arguments.replay is not None:
        failed = False
        for trace in json.loads(arguments.replay.read_text())["scenarios"]:
            message = failure_of({"seed": 0, **trace}, arguments.legacy)
            print(f"{trace['name']}: {message or 'ok'}")
            failed = failed or message is not None
        return 1 if failed else 0

    started = time.monotonic()
    counts: Counter = Counter()
    failures: Dict[str, Failure] = {}
    violations = 0
    for seed in range(arguments.start, arguments.start + arguments.seeds):
        failure = run_seed(seed, arguments.steps, arguments.legacy, counts)
        if failure is not None:
            violations += 1
            failures.setdefault(category(failure.message), failure)
    elapsed = time.monotonic() - started
    print(f"fuzz: {arguments.seeds} seeds, {sum(counts.values())} steps, {violations} invariant violations, {elapsed:.1f}s")
    print("  " + " ".join(f"{op}={count}" for op, count in sorted(counts.items())))
    for failure in failures.values():
        shrunk = shrink(failure, arguments.legacy)
        print(f"seed {shrunk.trace['seed']}: {shrunk.message}")
        print(f"  monitors {json.dumps(shrunk.trace['monitors'])}")
        for step in shrunk.trace["steps"]:
            print(f"  {json.dumps(step)}")
        if arguments.export is not None:
            print(f"  wrote {export(shrunk, arguments.export)}")
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
