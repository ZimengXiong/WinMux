from __future__ import annotations

import argparse
import sys
from collections import deque
from typing import Deque, Dict, FrozenSet, List, NamedTuple, Optional, Tuple


class Event(NamedTuple):
    barrier: bool
    geometry: bool
    wake: bool
    reuse: bool
    reset: bool = False


EVENTS: Dict[str, Event] = {
    "geometry": Event(barrier=True, geometry=True, wake=False, reuse=False),
    "created": Event(barrier=True, geometry=False, wake=False, reuse=False),
    "focus": Event(barrier=False, geometry=False, wake=False, reuse=True),
    "tab": Event(barrier=False, geometry=False, wake=False, reuse=True),
    "wake": Event(barrier=True, geometry=False, wake=True, reuse=False),
    "reset": Event(barrier=True, geometry=False, wake=False, reuse=False, reset=True),
    "hotkey": Event(barrier=True, geometry=False, wake=False, reuse=True),
}
ARRIVALS = ("geometry", "created", "focus", "tab", "wake", "reset")
PHASES = ("queued", "started", "refreshed")

Operation = Tuple[str, str]
Trace = Tuple[Operation, ...]


class Active(NamedTuple):
    kind: str
    phase: str
    covers: FrozenSet[str]


class State(NamedTuple):
    active: Optional[Active] = None
    pending: Optional[str] = None
    owed: FrozenSet[str] = frozenset()
    light: Optional[str] = None


OPERATIONS: List[Operation] = (
    [("event", kind) for kind in ARRIVALS]
    + [("advance", "session"), ("begin", "light"), ("finish", "refresh"), ("finish", "skip"), ("finish", "cancelled")]
)


def score(kind: str) -> int:
    event = EVENTS[kind]
    return (4 if event.wake else 0) + (2 if event.barrier else 0) + (0 if event.reuse else 1)


def merge(old: Optional[str], new: str) -> str:
    return new if old is None or score(new) >= score(old) else old


def obligations(kind: str) -> FrozenSet[str]:
    event = EVENTS[kind]
    owed = set()
    if event.geometry or event.reset:
        owed.add("layout")
    if event.barrier and not event.geometry:
        owed.add("barrier")
    if event.wake:
        owed.add("reassert")
    return frozenset(owed)


def schedule(state: State, kind: str) -> State:
    pending = EVENTS[state.pending] if state.pending is not None else None
    if EVENTS[kind].geometry and pending is not None and (pending.geometry or pending.reset):
        return state
    if state.active is not None:
        return state._replace(pending=merge(state.pending, kind))
    return state._replace(active=Active(kind, "queued", frozenset()))


def advance(state: State) -> State:
    active = state.active
    event = EVENTS[active.kind]
    if active.phase == "queued":
        return state._replace(active=Active(active.kind, "started", state.owed))
    if active.phase == "started":
        done = active.covers & {"barrier"} if event.barrier else frozenset()
        return state._replace(active=Active(active.kind, "refreshed", active.covers), owed=state.owed - done)
    done = set()
    if not event.reuse:
        done.add("layout")
    if event.wake:
        done.add("reassert")
    state = state._replace(active=None, owed=state.owed - (active.covers & done))
    if state.pending is None:
        return state
    return schedule(state._replace(pending=None), state.pending)


def begin_light(state: State, legacy: bool) -> State:
    pending = state.pending
    if state.active is not None:
        event = EVENTS[state.active.kind]
        if event.wake or not legacy and (event.barrier or not event.reuse):
            pending = merge(pending, state.active.kind)
    return state._replace(active=None, pending=pending, light="running")


def finish_light(state: State, outcome: str, legacy: bool) -> State:
    state = state._replace(light=None)
    if outcome == "refresh":
        if legacy:
            return schedule(state, "hotkey")
        return schedule(state._replace(pending=None), merge(state.pending, "hotkey"))
    if legacy or state.active is not None or state.pending is None:
        return state
    return schedule(state._replace(pending=None), state.pending)


def step(state: State, operation: Operation, legacy: bool = False) -> Optional[State]:
    name, argument = operation
    if name == "event":
        return schedule(state._replace(owed=state.owed | obligations(argument)), argument)
    if name == "advance":
        return advance(state) if state.active is not None else None
    if name == "begin":
        return begin_light(state, legacy) if state.light is None else None
    return finish_light(state, argument, legacy) if state.light is not None else None


def violation(state: State) -> Optional[str]:
    if state.light is not None or state.active is not None:
        return None
    if state.pending is not None:
        return f"'{state.pending}' is parked in the pending slot with no session to drain it"
    if state.owed:
        return f"idle while {', '.join(sorted(state.owed))} is still owed"
    return None


class Exploration(NamedTuple):
    states: int
    depth: int
    violations: Dict[str, Trace]


def explore(legacy: bool = False) -> Exploration:
    start = State()
    seen = {start}
    queue: Deque[Tuple[State, Trace]] = deque([(start, ())])
    violations: Dict[str, Trace] = {}
    depth = 0
    while queue:
        state, trace = queue.popleft()
        depth = max(depth, len(trace))
        problem = violation(state)
        if problem is not None:
            violations.setdefault(problem, trace)
        for operation in OPERATIONS:
            following = step(state, operation, legacy)
            if following is None or following in seen:
                continue
            seen.add(following)
            queue.append((following, trace + (operation,)))
    return Exploration(len(seen), depth, violations)


def drains(state: State, legacy: bool = False) -> bool:
    if state.light is not None:
        state = finish_light(state, "skip", legacy)
    for _ in range(2 * len(PHASES) + 1):
        if state.active is None:
            break
        state = advance(state)
    return state == State()


def reachable(legacy: bool = False) -> List[State]:
    seen = {State()}
    stack = [State()]
    while stack:
        state = stack.pop()
        for operation in OPERATIONS:
            following = step(state, operation, legacy)
            if following is not None and following not in seen:
                seen.add(following)
                stack.append(following)
    return list(seen)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--legacy", action="store_true", help="model the queue as it was in 0.5.7")
    arguments = parser.parse_args()
    result = explore(arguments.legacy)
    stuck = [state for state in reachable(arguments.legacy) if not drains(state, arguments.legacy)]
    print(f"refresh queue: {result.states} states, depth {result.depth}, {len(result.violations)} violations, {len(stuck)} undrained")
    for problem, trace in sorted(result.violations.items(), key=lambda item: (len(item[1]), item[0])):
        print(f"  {problem}: {' '.join('/'.join(operation) for operation in trace)}")
    return 1 if result.violations or stuck else 0


if __name__ == "__main__":
    sys.exit(main())
