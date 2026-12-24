from __future__ import annotations

import argparse
import io
import re
import subprocess
import sys
import tokenize
from collections import defaultdict
from pathlib import Path
from typing import Dict, Iterable, List, NamedTuple, Optional, Set, Tuple

ROOT = Path(__file__).resolve().parent.parent
SOURCE_ROOTS = ("Sources", "ShellParserGenerated/Sources")

ESCAPE_HATCHES = {
    "nonisolated(unsafe)": re.compile(r"\bnonisolated\s*\(\s*unsafe\s*\)"),
    "@unchecked Sendable": re.compile(r"@unchecked\s+Sendable\b"),
    "@preconcurrency": re.compile(r"@preconcurrency\b"),
    "assumeIsolated": re.compile(r"\bassumeIsolated\b"),
}
ESCAPE_HATCH_BASELINE: Dict[str, Dict[str, int]] = {
    "Sources/AppBundle/GlobalObserver.swift": {"assumeIsolated": 1},
    "Sources/AppBundle/initAppBundle.swift": {"nonisolated(unsafe)": 1},
    "Sources/AppBundle/model/Monitor.swift": {"nonisolated(unsafe)": 2},
    "Sources/AppBundle/runLoop.swift": {"nonisolated(unsafe)": 1},
    "Sources/AppBundle/ui/core/DisplayRefreshDriver.swift": {"@unchecked Sendable": 1},
    "Sources/AppBundle/ui/tabs/DoubleSidedWindowGesture.swift": {"assumeIsolated": 1, "nonisolated(unsafe)": 2},
    "Sources/AppBundle/util/ThreadGuardedValue.swift": {"nonisolated(unsafe)": 1},
    "Sources/AppBundle/util/axTrustedCheckOptionPrompt.swift": {"@preconcurrency": 1},
    "Sources/AppBundleTests/ui/LayoutFrameWriteBenchmarkTest.swift": {"nonisolated(unsafe)": 2},
    "Sources/Common/model/Init.swift": {"nonisolated(unsafe)": 2},
    "Sources/Common/model/MonitorDescription.swift": {"nonisolated(unsafe)": 1},
    "Sources/Common/util/MainActorEx.swift": {"assumeIsolated": 1},
}

CLOSERS = {")": "(", "]": "[", "}": "{"}
INTERESTING = re.compile(r'[()\[\]{}"/#\n]')
STRING_START = re.compile(r'(#*)("""|")')
REGEX_BEFORE = re.compile(r"(?:^|[(,=:\[{!&|?;]|\breturn|\bcase|\bin)\s*$")
MODIFIER = r"(?:@\w+(?:\([^)\n]*\))?|public|package|internal|private|fileprivate|open|final|indirect|nonisolated(?:\(unsafe\))?|isolated|weak|lazy|static|mutating|prefix|postfix|infix)"
DECLARATION = re.compile(
    rf"^(?P<modifiers>(?:{MODIFIER}\s+)*)(?P<kind>func|struct|class|enum|protocol|actor|typealias|let|var)\s+(?P<name>`?\w+`?|[^\s\w(]+)",
    re.MULTILINE,
)
AI_NAMES = r"(?:github\s+)?(?:claude|codex|chatgpt|gpt-?[\d.]+\w*|copilot|cursor|gemini|devin|aider|openai|anthropic|windsurf|amp|jules)"
AI_SUFFIX = r"(?:[\s-]+(?:code|opus|sonnet|haiku|fable|agent|cli|bot|ai|swe|pro|flash|max|mini|v?[\d.]+|\([^)\n]*\)))*(?:\[bot\])?"
AI_TRAILER = re.compile(
    rf"^\s*(?:co-authored-by|co-developed-by|assisted-by|generated-by|generated-with)\s*:\s*"
    rf"(?:{AI_NAMES}{AI_SUFFIX}\s*(?:<[^>\n]*>)?\s*$|[^<\n]*<[^>\n]*@(?:[\w-]+\.)*(?:anthropic|openai|cursor)\.(?:com|sh)>)"
    rf"|^\W*generated\s+(?:with|by)\s+\[?{AI_NAMES}\b",
    re.IGNORECASE | re.MULTILINE,
)


class Problem(NamedTuple):
    path: str
    line: int
    message: str

    def __str__(self) -> str:
        return f"{self.path}:{self.line}: {self.message}" if self.line else f"{self.path}: {self.message}"


class Scan(NamedTuple):
    errors: List[Tuple[int, str]]
    comments: Set[int]
    code: str


