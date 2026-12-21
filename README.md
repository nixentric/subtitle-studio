# Subtitle Studio

Subtitle Studio is a native **Aegisub Automation 4 Lua** plugin for AI subtitle
translation, review and local speech transcription. It runs inside Aegisub: no
separate app, no server, no Electron/Tauri shell, no Rust/Node/Python backend.
It talks to AI providers only through the CLIs you already installed
(`codex`, `claude`, `agy`, `opencode`) and to Whisper only through a local
`whisper-cli` binary and FFmpeg.

**What it is not:** it does not bundle a model, does not download models, does
not send anything anywhere on its own, and does not modify the Aegisub
application bundle.

---

## Status at a glance

The table below is deliberately conservative. "Tested" means covered by the
headless Lua test suite (`luajit tests/run.lua`). "Manually verified" means it
was exercised against the real CLI or the real Aegisub build on the development
machine. "Not verified" means exactly that — the code exists, but nobody has
proven it against the real thing yet.

### Implemented and covered by automated tests

| Area | What is tested |
| --- | --- |
| Foundation | strict pure-Lua JSON codec, UTF-8 helpers, error objects, config schema/validation, settings and draft JSON stores, hashing, logging, paths |
| Process control | generated POSIX driver script: stdin/stdout/stderr capture, real exit codes, timeouts, cancellation, process-group termination, cleanup |
| Provider adapters | Codex, Claude Code (`claude`), Antigravity (`agy`) and OpenCode argument construction, JSON/JSONL parsing, auth/version checks, model discovery parsing and error paths — against mock CLIs that reproduce the verified output shapes |
| Model discovery | provider model lists, provider-default option, cache, never inventing a model id, reasoning-effort options |
| Translation | ASS tag/line-break/drawing protection and strict restore, prompt construction, JSON response validation, batching with context, glossary matching, translation memory keys/LRU/quarantine, retries, cancellation, draft ordering |
| Review | pagination, selection, editing, approval rules, draft persistence, apply planning (conflicts, invalid lines), the single write path (text only), dialog driver against a scripted fake Aegisub API |
| Quality checks | unchanged text, markup drift, dropped line breaks, leftover placeholders, line length, reading speed, repeated words, glossary omissions |
| Transcription | whisper.cpp JSON parsing and argv, local model listing, deterministic segmentation/merging/clamping, FFmpeg argv shape, the full media → WAV → transcript → line pipeline through mock FFmpeg/whisper CLIs |
| UI layout | every dialog is built only from Aegisub's supported control classes; every control carries explicit `x`/`y`/`width`/`height` cells, no two controls share a cell on a page, cells stay inside the declared grid, and the paged settings form carries its six buttons on every page |
| Packaging | autoload entry point, installer executability, mock CLI executability, absence of hardcoded model ids, installer dry run and sandboxed install/uninstall round trip |

Current suite: **332 tests, 0 failures** under LuaJIT 2.1, including a
regression spec that reproduces the exact `aegisub.lfs` return shapes of
Aegisub 3.4.2 (`tests/spec/15_core_fs_aegisub_spec.lua`).

### Implemented, but only manually verified (no automated test)

