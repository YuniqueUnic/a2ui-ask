# The engine underneath

`scripts/ask.py` and its twins wrap `schemaui web`. They pick the port, open the
browser, relay the answers, and map failures to the
[script exit codes](../SKILL.md#exit-codes).

## Script contract

```text
ask.py --schema SPEC [--config SPEC] [--title T] [--description D]
       [--output DEST]... [--host 0.0.0.0] [--port 8787]
       [--timeout 300] [--open|--no-open] [--force] [--theme CSS]
```

The default output is `record:<topic>`. The title or local schema filename
supplies the topic, falling back to `question`. Repeat `--output` to combine
destinations. `--output -` alone keeps the answer on stdout. Pass schema and
config specs directly to the engine, including `-` for stdin,
`--schema record:<topic>` to ask the same question again, or
`--config record:<topic>` to prefill the latest answer. Run
`schemaui record-dir` to locate the current workspace. See the
[engine's endpoint reference](https://github.com/YuniqueUnic/schemaui/blob/main/docs/en/cli_usage.md)
for workspace selection, `SCHEMAUI_HOME`, and formats.

The script prints `SCHEMAUI_URL`, then `SCHEMAUI_LAN_URL` when a wildcard bind
has a LAN address. When the answer has a file destination, `SCHEMAUI_ANSWER`
announces the first record answer or, if there is no record, the first file. On
successful submission, the payload appears once in the engine's format, followed
by `SCHEMAUI_RESULT` when there is a file. Engine diagnostics go to stderr.
`SCHEMAUI_BIN` selects the executable.

**Save & Exit** submits the current valid form. **Exit without saving** returns
the last value explicitly saved in this session. If the user has not saved
anything, the launcher exits 130 without an answer or record. Pressing Ctrl+C in
the launcher's terminal also exits 130. On exit 130, ask in chat whether the
user wants to continue and wait for their reply. The recommendations remain
unconfirmed. On exit 6, fix the schema or config and rerun. For any other
non-zero launcher exit, fall back to plain text. Closing the browser tab alone
leaves the session running until its deadline.

## Raw CLI

```bash
schemaui web --schema examples/env-schema.json --config examples/env-defaults.json \
  --title "Deployment config" --port 8787 --timeout 300 -o record:deploy-config -o -
```

- **Read stderr for the URL and deadline.** The engine prints
  `<title> schemaui UI available at http://<addr>/`, then
  `Session closes automatically in <budget>` when `--timeout` is set.
- **Port 8787 busy:** stderr says `failed to bind … Address already in use`;
  rerun with `--port 0` and read the URL line.
- **Exit codes:** 0 submitted, 4 deadline reached, 130 cancelled without
  submitting, 1 for other errors, including a rejected schema (the message names
  the field). `--timeout 0` means no deadline.
- **Never use `schemaui tui`** from an agent: there is no terminal to draw on.

## Theming

The web UI is built on design tokens, and a plain stylesheet overrides them. No
build step and no `!important` are needed. Pass it with the script's
`--theme PATH` (raw CLI: `--web-theme PATH`); the engine serves it at
`/api/v1/theme.css` on top of its own styles.

Tokens worth overriding (the Tailwind v4 `@theme` block in schemaui's
`web/ui/src/styles/globals.css`): `--color-primary`,
`--color-primary-foreground`, `--color-background`, `--color-muted`,
`--color-ring`, `--color-destructive`, `--color-border`, the `--color-chart-*`
set, and the `--radius-*` scale. Override them under `.dark { … }` as well, or
dark mode keeps the default accent. A worked theme to copy:
[`examples/themes/midnight.css`](https://github.com/YuniqueUnic/schemaui/blob/main/examples/themes/midnight.css).

To match a project's design system, map its variables onto these tokens in the
stylesheet, one commented line per mapping (for example the design system's
`--xx-accent` → `--color-primary`).

## Custom frontends

Rarely what was asked; use one only when CSS cannot express the request. The
engine speaks a plain REST contract (`GET /api/v1/session`,
`POST /api/v1/save|exit|validate|preview|render`) and serves any directory with
an `index.html` via `--frontend DIR`. The minimal scaffold is schemaui's
[`examples/frontend/`](https://github.com/YuniqueUnic/schemaui/blob/main/examples/frontend/README.md).
