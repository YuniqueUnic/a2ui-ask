#!/usr/bin/env python3
"""Ask the user structured questions through a schemaui Web form.

Built for AI agents, which have no TTY: this script spawns
`schemaui web --host 0.0.0.0`, prints the form URL, optionally opens the
user's browser, waits for the session to end, and records any submitted answer
with the project by default.

--schema and --config take engine input specs. Repeat --output to select
record:<topic>, record:<workspace>/<topic>, a file, or '-' for stdout only.
The default topic comes from the title or schema filename, or 'question'.

Stdout contract:
  SCHEMAUI_URL=http://127.0.0.1:8787/        URL to open on this machine
  SCHEMAUI_LAN_URL=http://192.168.1.5:8787/  LAN URL (only for wildcard hosts)
  SCHEMAUI_ANSWER=<path>                     record answer or first output file
  <answer payload>                           echoed once on success
  SCHEMAUI_RESULT=<path>                     same file, after a successful save

Stdout-only runs omit the two file markers.

Exit codes:
  0  success, answer emitted
  2  usage error (argparse)
  3  schemaui-cli missing or too old (requires 0.10.0 or later)
  4  timed out waiting for the user (no answer committed)
  5  session or output failure
  6  schema/config input problem
  130  cancelled ("Exit without saving" with no prior save, or Ctrl+C in the terminal)

On exit 130, ask in chat whether to continue and wait for a reply. On exit 6,
fix the input and rerun. For any other non-zero exit, fall back to plain text.

schemaui enforces --timeout and shows a countdown in the form. The wrapper
kills an engine that overruns its deadline and grace period.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import threading
import webbrowser
from pathlib import Path

EXIT_OK = 0
EXIT_NO_BINARY = 3
EXIT_TIMEOUT = 4
EXIT_SESSION_FAILED = 5
EXIT_BAD_INPUT = 6
EXIT_CANCELLED = 130

# Exit code schemaui uses when a session's own deadline fires. Deliberately
# distinct from 1 so "nobody answered" is not confused with "the run failed".
ENGINE_EXIT_TIMEOUT = 4

DEFAULT_HOST = "0.0.0.0"
DEFAULT_PORT = 8787
DEFAULT_TIMEOUT = 300
# Extra wall-clock time allowed after schemaui's own deadline before the wrapper
# kills it. The engine is expected to exit on its own; this only catches an
# engine that wedges, and it must be comfortably longer than the deadline so a
# normal timeout is never mistaken for a hang.
TIMEOUT_GRACE = 30.0
WILDCARD_HOSTS = {"0.0.0.0", "::"}
URL_PARTS = re.compile(r"^(https?://)(\[[0-9a-fA-F:]+\]|[^:/]+)(:\d+)?(/.*)?$")
URL_IN_TEXT = re.compile(r"schemaui (?:web )?UI available at (https?://\S+)")
RECORD_ANSWER = "schemaui: record answer "
# The engine's wording for a busy port ("failed to bind web listener",
# "Address already in use"); Windows and Linux phrase the OS error differently.
BIND_FAILURE = re.compile(r"failed to bind|address (already )?in use", re.IGNORECASE)


def slugify(topic: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", topic.lower()).strip("-")
    return slug or "question"


def extract_url(text: str) -> str | None:
    """Read the server's URL announcement, ignoring URLs in diagnostics or titles."""
    match = URL_IN_TEXT.search(text)
    return match.group(1) if match else None


def _split_url(url: str) -> tuple[str, str, str, str] | None:
    match = URL_PARTS.match(url)
    if not match:
        return None
    scheme, host, port, path = match.groups()
    return scheme, host, port or "", path or "/"


def localize_url(url: str) -> str:
    """Rewrite a wildcard bind address so a local browser can open it."""
    parts = _split_url(url)
    if not parts:
        return url
    scheme, host, port, path = parts
    if host.strip("[]") in WILDCARD_HOSTS:
        host = "127.0.0.1"
    return f"{scheme}{host}{port}{path}"


def detect_lan_ip() -> str | None:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            # TEST-NET-1 (RFC 5737); UDP connect sends no traffic.
            probe.connect(("192.0.2.1", 80))
            return probe.getsockname()[0]
    except OSError:
        return None


