# Subtitle Studio — Implementation Plan

Status: living document. Last updated during the MVP implementation pass.

## 1. Environment facts (verified, not assumed)

| Item | Result | How it was verified |
| --- | --- | --- |
| Lua runtime available | **LuaJIT 2.1.1779665312** at `/opt/homebrew/bin/luajit` | `luajit -v` |
| Standalone `lua` | **not installed** (`lua`, `lua5.1`..`lua5.4` all missing) | `which lua lua5.1 lua5.4` |
| Aegisub app | **Aegisub 3.4.2 installed** at `/Applications/Aegisub.app`; plugin installed into `~/Library/Application Support/Aegisub/automation/` | `open -a Aegisub`, Automation menu, plugin screenshots |
| Aegisub Lua runtime | LuaJIT 2.1 + all standard libs (`luaL_openlibs`) | `libaegisub/lua/modules.cpp` in the Aegisub source |
| Codex CLI | `codex-cli 0.179.0` at `~/.local/bin/codex` | `codex --version` |
| Antigravity CLI | `1.6.1` at `/opt/homebrew/bin/agy` | `agy --version` |
| Claude Code CLI | `2.1.326` at `/opt/homebrew/bin/claude`, **signed out** on this machine | `claude --version`, `claude auth status` |
| OpenCode CLI | `opencode v2.6.6` at `/opt/homebrew/bin/opencode` | `opencode --version` |
| FFmpeg | 8.1.1 at `/opt/homebrew/bin/ffmpeg` | `ffmpeg -version` |
| whisper.cpp | **not installed** | `which whisper-cli whisper-cpp` |
| Test suite | **332 tests, 0 failures** (LuaJIT 2.1) | `luajit tests/run.lua` |
| GitHub | `gh` auth + remote `origin` | `git remote -v`, PR opened from the branch |

Because the tests must run without Aegisub, every module that touches the Aegisub
API takes it from a single injection point (`subtitle_studio.core.env`). Under
Aegisub that resolves to the real `aegisub` global; under the test harness it
resolves to a stub that records calls.

## 2. Verified Aegisub Automation 4 API surface

Read from <https://aegisub.org/docs/latest/automation/lua/> and cross-checked
against `github.com/Aegisub/Aegisub` (`libaegisub/lua/modules.cpp`,
`src/auto4_lua_dialog.cpp`, `libaegisub/lua/script_reader.cpp`,
`src/libresrc/default_config.json`).

* `aegisub.register_macro(name, description, process, validate, is_active)`;
  `/` in the name creates a submenu.
* Macro callbacks are `process(subs, selected_lines, active_line)` and
  `validate(subs, selected_lines, active_line) -> bool[, reason]`.
* `subs` supports `#subs`, `subs[i]` (1-based), `subs[i] = line`,
  `subs[0] = line`, `subs.insert`, `subs.append`, `subs.delete`,
  `subs.deleterange`. `aegisub.set_undo_point(desc)` creates the undo entry.
* Dialogue line tables expose `class`, `section`, `raw`, `start_time`,
  `end_time`, `style`, `actor`, `layer`, `margin_l/r/t/b`, `effect`,
  `comment`, `text`. **Only `text` may be rewritten by a translator.**
* Dialog control classes are exactly: `label`, `edit`, `intedit`,
  `floatedit`, `textbox`, `dropdown`, `checkbox`, `color`, `coloralpha`,
  `alpha`. Each control is placed in a `wxGridBagSizer` cell by `x` (column)
  and `y` (row), both 0-based, with `width` as the column span and `height` as
  the row span; there is no `span` key, and a control with no coordinates is
  put on cell (0, 0) together with everything else. There is **no
  table/grid control**, so the review UI is a grid of labels + edit boxes
  (documented limitation, see §7).
* Every control takes `x`, `y`, `width`, `height`; `dialog.display` puts them
  in a `wxGridBagSizer` at `(row, column)` with `(rowspan, colspan)`, and a
  control **without** coordinates defaults to `x=0, y=0, width=1, height=1`.
  That default is what made all 46 settings controls pile up in the top-left
  cell. `ui/layout.lua` therefore refuses any control without whole, numeric,
  0-based coordinates and checks each page for shared cells.
