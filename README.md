# grok-review-harness

A Windows PowerShell wrapper that runs xAI's Grok CLI as a contained, read-only, "blind" second reviewer
for code, plans and specs.

Unofficial. Not affiliated with or endorsed by xAI.

The Grok CLI's `--sandbox` option works on Linux and macOS only; on Windows it prints a warning and runs
unenforced. A review run there can read whatever the user can read and inherits the user's project rules,
hooks, plugins and memory. This wrapper starts the CLI so a review on Windows is pointed at a filtered copy of the
evidence, gets read-only tools and no commands, starts from a fake home that must show zero project rules, hooks,
MCP servers, plugins and permission sources, is not given reviewer metadata or other reviewers' reports, and
leaves a receipt of what went into the packet. It narrows what the CLI sees; it is not a filesystem sandbox.

## Usage

Copy `config.example.json` to `config.json` beside the script and set your roots. A missing or invalid config
fails closed before anything is written.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\grok-review.ps1 `
  -Brief C:\work\reviews\brief.md -Artifacts C:\work\project\src\app.js `
  -Pair codex -Category code -Reason "Independent correctness review" `
  -Out C:\work\reviews\review-app.json

powershell -NoProfile -ExecutionPolicy Bypass -File .\grok-review.ps1 -Status
```

Required: `-Brief`, `-Out`, `-Pair` (`claude`, `codex`, `none`), `-Category` (`code`, `plan`, `spec`,
`factcheck`, `options`, `direction`, `other`) and `-Reason`; pair, category and reason go to the receipt and
ledger, never into the packet. `-Status` prints the state, version, config path, roots, ledger path and whether
the CLI exists. Other switches: `-ContextFiles`, `-Web`, `-Model`, `-Effort`, `-TimeoutSec`, `-MaxPacketKB`,
`-RunRoot` (run storage; default `%LOCALAPPDATA%\grok-trial\runs`), `-RepoRoot`, `-DiffBase`, `-PacketOnly`,
`-NoGitContext`, `-AllowSecretHit`, `-AllowAbsolutePaths`, `-RetryOf`. The brief itself is checked for
absolute paths; refer to files by their packet paths (`files/src/app.js`).

## How it works