def lan_url(url: str) -> str | None:
    """Swap a wildcard host for this machine's LAN address, if detectable."""
    parts = _split_url(url)
    if not parts:
        return None
    scheme, host, port, path = parts
    if host.strip("[]") not in WILDCARD_HOSTS:
        return None
    lan_ip = detect_lan_ip()
    if not lan_ip:
        return None
    return f"{scheme}{lan_ip}{port}{path}"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="ask",
        description=__doc__.splitlines()[0],
        epilog="Agents: relay SCHEMAUI_URL to the user in chat, then block on "
        "this command. On exit 130, ask in chat whether to continue and wait for a reply. "
        "On exit 6, fix the input and rerun. For any other non-zero exit, fall back to plain text.",
    )
    parser.add_argument(
        "--schema",
        required=True,
        help="schema input: file, URL, inline schema, record:<topic>, or '-' for stdin",
    )
    parser.add_argument("--config", help="defaults input, including record:<topic> for the last answer")
    parser.add_argument("--title", help="title shown at the top of the form")
    parser.add_argument("--description", help="one-line context under the title")
    parser.add_argument(
        "--output", action="append", metavar="DEST",
        help="answer destination: record:<topic>, record:<workspace>/<topic>, file, or '-' "
        "for stdout. Repeat to combine. Default: record:<title or schema filename>.",
    )
    parser.add_argument(
        "--host",
        default=DEFAULT_HOST,
        help=f"bind address (default: {DEFAULT_HOST})",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=DEFAULT_PORT,
        help=f"bind port, 0 = random free port (default: {DEFAULT_PORT}; "
        "auto-retried as 0 if busy)",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=DEFAULT_TIMEOUT,
        help=f"seconds to wait for the user, 0 = forever (default: {DEFAULT_TIMEOUT}); "
        "the form shows the remaining time",
    )
    parser.add_argument(
        "--open",
        dest="open_browser",
        action="store_true",
        default=True,
        help="open the form in the user's browser (default)",
    )
    parser.add_argument(
        "--no-open",
        dest="open_browser",
        action="store_false",
        help="do not open a browser (remote/headless runs; print the URL only)",
    )
    parser.add_argument(
        "--force", action="store_true", help="overwrite an existing answer file"
    )
    parser.add_argument(
        "--theme",
        help="CSS file layered over the web UI's design tokens (--color-*/--radius-*); "
        "served at /api/v1/theme.css",
    )
    return parser.parse_args(argv)


def build_command(binary: str, args: argparse.Namespace, port: int) -> list[str]:
    cmd = [
        binary,
        "web",
        "--host",
        args.host,
        "--port",
        str(port),
        "--schema",
        args.schema,
    ]
    if args.config:
        cmd += ["--config", args.config]
    if args.title:
        cmd += ["--title", args.title]
    if args.description:
        cmd += ["--description", args.description]
    if args.timeout > 0:
        cmd += ["--timeout", str(args.timeout)]
    if args.force:
        cmd += ["--force"]
    if args.theme:
        cmd += ["--web-theme", str(args.theme)]
    # The engine writes the payload once, using the same format for every destination.
    has_stdout = False
    for dest in args.output:
        if dest == "-":
            if has_stdout:
                continue
            has_stdout = True
        cmd += ["-o", dest]
    if not has_stdout:
        cmd += ["-o", "-"]
    return cmd


def announce(url: str, answer: str | None, open_browser: bool) -> None:
    local = localize_url(url)
    print(f"SCHEMAUI_URL={local}", flush=True)
    lan = lan_url(url)
    if lan:
        print(f"SCHEMAUI_LAN_URL={lan}", flush=True)
    if answer is not None:
        print(f"SCHEMAUI_ANSWER={answer}", flush=True)
    if open_browser:
        opened = webbrowser.open(local)
        note = "opened in your browser" if opened else "could not auto-open a browser"
        print(f"Form ready at {local} ({note}).", flush=True)
    else:
        print(f"Form ready at {local}", flush=True)


