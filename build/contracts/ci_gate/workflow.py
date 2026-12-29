"""Extract and check the commands in BuildBuddy and release workflows."""

import re

from .inputs import OBSERVER_BUILD, RELEASE_WORKFLOW, WORKFLOW


def named_action(name: str) -> str:
    workflow = WORKFLOW.read_text(encoding="utf-8")
    match = re.search(
        rf'^  - name: "{re.escape(name)}"\n(?P<block>.*?)(?=^  - name:|\Z)',
        workflow,
        re.MULTILINE | re.DOTALL,
    )
    if not match:
        raise AssertionError(f"{name} action is missing")
    return match.group(0)


def integration_benchmark_action() -> str:
    return named_action("IntegrationBenchmark")


def literal_run_bodies(action: str) -> list[str]:
    """Every literal (`|`) run block in an action, dedented to a runnable shell."""
    marker = "      - run: |\n"
    bodies = []
    for match in re.finditer(re.escape(marker), action):
        body = []
        for line in action[match.end() :].splitlines(keepends=True):
            if line.strip() == "":
                body.append(line)
            elif line.startswith("          "):
                body.append(line[10:])
            else:
                break
        bodies.append("".join(body))
    return bodies


def sole_literal_run_body(action: str, marker: str, description: str) -> str:
    """The one literal run block containing `marker`."""
    matches = [body for body in literal_run_bodies(action) if marker in body]
    if len(matches) != 1:
        raise AssertionError(f"expected exactly one {description}, found {len(matches)}")
    return matches[0]


def database_lifecycle_shell(action: str) -> str:
    """The measured database lifecycle shell: the `|` block owning cleanup().

    Scoped by content, not by count: only the lifecycle defines cleanup(), so
    a future literal `|` step cannot be mistaken for it.
    """
    return sole_literal_run_body(action, "cleanup() {", "database lifecycle shell")


def measured_database_lifecycle_shell(action: str) -> str:
    shell = database_lifecycle_shell(action)
    match = re.search(r"^RUN_ID=", shell, re.MULTILINE)
    if not match:
        raise AssertionError("measured RUN_ID boundary is missing")
    return shell[match.start() :]


def normalized_shell_lines(shell: str) -> tuple[str, ...]:
    logical_lines = []
    pending = ""
    for raw_line in shell.splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        pending = f"{pending} {stripped}".strip()
        if pending.endswith("\\"):
            pending = pending[:-1].rstrip()
            continue
        logical_lines.append(" ".join(pending.split()))
        pending = ""
    if pending:
        logical_lines.append(" ".join(pending.split()))
    return tuple(logical_lines)


def shell_command_segments(line: str) -> tuple[str, ...]:
    """Split one logical shell line at unquoted command terminators."""
    segments = []
    start = 0
    index = 0
    quote = None
    while index < len(line):
        character = line[index]
        if character == "\\" and quote != "'":
            index += 2
            continue
        if quote:
            if character == quote:
                quote = None
            index += 1
            continue
        if character in ("'", '"'):
            quote = character
            index += 1
            continue

        terminator = next(
            (
                candidate
                for candidate in (";;", "&&", "||", ";")
                if line.startswith(candidate, index)
            ),
            None,
        )
        if terminator:
            segment = line[start:index].strip()
            if segment:
                segments.append(segment)
            index += len(terminator)
            start = index
            continue
        index += 1

    segment = line[start:].strip()
    if segment:
        segments.append(segment)
    return tuple(segments)


def is_executable_bazel_test(segment: str, start: int) -> bool:
    """Reject mentions of ``bazel test`` that are arguments to another command."""
    prefix = segment[:start].strip()
    if not prefix:
        return True
    if prefix.endswith((")", "$(", "(")):
        return True
    if re.search(r"(?:^|\s)(?:if|then|elif|while|until|do|!|time)$", prefix):
        return True
    prefix_tokens = prefix.split()
    if prefix_tokens and prefix_tokens[0] in (
        "scripts/ci/unless_docs_only.sh",
        "./scripts/ci/unless_docs_only.sh",
    ):
        prefix_tokens = prefix_tokens[1:]
        if not prefix_tokens:
            return True
    return bool(prefix_tokens) and all(
        re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", token)
        for token in prefix_tokens
    )


def run_step_shell_lines(action: str) -> tuple[str, ...]:
    """Normalized shell lines of every top-level ``run:`` step.

    Literal blocks keep shell structure: comments drop out and continuations
    join. Folded and inline scalars collapse to one command. The workflow YAML
    is the contract, so callers assert these commands rather than raw text.
    """
    lines_out: list[str] = []
    raw_lines = action.splitlines()
    index = 0
    while index < len(raw_lines):
        match = re.match(r"^      - run: ?(.*)$", raw_lines[index])
        if not match:
            index += 1
            continue
        rest = match.group(1)
        index += 1
        if rest in {"|", "|-", "|+"}:
            body: list[str] = []
            while index < len(raw_lines):
                candidate = raw_lines[index]
                if candidate.strip() == "":
                    body.append(candidate)
                    index += 1
                    continue
                if candidate.startswith("          "):
                    body.append(candidate[10:])
                    index += 1
                    continue
                break
            lines_out.extend(normalized_shell_lines("\n".join(body)))
            continue
        if rest in {">", ">-", ">+"}:
            folded: list[str] = []
            while index < len(raw_lines):
                candidate = raw_lines[index]
                if candidate.strip() == "":
                    index += 1
                    continue
                if candidate.startswith("          "):
                    folded.append(candidate.strip())
                    index += 1
                    continue
                break
            if folded:
                lines_out.append(" ".join(" ".join(folded).split()))
            continue
        if rest:
            lines_out.append(" ".join(rest.split()))
    return tuple(lines_out)