def scan(source: str) -> Scan:
    errors: List[Tuple[int, str]] = []
    comments: Set[int] = set()
    code: List[str] = []
    stack: List[Tuple[str, int]] = []
    resume: List[Tuple[int, str, str]] = []
    position = 0
    line = 1
    length = len(source)
    string: Optional[Tuple[str, str]] = None
    string_line = 0

    def skip(end: int, keep: bool = False) -> None:
        nonlocal position, line
        text = source[position:end]
        newlines = text.count("\n")
        code.append(text if keep else "\n" * newlines)
        line += newlines
        position = end

    while position < length:
        if string is not None:
            terminator, escape = string
            multiline = terminator.startswith('"""')
            pattern = re.escape(terminator) + "|" + re.escape(escape) + ("" if multiline else r"|\n")
            match = re.compile(pattern).search(source, position)
            if match is None:
                skip(length)
                break
            found = match.group()
            if found == "\n":
                errors.append((line, "unterminated string"))
                string = None
                skip(match.start())
            elif found == terminator:
                skip(match.end())
                code.append('""')
                string = None
            elif source.startswith("(", match.end()):
                skip(match.end())
                code.append("(")
                stack.append(("(", line))
                resume.append((len(stack), terminator, escape))
                string = None
                position += 1
            else:
                skip(min(match.end() + 1, length))
            continue

        match = INTERESTING.search(source, position)
        if match is None:
            skip(length, keep=True)
            break
        skip(match.start(), keep=True)
        character = match.group()
        if character in "\"#":
            start = STRING_START.match(source, position)
            if start is not None:
                hashes, quote = start.groups()
                string = (quote + hashes, "\\" + hashes)
                string_line = line
                skip(start.end())
                continue
            extended = re.compile(r"(#+)/").match(source, position)
            if extended is not None:
                end = source.find("/" + extended.group(1), extended.end())
                if end < 0:
                    errors.append((line, "unterminated regex"))
                    skip(length)
                    break
                skip(end + 1 + len(extended.group(1)))
                code.append('""')
                continue
        if source.startswith("//", position):
            comments.add(line)
            end = source.find("\n", position)
            skip(length if end < 0 else end)
            continue
        if source.startswith("/*", position):
            depth = 0
            end = position
            for marker in re.compile(r"/\*|\*/").finditer(source, position):
                depth += 1 if marker.group() == "/*" else -1
                if depth == 0:
                    end = marker.end()
                    break
            if depth != 0:
                errors.append((line, "unterminated comment"))
                end = length
            comments.update(range(line, line + source.count("\n", position, end) + 1))
            skip(end)
            continue
        if character == "/":
            before = source[source.rfind("\n", 0, position) + 1:position]
            literal = re.compile(r"/(?![\s=*/])(?:\\.|[^/\\\n])+(?<!\s)/").match(source, position)
            if literal is not None and REGEX_BEFORE.search(before):
                skip(literal.end())
                code.append('""')
                continue
        if character in "([{":
            stack.append((character, line))
        elif character in CLOSERS:
            if not stack or stack[-1][0] != CLOSERS[character]:
                opened = f", '{stack[-1][0]}' from line {stack[-1][1]} is still open" if stack else ""
                errors.append((line, f"unexpected '{character}'{opened}"))
            else:
                if resume and resume[-1][0] == len(stack):
                    _, terminator, escape = resume.pop()
                    string = (terminator, escape)
                    string_line = line
                stack.pop()
        skip(position + 1, keep=True)
    if string is not None:
        errors.append((string_line, "unterminated string"))
    errors.extend((opened, f"unclosed '{character}'") for character, opened in stack)
    return Scan(sorted(errors), comments, "".join(code))


def swift_files(root: Path) -> List[Path]:
    return sorted(path for source in SOURCE_ROOTS for path in (root / source).rglob("*.swift"))


def check_escape_hatches(path: str, code: str) -> List[Problem]:
    problems = []
    for name, pattern in ESCAPE_HATCHES.items():
        found = [code.count("\n", 0, match.start()) + 1 for match in pattern.finditer(code)]
        allowed = ESCAPE_HATCH_BASELINE.get(path, {}).get(name, 0)
        if len(found) > allowed:
            problems.append(Problem(path, found[-1], f"{len(found)} uses of {name}, the baseline allows {allowed}"))
    return problems


class Declaration(NamedTuple):
    key: Tuple[str, str, str, str]
    path: str
    line: int
    name: str


def outermost(code: str) -> str:
    kept: List[str] = []
    depth = 0
    conditions = 0
    for line in code.split("\n"):
        directive = re.match(r"\s*#(if|endif)\b", line)
        if directive is not None:
            conditions += 1 if directive.group(1) == "if" else -1
        visible = []
        for character in line:
            if character in "}":
                depth -= 1
            if depth == 0 and conditions == 0:
                visible.append(character)
            if character == "{":
                depth += 1
        kept.append("".join(visible))
    return "\n".join(kept)


def signature(code: str, start: int) -> str:
    depth = 0
    end = start
    while end < len(code):
        character = code[end]
        if character in "([":
            depth += 1
        elif character in ")]":
            depth -= 1
        elif depth == 0 and (character == "{" or character == "\n" and not re.match(r"\s*(?:->|where\b|throws\b|async\b)", code[end:])):
            break
        end += 1
    return re.sub(r",(?=\))", "", re.sub(r"\s+", "", code[start:end]))


