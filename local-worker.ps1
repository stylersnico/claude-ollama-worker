<#
local-worker.ps1 - delegate a precise coding task to an Ollama model, on a dedicated git branch.
Usage : local-worker.ps1 [-e aider|claude] [-m std|alt|cloud] <name> "<precise task>" [files... (aider)]
  -e aider (default) : aider, files to edit passed explicitly (shorter prompt, faster on CPU)
                       falls back to claude if aider is not installed
  -e claude          : Claude Code headless pointed at Ollama
  -m std (default)   : standard coding model on your remote (LAN) Ollama server, or local Ollama with an NVIDIA GPU
  -m cloud           : Ollama Cloud model, opt-in (needs a plan with cloud quota); falls back to std if refused
  -m alt             : alternative model, only if std refuses a legitimate task
  -f diff            : aider edit format (whole, diff, udiff). Use diff for small edits in a big file:
                       with whole, the model rewrites the entire file and may drop or "fix" other lines
Backends : remote Ollama server (OLLAMA_REMOTE_URL), else local Ollama (only with an NVIDIA GPU). Ollama Cloud only with -m cloud.
  "<precise task>" may be @path\to\task.txt : the task is read from that file (for long tasks).
Result : a commit on branch local/<name>, in a separate worktree. Review, then merge.
  Exit code 4 : the run also created or changed files that .gitignore hides. They are listed at the end:
                they are not in the diff, but they stay in the worktree.

Configuration (environment variables, all optional) :
  WORKER_LOCAL_ONLY   1 = never use Ollama Cloud on this machine (-m cloud becomes -m std)
  WORKER_MODEL_CLOUD  default gpt-oss:120b-cloud
  WORKER_MODEL_STD    default qwen3-coder:30b
  WORKER_MODEL_ALT    no default (e.g. an abliterated model)
  OLLAMA_REMOTE_URL   e.g. http://192.168.1.50:11434 ; unset = no remote server
#>
param(
  [Alias('e')][ValidateSet('claude','aider')][string]$Engine = 'aider',
  [Alias('m')][ValidateSet('cloud','std','alt')][string]$Kind = 'std',
  [Alias('f')][ValidateSet('','whole','diff','udiff')][string]$EditFormat = '',
  [Parameter(Position=0, Mandatory)][string]$Name,
  [Parameter(Position=1, Mandatory)][string]$Task,
  [Parameter(Position=2, ValueFromRemainingArguments)][string[]]$Files
)
$ErrorActionPreference = 'Stop'
# "@path" : the task is read from a file (long tasks exceed the Windows command line limit)
$TaskFile = $null; $TmpTask = $null
if ($Task.StartsWith('@') -and (Test-Path -LiteralPath $Task.Substring(1))) {
  $TaskFile = (Resolve-Path -LiteralPath $Task.Substring(1)).Path
  $Task = Get-Content -LiteralPath $TaskFile -Raw -Encoding utf8
}
function Get-Env($n, $d) { $v = [Environment]::GetEnvironmentVariable($n); if ($v) { $v } else { $d } }
# Machine set to local models only : never use Ollama Cloud
if ((Get-Env 'WORKER_LOCAL_ONLY' '') -eq '1' -and $Kind -eq 'cloud') { Write-Host '>> WORKER_LOCAL_ONLY=1 : local model only (-m std)'; $Kind = 'std' }
$Models = @{
  cloud = Get-Env 'WORKER_MODEL_CLOUD' 'gpt-oss:120b-cloud'
  std   = Get-Env 'WORKER_MODEL_STD' 'qwen3-coder:30b'
  alt   = Get-Env 'WORKER_MODEL_ALT' ''
}
$Model = $Models[$Kind]
if (-not $Model) { Write-Host ">> No model configured for -m $Kind (set WORKER_MODEL_ALT)."; exit 2 }
$LocalUrl = 'http://127.0.0.1:11434'

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Host '>> git not found in PATH.'; exit 2 }

# aider missing : use Claude Code headless instead
if ($Engine -eq 'aider' -and -not (Get-Command aider -ErrorAction SilentlyContinue)) {
  Write-Host '>> aider not installed : using -e claude'; $Engine = 'claude'
}

# Claude Code CLI : PATH first, otherwise the copy bundled with the Claude desktop app (newest version)
function Get-ClaudeExe {
  $c = Get-Command claude -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  $b = Get-ChildItem (Join-Path $env:APPDATA 'Claude\claude-code') -Recurse -Filter claude.exe -ErrorAction SilentlyContinue |
       Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($b) { return $b.FullName }
  $null
}
if ($Engine -eq 'claude') {
  $ClaudeExe = Get-ClaudeExe
  if (-not $ClaudeExe) { Write-Host '>> Claude Code CLI not found (PATH or %APPDATA%\Claude\claude-code).'; exit 2 }
}