def normalized_bazel_test_commands(action: str) -> tuple[str, ...]:
    """Inventory every literal executable ``bazel test`` in lifecycle order."""
    commands = []
    pattern = re.compile(r"(?:command\s+)?bazel\s+test\b")
    for line in normalized_shell_lines(database_lifecycle_shell(action)):
        for segment in shell_command_segments(line):
            match = pattern.search(segment)
            if not match or not is_executable_bazel_test(segment, match.start()):
                continue
            command = segment[match.start() :]
            command = re.sub(r"^command\s+", "", command, count=1)
            command = re.sub(
                r"\$\{(PREFLIGHT_FLAGS|FLAGS)\}",
                lambda variable: f"${variable.group(1)}",
                command,
            )
            commands.append(" ".join(command.split()))
    return tuple(commands)


def observe_connections_rule() -> str:
    lines = OBSERVER_BUILD.read_text(encoding="utf-8").splitlines(keepends=True)
    for index, line in enumerate(lines):
        if line == "rust_binary(\n" and 'name = "observe_connections"' in "".join(lines[index : index + 4]):
            depth = 0
            rule = []
            for candidate in lines[index:]:
                depth += candidate.count("(") - candidate.count(")")
                rule.append(candidate)
                if depth == 0:
                    return "".join(rule)
    raise AssertionError("observe_connections rust_binary rule is missing")


def named_starlark_rule(source: str, rule_kind: str, name: str) -> str:
    lines = source.splitlines(keepends=True)
    for index, line in enumerate(lines):
        if line == f"{rule_kind}(\n" and f'name = "{name}"' in "".join(
            lines[index : index + 5]
        ):
            depth = 0
            rule = []
            for candidate in lines[index:]:
                depth += candidate.count("(") - candidate.count(")")
                rule.append(candidate)
                if depth == 0:
                    return "".join(rule)
    raise AssertionError(f"{rule_kind} {name} is missing")


def named_release_step(name: str) -> str:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    match = re.search(
        rf"^      - name: {re.escape(name)}\n(?P<body>.*?)(?=^      - name:|^  [a-zA-Z_]|\Z)",
        workflow,
        re.MULTILINE | re.DOTALL,
    )
    if not match:
        raise AssertionError(f"release step {name} is missing")
    return match.group(0)


def release_permissions() -> tuple[str, ...]:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    match = re.search(r"^permissions:\n(?P<body>(?:  .+\n)+)", workflow, re.MULTILINE)
    if not match:
        raise AssertionError("release workflow permissions are missing")
    return tuple(line.strip() for line in match.group("body").splitlines())


def ordinary_integration_target_comprehension(core_build: str) -> str:
    start = core_build.index(
        '[\n    ex_unit_test(\n        name = "integration_tests_{}"'
    )
    end = core_build.index(
        'ex_unit_test(\n    name = "large_ingestion_release_gate"', start
    )
    return core_build[start:end]


def normalized(value: str) -> bytes:
    return ("\n".join(line.rstrip() for line in value.splitlines()) + "\n").encode()


def declared_test_output_modes(action: str) -> tuple[str, ...]:
    """Every --test_output mode an action declares, in source order."""
    return tuple(re.findall(r"--test_output=(\S+)", action))


def with_test_output_mode(action: str, index: int, mode: str) -> str:
    """Rewrite exactly one --test_output site, so a drift can be simulated."""
    sites = list(re.finditer(r"--test_output=\S+", action))
    if index >= len(sites):
        raise AssertionError(f"action declares no --test_output site {index}")
    site = sites[index]
    return f"{action[: site.start()]}--test_output={mode}{action[site.end() :]}"


def assert_test_output_mode(action: str, expected: str) -> None:
    """Pin EVERY --test_output site in an action to one mode.

    `all` prints the log of every test that RUNS, not just the ones that fail.
    Measured on two green BazelCI runs either side of #4119, which restored the
    INFO events these logs ride on: 592 console lines became 17318, of which
    16726 were eight passing integration lanes narrating themselves. `errors`
    keeps the failing test's full ExUnit block -- the output the console exists
    for -- and drops the rest.

    The two lanes that run on pull requests and staging therefore pin `errors`,
    and the branch-only IntegrationBenchmark harness keeps `all`: it never runs
    on a PR, so it contributes none of that noise, and its command block is
    hashed verbatim by //build/contracts:integration_benchmark_harness_hash. Editing it for
    consistency alone would invalidate published benchmark evidence for a
    console nobody reads. See the mode-drift test below.

    Asserted over EVERY site rather than one, because each action carries the
    mode in several blocks: a change that flips a single block still leaves an
    `assertIn` anchored on another block passing.
    """
    modes = declared_test_output_modes(action)
    if not modes:
        raise AssertionError("action declares no --test_output mode")
    unexpected = sorted(set(modes) - {expected})
    if unexpected:
        raise AssertionError(
            f"expected every site to be --test_output={expected}, found "
            + ", ".join(f"--test_output={mode}" for mode in unexpected)
        )