def declarations(module: str, path: str, code: str) -> Iterable[Declaration]:
    top = outermost(code)
    for match in DECLARATION.finditer(top):
        kind = match.group("kind")
        name = match.group("name").strip("`")
        is_function = kind == "func"
        scope = path if re.search(r"\b(?:file)?private\b", match.group("modifiers")) else ""
        shape = signature(top, match.end()) if is_function else ""
        yield Declaration((module, scope, name, shape), path, top.count("\n", 0, match.start("kind")) + 1, name)


def module_of(path: str) -> str:
    parts = Path(path).parts
    return "/".join(parts[:parts.index("Sources") + 2])


def check_duplicates(found: Iterable[Declaration]) -> List[Problem]:
    grouped: Dict[Tuple[str, str, str, str], List[Declaration]] = defaultdict(list)
    for declaration in found:
        grouped[declaration.key].append(declaration)
    problems = []
    for group in grouped.values():
        first = group[0]
        for other in group[1:]:
            problems.append(Problem(other.path, other.line, f"'{other.name}' is already declared at {first.path}:{first.line}"))
    return problems


def check_sources(root: Path) -> Tuple[int, List[Problem]]:
    problems: List[Problem] = []
    found: List[Declaration] = []
    files = swift_files(root)
    for file in files:
        path = file.relative_to(root).as_posix()
        result = scan(file.read_text(encoding="utf-8"))
        problems.extend(Problem(path, line, message) for line, message in result.errors)
        problems.extend(check_escape_hatches(path, result.code))
        if not result.errors:
            found.extend(declarations(module_of(path), path, result.code))
    return len(files), problems + check_duplicates(found)


def git(root: Path, *arguments: str) -> Optional[str]:
    result = subprocess.run(["git", "-C", str(root), *arguments], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return result.stdout.decode("utf-8", "replace") if result.returncode == 0 else None


def merge_base(root: Path, base: str) -> Optional[str]:
    found = git(root, "merge-base", "HEAD", base)
    return found.strip() if found else None


def added_lines(diff: str) -> Dict[str, Set[int]]:
    added: Dict[str, Set[int]] = defaultdict(set)
    path = None
    line = 0
    for text in diff.splitlines():
        if text.startswith("+++ "):
            path = text[6:] if text.startswith("+++ b/") else None
        elif text.startswith("@@"):
            line = int(re.search(r"\+(\d+)", text).group(1))
        elif text.startswith("+"):
            if path is not None:
                added[path].add(line)
            line += 1
        elif not text.startswith(("-", "\\")):
            line += 1
    return added


def comment_lines(path: str, source: str) -> Set[int]:
    if path.endswith(".swift"):
        return scan(source).comments
    try:
        tokens = list(tokenize.generate_tokens(io.StringIO(source).readline))
    except (tokenize.TokenError, SyntaxError):
        return set()
    return {token.start[0] for token in tokens if token.type == tokenize.COMMENT and not token.string.startswith("#!")}


def check_added_comments(root: Path, base: str) -> List[Problem]:
    added = added_lines(git(root, "diff", "--unified=0", "--no-color", "--no-ext-diff", base, "--", "*.swift", "*.py") or "")
    untracked = git(root, "ls-files", "--others", "--exclude-standard", "--", "*.swift", "*.py") or ""
    for path in untracked.splitlines():
        added[path] = set(range(1, (root / path).read_text(encoding="utf-8").count("\n") + 2))
    problems = []
    for path, lines in sorted(added.items()):
        file = root / path
        if file.exists():
            for line in sorted(lines & comment_lines(path, file.read_text(encoding="utf-8"))):
                problems.append(Problem(path, line, "added line has a comment"))
    return problems


def ai_trailers(message: str) -> List[str]:
    return [match.group().strip() for match in AI_TRAILER.finditer(message)]


def check_commits(root: Path, base: str) -> List[Problem]:
    problems = []
    for entry in (git(root, "log", "--format=%h%x00%B%x01", f"{base}..HEAD") or "").split("\x01"):
        commit, separator, message = entry.strip().partition("\x00")
        if separator:
            problems.extend(Problem(f"commit {commit}", 0, f"AI trailer '{trailer}'") for trailer in ai_trailers(message))
    return problems


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--base", default="origin/main", help="branch that outgoing changes are compared with")
    arguments = parser.parse_args()
    count, problems = check_sources(arguments.root)
    base = merge_base(arguments.root, arguments.base)
    if base is None:
        print(f"swift lint: no merge base with {arguments.base}, skipping the added-line and commit checks")
    else:
        problems += check_added_comments(arguments.root, base) + check_commits(arguments.root, base)
    for problem in problems:
        print(problem)
    print(f"swift lint: {count} files, {len(problems)} errors")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