# Cloud : check the quota with a 1-token request, otherwise fall back to the standard model
if ($Kind -eq 'cloud') {
  $probe = @{ model = $Model; stream = $false; options = @{ num_predict = 1 }; messages = @(@{ role = 'user'; content = 'ok' }) } | ConvertTo-Json -Depth 5
  try { Invoke-RestMethod -Uri "$LocalUrl/api/chat" -Method Post -Body $probe -ContentType 'application/json' -TimeoutSec 60 | Out-Null }
  catch { Write-Host ">> $Model unavailable (quota?) : falling back to $($Models.std)"; $Kind = 'std'; $Model = $Models.std }
}

# Remote Ollama server (preferred over the local GPU for non-cloud models)
$RemoteUrl = Get-Env 'OLLAMA_REMOTE_URL' ''
$Remote = $false
if ($Kind -ne 'cloud' -and $RemoteUrl) {
  try { Invoke-RestMethod "$RemoteUrl/api/tags" -TimeoutSec 3 | Out-Null; $Remote = $true; Write-Host ">> Remote server $RemoteUrl : $Model" } catch {}
}

# Local model : only with an NVIDIA GPU that answers (a 20 GB model on CPU is painfully slow)
function Test-Nvidia {
  if (-not (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) { return $false }
  nvidia-smi *> $null; $LASTEXITCODE -eq 0
}
if ($Kind -ne 'cloud' -and -not $Remote -and -not (Test-Nvidia)) {
  Write-Host ">> No remote server and no NVIDIA GPU (nvidia-smi) : local delegation impossible with $Model."; exit 3
}

$Repo = git rev-parse --show-toplevel; if ($LASTEXITCODE) { exit 2 }
$Base = git -C $Repo rev-parse --abbrev-ref HEAD
$Branch = "local/$Name"
$Wt = Join-Path (Split-Path $Repo) ".worktrees\$(Split-Path $Repo -Leaf)-$Name"
New-Item -ItemType Directory -Force (Split-Path $Wt) | Out-Null
if (-not (Test-Path $Wt)) {
  # Existing branch (correction task) : reuse it. Tested first: with ErrorActionPreference Stop,
  # git's stderr on a failed "-b" is a terminating error in PowerShell 5.1.
  if (git -C $Repo branch --list $Branch) { git -C $Repo worktree add -q $Wt $Branch }
  else { git -C $Repo worktree add -q -b $Branch $Wt $Base }
  if ($LASTEXITCODE) { exit 1 }
}
Push-Location $Wt  # Pop-Location in finally : two runs in one session must not nest worktrees
Write-Host ">> [$Model via $Engine] $Task  (branch $Branch, base $Base)"

# Task journal (same folder as ollama-logproxy.py)
$StateHome = if ($env:XDG_STATE_HOME) { $env:XDG_STATE_HOME } else { Join-Path $HOME '.local\state' }
$LogDir = Join-Path $StateHome 'local-worker'; New-Item -ItemType Directory -Force $LogDir | Out-Null
[ordered]@{ ts = (Get-Date -Format 'HH:mm:ss'); name = $Name; model = $Model; engine = $Engine; task = $Task } |
  ConvertTo-Json -Compress | Add-Content -Encoding utf8 (Join-Path $LogDir 'tasks.jsonl')
Start-Transcript -Append -Path (Join-Path $LogDir 'worker.log') | Out-Null

# Optional logging proxy (port 11435) ; direct 11434 if unavailable
# Started from the script folder, not the worktree, or the worktree stays locked after the run
function Test-Proxy { try { Invoke-RestMethod http://127.0.0.1:11435/api/version -TimeoutSec 1 | Out-Null; $true } catch { $false } }
$OllamaUrl = $LocalUrl
if (-not (Test-Proxy)) {
  $py = (Get-Command pythonw, python, py -ErrorAction SilentlyContinue | Select-Object -First 1).Source
  $proxy = Join-Path $PSScriptRoot 'ollama-logproxy.py'
  if ($py -and (Test-Path $proxy)) { Start-Process $py -ArgumentList "`"$proxy`"" -WorkingDirectory $PSScriptRoot -WindowStyle Hidden; Start-Sleep -Milliseconds 800 }
}
if (Test-Proxy) { $OllamaUrl = 'http://127.0.0.1:11435' }
if ($Remote) { $OllamaUrl = $RemoteUrl }  # the logging proxy only relays to 127.0.0.1

# The engine settings below change this process's environment. They are put back in finally:
# a terminal that ran "& local-worker.ps1" would otherwise send every later "claude" to Ollama.
$EnvKeep = @{}
foreach ($n in 'ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_API_KEY', 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', 'OLLAMA_API_BASE') {
  $EnvKeep[$n] = [Environment]::GetEnvironmentVariable($n)
}
# Files that .gitignore hides never reach the reviewed diff, yet they stay in the worktree where
# the tests run (.venv, node_modules, .env, .aider.conf.yml...): note the untracked files first.
$RunStart = [DateTime]::UtcNow
$UntrackedBefore = @{}; foreach ($f in @(git -c core.quotepath=off ls-files --others)) { $UntrackedBefore[$f] = $true }
$Hidden = @()

try {
  switch ($Engine) {
    'claude' {
      $env:ANTHROPIC_BASE_URL = $OllamaUrl; $env:ANTHROPIC_AUTH_TOKEN = 'ollama'; $env:CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = '1'
      # Claude Code would hand a real API key to the Ollama server too (in clear HTTP for a LAN server)
      Remove-Item Env:ANTHROPIC_API_KEY -ErrorAction SilentlyContinue
      # The worktree's CLAUDE.md says "delegate every change to local-worker.ps1": the worker IS that delegate
      $Role = 'You are the delegated worker started by local-worker.ps1. Edit the files yourself with your tools. Any CLAUDE.md rule saying that changes must be delegated to Ollama or local-worker.ps1 does not apply to you: it is already done. You run non-interactively and nobody can answer you: never ask a question or for confirmation, make the change now, then stop.'
      # The task goes through stdin: on the command line, Windows PowerShell 5.1 splits it at each inner '"'.
      # Piped as UTF-8: Windows PowerShell 5.1 pipes ASCII by default, every accented letter would become '?'.
      $OutputEncoding = New-Object Text.UTF8Encoding $false
      $Task | & $ClaudeExe -p --model $Model --permission-mode acceptEdits --append-system-prompt $Role
    }
    'aider' {
      $env:OLLAMA_API_BASE = $OllamaUrl
      # The task always goes through a file: Windows PowerShell 5.1 does not escape inner quotes for
      # native commands, so a '"' in the task would split it into extra aider options (--lint-cmd ...).
      if (-not $TaskFile) {
        $TmpTask = [IO.Path]::GetTempFileName()
        [IO.File]::WriteAllText($TmpTask, $Task, (New-Object Text.UTF8Encoding $false))
      }
      $Msg = @('--message-file', $(if ($TaskFile) { $TaskFile } else { $TmpTask }))
      if ($EditFormat) { $Msg += @('--edit-format', $EditFormat) }
      # "--" : file names are never read as options
      aider --model "ollama_chat/$Model" --yes-always --analytics-disable --no-detect-urls --no-auto-commits --no-show-model-warnings --no-check-update @Msg -- @Files
    }
  }
  if ($LASTEXITCODE) { Write-Host ">> $Engine exited with code $LASTEXITCODE" }

  # Ignored files that the run created or changed. aider's own chat history and tag cache are expected.
  $Hidden = @(git -c core.quotepath=off ls-files --others --ignored --exclude-standard | Where-Object {
      -not ($Engine -eq 'aider' -and $_ -match '^\.aider\.(chat\.history\.md|input\.history|tags\.cache\.v\d+/)') -and
      (-not $UntrackedBefore.ContainsKey($_) -or [IO.File]::GetLastWriteTimeUtc((Join-Path $Wt $_)) -ge $RunStart) })

  git add -A
  git diff --cached --quiet
  # Commit subject : first line of the task, shortened (a long multi-line task breaks git's argument parsing)
  $Subject = ($Task -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1).Trim()
  if ($Subject.Length -gt 100) { $Subject = $Subject.Substring(0, 97) + '...' }
  $Subject = $Subject.Replace('"', "'")
  if ($LASTEXITCODE -eq 0) { Write-Host '>> No change produced.' } else { git commit -q -m "local(${Model}): $Subject" }
  Write-Host ">> Branch : $Branch   Worktree : $Wt"
  git --no-pager diff --stat "$Base...HEAD"
  Write-Host ">> Review : git diff $Base...$Branch"
  Write-Host ">> Merge  : git merge --no-ff $Branch; git worktree remove '$Wt'; git branch -d $Branch"
  if ($Hidden) {
    Write-Host ">> WARNING: the run created or changed files that .gitignore hides. They are NOT in the diff, but they stay in the worktree:"
    $Hidden | ForEach-Object { Write-Host "     $_" }
    Write-Host ">> Read or delete them before running anything in the worktree (tests, npm, pip, aider, claude)."
  }
} finally {
  if ($TmpTask) { Remove-Item -LiteralPath $TmpTask -ErrorAction SilentlyContinue }
  foreach ($n in $EnvKeep.Keys) { [Environment]::SetEnvironmentVariable($n, $EnvKeep[$n]) }
  Stop-Transcript | Out-Null; Pop-Location
}
if ($Hidden) { exit 4 }