* `aegisub.dialog.display(dialog, buttons, button_ids) -> button, result`.
* File pickers: `aegisub.dialog.open/save`.
* Progress: `aegisub.progress.title/task/set/is_cancelled`; cancellation is
  cooperative (`aegisub.cancel()` rolls the macro back).
* Paths: `aegisub.decode_path("?user/…")`. Default include path is
  `?user/automation/include/|?data/automation/include/`
  (`src/libresrc/default_config.json`), and a script's own directory is always
  on `package.path`, so `require "subtitle_studio.…"` resolves without the user
  touching preferences.
* Available modules: `aegisub.re`, `aegisub.unicode`
  (`to_upper_case`/`to_lower_case`/`to_fold_case`), `aegisub.lfs`
  (`dir_new`/`dir_next`/`get_mode`/`get_size`/`mkdir`/`rmdir`/`touch`…),
  `lpeg`, `luabins`, plus `ffi` from LuaJIT.
* **No JSON module is shipped.** Subtitle Studio therefore ships its own
  strict pure-Lua JSON codec (`core/json.lua`), which is also what makes the
  translation cache/drafts portable.
* **`os.execute` has two conventions.** Most LuaJIT builds (and Aegisub)
  return a POSIX wait status, while PUC 5.2+ and LUA52COMPAT builds return
  `true` / `nil, "exit", code`; `luajit` 2.1.1761786044 from GitHub's runner
  image is one of the latter. `core/fs.lua` normalises both through one
  `exit_code` helper. Ubuntu ships no LuaFileSystem with `luajit` at all
  (verified in a clean `ubuntu:24.04`: `require "lfs"` fails, 332 tests pass),
  so `core.fs` must work from shell probes alone. A dedicated spec emulates
  the boolean-status, no-lfs runtime on any host.

## 3. Verified CLI contracts

### Codex (`codex-cli 0.179.0`)

* Non-interactive: `codex exec [OPTIONS] [PROMPT]`.
* Useful flags confirmed in `codex exec --help`: `-m/--model`,
  `-c/--config key=value`, `-s/--sandbox read-only|workspace-write|danger-full-access`,
  `--json` (JSONL events), `-o/--output-last-message <FILE>`,
  `--output-schema <FILE>`, `--skip-git-repo-check`, `--ephemeral`.
* Auth: `codex login status` → `Logged in using ChatGPT` (exit 0).
* Model discovery: App Server JSON-RPC over stdio.
  `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{…}}}`
  then `{"jsonrpc":"2.0","id":2,"method":"model/list","params":{}}`.
  Verified live: **9 models** returned in ~0.4s.
  Verified response fields: `data[].id`, `displayName`, `description`,
  `isDefault`, `defaultReasoningEffort`,
  `supportedReasoningEfforts[].reasoningEffort`, `inputModalities[]`,
  `hidden`, `nextCursor`. The fixture in
  `tests/fixtures/json/codex-models.json` is trimmed from that recorded
  response (plus one `hidden: true` entry to exercise the filter).
* **`params` must be a JSON object.** The schema is generated by the CLI
  itself (`codex app-server generate-json-schema --out DIR`):
  `ModelListParams` is an object with the optional `cursor`, `includeHidden`,
  `limit` and `modelProvider`. An empty Lua table encodes as `[]` without a
  hint, and the real server answers
  `Invalid request: invalid length 0, expected struct ModelListParams with 4
  elements` — so `providers/jsonrpc.lua` tags empty named params as an
  object and `mock-codex` rejects `"params":[]` with the same message.
* **The process exits when stdin closes**: piping both requests in and
  closing stdin answers only `initialize` and drops `model/list` (verified).
  The handshake therefore runs from a generated driver script that keeps
  stdin open while the response file is polled (see `providers/jsonrpc.lua`).
  The driver waits on the server process itself, so a crashed app server is
  reported in milliseconds instead of after the 30s timeout.
