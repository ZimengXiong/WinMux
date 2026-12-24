from __future__ import annotations

import json
import math
import random
import re
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Set, Tuple

DEFAULT_PROJECT = "default"
SCENARIOS_PATH = Path(__file__).with_name("scenarios.json")

COMMANDS = {
    "focus_window",
    "focus_workspace",
    "move_window",
    "blank",
    "rename",
    "delete_workspace",
    "move_workspace",
    "new_project",
    "switch_project",
    "delete_project",
}

Point = Tuple[int, int]
Step = Dict[str, Any]


class InvariantViolation(Exception):
    pass


def require(condition: bool, message: str) -> None:
    if not condition:
        raise InvariantViolation(message)


def name_key(name: str) -> List[Tuple[int, int, str]]:
    return [
        (0, int(part), "") if part.isdigit() else (1, 0, part)
        for part in re.findall(r"\d+|\D+", name)
    ]


class Monitor:
    def __init__(self, x: int, y: int = 0, w: int = 1920, h: int = 1080, main: bool = False):
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.main = main

    @staticmethod
    def parse(raw: Dict[str, Any]) -> Monitor:
        return Monitor(raw["x"], raw.get("y", 0), raw.get("w", 1920), raw.get("h", 1080), raw.get("main", False))

    @property
    def point(self) -> Point:
        return (self.x, self.y)

    def contains(self, point: Point) -> bool:
        return self.x <= point[0] < self.x + self.w and self.y <= point[1] < self.y + self.h

    def distance(self, point: Point) -> float:
        dx = max(self.x - point[0], 0, point[0] - (self.x + self.w))
        dy = max(self.y - point[1], 0, point[1] - (self.y + self.h))
        return math.hypot(dx, dy)


class Node:
    def __init__(self, kind: str):
        self.kind = kind
        self.parent: Optional[Node] = None
        self.children: List[Node] = []
        self.recent: List[Node] = []

    def bind(self, parent: Node, index: int = -1) -> None:
        if self.parent is not None:
            self.unbind()
        parent.children.insert(len(parent.children) if index < 0 else index, self)
        self.parent = parent
        self.mark_recent()

    def unbind(self) -> Node:
        parent = self.parent
        require(parent is not None, f"{self.kind} is already unbound")
        parent.children.remove(self)
        parent.recent.remove(self)
        self.parent = None
        return parent

    def mark_recent(self) -> None:
        parent = self.parent
        if parent is None:
            return
        if self in parent.recent:
            parent.recent.remove(self)
        parent.recent.insert(0, self)
        parent.mark_recent()

    def windows(self) -> List[Window]:
        found: List[Window] = []
        for child in self.children:
            if isinstance(child, Window):
                found.append(child)
            else:
                found.extend(child.windows())
        return found

    def workspace(self) -> Optional[Workspace]:
        node: Optional[Node] = self
        while node is not None and not isinstance(node, Workspace):
            node = node.parent
        return node

    def most_recent_window(self) -> Optional[Window]:
        if isinstance(self, Window):
            return self
        return self.recent[0].most_recent_window() if self.recent else None

    def focusable_window(self, excluding: Optional[Window] = None) -> Optional[Window]:
        if isinstance(self, Window):
            return self if self is not excluding and self.focusable else None
        if self.kind not in ("workspace", "tiles"):
            return None
        for child in self.recent:
            found = child.focusable_window(excluding)
            if found is not None:
                return found
        return None


class Window(Node):
    def __init__(self, window_id: int, app: int):
        super().__init__("window")
        self.id = window_id
        self.app = app
        self.native = "normal"
        self.cached: Optional[str] = None
        self.generation = 0
        self.origin: Optional[Tuple[str, Optional[str]]] = None

    @property
    def focusable(self) -> bool:
        return self.parent is not None and self.parent.kind in ("workspace", "tiles")

    @property
    def fullscreen(self) -> bool:
        return self.parent is not None and self.parent.kind == "fullscreen"

    def invalidate(self) -> None:
        self.generation += 1
        self.cached = None

    def transition(self, native: str) -> None:
        self.native = native
        self.invalidate()

    def record(self, observed: str, token: int) -> None:
        if self.generation == token:
            self.cached = observed


class Workspace(Node):
    def __init__(self, workspace_id: int, name: str):
        super().__init__("workspace")
        self.id = workspace_id
        self.name = name
        self.project = DEFAULT_PROJECT
        self.preferred: Optional[Point] = None
        self.transient = False
        self.automatic = False

    @property
    def root(self) -> Node:
        return self.container("tiles")

    @property
    def floating(self) -> List[Node]:
        return [child for child in self.children if isinstance(child, Window)]

    @property
    def empty(self) -> bool:
        return not self.windows()

    @property
    def fullscreen(self) -> Node:
        return self.container("fullscreen")

    def container(self, kind: str) -> Node:
        for child in self.children:
            if child.kind == kind:
                return child
        node = Node(kind)
        node.bind(self)
        return node


class Project:
    def __init__(self, project_id: str, order: int):
        self.id = project_id
        self.order = order
        self.workspaces: List[int] = []


class Viewport:
    def __init__(self, active: Optional[int] = None, previous: Optional[int] = None, last: Optional[Dict[str, int]] = None):
        self.active = active
        self.previous = previous
        self.last = dict(last or {})


class Frozen:
    def __init__(self, window: Optional[int], workspace: str, monitor: int):
        self.window = window
        self.workspace = workspace
        self.monitor = monitor

    def key(self) -> Tuple[Optional[int], str, int]:
        return (self.window, self.workspace, self.monitor)


Live = Tuple[Optional[Window], Workspace]