| Item | Evidence |
| --- | --- |
| CLI versions / auth / model discovery on this machine | `codex-cli 0.179.0` (`codex login status` → logged in; app-server `model/list` → **9 models** live, schema checked with `codex app-server generate-json-schema`), `agy 1.6.1` (`agy models`), `opencode v2.6.6` (`opencode models`), `claude 2.1.326` (`claude auth status` → JSON). Recorded in `docs/implementation-plan.md`. |
| Real one-shot provider calls | The adapters' arg/parse logic was checked against those CLIs; the tests themselves use mock binaries so CI needs no credentials. |
| FFmpeg presence | `ffmpeg 8.1.1` installed; flags used here come from its own `-h`/`-version` output. Automated tests use a mock FFmpeg. |
| Aegisub 3.4.2 dialogs | Aegisub 3.4.2 is installed at `/Applications/Aegisub.app` and the plugin was installed into `~/Library/Application Support/Aegisub/automation/`. The settings form was opened and paged through all four pages (`< Previous` / `Next >`) with a screenshot of each, and the review grid rendered its header row plus one row per draft in a normal-sized window. Aegisub's own log confirms the cells, e.g. `created control: 'provider', (1,2)(1,1)` and `custom_instructions', (0,8)(2,4)`; screenshots are referenced in `docs/implementation-plan.md` §7. |
| Saving settings and review drafts inside Aegisub | Clicking `Automation > Subtitle Studio > Settings…` then `OK` writes `automation/subtitle-studio/settings.json` (plus `model-cache.json`). `Automation > Subtitle Studio > Review Translation Drafts…` lists saved drafts through `aegisub.lfs`, opens the review grid with their lines, and `Save Draft` after editing a translation rewrites that draft's JSON (`updated_at_ms` and `edited` change on disk). |

### Implemented but **not verified** against the real runtime

| Item | Why it is unverified |
| --- | --- |
| Running inside Aegisub | Macro registration, the settings and review dialogs, and draft storage were exercised in a real Aegisub 3.4.2 build, but the progress window, undo points and a full translation run are still covered only against a fake API; there is no automated test that drives the host. |
| whisper.cpp transcription | `whisper-cli` is not installed. The `-m/-f/-l/-oj/-of` contract is taken from whisper.cpp's documented CLI and covered by a mock; a real binary has never run this code. |
| Media file selection | `aegisub.dialog.open` is used when present, with a typed-path fallback. Neither has been clicked in a real Aegisub build. |
| Full translation in Aegisub | Text is generated into drafts and applied only after approval; that workflow has not been run inside Aegisub. |
| A successful Claude Code completion | `claude 2.1.326` is installed here, but its account is signed out (`claude auth status` → `"loggedIn": false`), so the adapter was verified on real version/auth/argv/error-envelope output only. A real translation through `claude` has not happened yet; the mock covers the success path. |
| Claude Code model discovery | Claude Code exposes no model listing command, so the adapter reports "unsupported" and the UI falls back to the provider default plus a manual model id override. |

### Not implemented / planned

| Item | Status |
| --- | --- |
| Whisper model download or conversion | Not implemented. Subtitle Studio only lists local `.bin` files and refuses to guess; download is left to the user. |
| Glossary editor UI | The engine and prompt support glossaries, but the settings dialog has no editor; entries currently live in `settings.json`. |
| Provider fallback between CLIs | Not implemented. |
| Claude Code model discovery | `claude` has no model listing command. The provider always shows "Provider default"; use the model id override field for an exact name. |
| Windows process control | POSIX only. The Windows path degrades to a blocking call without timeouts/cancellation. |
| Model-quality features | Speaker diarization, forced alignment, karaoke timing, batch project translation: out of scope for this MVP. |
| Automatic updates / notarized app packaging | Not applicable: this is a user Automation script, not an app. |

---

## Requirements

* Aegisub with Automation 4 (LuaJIT) — any current build.
* One AI CLI, already authenticated:
  * [Codex CLI](https://github.com/openai/codex) (`codex`)
  * [Claude Code](https://code.claude.com) (`claude`)
  * Antigravity CLI (`agy`)
  * [OpenCode](https://opencode.ai) (`opencode`)
* Optional, for local transcription:
  * FFmpeg (`brew install ffmpeg`)
  * whisper.cpp (`brew install whisper-cpp`, or a built `whisper-cli`)
  * a local ggml Whisper model (`ggml-*.bin`)

macOS is the supported platform for the installer and process control. The Lua
code itself is plain Lua 5.1/LuaJIT.

---

## Install (macOS)

The installer copies two paths into your Aegisub **user** directory
(`~/Library/Application Support/Aegisub/automation/…`). It never writes inside
`/Applications/Aegisub.app`.

```sh
git clone https://github.com/nixentric/subtitle-studio.git
cd subtitle-studio
./installers/install-macos.sh --dry-run   # see what will happen
./installers/install-macos.sh
```

Restart Aegisub. The macros appear under **Subtitle Studio** in the Automation
menu.

To remove it:

```sh
./installers/uninstall-macos.sh           # keeps settings, drafts, memory
./installers/uninstall-macos.sh --purge   # removes them too
```

If your Aegisub user directory is somewhere unusual, set
`SUBTITLE_STUDIO_AEGISUB_HOME=/path/to/Aegisub` for both scripts.

Manual install: copy `automation/autoload/subtitle-studio.lua` into
`<Aegisub user dir>/automation/autoload/` and
`automation/include/subtitle_studio/` into
`<Aegisub user dir>/automation/include/`.

---

## Macros

| Macro | Description |
| --- | --- |
| **AI Translate…** | Translates the selected dialogue, or every dialogue line when nothing is selected, into the configured target language. Produces drafts; nothing is written until you approve lines in the review dialog. |
| **Review Translation Drafts…** | Opens saved drafts. Lines can be edited, selected, approved and applied. Applying changes only the `text` field, after an undo point. |
| **Generate Subtitles…** | Extracts audio with FFmpeg, transcribes locally with whisper.cpp, segments the result into readable lines and inserts them as new dialogue lines. |
| **Proofread Selected Lines…** | Sends selected text through the same draft/review workflow in the target language to catch awkward phrasing. |
| **Settings…** | Provider, executable path, model, reasoning effort, languages, tone, batch/context size, prompts, cache, timeouts, transcription paths. |

The first time you translate, Subtitle Studio asks for confirmation before
sending subtitle text to an external CLI. Provider terms, usage limits and
billing apply to whatever CLI you configured.

## Configuration

Settings are stored as JSON in
`<Aegisub user dir>/automation/subtitle-studio/settings.json` and edited
through **Subtitle Studio → Settings…**.

Notable fields:

* `ai.provider` — `codex`, `claude`, `antigravity`, or `opencode`.
* `ai.executable` — blank means auto-detect (PATH, Homebrew, common install
  dirs, user-local bins).
* `ai.model` — blank means "let the CLI decide". Model ids are only ever the
  ones the CLI reports; nothing is hardcoded. Claude Code has no model listing
  command, so for that provider the settings dialog keeps "Provider default"
  and offers a **model id override** field for an exact name.
* `translation.source_language` / `target_language` / `tone` — language codes
  and one of `natural`, `formal`, `casual`, `literal`, `custom`.
* `translation.batch_size` (lines per request) and `context_lines`
  (neighbouring dialogue sent for context).
* `translation.custom_instructions` — extra prompt text.
* `translation.cache_enabled` — reuse previous translations from local memory.
* `translation.glossary` — array of `{source, target, note}` entries (file only
  for now).
* `transcription.ffmpeg` / `whisper` / `model_dir` / `model` — optional explicit
  paths; blank means auto-detect.

## Privacy

* AI text leaves your machine **only** when you run a translate/proofread macro
  and confirm the prompt.
* Transcription is fully local: FFmpeg → WAV → whisper.cpp. No audio or
  subtitles are uploaded.
* Settings, drafts, translation memory, model cache and logs live under the
  Aegisub user directory, never in the app bundle.
* No credentials are read or stored by the plugin; authentication belongs to
  each CLI.

## How it works (short)

```
automation/autoload/subtitle-studio.lua     registers macros at startup
automation/include/subtitle_studio/
  core/         env shim, JSON, process, fs/paths, config, errors, log, hash
  providers/    discovery, JSON-RPC, codex, claude, antigravity, opencode, registry, models
  translation/  protector, prompt, validator, batching, glossary, memory, checks, engine
  review/       session, drafts, apply (the only document write path)
  transcription/ffmpeg, whisper, models, segmenter, generator
  ui/           pure layouts + review/settings dialog drivers
  storage/      settings, JSON store, model cache
  app.lua       macro orchestration