* Timeouts use `core.clock`, which reaches `clock_gettime` through
  `ffi.C`; LuaJIT does not expose `ffi.clock_gettime`, and the old check
  silently fell back to whole-second `os.time()`.
* Observed JSONL event shape: `{"type":"item.completed","item":{"type":"agent_message","text":"PONG"}}`.

### Antigravity (`agy 1.6.1`)

* Print mode: `agy --print='<prompt>'` — the prompt **must** be attached to the
  flag; a positional prompt is rejected (`--print took "--output-format" as its
  prompt`). Verified.
* Flags: `--model`, `--effort none|low|medium|high|xhigh|max`,
  `--output-format text|json|stream-json`, `--json-schema`,
  `--disable-slash-commands`, `--sandbox`, `--print-timeout`.
* Auth: `agy login --status` (exit 0 + `Signed in as …`).
* Models: `agy models` → `id<TAB>Display Name` lines. Verified 23 models.

### OpenCode (`opencode v2.6.6`)

* Non-interactive: `opencode run [--format default|json] [--model provider/model#variant] <message…>`.
* Flags: `--model/-m`, `--format`, `--archived`, `--auto`, `--session`.
* Auth: `opencode auth list` → `<Provider>  <Name>  stored`.
* Models: `opencode models` → one `provider/model` (optionally `#variant`) per line.
* The `--model` variant separator is **`#`** (verified in `opencode run --help`);
  `:` belongs to real model ids (`routerhook/deepseek/deepseek-v4.1-flash:fast`),
  so it cannot be used as a separator.
* Verified JSONL: `{"type":"text","part":{"type":"text","text":"PONG"}}`
  and `{"type":"step_finish","part":{"tokens":{…}}}`.

### Claude Code (`claude 2.1.326`)

* Non-interactive: `claude -p [--output-format text|json|stream-json] [--model <alias|name>] [--effort <level>] [--tools <…>]`.
* Verified `claude --version` -> `2.1.326 (Claude Code)`.
* Verified `claude auth status` -> `{"loggedIn":true|false,"authMethod":"oauth"|"none","apiProvider":"firstParty",…}`,
  exit 1 when signed out (the JSON is still printed, so it is parsed regardless
  of the exit status). On this machine it reports `loggedIn:false`.
* **No model listing command exists.** `claude --help` exposes only
  `--model` (an alias such as `opus`/`sonnet`, or a full name) and
  `--fallback-model`; `claude models` is treated as a prompt. Subtitle Studio
  therefore reports `unsupported` for discovery rather than inventing ids.
* `--tools` is **variadic**: it consumes a following bare word, so the prompt
  is written to stdin and `--tools ""` is placed after the single-value flags.
* Verified JSON result envelope (success shape from the CLI, and the observed
  failure envelope): `{"type":"result","subtype":"success","is_error":false,
  "result":"…","session_id":"…","usage":{…}}`. Failures set
  `"is_error":true` and carry the reason in `result`
  (`Failed to authenticate: OAuth session expired…`) with `terminal_reason`
  (`api_error`) and exit status 1. `parse_exec` treats `is_error` as a failure,
  so an auth error can never be applied as subtitle text.
* The adapter runs `-p --output-format json [--model] [--effort]
  --tools "" --no-session-persistence`: no tools (no file or shell access), no
  transcript persistence, and `--dangerously-skip-permissions` is never passed.

### whisper.cpp (not installed)

`whisper-cli` is absent on this machine, so the transcription contract is
documented, not observed:

* `-m FILE`, `-f FILE`, `-l LANG`, `-oj` (write JSON), `-of PREFIX`, `-t N`.
* The JSON document is expected at `<prefix>.json` with
  `transcription[].text` and `transcription[].offsets`/`timestamps`.
* Everything downstream of that shape (segment normalisation, splitting,
  merging, clamping, insertion) is unit tested; the CLI itself is exercised
  only through `tests/fixtures/bin/mock-whisper`.

## 4. Architecture