def run_session(
    cmd: list[str], args: argparse.Namespace, replay: bytes | None
) -> tuple[int, bool]:
    """Spawn schemaui, relay stderr, announce the URL, block until done.

    Returns (exit_code, announced): announced=False means the server never
    came up. EXIT_SESSION_FAILED then means a bind failure (retrying on another
    port is safe); EXIT_BAD_INPUT means the engine rejected the schema/config.
    """
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE if replay is not None else None,
        stderr=subprocess.PIPE,
        text=True,
        # Engine diagnostics and titles are UTF-8 even under a non-UTF-8 locale.
        encoding="utf-8",
        errors="replace",
    )
    expired = False

    def kill_overrun() -> None:
        nonlocal expired
        if proc.poll() is None:
            expired = True
            proc.kill()

    watchdog = None
    if args.timeout > 0:
        watchdog = threading.Timer(args.timeout + TIMEOUT_GRACE, kill_overrun)
        watchdog.start()

    answer = next((d for d in args.output if d != "-" and not d.startswith("record:")), None)
    record_answer = None
    announced = bind_failed = False
    assert proc.stderr is not None
    try:
        if replay is not None:
            assert proc.stdin is not None
            try:
                with proc.stdin:
                    proc.stdin.buffer.write(replay)
            except BrokenPipeError:
                pass  # The engine reports why it rejected the input.
        for line in proc.stderr:
            sys.stderr.write(line)
            sys.stderr.flush()
            if announced:
                continue
            if line.startswith(RECORD_ANSWER):
                if record_answer is None:
                    record_answer = line[len(RECORD_ANSWER):].rstrip("\r\n")
                continue
            if BIND_FAILURE.search(line):
                bind_failed = True
            url = extract_url(line)
            if url:
                answer = record_answer or answer
                announce(url, answer, args.open_browser)
                announced = True
        code = proc.wait()
    except KeyboardInterrupt:
        if proc.poll() is None:
            proc.terminate()
        proc.wait()
        raise
    finally:
        if watchdog is not None:
            watchdog.cancel()
            watchdog.join()
    if expired:
        print(
            f"schemaui exceeded its {args.timeout}s deadline and {TIMEOUT_GRACE:.0f}s "
            "grace period. Session killed. Fall back to plain-text questions.", file=sys.stderr,
        )
        return EXIT_TIMEOUT, announced
    if code in (EXIT_CANCELLED, -signal.SIGINT):
        return EXIT_CANCELLED, announced
    if not announced:
        if bind_failed:
            return EXIT_SESSION_FAILED, False
        # Any other early exit is the engine refusing the input; a retry on
        # another port would only hit the same error.
        print(
            "schemaui rejected the schema or --config (see the error above). "
            "Fix it and ask again; fall back to plain text only if it cannot be fixed.",
            file=sys.stderr,
        )
        return EXIT_BAD_INPUT, False
    if code == ENGINE_EXIT_TIMEOUT:
        print(
            f"Timed out after {args.timeout}s waiting for the user; "
            "no answer was committed. Fall back to plain-text questions.",
            file=sys.stderr,
        )
        return EXIT_TIMEOUT, True
    if code != 0:
        print(
            f"schemaui exited with code {code}; no answer was committed. "
            "Fall back to plain-text questions.",
            file=sys.stderr,
        )
        return EXIT_SESSION_FAILED, True
    if answer is not None:
        if not Path(answer).is_file():
            print(f"answer file missing: {answer}", file=sys.stderr)
            return EXIT_SESSION_FAILED, True
        print(f"SCHEMAUI_RESULT={answer}", flush=True)
    return EXIT_OK, True


def force_utf8_stdio() -> None:
    """Keep URL markers, paths and engine diagnostics readable in any locale."""
    for stream in (sys.stdout, sys.stderr):
        reconfigure = getattr(stream, "reconfigure", None)
        if reconfigure is not None:
            reconfigure(encoding="utf-8", errors="replace")


def main(argv: list[str] | None = None) -> int:
    force_utf8_stdio()
    args = parse_args(argv or sys.argv[1:])

    binary = shutil.which(os.environ.get("SCHEMAUI_BIN") or "schemaui")
    if not binary:
        print(
            "schemaui binary not found (set SCHEMAUI_BIN or install schemaui-cli). "
            "Fall back to plain-text questions.",
            file=sys.stderr,
        )
        return EXIT_NO_BINARY

    if subprocess.run([binary, "record-dir", "--help"], stdin=subprocess.DEVNULL,
                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        print(
            "Upgrade to schemaui-cli 0.10.0 or later using bash scripts/install.sh "
            "or pwsh scripts/install.ps1.", file=sys.stderr,
        )
        return EXIT_NO_BINARY

    if args.output is None:
        name = args.title or (Path(args.schema).stem if os.path.isfile(args.schema) else "")
        args.output = [f"record:{slugify(name)}"]
    for dest in args.output:
        if dest != "-" and not dest.startswith("record:"):
            try:
                Path(dest).parent.mkdir(parents=True, exist_ok=True)
            except OSError as err:
                print(f"cannot create output directory: {err}", file=sys.stderr)
                return EXIT_BAD_INPUT

    # The engine reads stdin before binding. Retain it only when a port retry is possible.
    replay = sys.stdin.buffer.read() if args.port and "-" in (args.schema, args.config) else None
    code, announced = run_session(build_command(binary, args, args.port), args, replay)
    if code == EXIT_SESSION_FAILED and not announced and args.port != 0:
        print(
            f"Port {args.port} unavailable; retrying with a random free port.",
            file=sys.stderr,
        )
        code, _ = run_session(build_command(binary, args, 0), args, replay)
    return code


if __name__ == "__main__":
    try:
        status = main()
    except KeyboardInterrupt:
        status = EXIT_CANCELLED
    if status == EXIT_CANCELLED:
        print(
            "The user closed the form without submitting. Nothing was saved. "
            "Do not assume the recommended answers. Ask in chat whether to continue.",
            file=sys.stderr,
        )
    raise SystemExit(status)