- **Approved roots only.** Artifacts must sit under one root listed in `config.json`; supporting context may
  also come from a separate context-only root. Denied roots (key folders, the CLI's own home) override approval.
  Files are copied into a per-run packet; the CLI is pointed at the packet, never at the project.
- **Secret tripwire.** Before launch the whole packet is scanned for four patterns (private-key blocks, AWS
  access keys, common provider tokens, credential assignments). Any hit stops the run and is reported as
  `packetPath:line:pattern`, never the value. `-AllowSecretHit packetPath:line:pattern` clears a false alarm;
  there is no blanket override. Sensitive filenames (`.env`, `*.pem`, `id_rsa`, names containing `secret` or
  `credential`, ...) and build/dependency folders are never copied, even when named explicitly.
- **Path hardening.** Every input path must be a canonical absolute local path. Relative and drive-relative
  paths, UNC and device forms (`\\server\share`, `\\?\`, `\\.\`), dot segments, trailing dots or spaces and
  alternate data streams are refused. 8.3 short-name aliases and `subst` drives are caught by comparing
  against the final path from `GetFinalPathNameByHandle`; storage paths (`-RunRoot`, ledger, standalone roots
  and context under them) adopt the final path instead. Reparse points are never traversed, copied or deleted
  through (checked before use; a path swapped afterwards is not caught).
- **Fake home and a tool allow-list.** `USERPROFILE` and `HOME` point at an empty per-run folder; `GROK_HOME`
  is the real `~\.grok`, so the existing login works. `XAI_API_KEY` and `GROK_DEPLOYMENT_KEY` are cleared and a
  CLI config setting `api_key` or `env_key` stops the run. `GROK_MEMORY=0` is set (its effect alone is
  untested) and the run's CLI session and memory folders are deleted afterwards. The CLI gets an allow-list
  (`read_file`, `list_dir`, `grep`; web search/fetch only with `-Web`), plan mode and no subagents. A
  `grok inspect --json` preflight must report zero project rules, hooks, MCP servers, plugins and permission
  sources before the review starts.
- **Blind packets.** The packet's index carries no pair, category, reason, model, source paths or repo
  location. Project instruction files (`CLAUDE.md`, `.claude/CLAUDE.md`, `AGENTS.md`) are copied under
  neutral names so they are read as context, not auto-loaded; in those copies, lines that mention the
  wrapper itself (a fixed pattern in the script) are replaced by a redaction marker. Configurable blind
  exclusions (name patterns, for example other reviewers' reports and receipts) keep matching files out of
  the packet and the git evidence, and the index records only their count. A file named explicitly in
  `-Artifacts` or `-ContextFiles` overrides the blind exclusions and is marked so in the receipt.
- **Packet hash.** `packetSha256` is a SHA-256 over the listed payload files' packet paths and hashes, in
  ordinal order: a build-time fingerprint of the payload. The index itself is not hashed (it holds a
  timestamp, among other fields). Two builds from unchanged inputs give the same value, so a `-PacketOnly`
  build for a second reviewer and the Grok run can be compared; it does not show what a reviewer opened.
- **Bounded git context.** Status, diff-stat, diff and log are generated by the wrapper, scoped to the
  artifacts' paths (uncommitted changes outside them are not included), filtered by the same exclusion rules
  and capped at 200 KB each with an explicit truncation marker. `-NoGitContext` skips them.
- **Run ledger and receipts.** Each attempt past the config, `-Status` and dormancy gates appends a JSON line
  to a ledger (named mutex; local fallback file beside the script; if both fail, a warning, exit unchanged).
  A run that passes input validation reserves its output and writes a receipt (`<Out>.manifest.json`); if it
  then fails it writes `<Out>.FAILED.txt`, never a file where a review is expected.
- **Dormant switch.** `state: dormant` makes every invocation except `-Status` exit 3 without writing anything.
- **Timeouts.** At the time limit (`timeoutSec`, capped by `timeoutSecMax`) the review is ended with
  `taskkill /T /F` on its process tree. `-RetryOf <runId>` records an earlier attempt in the receipt and
  ledger; the wrapper does not limit retries.

Order of checks: config, `-Status`, dormancy, input validation and output reservation all run before
anything is copied. Then run folders in `RunRoot` older than 24 hours whose names match the wrapper's run-ID
pattern are removed. Afterwards the run folder (except a `-PacketOnly` packet) and the CLI's per-run session
data are deleted; after a completed review, a cleanup failure is only a warning, so files can remain.

## Limits

- **Not a filesystem sandbox.** The wrapper controls what goes into the packet and which tools the CLI may
  use. It cannot stop the CLI's `read_file` from opening a guessed absolute path elsewhere on the machine.
- **The evidence leaves the machine.** A review sends the packet to xAI's service through the CLI; `-Web`
  also lets the model search and fetch web pages. The packet header tells the reviewer to rely on the packet
  only; that is an instruction, not enforcement.
- **The secret scan is a tripwire, not secret detection.** Four regular expressions catch common shapes; a
  secret in any other format passes. An exemption is identified by packet path, line and pattern only, so
  one exemption covers every match of that pattern on that line, including a different value there in a
  later run. Keep real secrets out of approved roots.
- **Blindness is about metadata, not content.** The source, the brief and commit subjects can still identify
  an author. Commit subjects in `git log` are not filtered; use `-NoGitContext` when they could reveal prior
  review information. A changed `CLAUDE.md` or `AGENTS.md` inside the artifacts' scope appears in the git diff
  as-is, without the redaction applied to its renamed copy.
- **Omissions within the requested evidence are shown to the reviewer.** The packet's `_manifest.json` names
  only omissions inside the named artifacts and context (blind exclusions only as a count); the full list stays
  in the operator receipt (`<Out>.manifest.json`). A named file covers only itself; a named folder covers what
  is inside it. Git status, stat and diff rows are held to the same scope.
- **A blind file that also has a sensitive name is listed by name.** The sensitive (or reparse-point) reason
  wins over the blind one, so inside a requested folder such a file appears in the index instead of the count.
- **Scope matching ignores case.** In a case-sensitive Windows folder, requesting `src` also covers `SRC`.
- **`blindOmitted` counts the whole run.** It is every blind record in the receipt, not only those in the
  requested evidence, so an unrelated blind file changes it, and one path can count twice (inventory and git).
- **Inputs taken as found.** Directories are copied without consulting `.gitignore`, so an earlier review inside
  a selected folder is copied unless it matches a blind exclusion. The brief need not be under an approved root
  (only outside denied ones) and is not filtered by name. `-MaxPacketKB` is checked after the packet is built.
- **Test config variable.** If `GROK_REVIEW_TEST_CONFIG` is set, the script loads that file instead of the
  sibling `config.json` (roots and `grokExe` included), prints `WARNING: test config in use`, and records
  `configIsDefault: false`. It exists for the test suite; keep it unset in normal use.
- **Windows PowerShell 5.1 only.** It compiles a small C# helper with `Add-Type` for final-path checks.
- **CLI version drift.** Isolation was observed with Grok CLI 1.0.70, which updates itself on launch by
  default; each run records the version `inspect` reports. The preflight fails closed if `inspect` fails, is
  not JSON, or lacks one of its five checked fields or finds it non-empty. Other fields, the version included,
  are not checked, and new CLI behavior is not otherwise guaranteed.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\run-acceptance.ps1
```

Offline; it never calls the real CLI. It compiles a stub CLI (`tests/stub-grok/Stub.cs`) with the .NET
Framework C# compiler and builds fixture repositories, junctions and configs under `tests/`. Most cases run a
copy of the wrapper whose CLI-home line points at a fixture folder; fault cases (cleanup, write and reservation
failures, traversal markers) run copies with a line replaced, and a few load single functions. It covers path
refusals, reparse handling, blind filtering, git scoping, secret stops, preflight leaks, timeouts, cleanup
faults, ledger concurrency and the dormant switch. Checks needing an 8.3 short name or a free `subst` drive
letter report `SKIP` in their result line when the machine has none. Outputs land in ignored folders.

## License

MIT. See `LICENSE`.