```
automation/autoload/subtitle-studio.lua   entry point (path bootstrap + macros)
automation/include/subtitle_studio/
  core/         env, json, util, process, shell, fs, paths, config, log, errors, hash, clock, sleep
  providers/    base, registry, discovery, jsonrpc, codex, claude, antigravity, opencode, models
  transcription/ ffmpeg, whisper, models, segmenter, generator
  translation/  protector, prompt, validator, batching, glossary, memory, checks, engine
  review/       session, drafts, apply
  storage/      settings, json_store, model_cache
  ui/           layout, review_dialog, settings_dialog
  app.lua       macro orchestration (generate/translate/review/proofread/settings)
tests/          framework.lua, run.lua, spec/*, fixtures/bin/*, fixtures/json/*
installers/     install-macos.sh, uninstall-macos.sh
```

Design rules enforced in code:

1. **No global state.** Every module returns a table; dependencies are passed
   in (`ctx`), with a single `env` shim for the Aegisub API.
2. **No shell string interpolation of subtitle text.** `core/shell.lua` quotes
   each argv element; subtitle text only ever travels through stdin
   (`--print=` argv or a file), never through an unquoted command line.
3. **Providers are data-driven.** `providers/registry.lua` maps an id to an
   adapter; adding a CLI never touches the translation engine.
4. **Nothing is applied to the document except validated, approved lines.**
5. **No hardcoded model identifiers anywhere** (enforced by a test that greps
   the source for the model names observed on this machine).

## 5. Phase order (and what "done" means)

| Phase | Content | Verification |
| --- | --- | --- |
| 1 | Foundation: env shim, JSON, process, fs/paths, config, settings dialog, CLI discovery, model discovery | `luajit tests/run.lua` |
| 2 | Translation: protector, prompt, validator, batching, memory, engine | unit tests + mock CLIs |
| 3 | Review: session, drafts, review dialog, apply | unit tests on draft/apply logic |
| 4 | Transcription: ffmpeg/whisper detection, model discovery, segmenter | unit tests on the segmenter + mock whisper |
| 5 | Reliability: glossary, checks, installers, CI, docs | CI green |

## 6. Process execution strategy

Aegisub only exposes `io.popen` / `os.execute`, which cannot give exit codes,
timeouts or cancellation on their own. `core/process.lua` therefore writes a
per-job `run.sh` that:

1. starts the real argv as a child with `stdin`/`stdout`/`stderr` redirected to
   files in a dedicated job directory,
2. traps `TERM`/`INT` and forwards them to the child (this is how timeout and
   the Cancel button kill the process tree),
3. writes the child's exit status to `cmd.exit`.

Lua polls `cmd.exit` (with `core/sleep.lua`), so timeout, cancellation and
incremental progress all work without a server, threads or FFI forking.
POSIX is the supported path; Windows falls back to a blocking `os.execute`
with no timeout (documented limitation).

## 7. Known limitations (carried into README)

* **Only the dialogs were opened inside a real Aegisub build in the earlier
  pass.** Aegisub 3.4.2 at `/Applications/Aegisub.app` renders both the
  settings form (four pages) and the review grid correctly; macro registration,
  progress and undo points have not been driven in the host (see §7.1 for
  exactly what was seen, and §7.2 for the filesystem fix verified since).
* **Settings saving and draft listing now work inside Aegisub** (fixed in
  `core/fs.lua`, see §7.2). Before the fix, saving failed with
  `could not save settings: cannot create directory …/automation/subtitle-studio:
  cannot create parent directory …/automation` even though both directories
  existed.
* whisper.cpp is not installed; the transcription CLI contract is documented
  and mock-tested, never verified against a real binary.
* The media picker (`aegisub.dialog.open`) and the typed-path fallback have
  not been exercised in Aegisub.
* No Whisper model download. The plugin lists local `ggml-*.bin` files only.
* No glossary editor UI: glossary entries are read from `settings.json`.
* Provider fallback (`ai.allow_provider_fallback`) is not implemented.
* Windows process control is degraded (see §6).
* Aegisub has no grid/table control: the review screen is a paginated native
  grid built from labels and edit boxes, not a real spreadsheet widget.