tests/          framework, runner, specs, mock CLIs and JSON fixtures
installers/     macOS install/uninstall
```

Provider calls are made by a generated POSIX driver script with file-backed
stdin/stdout/stderr, so exit codes, timeouts and cancellation work without
sockets, threads or FFI. Subtitle text is passed through stdin, a file, or a
single quoted argv element; it is never interpolated into a shell command.

## Development

Run the full suite (no Aegisub, no network, no credentials needed):

```sh
luajit tests/run.lua
```

Run one area (substring match on the test name):

```sh
luajit tests/run.lua review
luajit tests/run.lua transcription
```

The suite sandboxes all plugin data into a throwaway directory, and every
provider/whisper/ffmpeg interaction is a local mock under
`tests/fixtures/bin/`. CI (`.github/workflows/ci.yml`) compiles every module,
runs the suite, lints the shell scripts, checks packaging, and performs a
sandboxed installer round trip. A clean `ubuntu:24.04` with apt's `luajit`
(same 332 tests, no LuaFileSystem) also passes. CI's runner build differs
again: its `os.execute` returns `true, "exit", 0` rather than a wait status,
which is why a dedicated spec reproduces both conditions on any host — a
`status == 0` check used to make every directory look missing there.

## License

MIT. See [LICENSE](LICENSE).