class World:
    def __init__(self, monitors: Iterable[Monitor], seed: int = 0, legacy: bool = False):
        self.monitors = list(monitors)
        self.legacy = legacy
        self.rng = random.Random(seed)
        self.workspaces: Dict[int, Workspace] = {}
        self.projects: Dict[str, Project] = {DEFAULT_PROJECT: Project(DEFAULT_PROJECT, 0)}
        self.viewports: Dict[Point, Viewport] = {}
        self.minimized = Node("minimized")
        self.popups = Node("popups")
        self.windows: Dict[int, Window] = {}
        self.dead: List[Window] = []
        self.force: Dict[str, List[Any]] = {}
        self.persistent: Set[str] = set()
        self.labels: Dict[str, str] = {}
        self.next_workspace = 1
        self.next_project = 1
        self.native_order: List[int] = []
        self.native_focused: Optional[int] = None
        self.last_native: Optional[int] = None
        self.requested_native: Optional[int] = None
        self.return_target: Optional[Tuple[int, int, int]] = None
        self.observations: Dict[int, Tuple[str, int]] = {}
        self.drifted: Set[int] = set()
        self.owes_reassertion = False
        self.pending = False
        self.active_depth = 0
        start = self.get("start")
        self.focus = Frozen(None, start.name, 0)
        self.last_known = self.focus
        self.previous: Optional[Frozen] = None
        self.previous_workspace: Optional[str] = None
        self.previous_workspace_recent = False
        require(self.focus_workspace(start), "start workspace can't be focused")
        self.refresh_model()

    def shuffled(self, items: Iterable[Any]) -> List[Any]:
        result = list(items)
        self.rng.shuffle(result)
        return result

    def main_monitor(self) -> Monitor:
        return next((m for m in self.monitors if m.main), self.monitors[0])

    def sorted_monitors(self) -> List[Monitor]:
        return sorted(self.monitors, key=lambda m: m.point)

    def approximate(self, point: Point) -> Monitor:
        for monitor in self.monitors:
            if monitor.contains(point):
                return monitor
        return min(self.monitors, key=lambda m: m.distance(point))

    def all(self) -> List[Workspace]:
        return sorted(self.workspaces.values(), key=lambda w: name_key(w.name))

    def existing(self, name: str) -> Optional[Workspace]:
        return next((w for w in self.workspaces.values() if w.name == name), None)

    def by_id(self, workspace_id: Optional[int]) -> Optional[Workspace]:
        return self.workspaces.get(workspace_id) if workspace_id is not None else None

    def get(self, name: str) -> Workspace:
        found = self.existing(name)
        if found is not None:
            return found
        workspace = Workspace(self.next_workspace, name)
        self.next_workspace += 1
        self.workspaces[workspace.id] = workspace
        self.projects[DEFAULT_PROJECT].workspaces.append(workspace.id)
        return workspace

    def assign_project(self, workspace: Workspace, project: str) -> None:
        if workspace.project == project:
            return
        self.projects[workspace.project].workspaces.remove(workspace.id)
        workspace.project = project
        self.projects[project].workspaces.append(workspace.id)

    def seed_monitor(self, workspace: Workspace, monitor: Monitor) -> None:
        if workspace.preferred is None:
            workspace.preferred = (self.forced_monitor(workspace.name) or monitor).point

    def resolve(self, description: Any) -> Optional[Monitor]:
        ordered = self.sorted_monitors()
        if description == "main":
            return self.main_monitor()
        if description == "secondary":
            if len(ordered) != 2:
                return None
            return next((m for m in ordered if m.point != self.main_monitor().point), None)
        return ordered[description - 1] if 0 < description <= len(ordered) else None

    def forced_monitor(self, name: str) -> Optional[Monitor]:
        for description in self.force.get(name, []):
            monitor = self.resolve(description)
            if monitor is not None:
                return monitor
        return None

    def valid(self, name: str, point: Point) -> bool:
        forced = self.forced_monitor(name)
        return forced is None or forced.point == point

    def visible(self, workspace: Workspace) -> bool:
        return any(v.active == workspace.id for v in self.viewports.values())

    def visible_monitor(self, workspace: Workspace) -> Optional[Monitor]:
        for point, viewport in self.shuffled(self.viewports.items()):
            if viewport.active == workspace.id:
                return self.approximate(point)
        return None

    def monitor_of(self, workspace: Workspace) -> Monitor:
        found = self.visible_monitor(workspace) or self.forced_monitor(workspace.name)
        if found is not None:
            return found
        if workspace.preferred is not None:
            return self.approximate(workspace.preferred)
        return self.visible_monitor(self.live()[1]) or self.main_monitor()

    def viewport(self, point: Point) -> Viewport:
        return self.viewports.setdefault(point, Viewport())

    def set_active(self, point: Point, workspace: Workspace) -> bool:
        if not self.valid(workspace.name, point):
            return False
        if any(other != point and v.active == workspace.id for other, v in self.viewports.items()):
            return False
        viewport = self.viewport(point)
        if viewport.active != workspace.id:
            viewport.previous = viewport.active
        viewport.active = workspace.id
        viewport.last[workspace.project] = workspace.id
        self.check_hierarchy()
        return True

    def active(self, monitor: Monitor) -> Workspace:
        found = self.by_id(self.viewport(monitor.point).active)
        if found is not None:
            return found
        self.active_depth += 1
        try:
            require(self.active_depth < 8, f"active workspace of {monitor.point} recurses forever")
            self.rearrange()
            return self.active(monitor)
        finally:
            self.active_depth -= 1

    def frozen(self, live: Live) -> Frozen:
        window, workspace = live
        point = self.monitor_of(workspace).point
        ordered = [m.point for m in self.sorted_monitors()]
        return Frozen(window.id if window else None, workspace.name, ordered.index(point) + 1 if point in ordered else 0)

    def attached(self, window_id: Optional[int]) -> Optional[Window]:
        window = self.windows.get(window_id) if window_id is not None else None
        return window if window is not None and window.workspace() is not None else None

    def thaw(self, frozen: Optional[Frozen]) -> Optional[Live]:
        if frozen is None:
            return None
        workspace = self.existing(frozen.workspace)
        if workspace is None:
            return None
        window = self.attached(frozen.window)
        if window is not None and window.focusable and window.workspace() is workspace:
            return (window, workspace)
        return (workspace.focusable_window(), workspace)

    def live(self) -> Live:
        found = self.thaw(self.focus)
        if found is not None:
            return found
        workspace = self.active(self.main_monitor())
        return (workspace.focusable_window(), workspace)

    def history(self, frozen: Optional[Frozen]) -> Optional[Live]:
        found = self.thaw(frozen)
        return None if found is None or found == self.live() else found

    def set_focus(self, live: Live) -> bool:
        window, workspace = live
        requested = window.id if window is not None and window.fullscreen else None
        if self.focus.key() == self.frozen(live).key():
            self.requested_native = requested or self.requested_native
            return self.visible(workspace) or self.set_active(self.monitor_of(workspace).point, workspace)
        old_window, old_workspace = self.live()
        if not self.set_active(self.monitor_of(workspace).point, workspace):
            return False
        if old_workspace is not workspace and old_window is not None:
            old_window.mark_recent()
        self.focus = self.frozen(live)
        self.requested_native = requested
        if window is not None:
            window.mark_recent()
        return True

    def native_target(self) -> Optional[Window]:
        window = self.attached(self.focus.window)
        if (
            window is not None
            and window.fullscreen
            and window.workspace().name == self.focus.workspace
            and window.id in (self.requested_native, self.last_native)
        ):
            return window
        return self.live()[0]

    def focus_workspace(self, workspace: Workspace, or_fullscreen: bool = True) -> bool:
        window = workspace.focusable_window()
        if window is None and or_fullscreen:
            window = workspace.fullscreen.most_recent_window()
        return self.set_focus((window, workspace))

    def focus_window(self, window: Window) -> bool:
        workspace = window.workspace()
        return workspace is not None and self.set_focus((window, workspace))

    def focus_changed(self) -> None:
        current = self.frozen(self.live())
        if current.key() != self.last_known.key():
            self.previous = self.last_known
        if current.workspace != self.last_known.workspace:
            self.previous_workspace = self.last_known.workspace
            self.previous_workspace_recent = True
        self.last_known = current

    def has_windows(self, workspace: Workspace) -> bool:
        return not workspace.empty or any(
            isinstance(w, Window) and w.origin is not None and w.origin[1] == workspace.name
            for w in self.minimized.children
        )

    def ordinary_empty(self, workspace: Workspace) -> bool:
        return not self.has_windows(workspace) and workspace.name not in self.persistent

    def ordered(self, project: str) -> List[Workspace]:
        if project not in self.projects:
            return []
        return [self.workspaces[i] for i in self.projects[project].workspaces if i in self.workspaces]

    def presentation(self) -> List[Workspace]:
        ordered = sorted(self.projects.values(), key=lambda p: (p.id != DEFAULT_PROJECT, p.order, name_key(p.id)))
        for project in ordered:
            self.ensure_minimum(project.id)
        return [w for project in ordered for w in self.ordered(project.id)]

    def ensure_minimum(self, project: str) -> None:
        if not any(w.project == project for w in self.workspaces.values()):
            self.create_blank(project, self.main_monitor())

    def retained_empty(self, project: str) -> Optional[Workspace]:
        ordered = self.ordered(project)
        empty = sorted(
            (w for w in ordered if self.ordinary_empty(w)),
            key=lambda w: (w.transient, name_key(w.name)),
        )
        if not empty:
            return None
        shown = next((w for w in empty if self.visible(w)), None)
        if all(self.ordinary_empty(w) for w in ordered):
            return shown or empty[0]
        if shown is None:
            return None
        index = ordered.index(shown)
        neighbours = ordered[max(index - 1, 0):index] + ordered[index + 1:index + 2]
        return shown if any(not self.ordinary_empty(w) for w in neighbours) else None

    def user_facing(self, workspace: Workspace) -> bool:
        return (
            self.has_windows(workspace)
            or self.visible(workspace)
            or workspace.name in self.persistent
            or self.retained_empty(workspace.project) is workspace
        )

    def available(self, workspace: Workspace, monitor: Monitor) -> bool:
        return self.valid(workspace.name, monitor.point) and (
            not self.visible(workspace) or self.monitor_of(workspace).point == monitor.point
        )

    def automatic_name(self, monitor: Monitor) -> str:
        index = 1
        while self.existing(str(index)) is not None or not self.valid(str(index), monitor.point):
            index += 1
        return str(index)

    def create_blank(self, project: str, monitor: Monitor, transient: bool = True) -> Workspace:
        workspace = self.get(self.automatic_name(monitor))
        workspace.automatic = True
        workspace.transient = transient
        self.assign_project(workspace, project)
        self.seed_monitor(workspace, monitor)
        return workspace

    def fallback(self, project: str, monitor: Monitor, excluding: Optional[Workspace]) -> Workspace:
        retained = self.retained_empty(project)
        if retained is not None and retained is not excluding and self.available(retained, monitor):
            return retained
        for workspace in self.ordered(project):
            if workspace is not excluding and workspace.empty and self.available(workspace, monitor):
                return workspace
        return self.create_blank(project, monitor, transient=False)

    def activate_preserving_source(self, workspace: Workspace, target: Monitor) -> bool:
        if self.visible(workspace):
            source = self.monitor_of(workspace)
            if source.point != target.point:
                replacement = self.fallback(workspace.project, source, workspace)
                require(
                    self.set_active(source.point, replacement),
                    f"generated incompatible fallback workspace '{replacement.name}' for {source.point}",
                )
        return self.set_active(target.point, workspace)

    def invalid_viewports(self) -> List[Tuple[Point, Viewport, Workspace]]:
        found = []
        for point, viewport in self.shuffled(self.viewports.items()):
            workspace = self.by_id(viewport.active)
            if workspace is not None and not self.valid(workspace.name, point):
                found.append((point, viewport, workspace))
        return found

    def repair_viewports(self) -> None:
        if self.legacy:
            for _, _, workspace in self.invalid_viewports():
                forced = self.forced_monitor(workspace.name)
                if forced is not None:
                    self.activate_preserving_source(workspace, forced)
            for _, viewport, workspace in self.invalid_viewports():
                viewport.active = None
                if viewport.previous == workspace.id:
                    viewport.previous = None
            return
        displaced = []
        for _, viewport, workspace in self.invalid_viewports():
            viewport.active = None
            viewport.previous = workspace.id
            displaced.append(workspace)
        for workspace in sorted(displaced, key=lambda w: (w.name == self.focus.workspace, name_key(w.name))):
            forced = self.forced_monitor(workspace.name)
            if forced is not None:
                self.set_active(forced.point, workspace)

    def rearrange(self) -> None:
        old = {point: Viewport(v.active, v.previous, v.last) for point, v in self.viewports.items()}
        current = [m.point for m in self.monitors]
        occupied = {point for point, v in old.items() if self.by_id(v.active) is not None}
        if {p for p in occupied if self.valid(self.workspaces[old[p].active].name, p)} == set(current):
            return
        mapping: Dict[Point, Point] = {}
        for point in current:
            if point in occupied:
                occupied.remove(point)
                mapping[point] = point
        for point in current:
            if point in mapping or not occupied:
                continue
            candidates = self.shuffled(occupied)
            nearest = min(candidates, key=lambda p: (math.dist(p, point), (0, 0) if self.legacy else p))
            occupied.remove(nearest)
            mapping[point] = nearest
        self.viewports = {}
        for point in current:
            source = mapping.get(point)
            preserved = old.get(source) if source is not None else old.get(point)
            if preserved is not None:
                self.viewports[point] = Viewport(None, preserved.previous, preserved.last)
            existing = self.by_id(old[source].active) if source is not None else None
            if existing is not None and self.set_active(point, existing):
                continue
            project = existing.project if existing is not None else DEFAULT_PROJECT
            replacement = self.fallback(project, self.approximate(point), existing)
            require(
                self.set_active(point, replacement),
                f"generated incompatible fallback workspace '{replacement.name}' for {point}",
            )

    def survives(self, workspace: Workspace, retained: Dict[str, Optional[Workspace]]) -> bool:
        return (
            self.visible(workspace)
            or self.has_windows(workspace)
            or workspace.name in self.persistent
            or self.return_target is not None and self.return_target[0] == workspace.id
            or len(self.ordered(workspace.project)) == 1
            or retained.get(workspace.project) is workspace
        )

    def prune(self) -> None:
        retained = {p: self.retained_empty(p) for p in self.projects}
        focused = self.live()[1]
        replacement: Optional[Workspace] = None
        for workspace in [w for w in self.all() if not self.survives(w, retained)]:
            if workspace is focused:
                replacement = self.pruned_focus_replacement(workspace)
            self.remove(workspace)
        if replacement is not None and self.live()[1] is not replacement:
            self.focus_workspace(replacement, or_fullscreen=False)

    def pruned_focus_replacement(self, workspace: Workspace) -> Optional[Workspace]:
        shown = [w for w in self.all() if w is not workspace and self.visible(w)]
        main = self.active(self.main_monitor())
        if main in shown:
            return main
        return next((w for w in shown if w.project == workspace.project), shown[0] if shown else None)

    def remove(self, workspace: Workspace) -> None:
        del self.workspaces[workspace.id]
        self.projects[workspace.project].workspaces.remove(workspace.id)
        for viewport in self.viewports.values():
            if viewport.active == workspace.id:
                viewport.active = None
            if viewport.previous == workspace.id:
                viewport.previous = None
            viewport.last = {p: i for p, i in viewport.last.items() if i != workspace.id}

    def ensure_visible(self) -> None:
        for monitor in self.monitors:
            viewport = self.viewport(monitor.point)
            if self.by_id(viewport.active) is not None:
                continue
            project = self.missing_project(viewport)
            workspace = self.preferred_workspace(project, monitor) or self.create_blank(project, monitor)
            require(self.set_active(monitor.point, workspace), f"can't show '{workspace.name}' on {monitor.point}")

    def missing_project(self, viewport: Viewport) -> str:
        previous = self.by_id(viewport.previous)
        if previous is not None:
            return previous.project
        for project, workspace_id in sorted(viewport.last.items(), key=lambda item: name_key(item[0])):
            if workspace_id in self.workspaces:
                return project
        return DEFAULT_PROJECT

    def preferred_workspace(self, project: str, monitor: Monitor) -> Optional[Workspace]:
        return next((w for w in self.presentation() if w.project == project and self.available(w, monitor)), None)

    def reconcile(self) -> None:
        for workspace in self.workspaces.values():
            if workspace.transient and self.has_windows(workspace):
                workspace.transient = False
        for viewport in self.viewports.values():
            if viewport.active not in self.workspaces:
                viewport.active = None
            if viewport.previous not in self.workspaces:
                viewport.previous = None
            viewport.last = {
                p: i for p, i in viewport.last.items() if i in self.workspaces and self.workspaces[i].project == p
            }
        self.repair_viewports()
        self.rearrange()
        self.prune()
        self.ensure_visible()
        if not self.legacy:
            self.recover_hidden_focus()
        self.check_hierarchy(require_active=True)

    def recover_hidden_focus(self) -> None:
        window, workspace = self.live()
        if self.visible(workspace):
            if self.focus.workspace != workspace.name:
                self.focus_workspace(workspace, or_fullscreen=False)
            return
        monitor = self.monitor_of(workspace)
        if window is None or not self.set_active(monitor.point, workspace):
            self.focus_workspace(self.active(monitor), or_fullscreen=False)

    def refresh_model(self) -> None:
        self.reconcile()
        self.focus_changed()
        for workspace in self.workspaces.values():
            self.drop_empty_containers(workspace.root)

    def drop_empty_containers(self, node: Node) -> None:
        for child in list(node.children):
            if child.kind == "tiles":
                self.drop_empty_containers(child)
        if not node.children and node.parent is not None and node.parent.kind != "workspace":
            node.unbind()

    def update_focus_cache(self) -> Optional[Window]:
        window = self.windows.get(self.native_focused) if self.native_focused is not None else None
        if window is not None and window.parent is self.popups:
            return window
        native_id = window.id if window is not None else None
        if native_id != self.last_native:
            before_window, before_workspace = self.live()
            if window is not None and self.focus_window(window):
                target = window.workspace()
                if before_window is None and before_workspace.empty and target is not before_workspace:
                    self.return_target = (before_workspace.id, window.app, target.id)
            self.last_native = native_id
        if window is not None and window.id == self.requested_native and window.workspace() is not None:
            self.requested_native = None
        return window

    def focus_restored(self, native: Optional[Window], could_focus: bool) -> None:
        if native is not None and not could_focus and native.focusable and self.focus_window(native):
            self.last_native = native.id

    def return_workspace(self, app: int) -> Optional[Workspace]:
        if self.return_target is None:
            return None
        workspace_id, target_app, jumped_to = self.return_target
        workspace = self.by_id(workspace_id)
        if target_app != app or self.live()[1].id != jumped_to or workspace is None or not workspace.empty:
            return None
        return workspace

    def focus_after_closure(self, closing: Window, workspace: Optional[Workspace], snapshot: Dict[str, Any]) -> Optional[Live]:
        current = self.live()
        previous = self.history(self.previous)
        close_fallback = self.thaw(snapshot["fallback"])
        snapshot_previous = self.thaw(snapshot["previous"])
        recent = (
            workspace is not None
            and self.previous_workspace_recent
            and self.existing(self.previous_workspace or "") is workspace
        )
        if workspace is None or snapshot["focus"].window != closing.id:
            return None
        if workspace is not current[1] and not recent:
            return None

        def usable(candidate: Optional[Live]) -> bool:
            return candidate is not None and candidate[1] is workspace and candidate[0] is not closing

        if (
            usable(close_fallback)
            and close_fallback[0] is not current[0]
            and current[0] is not None
            and current[0].app == closing.app
        ):
            return close_fallback
        for candidate in (close_fallback, snapshot_previous, previous):
            if usable(candidate):
                return candidate
        return (workspace.focusable_window(), workspace)

    def collect_dead(self, snapshot: Dict[str, Any]) -> None:
        for window in self.dead:
            del self.windows[window.id]
            self.observations.pop(window.id, None)
            self.drifted.discard(window.id)
            parent = window.unbind()
            replacement = self.focus_after_closure(window, parent.workspace(), snapshot)
            if replacement is None:
                continue
            before = self.live()[0]
            self.set_focus(replacement)
            if replacement[0] is not None and replacement[0] is not before:
                self.native_focus(replacement[0])
        self.dead = []

    def native_focus(self, window: Optional[Window]) -> None:
        self.native_focused = window.id if window is not None else None
        if window is not None:
            if window.id in self.native_order:
                self.native_order.remove(window.id)
            self.native_order.insert(0, window.id)

    def native_refocus_after(self, gone: Window) -> None:
        if self.native_focused != gone.id:
            return
        for window_id in self.native_order:
            window = self.windows.get(window_id)
            if (
                window is not None
                and window is not gone
                and window not in self.dead
                and window.app == gone.app
                and window.native != "minimized"
            ):
                self.native_focus(window)
                return
        self.native_focus(None)

    def tiling_target(self, workspace: Workspace) -> Tuple[Node, int]:
        recent = workspace.most_recent_window()
        if recent is None or recent.parent is None or recent.parent.kind != "tiles":
            return workspace.root, -1
        return recent.parent, recent.parent.children.index(recent) + 1

    def normalize_native_state(self, stalled: Set[int]) -> None:
        batches = [(workspace, workspace.windows()) for workspace in self.all()]
        for workspace, windows in batches:
            self.normalize_windows(workspace, windows, stalled)
        minimized = [w for w in self.minimized.children if isinstance(w, Window)]
        self.normalize_windows(self.live()[1], minimized, stalled)

    def normalize_windows(self, workspace: Workspace, windows: List[Window], stalled: Set[int]) -> None:
        for window in windows:
            if window.cached is None and window.id not in stalled:
                window.record(window.native, window.generation)
            elif window.cached is None and self.legacy:
                window.record("normal", window.generation)
        for window in windows:
            state = window.cached
            if state is None:
                continue
            if window.origin is None:
                if state == "fullscreen":
                    window.origin = (window.parent.kind, workspace.name)
                    window.bind(workspace.fullscreen)
                elif state == "minimized":
                    window.origin = (window.parent.kind, None)
                    window.bind(self.minimized)
            elif state == "fullscreen":
                if window.fullscreen:
                    continue
                home = window.workspace() or (self.existing(window.origin[1]) if window.origin[1] else None) or workspace
                window.bind(home.fullscreen)
                window.origin = (window.origin[0], home.name)
            elif state == "minimized":
                if window.parent is self.minimized:
                    continue
                window.origin = (window.origin[0], None)
                window.bind(self.minimized)
            elif state == "normal":
                kind, home = window.origin
                window.origin = None
                target = (self.existing(home) if home is not None else None) or workspace
                self.seed_monitor(target, self.monitor_of(workspace))
                window.unbind()
                if kind == "workspace":
                    window.bind(target)
                else:
                    parent, index = self.tiling_target(target)
                    window.bind(parent, index)

    def repair_before_session(self) -> None:
        if not self.legacy:
            self.repair_viewports()
            self.rearrange()

    def refresh(self, stalled: Optional[Set[int]] = None) -> None:
        self.repair_before_session()
        snapshot = {
            "focus": self.focus,
            "previous": self.previous,
            "fallback": None,
        }
        window, workspace = self.native_target(), self.live()[1]
        if window is not None:
            snapshot["fallback"] = self.frozen((workspace.focusable_window(window), workspace))
        native = self.windows.get(self.native_focused) if self.native_focused is not None else None
        could_focus = native is not None and native.workspace() is not None
        native = self.update_focus_cache()
        self.refresh_model()
        self.collect_dead(snapshot)
        self.reconcile()
        self.rearrange()
        self.normalize_native_state(stalled or set())
        self.focus_restored(native, could_focus)
        self.refresh_model()
        self.layout()
        focused = self.native_target()
        if focused is not None and focused is not native and (native is None or native.focusable):
            self.native_focus(focused)

    def light(self, body: Callable[[], Any]) -> None:
        self.repair_before_session()
        self.update_focus_cache()
        before = self.native_target()
        self.refresh_model()
        body()
        self.refresh_model()
        after = self.native_target()
        if after is not None and after is not before:
            self.native_focus(after)

    def layout(self) -> None:
        if self.owes_reassertion:
            self.drifted.clear()
            self.owes_reassertion = False

    def frames(self) -> Dict[int, Tuple[float, float, float, float]]:
        result: Dict[int, Tuple[float, float, float, float]] = {}

        def place(node: Node, x: float, y: float, w: float, h: float) -> None:
            if isinstance(node, Window):
                result[node.id] = (x, y, w, h)
                return
            for index, child in enumerate(node.children):
                share = w / len(node.children)
                place(child, x + share * index, y, share, h)

        for monitor in self.monitors:
            workspace = self.by_id(self.viewport(monitor.point).active)
            if workspace is not None:
                place(workspace.root, monitor.x, monitor.y, monitor.w, monitor.h)
        return result

    def delete_workspace(self, workspace: Workspace) -> None:
        monitor = self.monitor_of(workspace)
        target = self.deletion_fallback(workspace, workspace.project, monitor)
        self.move_contents(workspace, target)
        if self.visible(workspace):
            require(
                self.set_active(monitor.point, target),
                f"can't activate '{target.name}' while deleting '{workspace.name}'",
            )
        if self.live()[1] is workspace:
            self.focus_workspace(target, or_fullscreen=False)
        self.labels.pop(workspace.name, None)
        self.remove(workspace)
        self.check_hierarchy()

    def deletion_fallback(self, workspace: Workspace, project: str, monitor: Monitor) -> Workspace:
        scoped = [
            w for w in self.ordered(project)
            if self.user_facing(w) and (w is workspace or self.available(w, monitor))
        ]
        automatic = [w for w in scoped if w.automatic]
        candidates = automatic if workspace.automatic and workspace in automatic else scoped
        if workspace not in candidates:
            found = next((w for w in candidates if w is not workspace), None)
        else:
            index = candidates.index(workspace)
            if index + 1 < len(candidates):
                found = candidates[index + 1]
            else:
                found = candidates[index - 1] if index > 0 else None
        return found or self.create_blank(project, monitor)

    def move_contents(self, source: Workspace, target: Workspace) -> None:
        for child in list(source.children):
            if isinstance(child, Window):
                child.bind(target)
            elif child.kind == "tiles":
                child.bind(target.root)
            else:
                for window in list(child.children):
                    self.move_fullscreen(window, target)
        for window in self.minimized.children:
            if isinstance(window, Window) and window.origin is not None and window.origin[1] == source.name:
                window.origin = (window.origin[0], target.name)

    def move_fullscreen(self, window: Window, target: Workspace) -> None:
        window.bind(target.fullscreen)
        if window.origin is not None:
            window.origin = (window.origin[0], target.name)

    def switch_project(self, project: str, monitor: Monitor) -> Optional[Workspace]:
        remembered = self.by_id(self.viewport(monitor.point).last.get(project))
        if remembered is not None and not self.available(remembered, monitor):
            remembered = None
        workspace = remembered or self.preferred_workspace(project, monitor) or self.create_blank(project, monitor)
        return workspace if self.set_active(monitor.point, workspace) else None

    def delete_project(self, project: str) -> None:
        ordered = sorted(self.projects.values(), key=lambda p: (p.id != DEFAULT_PROJECT, p.order, name_key(p.id)))
        ids = [p.id for p in ordered]
        index = ids.index(project)
        fallback = ids[index + 1] if index + 1 < len(ids) else ids[index - 1]
        showing = [
            point for point, v in self.shuffled(self.viewports.items())
            if self.by_id(v.active) is not None and self.workspaces[v.active].project == project
        ]
        if not self.legacy:
            showing.sort()
        for point in showing:
            self.switch_project(fallback, self.approximate(point))
        for workspace in [w for w in self.all() if w.project == project]:
            if self.has_windows(workspace):
                target = self.deletion_fallback(workspace, fallback, self.monitor_of(workspace))
                self.move_contents(workspace, target)
            self.labels.pop(workspace.name, None)
            self.remove(workspace)
        del self.projects[project]
        for viewport in self.viewports.values():
            viewport.last.pop(project, None)
        self.ensure_visible()
        self.check_hierarchy()

    def check_hierarchy(self, require_active: bool = False) -> None:
        for workspace in self.workspaces.values():
            require(workspace.project in self.projects, f"workspace '{workspace.name}' references a missing project")
        for point, viewport in self.viewports.items():
            if viewport.active is None:
                continue
            workspace = self.by_id(viewport.active)
            require(workspace is not None, f"viewport {point} references a missing workspace")
            require(
                sum(v.active == viewport.active for v in self.viewports.values()) == 1,
                f"workspace '{workspace.name}' is active on more than one viewport",
            )
            require(
                self.valid(workspace.name, point),
                f"viewport {point} has incompatible active workspace '{workspace.name}'",
            )
        if require_active:
            for monitor in self.monitors:
                viewport = self.viewports.get(monitor.point)
                require(
                    viewport is not None and self.by_id(viewport.active) is not None,
                    f"monitor {monitor.point} has no active workspace",
                )

    def check(self) -> None:
        self.check_hierarchy(require_active=True)
        self.check_tree()
        self.check_focus()
        for window in self.windows.values():
            require(
                window.cached is None or window.cached == window.native,
                f"window {window.id} cached '{window.cached}' while it is '{window.native}'",
            )
        require(not self.drifted, f"parked windows {sorted(self.drifted)} stayed where the wake left them")
        placed = sorted(self.frames().items())
        for index, (left_id, left) in enumerate(placed):
            for right_id, right in placed[index + 1:]:
                require(not overlaps(left, right), f"windows {left_id} and {right_id} overlap")

    def check_tree(self) -> None:
        seen: Dict[int, int] = {}
        roots: List[Node] = [*self.workspaces.values(), self.minimized, self.popups]
        while roots:
            node = roots.pop()
            require(sorted(map(id, node.children)) == sorted(map(id, node.recent)), f"{node.kind} lost track of recency")
            for child in node.children:
                require(child.parent is node, f"{child.kind} is listed by a node that isn't its parent")
                if isinstance(child, Window):
                    seen[child.id] = seen.get(child.id, 0) + 1
            roots.extend(node.children)
        require(all(count == 1 for count in seen.values()), "a window has more than one parent")
        require(set(seen) == set(self.windows), "a tracked window is missing from the tree")

    def check_focus(self) -> None:
        window, workspace = self.live()
        require(self.existing(self.focus.workspace) is not None, f"focus names missing workspace '{self.focus.workspace}'")
        require(workspace.id in self.workspaces, "focus points at a removed workspace")
        require(self.visible(workspace), f"focused workspace '{workspace.name}' isn't on any display")
        require(window is None or window.workspace() is workspace, "focused window isn't on the focused workspace")
        require(window is not None or workspace.focusable_window() is None, "focus ignores a focusable window")

    def snapshot(self) -> Dict[str, Any]:
        window, workspace = self.live()
        return {
            "focus": {"window": window.id if window else None, "workspace": workspace.name},
            "visible": {
                f"{point[0]},{point[1]}": self.workspaces[v.active].name
                for point, v in sorted(self.viewports.items())
                if v.active in self.workspaces
            },
            "workspaces": {w.name: sorted(x.id for x in w.windows()) for w in self.all()},
            "projects": {w.name: w.project for w in self.all()},
            "minimized": sorted(w.id for w in self.minimized.children if isinstance(w, Window)),
            "labels": dict(sorted(self.labels.items())),
        }

    def settle(self, stalled: Optional[Set[int]] = None) -> None:
        self.previous_workspace_recent = False
        self.pending = bool(stalled)
        self.refresh(stalled)
        self.check()
        before = self.snapshot()
        self.reconcile()
        require(self.snapshot() == before, "a second reconcile changed the world")

    def close(self, window: Window) -> None:
        focused_before = self.live()
        focused = focused_before[0] is window or self.native_focused == window.id
        self.dead.append(window)
        self.native_refocus_after(window)
        pending = self.pending
        self.settle()
        if not focused and not pending:
            require(self.live() == focused_before, f"closing unfocused window {window.id} moved focus")

    def apply(self, step: Step) -> None:
        op = step["op"]
        if op == "expect":
            self.expect(step)
            return
        handler = getattr(self, "do_" + op)
        if op in COMMANDS:
            self.light(lambda: handler(step))
        else:
            handler(step)
        if op == "close":
            return
        if step.get("settle", True):
            self.settle(set(step.get("stalled", [])))
        else:
            self.pending = True

    def expect(self, step: Step) -> None:
        actual = self.snapshot()
        for key, value in step.items():
            if key in ("op", "note"):
                continue
            if key == "gone":
                present = [name for name in value if self.existing(name) is not None]
                require(not present, f"expected {present} to be gone")
                continue
            if key in ("focus", "workspaces", "projects", "labels"):
                found = {k: actual[key].get(k) for k in value}
            else:
                found = actual[key]
            require(found == value, f"expected {key} {json.dumps(value)}, got {json.dumps(found)}")

    def do_open(self, step: Step) -> None:
        window = Window(step["window"], step.get("app", 1))
        self.windows[window.id] = window
        kind = step.get("kind", "tiling")
        if kind == "popup":
            window.bind(self.popups)
            return
        returned = self.return_workspace(window.app)
        workspace = returned or self.live()[1]
        if kind == "floating":
            window.bind(workspace)
        else:
            parent, index = self.tiling_target(workspace)
            window.bind(parent, index)
        if returned is not None:
            self.return_target = None
        if step.get("focused", True):
            self.native_focus(window)

    def do_close(self, step: Step) -> None:
        self.close(self.windows[step["window"]])

    def do_native(self, step: Step) -> None:
        window = self.windows[step["window"]]
        window.transition(step["state"])
        if step["state"] == "minimized":
            self.native_refocus_after(window)
        else:
            self.native_focus(window)

    def do_activate(self, step: Step) -> None:
        self.native_focus(self.windows[step["window"]] if "window" in step else None)

    def do_focus_window(self, step: Step) -> None:
        self.focus_window(self.windows[step["window"]])

    def do_focus_workspace(self, step: Step) -> None:
        self.focus_workspace(self.target_workspace(step["workspace"]))

    def target_workspace(self, name: str) -> Workspace:
        found = self.existing(name)
        if found is not None:
            return found
        current = self.live()[1]
        workspace = self.get(name)
        self.assign_project(workspace, current.project)
        self.seed_monitor(workspace, self.monitor_of(current))
        return workspace

    def do_move_window(self, step: Step) -> None:
        window = self.windows[step["window"]]
        target = self.target_workspace(step["workspace"])
        if window.workspace() is None or window.workspace() is target:
            return
        if window.parent.kind == "workspace":
            window.bind(target)
        elif window.fullscreen:
            self.move_fullscreen(window, target)
        else:
            window.bind(target.root)

    def do_blank(self, step: Step) -> None:
        current = self.live()[1]
        self.focus_workspace(self.create_blank(current.project, self.monitor_of(current)))

    def do_rename(self, step: Step) -> None:
        if self.existing(step["workspace"]) is not None:
            self.labels[step["workspace"]] = step["label"]

    def do_delete_workspace(self, step: Step) -> None:
        workspace = self.existing(step["workspace"])
        if workspace is not None:
            self.delete_workspace(workspace)

    def do_move_workspace(self, step: Step) -> None:
        workspace = self.existing(step["workspace"])
        if workspace is not None:
            self.activate_preserving_source(workspace, self.approximate(tuple(step["to"])))

    def do_new_project(self, step: Step) -> None:
        project = f"project-{self.next_project}"
        self.next_project += 1
        self.projects[project] = Project(project, self.next_project - 1)
        self.ensure_minimum(project)

    def do_switch_project(self, step: Step) -> None:
        if step["project"] not in self.projects:
            return
        workspace = self.switch_project(step["project"], self.monitor_of(self.live()[1]))
        if workspace is not None:
            self.focus_workspace(workspace)

    def do_delete_project(self, step: Step) -> None:
        if step["project"] in self.projects and step["project"] != DEFAULT_PROJECT:
            self.delete_project(step["project"])

    def do_config(self, step: Step) -> None:
        if "force" in step:
            self.force = {name: list(value) for name, value in step["force"].items()}
        if "persistent" in step:
            self.persistent = set(step["persistent"])

    def do_displays(self, step: Step) -> None:
        self.monitors = [Monitor.parse(raw) for raw in step["monitors"]]

    def do_sleep(self, step: Step) -> None:
        self.pending = True

    def do_wake(self, step: Step) -> None:
        shown = {w.id for v in self.viewports.values() if v.active in self.workspaces
                 for w in self.workspaces[v.active].windows()}
        self.drifted = {i for i, w in self.windows.items() if i not in shown and w.workspace() is not None}
        self.owes_reassertion = True

    def do_observe(self, step: Step) -> None:
        window = self.windows[step["window"]]
        self.observations[window.id] = (window.native, window.generation)

    def do_observed(self, step: Step) -> None:
        pending = self.observations.pop(step["window"], None)
        window = self.windows.get(step["window"])
        if pending is None or window is None or step.get("timeout", False):
            return
        window.record(pending[0], pending[1] if not step.get("unguarded", False) else window.generation)

    def do_idle(self, step: Step) -> None:
        self.return_target = None


def overlaps(a: Tuple[float, float, float, float], b: Tuple[float, float, float, float]) -> bool:
    slack = 1e-6
    return (
        a[0] + a[2] > b[0] + slack
        and b[0] + b[2] > a[0] + slack
        and a[1] + a[3] > b[1] + slack
        and b[1] + b[3] > a[1] + slack
    )


def load_scenarios(path: Path = SCENARIOS_PATH) -> List[Dict[str, Any]]:
    return json.loads(path.read_text())["scenarios"]


def replay(trace: Dict[str, Any], seed: int = 0, legacy: bool = False) -> World:
    world = World([Monitor.parse(raw) for raw in trace["monitors"]], seed, legacy)
    for index, step in enumerate(trace["steps"]):
        try:
            world.apply(step)
        except InvariantViolation as error:
            raise InvariantViolation(f"step {index} {json.dumps(step)}: {error}") from error
    return world