* Cancellation during AI inference is best-effort (SIGTERM + SIGKILL to the
  child); a provider that ignores SIGTERM can linger briefly.
* Model discovery depends on the provider's own CLI; when it fails we surface
  the error and offer the provider default, never a guessed model id.
* whisper.cpp is not installed; its CLI contract is documented and mock-tested
  but has never run against the real binary.
* Whisper models are only listed, never downloaded. A user must place a
  `ggml-*.bin` file in the configured directory.
* Glossary entries are supported by the engine, prompt and checks, but there
  is no glossary editor in the settings dialog yet.
* Provider fallback (`ai.allow_provider_fallback`) is in the settings schema
  but not implemented.
* Claude Code is signed out on this machine: its version, auth JSON, argv and
  error envelope were exercised against the real binary, but no successful
  completion was ever produced. The success path is mock-tested only.
* Claude Code has no model listing command, so its model dropdown only offers
  "Provider default"; an exact id must be typed into the override field.

### 7.1 Real-Aegisub verification of the dialog layout (this pass)

The dialogs used to be a single pile of ~46 controls: Aegisub's dialog builder
is a `wxGridBagSizer`, a control without `x`/`y` lands on cell (0, 0), and the
old layout code wrote no coordinates at all. What was checked in Aegisub 3.4.2
(`/Applications/Aegisub.app`, plugin installed into
`~/Library/Application Support/Aegisub/automation/`):

* Semantics from Aegisub's own `src/auto4_lua_dialog.cpp`: the control table
  takes `x`, `y`, `width` (column span) and `height` (row span); there is no
  `span` key. Aegisub logs every control it creates, which is what the
  screenshots were cross-checked against.
* **Settings, page 1 (AI provider)**: title and status line on their own rows,
  then a two-column form — `provider`, `executable`, `model`, `model_id`,
  `effort`; `< Previous`, `Next >`, `Refresh Models`, `Test Connection`,
  `OK`, `Cancel`.
* **Settings, page 2 (Translation)**: `source_language`, `target_language`,
  `tone`, `batch_size`, `context_lines`, `custom_instructions` (4-row textbox
  spanning both columns), `cache_enabled`, `memory_only_approved`; same six
  buttons.
* **Settings, page 3 (Transcription)**: `ffmpeg`, `whisper`,
  `whisper_model_dir`, `whisper_model`; same six buttons.
* **Settings, page 4 (Advanced)**: `timeout_seconds`, `retry_limit`,
  `debug_logging`; same six buttons.
* Paging was clicked through in the host with `< Previous` / `Next >`; the
  dialog redraws one page at a time because the dialog API has no notebook
  control.
* Aegisub's log for the same run shows the cells, e.g.
  `created control: 'provider', (1,2)(1,1)`,
  `created control: 'custom_instructions', (0,8)(2,4)`,
  `created control: '', (0,0)(2,1)` for the title.
* **Review grid**: rendered a header row (`Sel`, `Approve`, `#`, `Start`,
  `End`, `Style`, `Original`, `Translation`) and one row per draft in a
  normal-sized window, with `Apply Approved`, `Approve Selected`,
  `Select All`, `Clear Selection`, `< Previous`, `Next >`, `Save Draft`,
  `Close`. Its log cells are `select_N (0,y)`, `approve_N (1,y)`, `(2..6,y)`
  labels, `translation_N (7,y)`.
* **Not verified in the host**: a full translation run, progress reporting and
  undo points. A long save-error status line used to stretch the window to the
  screen width; it is now clipped (`ui.layout` clips the status to 90
  characters).

### 7.2 The `aegisub.lfs` directory bug (fixed after the layout pass)

Saving settings and listing drafts inside Aegisub failed because `core.fs`
probed existence with `attributes(path)`. Aegisub 3.4.2 does not ship real
LuaFileSystem: `require "aegisub.lfs"` and `require "lfs"` return the same
reduced MoonScript wrapper (`automation/include/aegisub/lfs.moon`). Values
captured from a live build with a temporary diagnostic macro:

| Call | Result |
| --- | --- |
| `attributes(existing dir)` | `nil, "Path is not a file (and should be): …"` |
| `attributes(existing dir, "mode")` | `"directory", nil` |
| `attributes(missing, "mode")` | `nil, nil` |
| `attributes(file)` | `{mode="file", modification=…, size=…}, nil` |
| `mkdir(new or existing dir)` | `nil, nil` (recursive and idempotent) |
| `lfs.dir(dir)` | iterator, state (works) |
| `os.execute(...)` | LuaJIT 5.2 semantics: `true` / `nil, "exit", N` |

`attributes(path)` builds its table from `get_mode`, `get_mtime` and
`get_size`; `get_size` throws `Path is not a file (and should be): …` for
directories. The one-argument call therefore returned `nil` for every existing
directory, so `M.type_of` said "missing", `mkdir_p` failed on the parent check,
and `list_dir` (which required `is_dir` first) returned nothing.

The fix probes with `attributes(path, "mode")` first, treats `mkdir`'s
`nil, nil` as ambiguous and confirms with `is_dir`, keeps shell `mkdir -p` as an
idempotent fallback, and lists through `lfs.dir` without an existence probe.
`tests/spec/15_core_fs_aegisub_spec.lua` reproduces the table above and fails
2/2 on the old code. Verified in the host: `Settings… → OK` writes
`settings.json`, `Review Translation Drafts…` lists and opens a saved draft,
and `Save Draft` rewrites it after an edit. Still not run in the host: a full
provider translation and *Apply Approved* (undo point and document write).

## 8. Test suite (as of this implementation pass)

* Runner: `luajit tests/run.lua` (LuaJIT 2.1). Optional substring filter:
  `luajit tests/run.lua review`.
* All persistent plugin state is redirected to a `fs.mkdtemp` sandbox, so the
  suite never touches a real Aegisub installation.
* Provider, whisper and FFmpeg interactions go through mock executables in
  `tests/fixtures/bin/`:
  * `mock-codex` — auth, exec JSONL, last-message file, app-server JSON-RPC
    (including the stdin-stays-open handshake).
  * `mock-agy` — `--version`, `--print=`, model listing.
  * `mock-opencode` — `--version`, `run --format json`, model listing.
  * `mock-whisper` — documented `-oj`/`-of` JSON contract.
  * `mock-ffmpeg` — `-version` and extraction to the final argv element.
* Specs cover: syntax/requires of every module, JSON, UTF-8 utilities,
  subprocess execution/timeouts/cancellation, provider adapters and discovery,
  translation protection/validation/batching/memory/engine, review
  session/drafts/apply/dialog, quality checks, UI layouts, transcription
  parsing/models/segmenting/generator, macro registration, packaging.

## 9. Installer verification

* `installers/install-macos.sh` detects the Aegisub user directory
  (`SUBTITLE_STUDIO_AEGISUB_HOME`, `~/Library/Application Support/Aegisub`,
  then `~/.aegisub`), copies the autoload file and the `subtitle_studio`
  include tree, and refuses any target inside an `.app` bundle.
* `installers/uninstall-macos.sh` removes only those two paths; `--purge`
  deletes plugin data as well.
* Verified in CI and manually: `--dry-run` writes nothing, a real install and
  uninstall round trip succeeds against a temporary directory, and an
  `/Applications/Aegisub.app/...` target is rejected.
* The real install path was exercised against Aegisub 3.4.2 on this machine:
  `installers/install-macos.sh` copied the tree into
  `~/Library/Application Support/Aegisub/automation/`, the installed tree was
  `diff -r`-identical to the repository, and restarting Aegisub showed the
  **Subtitle Studio** submenu with every macro.

## 10. Whisper contract status (unverified against a real binary)

`whisper-cli` is not installed. `transcription/whisper.lua` implements the
documented whisper.cpp CLI: `-m MODEL`, `-f WAV`, `-l LANG`, `-oj`, `-of PREFIX`
(JSON is written to `PREFIX.json` with `transcription[].offsets`/`.text`). The
plugin treats the JSON file as the only output source and never parses console
text. This is mock-tested end-to-end but not verified against a real
whisper.cpp build; the README says so.
