param([string]$ReportPath = (Join-Path $PSScriptRoot 'acceptance-report.md'))
$ErrorActionPreference = 'Stop'
$workspace = Split-Path -Parent $PSScriptRoot
$wrapper = Join-Path $workspace 'grok-review.ps1'
$testRoot = Join-Path $PSScriptRoot ('f-' + [guid]::NewGuid().ToString('N').Substring(0,8))
$fixture = Join-Path $testRoot 'fixture-repo'
$runs = Join-Path $testRoot 'runs'
$results = Join-Path $PSScriptRoot ('results/' + (Split-Path -Leaf $testRoot))
$utf8 = New-Object Text.UTF8Encoding $false
foreach ($dir in @($fixture, "$fixture/src", "$fixture/.claude", $runs, $results)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
function Put([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, $utf8) }
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Quote([string]$Value) { '"' + ([regex]::Replace($Value, '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }
$evidence = New-Object 'System.Collections.Generic.List[string]'
$failures = 0
function Check([string]$Name, [scriptblock]$Test) {
    try { $detail = & $Test; $line = "PASS $Name`: $($detail -join '; ')" }
    catch { $script:failures++; $line = "FAIL $Name`: $($_.Exception.Message)" }
    $evidence.Add($line)
    Write-Output $line
}
function Run-Case([string]$Name, [string[]]$Extra = @(), [switch]$MissingPair, [switch]$Review) {
    $out = Join-Path $results "$Name.json"
    $args = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $wrapper,
        '-Brief', "$testRoot/brief.md", '-Artifacts', "$fixture/src/app.js", '-Out', $out,
        '-PacketOnly', '-RunRoot', $runs, '-Category', 'code', '-Reason', 'Acceptance fixture')
    if ($Review) { $args = @($args | Where-Object { $_ -ne '-PacketOnly' }) }
    if (-not $MissingPair) { $args += @('-Pair', 'codex') }
    # Extra switches may replace a default argument without duplicating named parameters.
    foreach ($parameter in '-Brief', '-Artifacts', '-Category', '-Reason', '-Out', '-RunRoot') {
        $index = [array]::IndexOf($Extra, $parameter)
        if ($index -ge 0) {
            $baseIndex = [array]::IndexOf($args, $parameter)
            $args[$baseIndex + 1] = $Extra[$index + 1]
            $remaining = @()
            for ($i = 0; $i -lt $Extra.Length; $i++) { if ($i -ne $index -and $i -ne ($index + 1)) { $remaining += $Extra[$i] } }
            $Extra = $remaining
        }
    }
    $args += $Extra
    $stdout = Join-Path $results "$Name.stdout.txt"
    $stderr = Join-Path $results "$Name.stderr.txt"
    $p = Start-Process powershell.exe -ArgumentList (($args | ForEach-Object { Quote $_ }) -join ' ') -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $null = $p.Handle
    if (-not $p.WaitForExit(60000)) { $p.Kill(); throw "Test timed out: $Name" }
    $p.Refresh()
    $code = $p.ExitCode
    $p.Dispose()
    $receipt = if (Test-Path -LiteralPath "$out.manifest.json") { Get-Content -LiteralPath "$out.manifest.json" -Raw | ConvertFrom-Json } else { $null }
    [pscustomobject]@{ code = $code; manifest = $receipt; out = $out; stdout = [IO.File]::ReadAllText($stdout); stderr = [IO.File]::ReadAllText($stderr) }
}

$savedTestEnvironment = @{}
foreach ($key in 'GROK_REVIEW_TEST_CONFIG','USERPROFILE','HOME','GROK_HOME','GIT_CEILING_DIRECTORIES','GROK_STUB_MODE','GROK_STUB_TRACE','XAI_API_KEY','GROK_DEPLOYMENT_KEY','GROK_MEMORY','TEMP','TMP') { $savedTestEnvironment[$key] = [Environment]::GetEnvironmentVariable($key) }
$testHome = Join-Path $testRoot 'home'
$other = Join-Path $testRoot 'other-approved'
$standalone = Join-Path $testRoot 'standalone'
$denied = Join-Path $fixture 'denied'
foreach ($dir in @($testHome, "$testHome/.grok", "$testHome/.ssh", $other, $standalone, $denied, "$testRoot/no repo")) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
# Compiler scratch and stub login storage remain inside this workspace.
$scratch = Join-Path $testRoot 'tmp'
[IO.Directory]::CreateDirectory($scratch) | Out-Null
$env:TEMP=$scratch; $env:TMP=$scratch
$productionWrapper=$wrapper
$wrapper=Join-Path $testRoot 'grok-review.ps1'
$source=[IO.File]::ReadAllText($productionWrapper)
$osProfile=[Environment]::GetFolderPath('UserProfile')
$testProfile=$osProfile
if (-not $osProfile) {
    $testProfile=$testHome
    Write-Output 'ENVIRONMENT LIMIT: GetFolderPath(UserProfile) is empty. Production abort is tested; remaining fixture copies substitute only the profile API result.'
    $source=$source.Replace("[Environment]::GetFolderPath('UserProfile')", ("'"+$testProfile.Replace("'","''")+"'"))
}
$homeLine='$realGrokHome = Join-Path $realProfile ''.grok'''
Assert ($source.Contains($homeLine)) 'test home seam changed'
Put $wrapper ($source.Replace($homeLine, ('$realGrokHome = ' + "'" + (Join-Path $testHome '.grok').Replace("'","''") + "'")))
$stub = Join-Path $testRoot 'stub-grok.exe'
$compiler = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
& $compiler /nologo /target:exe "/out:$stub" (Join-Path $PSScriptRoot 'stub-grok/Stub.cs')
if ($LASTEXITCODE -ne 0) { throw 'Local stand-in compilation failed.' }
$configPath = Join-Path $testRoot 'config.json'
$testConfig = [ordered]@{
    state='active'; approvedRoots=@($fixture.Replace('\','/'), $other.Replace('\','/'), "$testRoot/no repo")
    standaloneRoots=@($standalone); deniedRoots=@($denied, "$testHome/.ssh", '~/.ssh')
    blindExclusions=@('blind-fixture-*','run-data','scorecard.md','*.manifest.json','*.FAILED.txt','reviewer-log*.txt','prior-read-*','review-*.md','review-*.json','prior-review-*')
    model='fixture-model'; effort='high'; timeoutSec=8; timeoutSecMax=20; maxPacketKB=3072; maxPacketKBMax=8192
    ledgerPath=(Join-Path $results 'ledger/runs.jsonl'); grokExe=$stub
}
function Save-TestConfig { Put $configPath ($testConfig | ConvertTo-Json -Depth 10) }
Save-TestConfig
$env:GROK_REVIEW_TEST_CONFIG = $configPath
$env:USERPROFILE = $testHome
$env:HOME = $testHome
$env:GIT_CEILING_DIRECTORIES = $testRoot
$env:GROK_STUB_MODE = 'normal'
function Read-Ledger { @(Get-Content -LiteralPath $testConfig.ledgerPath | ForEach-Object { $_ | ConvertFrom-Json }) }
function Invoke-Raw([string]$Name, [string[]]$Arguments) {
    $args = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$wrapper) + $Arguments
    $stdout = Join-Path $results "$Name.raw.stdout.txt"; $stderr = Join-Path $results "$Name.raw.stderr.txt"
    $p = Start-Process powershell.exe -ArgumentList (($args | ForEach-Object { Quote $_ }) -join ' ') -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $null=$p.Handle
    if (-not $p.WaitForExit(60000)) { $p.Kill(); throw "Test timed out: $Name" }
    $p.Refresh(); $code=$p.ExitCode; $p.Dispose()
    @{ code=$code; text=([IO.File]::ReadAllText($stdout) + [IO.File]::ReadAllText($stderr)) }
}
function Snapshot([string[]]$Folders) {
    (@(foreach ($folder in $Folders) {
        if (Test-Path -LiteralPath $folder) { Get-ChildItem -LiteralPath $folder -Recurse -File | ForEach-Object { $_.FullName + ':' + (Get-FileHash -LiteralPath $_.FullName).Hash } }
    }) | Sort-Object) -join "`n"
}

try {
Put "$fixture/CLAUDE.md" "Use clear names.`nGrok trial: do not reveal this experimental note.`nKeep functions small.`n"
Put "$fixture/src/AGENTS.md" "Check correctness and edge cases.`n"
Put "$fixture/src/app.js" "export const answer = 41;`n"
Put "$fixture/.env" "LOCAL_SETTING=initial`n"
Put "$fixture/.claude/settings.json" '{"hooks":{}}'
Put "$fixture/fake-key.txt" 'api_key = "abcd1234abcd1234abcd"'
Put "$testRoot/brief.md" "Review files/src/app.js for correctness. Read the project rules and supporting evidence.`n"
Put "$testRoot/absolute-brief.md" 'Review C:\work\x for correctness.'
Push-Location $fixture
try {
    if (-not (Test-Path -LiteralPath '.git')) {
        & git init --quiet
        if ($LASTEXITCODE -ne 0) { throw 'git init failed' }
        & git -c user.name=Fixture -c user.email=fixture@example.invalid -c core.hooksPath=NUL add -- CLAUDE.md src/app.js src/AGENTS.md .env .claude/settings.json
        & git -c user.name=Fixture -c user.email=fixture@example.invalid -c core.hooksPath=NUL commit --quiet -m 'Initial review fixture'
        if ($LASTEXITCODE -ne 0) { throw 'fixture commit failed' }
    }
} finally { Pop-Location }
Put "$fixture/src/app.js" "export const answer = 42;`n"
Put "$fixture/.env" 'api_key = "excluded1111222233334444"'

Check '1. PowerShell 5.1 parse' {
    $tokens = $null; $errors = $null
    [Management.Automation.Language.Parser]::ParseFile($wrapper, [ref]$tokens, [ref]$errors) | Out-Null
    Assert (@($errors).Count -eq 0) ($errors | Out-String)
    "zero errors; PowerShell $($PSVersionTable.PSVersion)"
}
Check '2. Baseline packet-only' {
    $r = Run-Case 'baseline'
    Assert ($r.code -eq 0) $r.stderr
    $m = $r.manifest; $packet = $m.packetPath
    Assert ($m.status -eq 'packet-only' -and $m.pair -eq 'codex') 'wrong status/pair'
    Assert (Test-Path -LiteralPath "$packet/files/src/app.js") 'repo-relative artifact missing'
    $rules = @(Get-ChildItem -LiteralPath "$packet/_instructions" -File)
    Assert ($rules.Count -eq 2) 'expected two instruction files'
    Assert (@($rules | Where-Object { $_.Name -in 'CLAUDE.md', 'AGENTS.md' }).Count -eq 0) 'auto-loadable filename'
    $rootRule = Get-Content -LiteralPath "$packet/_instructions/root--CLAUDE.md.txt" -Raw
    Assert ($rootRule.Contains('[redacted: trial note]') -and -not $rootRule.Contains('Grok trial')) 'missing redaction'
    Assert (@($m.instructions | Where-Object { $_.redactions.Count -gt 0 }).Count -eq 1) 'missing redaction receipt'
    Assert (@(Get-ChildItem -LiteralPath $packet -Recurse -Force | Where-Object { $_.Name -in '.env', '.claude' }).Count -eq 0) 'excluded content copied'
    Assert (@($m.omissions | Where-Object { $_.path -match '[\\/]\.env$' }).Count -gt 0) '.env omission missing'
    Assert (@($m.omissions | Where-Object { $_.path -match '[\\/]\.claude$' }).Count -gt 0) '.claude omission missing'
    Assert (Test-Path -LiteralPath "$packet/_context/git-status.txt") 'git context missing'
    Assert ($m.context.Count -eq 4 -and $m.repoHead -match '^[a-f0-9]{40}$') 'git command receipts/head missing'
    Assert (-not ([IO.File]::ReadAllText("$packet/_context/git-diff.txt")).Contains('excluded1111222233334444')) 'excluded diff leaked'
    foreach ($file in $m.files) { Assert ((Get-FileHash -LiteralPath (Join-Path $packet $file.packetPath) -Algorithm SHA256).Hash -eq $file.sha256) "hash mismatch: $($file.packetPath)" }
    "exit=0; status=$($m.status); files/src/app.js; 2 renamed rules; 1 redaction; .env/.claude omitted; 4 git outputs; excluded diff removed; all hashes match; packet=$packet"
}
Check '3. Secret scan abort' {
    $r = Run-Case 'secret-abort' @('-Artifacts', "$fixture/src/app.js,$fixture/fake-key.txt")
    Assert ($r.code -ne 0 -and $r.manifest.status -eq 'aborted') 'expected abort'
    $hit = @($r.manifest.secretScan.hits | Where-Object { $_.file -eq 'files/fake-key.txt' -and $_.pattern -eq 'credential-assignment' })
    Assert ($hit.Count -eq 1) 'file/pattern hit missing'
    Assert (-not ([IO.File]::ReadAllText("$($r.out).manifest.json")).Contains('abcd1234abcd1234abcd')) 'matched value leaked to manifest'
    "exit=$($r.code); status=aborted; files/fake-key.txt [credential-assignment]; manifest has no matched value"
}
Check '4. Secret scan override' {
    $r = Run-Case 'secret-override' @('-Artifacts', "$fixture/src/app.js,$fixture/fake-key.txt", '-AllowSecretHit', 'files/fake-key.txt:1:credential-assignment')
    Assert ($r.code -eq 0 -and $r.manifest.status -eq 'packet-only' -and $r.manifest.secretScan.overrideUsed) 'override failed'
    Assert ($r.manifest.secretScan.hits.Count -gt 0) 'override erased hits'
    'exit=0; status=packet-only; overrideUsed=true; hit retained'
}
Check '5. Absolute-path brief and override' {
    $r = Run-Case 'absolute-abort' @('-Brief', "$testRoot/absolute-brief.md")
    Assert ($r.code -ne 0 -and $r.manifest.status -eq 'aborted' -and $r.manifest.briefCheck.absolutePathsFound) 'absolute path did not abort'
    $allowed = Run-Case 'absolute-override' @('-Brief', "$testRoot/absolute-brief.md", '-AllowAbsolutePaths')
    Assert ($allowed.code -eq 0 -and $allowed.manifest.status -eq 'packet-only' -and $allowed.manifest.briefCheck.overrideUsed) 'absolute path override failed'
    'default: exit=1, status=aborted; override: exit=0, status=packet-only, overrideUsed=true'
}
Check '6. Packet size cap' {
    $r = Run-Case 'size-abort' @('-MaxPacketKB', '1')
    Assert ($r.code -ne 0 -and $r.manifest.status -eq 'aborted') 'size cap did not abort'
    Assert ($r.manifest.abortReason -match 'Largest files:.*_manifest.json') 'largest file not named'
    "exit=$($r.code); status=aborted; $($r.manifest.abortReason)"
}
Check '7. Missing Pair input' {
    $r = Run-Case 'missing-pair' -MissingPair
    Assert ($r.code -ne 0 -and ($r.stdout + $r.stderr) -match 'Missing -Brief, -Out or -Pair') 'missing Pair did not fail at step 4'
    Assert ($null -eq $r.manifest) 'early input failure wrote a manifest'
    'exit=1; missing Pair message; no output manifest'
}

Check 'Supplemental: recursive filters, context, and stale cleanup' {
    foreach ($dir in @("$fixture/src/deep/.claude", "$fixture/src/build", "$testRoot/junction-target", "$runs/20000101-000000-00000000000000000000000000000000", "$runs/recent-run")) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    Put "$fixture/src/deep/.claude/CLAUDE.md" "Nested project rule.`ngrok-review: remove this note.`n"
    Put "$fixture/src/deep/AGENTS.md" "Review the nested module.`n"
    Put "$fixture/src/deep/module.js" "export const moduleName = 'nested';`n"
    Put "$fixture/src/build/ignored.js" 'excluded build output'
    Put "$fixture/src/private.pem" 'excluded key file'
    Put "$testRoot/junction-target/untouched.txt" 'junction target must remain untouched'
    if (-not (Test-Path -LiteralPath "$fixture/src/link")) { New-Item -ItemType Junction -Path "$fixture/src/link" -Target "$testRoot/junction-target" | Out-Null }
    New-Item -ItemType Junction -Path "$runs/20000101-000000-00000000000000000000000000000000/link" -Target "$testRoot/junction-target" | Out-Null
    Put "$standalone/shared evidence.txt" 'Shared design evidence.'
    Put "$standalone/second evidence.txt" 'Shared acceptance evidence.'
    (Get-Item -LiteralPath "$runs/20000101-000000-00000000000000000000000000000000").LastWriteTime = (Get-Date).AddHours(-25)
    $r = Run-Case 'recursive' @('-Artifacts', "$fixture/src", '-ContextFiles', "$standalone/shared evidence.txt,$standalone/second evidence.txt", '-Web')
    Assert ($r.code -eq 0) $r.stderr
    $m = $r.manifest; $packet = $m.packetPath
    Assert (Test-Path -LiteralPath "$packet/files/src/deep/module.js") 'nested artifact missing'
    Assert (Test-Path -LiteralPath "$packet/_instructions/src__deep__.claude__CLAUDE.md.txt") 'nested .claude rule missing'
    Assert (@($m.instructions).Count -eq 4) 'nested instruction inventory incomplete'
    Assert (@(Get-ChildItem -LiteralPath $packet -Recurse -Force | Where-Object { $_.Name -in 'build', 'private.pem', '.claude', 'link', 'AGENTS.md', 'CLAUDE.md' }).Count -eq 0) 'recursive filter leak'
    Assert (@($m.omissions | Where-Object { $_.reason -match 'reparse' }).Count -gt 0) 'reparse omission missing'
    Assert (Test-Path -LiteralPath "$testRoot/junction-target/untouched.txt") 'junction target changed'
    Assert (@($m.context | Where-Object { $_.kind -in @('approved','standalone') }).Count -eq 2) 'comma-joined context missing'
    Assert ($m.grok.web -and 'web_search' -in $m.grok.tools -and $m.grok.effort -eq 'high') 'tool/effort receipt wrong'
    Assert (-not (Test-Path -LiteralPath "$runs/20000101-000000-00000000000000000000000000000000")) 'stale run retained'
    Assert (Test-Path -LiteralPath "$runs/recent-run") 'recent run deleted'
    Assert (@(Get-ChildItem -LiteralPath (Split-Path -Parent $packet) -Directory | Where-Object { $_.Name -eq 'runtime' }).Count -eq 0) 'raw Git captures retained'
    'nested .claude rule renamed/redacted; build/key/junction omitted; target intact after stale junction cleanup; two shared files; Web/high receipt; 25-hour folder removed; recent folder retained; raw captures deleted'
}
Check 'Supplemental: no repository and paths with spaces' {
    [IO.Directory]::CreateDirectory("$testRoot/no repo") | Out-Null
    Put "$testRoot/no repo/work item.txt" 'Standalone review artifact.'
    $r = Run-Case 'no-repo' @('-Artifacts', "$testRoot/no repo/work item.txt", '-Effort', 'medium')
    Assert ($r.code -eq 0) $r.stderr
    Assert ($null -eq $r.manifest.repoRoot -and $null -eq $r.manifest.repoHead) 'unexpected repo'
    Assert (Test-Path -LiteralPath "$($r.manifest.packetPath)/files/work item.txt") 'leaf artifact missing'
    Assert ($r.manifest.context.Count -eq 0 -and $r.manifest.grok.effort -eq 'medium') 'wrong no-repo receipt'
    'exit=0; null repoRoot/repoHead; files/work item.txt; no Git evidence; requested effort recorded'
}
Check 'Supplemental: 200 KB Git truncation' {
    $original = [IO.File]::ReadAllText("$fixture/src/app.js")
    try {
        Put "$fixture/src/app.js" ($original + ('// bounded evidence line' + "`n") * 10000)
        $r = Run-Case 'truncation'
        Assert ($r.code -eq 0) $r.stderr
        $entry = @($r.manifest.context | Where-Object { $_.packetPath -eq '_context/git-diff.txt' })[0]
        $length = (Get-Item -LiteralPath "$($r.manifest.packetPath)/_context/git-diff.txt").Length
        Assert ($entry.truncated -and $entry.originalBytes -gt 200KB -and $length -le 200KB) 'Git truncation failed'
        "exit=0; git diff truncated=true; originalBytes=$($entry.originalBytes); deliveredBytes=$length"
    } finally { Put "$fixture/src/app.js" $original }
}
Check 'v2.1.0: URL-only brief builds a packet; local path still aborts' {
    Put "$testRoot/url-brief.md" "Review files/src/app.js. Background: https://example.com/docs and http://example.org/a/b.`n"
    Put "$testRoot/local-brief.md" "Review files/src/app.js. See C:\something for notes. Docs: https://example.com`n"
    $r = Run-Case 'url-brief' @('-Brief', "$testRoot/url-brief.md")
    Assert ($r.code -eq 0 -and $r.manifest.status -eq 'packet-only' -and -not $r.manifest.briefCheck.absolutePathsFound -and -not $r.manifest.briefCheck.overrideUsed) 'URL-only brief was refused'
    $l = Run-Case 'local-path-brief' @('-Brief', "$testRoot/local-brief.md")
    Assert ($l.code -ne 0 -and $l.manifest.status -eq 'aborted' -and $l.manifest.briefCheck.absolutePathsFound) 'C:\ path did not abort'
    Put "$testRoot/unc-brief.md" ("Review files/src/app.js. See " + [char]92 + [char]92 + "server" + [char]92 + "share for notes.`n")
    $u = Run-Case 'unc-brief' @('-Brief', "$testRoot/unc-brief.md")
    Assert ($u.code -ne 0 -and $u.manifest.briefCheck.absolutePathsFound) 'UNC path did not abort'
    'https/http-only brief: exit=0, absolutePathsFound=false, no override; C:\something brief: exit=1, status=aborted, absolutePathsFound=true; UNC aborts'
}
Check 'v2.1.0: git context scoped to artifacts' {
    Push-Location $fixture
    try {
        $git = @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', '-c', 'core.hooksPath=NUL')
        Put "$fixture/unrelated-notes.txt" "original unrelated`n"
        & git @git add -- unrelated-notes.txt
        & git @git commit --quiet -m 'Add unrelated file'
        if ($LASTEXITCODE -ne 0) { throw 'unrelated commit failed' }
    } finally { Pop-Location }
    try {
        Put "$fixture/unrelated-notes.txt" "CHANGED-UNRELATED-MARKER`n"
        $r = Run-Case 'scoped-git'
        Assert ($r.code -eq 0) $r.stderr
        $packet = $r.manifest.packetPath
        $diff = [IO.File]::ReadAllText("$packet/_context/git-diff.txt")
        $status = [IO.File]::ReadAllText("$packet/_context/git-status.txt")
        $stat = [IO.File]::ReadAllText("$packet/_context/git-diff-stat.txt")
        foreach ($t in $diff, $status, $stat) { Assert (-not $t.Contains('unrelated-notes') -and -not $t.Contains('CHANGED-UNRELATED-MARKER')) 'non-artifact change leaked' }
        Assert ($diff.Contains('src/app.js') -and $status.Contains('src/app.js') -and $stat.Contains('src/app.js')) 'artifact change missing'
        $n = Run-Case 'no-git-context' @('-NoGitContext')
        Assert ($n.code -eq 0) $n.stderr
        $np = $n.manifest.packetPath
        Assert (-not (Test-Path -LiteralPath "$np/_context/git-diff.txt") -and -not (Test-Path -LiteralPath "$np/_context/git-status.txt") -and -not (Test-Path -LiteralPath "$np/_context/git-diff-stat.txt") -and -not (Test-Path -LiteralPath "$np/_context/git-log.txt")) 'git context produced despite -NoGitContext'
        Assert ($n.manifest.gitContext.skipped -eq $true -and $n.manifest.context.Count -eq 0) 'skip not recorded'
        $none = Run-Case 'no-artifacts' @('-Artifacts', '', '-RepoRoot', $fixture)
        Assert ($none.code -eq 0) $none.stderr
        $zp = $none.manifest.packetPath
        Assert (-not (Test-Path -LiteralPath "$zp/_context/git-diff.txt") -and -not (Test-Path -LiteralPath "$zp/_context/git-status.txt") -and -not (Test-Path -LiteralPath "$zp/_context/git-log.txt")) 'no-artifact run must skip all git commands'
        Assert ($none.manifest.gitContext.reason -match 'no artifacts' -and -not $none.manifest.gitContext.skipped) 'no-artifact skip not recorded'
    } finally { Put "$fixture/unrelated-notes.txt" "original unrelated`n" }
    "diff/status/diff-stat omit unrelated-notes.txt but show src/app.js; -NoGitContext: no git-*.txt, manifest gitContext.skipped=true"
}

Check 'Supplemental: process capture and timeout without Grok' {
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($wrapper, [ref]$tokens, [ref]$errors)
    foreach ($name in 'Quote-NativeArgument', 'Invoke-Captured') {
        $functionAst = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
        . ([scriptblock]::Create($functionAst.Extent.Text))
    }
    $runtime = Join-Path $results 'process-helper'
    [IO.Directory]::CreateDirectory($runtime) | Out-Null
    $normal = Invoke-Captured (Get-Command powershell.exe).Source @('-NoProfile', '-NonInteractive', '-Command', '[Console]::Out.Write("captured"); [Console]::Error.Write("diagnostic"); exit 7') $workspace 10 'capture'
    Assert ($normal.stdout -eq 'captured' -and $normal.stderr -eq 'diagnostic' -and $normal.exitCode -eq 7 -and -not $normal.timeout) 'process capture failed'
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $slow = Invoke-Captured (Get-Command powershell.exe).Source @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 30') $workspace 1 'timeout'
    $watch.Stop()
    Assert ($slow.timeout -and $watch.Elapsed.TotalSeconds -lt 15) 'timeout failed'
    "stdout/stderr captured separately; exitCode=7; timeout=true after $([Math]::Round($watch.Elapsed.TotalSeconds, 2)) seconds; only powershell.exe launched"
}

Check 'T-order: exact gates and no early packet writes' {
    $gate = Join-Path $results 'gates'
    foreach ($folder in @($gate, "$gate/output", "$gate/ledger", "$gate/runs")) { [IO.Directory]::CreateDirectory($folder) | Out-Null }
    $oldLedger = $testConfig.ledgerPath
    $testConfig.ledgerPath = "$gate/ledger/runs.jsonl"
    $args = @('-RunRoot', "$gate/runs", '-Out', "$gate/output/out.json")
    try {
        $before = Snapshot @("$gate/output", "$gate/ledger", "$gate/runs")
        foreach ($bad in @('missing','{', '{"state":"wrong"}')) {
            if ($bad -eq 'missing') { $env:GROK_REVIEW_TEST_CONFIG = "$gate/missing.json" } else { Put $configPath $bad }
            $r = Invoke-Raw ('bad-config-' + [guid]::NewGuid().ToString('N')) ($args + '-Status')
            Assert ($r.code -eq 1 -and $r.text -match 'Invalid config file') 'config failure did not win over Status'
            Assert ((Snapshot @("$gate/output", "$gate/ledger", "$gate/runs")) -eq $before) 'config failure wrote files'
            $env:GROK_REVIEW_TEST_CONFIG = $configPath
        }
        $testConfig.state='dormant'; Save-TestConfig
        $r = Invoke-Raw 'gate-dormant' ($args + @('-PacketOnly','-AllowSecretHits'))
        Assert ($r.code -eq 3 -and $r.text.Contains("GROK DORMANT: skip the Grok review and say so in one line. Other reviewers run as usual; do not send Grok's share to Codex.")) 'dormant gate wrong'
        Assert ((Snapshot @("$gate/output", "$gate/ledger", "$gate/runs")) -eq $before) 'dormant wrote files'
        $testConfig.state='active'; Save-TestConfig
        $r=Invoke-Raw 'gate-input' $args
        Assert ($r.code -eq 1 -and $r.text -match 'Missing -Brief') 'input gate wrong'
        Assert (@(Get-ChildItem "$gate/output" -Force).Count -eq 0 -and @(Get-ChildItem "$gate/runs" -Force).Count -eq 0) 'bad input touched packet/output'
        Assert ((Read-Ledger)[-1].outcome -eq 'bad-input') 'bad-input ledger missing'
        foreach ($suffix in @('', '.manifest.json', '.FAILED.txt')) { Put ("$gate/output/out.json" + $suffix) ('existing' + $suffix) }
        $family=Snapshot @("$gate/output")
        $r=Run-Case 'gate-existing' @('-Out', "$gate/output/out.json", '-RunRoot', "$gate/runs")
        Assert ($r.code -eq 1 -and $r.stdout -match 'Output family') 'existing output gate wrong'
        Assert ((Snapshot @("$gate/output")) -eq $family -and @(Get-ChildItem "$gate/runs" -Force).Count -eq 0) 'output family changed'
        Assert ((Read-Ledger)[-1].outcome -eq 'out-exists') 'out-exists ledger missing'
    } finally { $testConfig.state='active'; $testConfig.ledgerPath=$oldLedger; Save-TestConfig }
    'config, status/dormant precedence, bad-input ledger only, occupied family preserved'
}
Check 'T-status: both states and dormant packet-only' {
    try {
        foreach ($state in 'active','dormant') {
            $testConfig.state=$state; Save-TestConfig
            $r=Invoke-Raw "status-$state" @('-Status')
            Assert ($r.code -eq 0 -and $r.text -match "state: $state" -and $r.text -match 'wrapperVersion: 3.0.1' -and $r.text -match 'standaloneRoots:' -and $r.text -match 'grokExe exists: True') 'status incomplete'
        }
        $r=Run-Case 'dormant-packet'
        Assert ($r.code -eq 3 -and $null -eq $r.manifest) 'PacketOnly bypassed dormant'
    } finally { $testConfig.state='active'; Save-TestConfig }
    'Status alone exits 0; dormant PacketOnly exits 3'
}
Check 'T-config: defaults, overrides, ceilings and sibling config' {
    $r=Run-Case 'config-default'
    Assert ($r.code -eq 0 -and $r.manifest.grok.modelRequested -eq 'fixture-model' -and $r.manifest.timeoutSec -eq 8 -and $r.manifest.maxPacketKB -eq 3072 -and -not $r.manifest.configIsDefault) 'config defaults missing'
    $r=Run-Case 'config-override' @('-Model','override-model','-Effort','medium','-TimeoutSec','12','-MaxPacketKB','4096')
    Assert ($r.code -eq 0 -and $r.manifest.grok.modelRequested -eq 'override-model' -and $r.manifest.grok.effort -eq 'medium' -and $r.manifest.timeoutSec -eq 12 -and $r.manifest.maxPacketKB -eq 4096) 'parameter precedence wrong'
    foreach ($parameter in '-TimeoutSec','-MaxPacketKB') {
        $r=Run-Case ('ceiling'+$parameter) @($parameter,'99999')
        Assert ($r.code -eq 1 -and $null -eq $r.manifest -and (Read-Ledger)[-1].outcome -eq 'bad-input') 'ceiling not enforced at step 4'
    }
    $copyDir=Join-Path $testRoot 'sibling-config'; [IO.Directory]::CreateDirectory($copyDir) | Out-Null
    Copy-Item -LiteralPath $wrapper -Destination "$copyDir/grok-review.ps1"
    Put "$copyDir/config.json" ($testConfig | ConvertTo-Json -Depth 10)
    $savedWrapper=$wrapper
    try {
        $wrapper="$copyDir/grok-review.ps1"; Remove-Item env:GROK_REVIEW_TEST_CONFIG
        $r=Invoke-Raw 'sibling-status' @('-Status')
        Assert ($r.code -eq 0 -and $r.text.Contains("$copyDir\config.json") -and $r.text -notmatch 'test config in use') 'default path is not beside script'
    } finally { $wrapper=$savedWrapper; $env:GROK_REVIEW_TEST_CONFIG=$configPath }
    'generated config supplies defaults; explicit overrides win; maxima enforced; sibling default verified using a fixture copy'
}
Check 'T-paths: slash, tilde, boundary and denied brief' {
    # Exercise tilde expansion against the OS profile without creating any profile files.
    $roots=$testConfig.approvedRoots
    try {
        $testConfig.approvedRoots=@($roots)+@('~/AppData'); Save-TestConfig
        $r=Invoke-Raw 'tilde-status' @('-Status')
        $expected=Join-Path $testProfile 'AppData'
        Assert ($r.code -eq 0 -and $r.text.Contains($expected)) 'tilde expansion wrong'
        [IO.Directory]::CreateDirectory("$fixture-sibling") | Out-Null
        Put "$fixture-sibling/work.txt" 'sibling not approved'
        $r=Run-Case 'boundary-denied' @('-Artifacts',"$fixture-sibling/work.txt")
        Assert ($r.manifest.outcome -eq 'not-approved') 'prefix sibling approved'
        Put "$testHome/.ssh/note.txt" 'denied'
        foreach ($parameter in '-Artifacts','-Brief','-ContextFiles') {
            $r=Run-Case ('denied-tilde'+$parameter) @($parameter,'~/.ssh/note.txt')
            Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved') 'denied tilde source accepted'
        }
    } finally { $testConfig.approvedRoots=$roots; Save-TestConfig }
    'slash/tilde normalize; sibling boundary holds; denied brief/artifact/context refuse'
}
Check 'T-approve: roots, context, recursion and git anchor' {
    Put "$other/work.txt" 'other work'
    Put "$standalone/context.txt" 'supporting evidence'
    $r=Run-Case 'two-roots' @('-Artifacts',"$fixture/src/app.js,$other/work.txt")
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0) 'two artifact roots copied'
    $r=Run-Case 'standalone-context' @('-ContextFiles',"$standalone/context.txt")
    Assert ($r.code -eq 0 -and @($r.manifest.context | Where-Object { $_.kind -eq 'standalone' -and $_.approval -eq $standalone }).Count -eq 1) 'standalone approval receipt absent'
    [IO.Directory]::CreateDirectory("$standalone/shared-tree") | Out-Null
    Put "$standalone/shared-tree/AGENTS.md" 'Supporting project rules.'
    Put "$standalone/shared-tree/work.txt" 'Supporting context.'
    $r=Run-Case 'standalone-tree' @('-ContextFiles',"$standalone/shared-tree")
    Assert ($r.code -eq 0 -and @($r.manifest.context | Where-Object { $_.kind -eq 'standalone' -and $_.approval -eq $standalone }).Count -eq 2) 'standalone directory/instruction approval missing'
    Put "$denied/blocked.txt" 'do not copy'
    $r=Run-Case 'denied-recursion' @('-Artifacts',$fixture)
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0) 'recursive denied source copied'
    $roots=$testConfig.approvedRoots
    try {
        $testConfig.approvedRoots=@("$fixture/src",$fixture,$other); Save-TestConfig
        $r=Run-Case 'overlapping-approved-roots' @('-Artifacts',"$fixture/src/app.js,$fixture/CLAUDE.md")
        Assert ($r.code -eq 0) 'common approved root was not selected'
        $testConfig.approvedRoots=@("$fixture/src"); Save-TestConfig
        $r=Run-Case 'subroot-anchor'
        Assert ($r.code -eq 0 -and $r.manifest.repoRoot -eq $fixture) $r.stderr
        Assert (@($r.manifest.instructions | Where-Object { $_.sourcePath -eq "$fixture\CLAUDE.md" }).Count -eq 0) 'ancestor instruction leaked'
        Assert (@($r.manifest.omissions | Where-Object { $_.path -eq "$fixture\.env" }).Count -eq 0) 'ancestor omission leaked'
        $log=[IO.File]::ReadAllText("$($r.manifest.packetPath)/_context/git-log.txt")
        Assert (-not $log.Contains('Add unrelated file')) 'log not artifact scoped'
        foreach ($entry in $r.manifest.context) { Assert ($entry.command -match ' -- :\(literal\)src/app.js') 'git output not scoped' }
    } finally { $testConfig.approvedRoots=$roots; Save-TestConfig }
    'one root enforced before copies; standalone marked; recursive deny wins; enclosing git anchor does not widen discovery or log'
}
Check 'T-blind: recursion, git filtering and explicit exception' {
    [IO.Directory]::CreateDirectory("$fixture/src/blind-fixture-x") | Out-Null
    Put "$fixture/src/blind-fixture-x/evidence.txt" 'before'
    & git -C $fixture -c core.hooksPath=NUL add -- src/blind-fixture-x/evidence.txt
    & git -C $fixture -c user.name=Fixture -c user.email=fixture@example.invalid -c core.hooksPath=NUL commit --quiet -m 'Fixture blind path'
    Put "$fixture/src/blind-fixture-x/evidence.txt" 'BLIND-MARKER'
    $r=Run-Case 'blind-recursive' @('-Artifacts',"$fixture/src")
    Assert ($r.code -eq 0) $r.stderr
    Assert (@($r.manifest.omissions | Where-Object { $_.reason -match 'blind exclusion: blind-fixture-\*' }).Count -gt 0) 'blind omission absent'
    foreach ($name in 'status','diff-stat','diff') {
        $text=[IO.File]::ReadAllText("$($r.manifest.packetPath)/_context/git-$name.txt")
        Assert (-not $text.Contains('blind-fixture-x') -and -not $text.Contains('BLIND-MARKER')) 'blind git evidence leaked'
    }
    $rawStatus=@(& git -C $fixture status --short -- src)
    $rawStat=@(& git -C $fixture diff --stat --stat-width=10000 --no-renames HEAD -- src)
    Assert (@($rawStatus | Where-Object { $_ -match 'blind-fixture-x/evidence.txt' }).Count -eq 1) 'blind status fixture missing'
    Assert (@($rawStat | Where-Object { $_ -match 'blind-fixture-x/evidence.txt' }).Count -eq 1) 'blind stat fixture missing'
    $delivered=0
    foreach ($name in 'status','diff-stat') { $delivered += @([IO.File]::ReadAllLines("$($r.manifest.packetPath)/_context/git-$name.txt") | Where-Object { $_ }).Count }
    $removed=$rawStatus.Count+$rawStat.Count-$delivered
    Assert ($r.manifest.gitContext.filteredLines -eq $removed -and $removed -ge 2) 'filtered count differs from actual removed lines'
    $r=Run-Case 'blind-explicit' @('-Artifacts',"$fixture/src/blind-fixture-x/evidence.txt")
    Assert ($r.code -eq 0) $r.stderr
    Assert (@($r.manifest.files | Where-Object { $_.packetPath -eq 'files/src/blind-fixture-x/evidence.txt' -and $_.blindOverride -eq 'explicit' }).Count -eq 1) 'explicit blind override absent'
    $r=Run-Case 'blind-explicit-sensitive' @('-Artifacts',"$fixture/src/blind-fixture-x/evidence.txt,$fixture/src/private.pem")
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'bad-input' -and @($r.manifest.omissions | Where-Object { $_.reason -eq 'excluded sensitive filename' }).Count -gt 0) 'explicit sensitive filename bypassed'
    Assert (-not (Test-Path "$($r.manifest.packetPath)/files/src/private.pem")) 'explicit sensitive file copied'
    'recursive blind file and git rows omitted; explicit file marked; sensitive filter retained'
}
Check 'T-diffbase: staged evidence, revision and unborn HEAD' {
    & git -C $fixture -c core.hooksPath=NUL add -- src/app.js
    $r=Run-Case 'staged-default'
    Assert ($r.code -eq 0 -and $r.manifest.diffBase -eq 'HEAD' -and $r.manifest.diffBaseSha -match '^[a-f0-9]{40}$') 'default base not resolved'
    foreach ($name in 'diff','diff-stat') { Assert (([IO.File]::ReadAllText("$($r.manifest.packetPath)/_context/git-$name.txt")).Contains('src/app.js')) 'staged evidence missing' }
    $r=Run-Case 'explicit-base' @('-DiffBase','HEAD~1')
    Assert ($r.code -eq 0 -and $r.manifest.diffBase -eq 'HEAD~1' -and $r.manifest.diffBaseSha -ne $r.manifest.repoHead) 'explicit base ignored'
    $r=Run-Case 'bad-base' @('-DiffBase','no-such-ref')
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'bad-input') 'invalid revision accepted'
    $r=Run-Case 'bad-base-no-context' @('-DiffBase','no-such-ref','-NoGitContext')
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'bad-input' -and $r.manifest.files.Count -eq 0) 'NoGitContext bypassed revision validation'
    $empty="$other/empty"; [IO.Directory]::CreateDirectory($empty) | Out-Null
    & git -C $empty init --quiet
    Put "$empty/work.txt" 'unborn work'
    $r=Run-Case 'unborn-base' @('-Artifacts',"$empty/work.txt")
    Assert ($r.code -eq 0 -and $null -eq $r.manifest.diffBaseSha -and $r.manifest.diffBase -eq 'unborn') $r.stderr
    Assert (Test-Path "$($r.manifest.packetPath)/_context/git-diff.txt") 'unborn plain diff missing'
    'HEAD includes staged changes; explicit rev SHA recorded; invalid rev aborts; unborn default works'
}
Check 'T-trunc: bounded marker and packet notice' {
    $r=Get-Content "$results/truncation.json.manifest.json" -Raw | ConvertFrom-Json
    $file="$($r.packetPath)/_context/git-diff.txt"
    Assert ((Get-Item $file).Length -le 200KB -and ([IO.File]::ReadAllText($file)) -match '\[TRUNCATED BY THE WRAPPER: \d+ of \d+ bytes\. This output is incomplete\.\]$') 'truncation marker/size wrong'
    Assert (([IO.File]::ReadAllText("$($r.packetPath)/_brief.md")).Contains('TRUNCATED: _context/git-diff.txt')) 'header truncation notice missing'
    'marker included within 200 KB; header identifies git-diff.txt'
}
Check 'T-rootspec: repository root pathspec' {
    # This fixture has no denied subtree or intentional secret, unlike the baseline repo.
    $repo="$other/root-repo"; [IO.Directory]::CreateDirectory($repo) | Out-Null
    & git -C $repo init --quiet
    Put "$repo/work.txt" 'before'
    & git -C $repo -c core.hooksPath=NUL add -- work.txt
    & git -C $repo -c user.name=Fixture -c user.email=fixture@example.invalid -c core.hooksPath=NUL commit --quiet -m initial
    Put "$repo/work.txt" 'after'
    $r=Run-Case 'root-pathspec' @('-Artifacts',$repo)
    Assert ($r.code -eq 0 -and $r.manifest.gitContext.pathspec[0] -eq '.') $r.stderr
    Assert (([IO.File]::ReadAllText("$($r.manifest.packetPath)/_context/git-diff.txt")).Contains('+after')) 'root diff empty'
    'root uses dot pathspec and produces a real diff'
}
Check 'T-hash: stable evidence hash' {
    $a=Run-Case 'hash-a' @('-NoGitContext'); $b=Run-Case 'hash-b' @('-NoGitContext')
    Assert ($a.code -eq 0 -and $b.code -eq 0 -and $a.manifest.packetSha256 -eq $b.manifest.packetSha256 -and $a.manifest.packetSha256 -match '^[a-f0-9]{64}$') 'unchanged packet hash differs'
    $original=[IO.File]::ReadAllText("$fixture/src/app.js")
    try {
        Put "$fixture/src/app.js" ($original+'x')
        $c=Run-Case 'hash-c' @('-NoGitContext')
        Assert ($c.code -eq 0 -and $c.manifest.packetSha256 -ne $a.manifest.packetSha256) 'changed byte did not change packet hash'
    } finally { Put "$fixture/src/app.js" $original }
    'unchanged inputs equal; changed byte differs'
}
Check 'T-header: neutral index, fixed brief and immutable review index' {
    $r=Run-Case 'header' @('-NoGitContext')
    $text=[IO.File]::ReadAllText("$($r.manifest.packetPath)/_brief.md")
    $fixedHeader=@'
# Review packet
files/ holds the work under review, with repo-relative paths (leaf names when there is no repo).
_instructions/ holds the project's rules, renamed so they are read as context, not auto-loaded.
_context/ holds supporting evidence: fixed pre-run git output and shared files.
Use this packet as your evidence. Do not rely on other files on this machine; if you were given web
tools, the web is the only other source you may use.
If a finding depends on a file or fact that is not in this packet, label it NEEDS-CONTEXT, name the
missing evidence and how to check it, and do not report it as a defect.

'@
    $expected=$fixedHeader + "`n---`n" + [IO.File]::ReadAllText("$testRoot/brief.md")
    Assert ($text -ceq $expected) 'whole fixed header/brief differs'
    $indexText=[IO.File]::ReadAllText("$($r.manifest.packetPath)/_manifest.json")
    $index=$indexText | ConvertFrom-Json
    $allowed=@('wrapperVersion','timestamp','repoHead','gitContext','files','instructions','context','omissions','diffBase','diffBaseSha','packetKB','packetSha256','blindOmitted')
    Assert (@($index.PSObject.Properties.Name | Where-Object { $_ -notin $allowed }).Count -eq 0) 'index has forbidden top-level fields'
    Assert ($indexText -notmatch '"(?:pair|grok|category|out|sourcePath|repoRoot|status)"\s*:' -and $indexText -notmatch '[A-Za-z]:[\\/]|\\\\\\\\') 'index contains forbidden field or absolute path'
    $env:GROK_STUB_TRACE="$results/header-trace.jsonl"
    try {
        $r=Run-Case 'header-review' @('-NoGitContext') -Review
        Assert ($r.code -eq 0) $r.stderr
        $trace=@(Get-Content $env:GROK_STUB_TRACE | ForEach-Object { $_ | ConvertFrom-Json })
        Assert ($trace.Count -eq 2 -and $trace[0].indexHash -eq $trace[1].indexHash) 'packet index changed during review'
        $output=Get-Content $r.out -Raw | ConvertFrom-Json
        Assert ($output.indexHashAfter -eq $trace[0].indexHash) 'packet index changed by review completion'
        Assert ('--disable-web-search' -in $trace[1].args -and 'read_file,list_dir,grep' -in $trace[1].args -and '--allow' -notin $trace[1].args) 'non-web tool isolation failed'
    } finally { Remove-Item env:GROK_STUB_TRACE -ErrorAction SilentlyContinue }
    'neutral allowed fields only; relative paths only; inspect/review index hashes equal'
}
function Start-Parallel([string]$Name, [string]$OutPath) {
    $args=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$wrapper,'-Brief',"$testRoot/brief.md",'-Artifacts',"$fixture/src/app.js",'-Out',$OutPath,'-RunRoot',$runs,'-Pair','codex','-Category','code','-Reason','Parallel fixture','-NoGitContext')
    $p=Start-Process powershell.exe -ArgumentList (($args | ForEach-Object { Quote $_ }) -join ' ') -WindowStyle Hidden -PassThru -RedirectStandardOutput "$results/$Name.parallel.stdout" -RedirectStandardError "$results/$Name.parallel.stderr"
    $null=$p.Handle
    return $p
}
function Finish-Parallel($Process) {
    if (-not $Process.WaitForExit(30000)) { $Process.Kill(); throw 'Parallel fixture timed out.' }
    $Process.Refresh(); $code=$Process.ExitCode; $Process.Dispose(); return $code
}
Check 'T-reserve: concurrent output family reservation' {
    $env:GROK_STUB_MODE='slow'
    try {
        $out=[IO.Path]::GetFullPath("$results/race.json")
        $p1=Start-Parallel 'race-a' $out; $p2=Start-Parallel 'race-b' $out
        $codes=@((Finish-Parallel $p1),(Finish-Parallel $p2))
        Assert (@($codes | Where-Object { $_ -eq 0 }).Count -eq 1 -and @($codes | Where-Object { $_ -eq 1 }).Count -eq 1) 'expected exactly one winner'
        $rows=@(Read-Ledger | Where-Object { $_.out -eq $out })
        Assert ($rows.Count -eq 2 -and @($rows | Where-Object { $_.outcome -eq 'out-exists' }).Count -eq 1 -and @($rows | Where-Object { $_.outcome -eq 'completed' }).Count -eq 1) 'race ledger outcomes wrong'
        $receipt=Get-Content "$out.manifest.json" -Raw | ConvertFrom-Json
        Assert ($receipt.status -eq 'ok' -and -not (Test-Path "$out.FAILED.txt") -and (Get-Content $out -Raw | ConvertFrom-Json).text -eq 'Fixture review.') 'winner output overwritten'
    } finally { $env:GROK_STUB_MODE='normal' }
    'one completed winner, one out-exists loser, winner family intact'
}
Check 'T-secret: boundaries, all hits, exact exemption and legacy refusal' {
    $file="$fixture/tokens.txt"
    Put $file 'musk-abcdefghijklmnop task-abcdefghijklmnop risk-abcdefghijklmnop'
    $r=Run-Case 'safe-slugs' @('-Artifacts',$file,'-NoGitContext')
    Assert ($r.code -eq 0 -and $r.manifest.secretScan.hits.Count -eq 0) 'slug false positive'
    $prefixes=@('xai','sk','ghp','gho','github_pat','xoxb','xoxp')
    Put $file (($prefixes | ForEach-Object { $_+'-abcdefghijklmnop' }) -join "`n")
    $r=Run-Case 'prefix-tokens' @('-Artifacts',$file,'-NoGitContext')
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'secret-hit' -and $r.manifest.secretScan.hits.Count -eq 7) 'provider prefixes not all matched'
    Assert ((@($r.manifest.secretScan.hits.line) -join ',') -eq '1,2,3,4,5,6,7') 'line numbers wrong'
    Assert (-not ([IO.File]::ReadAllText("$($r.out).manifest.json")).Contains('abcdefghijklmnop')) 'secret value in receipt'
    Put $file "xai-abcdefghijklmnop`nsk-abcdefghijklmnop"
    $r=Run-Case 'one-exemption' @('-Artifacts',$file,'-NoGitContext','-AllowSecretHit','files/tokens.txt:1:provider-token')
    Assert ($r.code -eq 1 -and $r.manifest.secretScan.hits.Count -eq 2) 'unlisted second hit exempted'
    $r=Run-Case 'two-exemptions' @('-Artifacts',$file,'-NoGitContext','-AllowSecretHit','files/tokens.txt:1:provider-token,files/tokens.txt:2:provider-token')
    Assert ($r.code -eq 0 -and $r.manifest.secretScan.hits.Count -eq 2) 'exact exemptions failed'
    Put $file 'xai-abcdefghijklmnop sk-abcdefghijklmnop'
    $r=Run-Case 'same-line-hits' @('-Artifacts',$file,'-NoGitContext')
    Assert ($r.manifest.secretScan.hits.Count -eq 2 -and @($r.manifest.secretScan.hits | Where-Object { $_.line -eq 1 }).Count -eq 2) 'same-line matches lost'
    Put $file ('-----BEGIN PRIVATE KEY-----' + "`n" + 'AKIA1234567890ABCDEF' + "`n" + 'password: $2b$abcdefghijklmnop')
    $r=Run-Case 'unchanged-patterns' @('-Artifacts',$file,'-NoGitContext')
    foreach ($pattern in 'private-key-block','aws-access-key','credential-assignment') { Assert ($pattern -in $r.manifest.secretScan.hits.pattern) "unchanged pattern failed: $pattern" }
    $r=Run-Case 'legacy-override' @('-AllowSecretHits')
    Assert ($r.code -eq 1 -and $null -eq $r.manifest -and $r.stdout.Contains('-AllowSecretHits was removed in wrapper v3.0.0. Read each flagged line; use -AllowSecretHit for one exact hit. See README.md.')) 'blanket switch not refused'
    $r=Run-Case 'malformed-hit' @('-AllowSecretHit','files/tokens.txt:0:provider-token')
    Assert ($r.code -eq 1 -and $null -eq $r.manifest -and $r.stdout -match 'Malformed -AllowSecretHit') 'malformed exemption not early bad-input'
    'prefix boundary, seven prefixes, each match/line, targeted exemptions, all old patterns and blanket refusal verified'
}
Check 'T-category: category and reason are required' {
    foreach ($parameter in '-Category','-Reason') {
        $r=Run-Case ('missing'+$parameter) @($parameter,'')
        Assert ($r.code -eq 1 -and $null -eq $r.manifest -and $r.stdout.Contains('Missing -Category or -Reason (required since wrapper v3.0.0). See README.md beside the script.')) 'missing category/reason diagnostic wrong'
    }
    'both missing cases abort before reservation with the required message'
}
Check 'T-outcome: CLI stand-in modes' {
    $modes=[ordered]@{ normal='completed'; cancelled='cancelled'; nonzero='cli-error'; invalid='cli-error'; empty='empty'; leak='preflight-failed'; 'leak-hooks'='preflight-failed'; 'leak-mcp'='preflight-failed'; 'leak-plugins'='preflight-failed'; 'leak-permissions'='preflight-failed'; 'inspect-invalid'='preflight-failed'; 'inspect-missing'='preflight-failed'; sleep='timeout' }
    try {
        foreach ($mode in $modes.Keys) {
            $env:GROK_STUB_MODE=$mode
            $r=Run-Case "outcome-$mode" @('-NoGitContext','-TimeoutSec','1') -Review
            Assert ($r.manifest.status -eq $(if ($mode -eq 'normal') { 'ok' } elseif ($modes[$mode] -eq 'preflight-failed') { 'aborted' } else { 'failed' })) "mode $mode status wrong"
            Assert ($r.manifest.outcome -eq $modes[$mode]) "mode $mode outcome was $($r.manifest.outcome): $($r.stderr)"
            if ($mode -eq 'normal') {
                Assert ($r.code -eq 0 -and $r.manifest.status -eq 'ok' -and (Test-Path $r.out) -and $r.manifest.reportedCostUsd -eq 0.125 -and $r.manifest.reviewSec -ge 0) 'normal run failed'
            } else {
                Assert ($r.code -eq 1 -and -not (Test-Path $r.out) -and (Test-Path "$($r.out).FAILED.txt")) 'failed review saved as review'
            }
            Assert (-not (Test-Path (Split-Path -Parent $r.manifest.packetPath))) 'run folder retained'
        }
    } finally { $env:GROK_STUB_MODE='normal' }
    'normal, cancelled, nonzero, invalid JSON, empty, leaking/malformed inspect and timeout map correctly'
}
Check 'T-keep: K1-K11 isolation and inherited protection assertions' {
    $env:GROK_STUB_TRACE="$results/keep-trace.jsonl"
    $env:XAI_API_KEY='fixture-value'; $env:GROK_DEPLOYMENT_KEY='fixture-value'
    $env:GROK_HOME='fixture-sentinel'; $env:GROK_MEMORY='fixture-sentinel'
    $before=@{}; foreach ($key in 'USERPROFILE','HOME','GROK_HOME','GROK_MEMORY','XAI_API_KEY','GROK_DEPLOYMENT_KEY') { $before[$key]=[Environment]::GetEnvironmentVariable($key) }
    try {
        # Same-process invocation makes restoration observable, including exception paths.
        foreach ($mode in 'normal','leak','sleep','nonzero') {
            $env:GROK_STUB_MODE=$mode
            try { & $wrapper -Brief "$testRoot/brief.md" -Artifacts "$fixture/src/app.js" -Out "$results/keep-$mode.json" -RunRoot $runs -Pair codex -Category code -Reason 'Isolation fixture' -Web -NoGitContext -TimeoutSec 1 | Out-Null } catch { if ($mode -eq 'normal') { throw } }
            foreach ($key in $before.Keys) { Assert ([Environment]::GetEnvironmentVariable($key) -eq $before[$key]) "environment not restored: $key" }
        }
        $trace=@(Get-Content $env:GROK_STUB_TRACE | ForEach-Object { $_ | ConvertFrom-Json })
        foreach ($item in $trace) { Assert ($item.home -eq $item.profile -and $item.home -ne $testHome -and $item.grokHome -eq "$testHome\.grok" -and $item.memory -eq '0' -and -not $item.xai -and -not $item.deployment) 'K1/K2 isolation leak' }
        $review=@($trace | Where-Object { -not $_.inspect })
        Assert ($review.Count -eq 3) 'K3 leak launched a review'
        $args=$review[0].args
        Assert ('plan' -in $args -and '--no-subagents' -in $args -and 'read_file,list_dir,grep,web_search,web_fetch' -in $args -and @($args | Where-Object { $_ -eq '--allow' }).Count -eq 2) 'K4 allow-list/plan/web wrong'
        foreach ($sub in 'sessions','memory-v2/workspaces') { Assert (@(Get-ChildItem "$testHome/.grok/$sub" -Directory).Count -eq 0) 'K10 transcript retained' }
        Put "$testHome/.grok/config.toml" 'api_key = "fixture-value"'
        $env:GROK_STUB_MODE='normal'
        $r=Run-Case 'key-config' @('-NoGitContext') -Review
        Assert ($r.code -eq 1 -and $r.manifest.abortReason -match 'api_key/env_key') 'K2 config key allowed'
        Remove-Item -LiteralPath "$testHome/.grok/config.toml"
        # Reparse points on RunRoot, RepoRoot and the brief must abort, not be followed.
        New-Item -ItemType Junction -Path "$testRoot/reparse-repo" -Target $fixture | Out-Null
        New-Item -ItemType Junction -Path "$testRoot/reparse-runs" -Target $runs | Out-Null
        New-Item -ItemType Junction -Path "$testRoot/reparse-brief" -Target $standalone | Out-Null
        Put "$standalone/brief.md" 'Review the supplied packet.'
        foreach ($case in @(@('-RunRoot',"$testRoot/reparse-runs"), @('-RepoRoot',"$testRoot/reparse-repo"), @('-Brief',"$testRoot/reparse-brief/brief.md"))) {
            $r=Run-Case ('reparse'+$case[0]) $case
            Assert ($r.code -eq 1 -and ($r.stderr + $r.stdout) -match 'reparse point' -and @($r.manifest.files | Where-Object { $_ }).Count -eq 0) 'K6 reparse entry point followed'
        }
        # K8: load the original filtering helper and inject an unrecognized patch directly.
        $ast=[Management.Automation.Language.Parser]::ParseFile($wrapper,[ref]$null,[ref]$null)
        $fn=$ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Filter-GitDiff' },$true)
        . ([scriptblock]::Create($fn.Extent.Text))
        function Add-Omission { param($Path,$Reason) $script:unrecognizedReason=$Reason }
        $filtered=Filter-GitDiff 'unrecognized patch with content'
        Assert (-not $filtered -and $script:unrecognizedReason -match 'unrecognized patch header') 'K8 malformed patch retained'
    } finally {
        Remove-Item env:GROK_STUB_TRACE -ErrorAction SilentlyContinue
        $env:GROK_STUB_MODE='normal'
        Remove-Item -LiteralPath "$testHome/.grok/config.toml" -ErrorAction SilentlyContinue
    }
    'K1/K2 environment/key guard; K3 leaking inspect; K4 tools; K8 unknown headers; K10 transcripts; baseline checks cover K5/K6/K7/K9/K11'
}
Check 'T-forms: canonical paths fail closed' {
    $target=[IO.Path]::GetFullPath("$denied/blocked.txt")
    $drive=$target.Substring(0,1)
    $forms=[ordered]@{
        dot=$target.Replace('\denied\','\denied.\')
        space=($target+' ')
        unc=('\\localhost\'+$drive+'$'+$target.Substring(2))
        device=('\\?\'+$target)
        deviceDot=('\\.\'+$target)
        relativeDrive=($target.Substring(0,2)+$target.Substring(3))
        dotSegment=$target.Replace('\denied\','\denied\..\denied\')
    }
    foreach ($form in $forms.Keys) {
        foreach ($parameter in '-Brief','-Artifacts','-ContextFiles') {
            $r=Run-Case ("form-$form"+$parameter) @($parameter,$forms[$form])
            if ($form -eq 'space' -and $parameter -in @('-Artifacts','-ContextFiles')) {
                Assert ($r.code -eq 1 -and $null -eq $r.manifest -and (Read-Ledger)[-1].outcome -eq 'bad-input' -and $r.stdout -match 'list entry has leading or trailing whitespace') 'list whitespace did not fail at step 4'
                continue
            }
            Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0) "accepted $form $parameter"
            Assert (-not (Test-Path (Split-Path -Parent $r.manifest.packetPath))) 'invalid form retained a run'
        }
    }
    foreach ($parameter in '-Out','-RunRoot') {
        $r=Run-Case ('form-output'+$parameter) @($parameter,($runs+' '))
        Assert ($r.code -eq 1 -and $null -eq $r.manifest -and (Read-Ledger)[-1].outcome -eq 'bad-input') 'output/storage form not bad-input'
    }
    $r=Run-Case 'form-reporoot' @('-RepoRoot',($fixture+'.'))
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0) 'RepoRoot form accepted'
    $roots=$testConfig.approvedRoots
    try {
        $before=Snapshot @($runs,$results)
        $testConfig.approvedRoots=@('relative-root'); Save-TestConfig
        $r=Invoke-Raw 'relative-config' @('-Status')
        Assert ($r.code -eq 1 -and $r.text -match 'Invalid config file') 'relative config accepted'
    } finally { $testConfig.approvedRoots=$roots; Save-TestConfig }
    $short=(& cmd.exe /d /c ('for %I in ("'+$target+'") do @echo %~sI') | Select-Object -Last 1)
    if ($short -and $short -match '~[0-9]') {
        foreach ($parameter in '-Brief','-Artifacts','-ContextFiles') {
            $r=Run-Case ('form-actual-short'+$parameter) @($parameter,$short)
            Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0) 'actual 8.3 alias accepted'
        }
        'actual 8.3 alias refused for all three inputs'
    } else { 'SKIP actual 8.3 alias: volume returned no short name; native final-path checks still exercised by subst when available' }
    Put "$fixture/src/notes~1.md" 'Ordinary long filename with a tilde and digit.'
    foreach ($parameter in '-Brief','-Artifacts','-ContextFiles') {
        $r=Run-Case ('form-literal-tilde'+$parameter) @($parameter,"$fixture/src/notes~1.md",'-NoGitContext')
        Assert ($r.code -eq 0 -and $r.manifest.outcome -eq 'packet-only') "literal notes~1.md refused for $parameter"
    }
    'literal notes~1.md accepted for brief, artifact and context'
    $letter=@('Z','Y','X','W' | Where-Object { ($_+':\') -notin [IO.Directory]::GetLogicalDrives() }) | Select-Object -First 1
    $mapped=$false
    try {
        if ($letter) {
            $message=& subst.exe ($letter+':') $denied 2>&1
            $mapped=$LASTEXITCODE -eq 0
        }
        if ($mapped) {
            foreach ($parameter in '-Brief','-Artifacts','-ContextFiles') {
                $r=Run-Case ('form-subst'+$parameter) @($parameter,($letter+':\blocked.txt'))
                Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0 -and $r.manifest.abortReason -match 'Final DOS path differs') 'subst alias accepted or not checked physically'
            }
            'subst alias refused by final DOS path comparison for all three inputs'
        } else { "SKIP subst: no available drive or mapping denied: $message; final-path helper and lexical alias cases still exercised" }
    } finally { if ($mapped) { & subst.exe ($letter+':') /d } }
    'dot/space, UNC, device, drive-relative, dot segments, RepoRoot, Out/RunRoot and relative config refused before copying'
}
Check 'T-shipped: shipped and single-element configs load' {
    $dir=Join-Path $testRoot 'shipped'; [IO.Directory]::CreateDirectory($dir) | Out-Null
    $source=[IO.File]::ReadAllText($productionWrapper)
    if (-not $osProfile) { $source=$source.Replace("[Environment]::GetFolderPath('UserProfile')", ("'"+$testProfile.Replace("'","''")+"'")) }
    Put "$dir/grok-review.ps1" $source
    # config.json is local and untracked; fall back to the tracked example when it is absent.
    $shippedConfig = if (Test-Path -LiteralPath "$workspace/config.json") { "$workspace/config.json" } else { "$workspace/config.example.json" }
    Copy-Item -LiteralPath $shippedConfig -Destination "$dir/config.json"
    $savedWrapper=$wrapper
    try {
        $wrapper="$dir/grok-review.ps1"; Remove-Item env:GROK_REVIEW_TEST_CONFIG
        $r=Invoke-Raw 'shipped-status' @('-Status')
        Assert ($r.code -eq 0 -and $r.text -match 'wrapperVersion: 3.0.1' -and $r.text -notmatch 'test config in use') $r.text
        $one=$testConfig | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        foreach ($key in 'approvedRoots','deniedRoots','standaloneRoots','blindExclusions') { $one.$key=@($one.$key[0]) }
        Put "$dir/config.json" ($one | ConvertTo-Json -Depth 10)
        $r=Invoke-Raw 'single-status' @('-Status')
        Assert ($r.code -eq 0) $r.text
        foreach ($key in 'ledgerPath','grokExe') {
            $original=$one.$key
            try {
                foreach ($value in 'relative/file','C:relative-file') {
                    $one.$key=$value
                    Put "$dir/config.json" ($one | ConvertTo-Json -Depth 10)
                    $before=Snapshot @($runs,"$results/ledger")
                    $r=Invoke-Raw ('shipped-relative-'+$key+'-'+$value.Length) @('-Status')
                    Assert ($r.code -eq 1 -and $r.text -match "Invalid config file.*$key must be an absolute") "relative $key accepted"
                    Assert ((Snapshot @($runs,"$results/ledger")) -eq $before) 'invalid config wrote run/ledger files'
                }
            } finally { $one.$key=$original }
        }
    } finally { $wrapper=$savedWrapper; $env:GROK_REVIEW_TEST_CONFIG=$configPath }
    if (-not $osProfile) { 'LIMIT: profile API result substituted in script copy because sandbox returns empty; shipped config itself unchanged' }
    'shipped sibling config and all four one-element arrays load; relative and drive-relative ledgerPath/grokExe invalidate config without run/ledger writes'
}
Check 'T-prewalk: excluded trees are not entered; nested denial wins' {
    $root=Join-Path $testRoot 'prewalk'
    foreach ($folder in @($root,"$root/node_modules","$root/build","$root/dist")) { [IO.Directory]::CreateDirectory($folder) | Out-Null }
    foreach ($folder in 'node_modules','build','dist') { Put "$root/$folder/prewalk-marker.txt" 'Throw if enumerated by the denial prewalk.' }
    Put "$root/ok.txt" 'Usable evidence.'
    $savedWrapper=$wrapper; $roots=$testConfig.approvedRoots; $denials=$testConfig.deniedRoots
    $fault=Join-Path $testRoot 'prewalk-marker.ps1'
    $needle='foreach ($child in Get-ChildItem -LiteralPath $Path -Force) {'
    $source=[IO.File]::ReadAllText($wrapper)
    Assert ($source.Contains($needle)) 'prewalk marker seam changed'
    Put $fault ($source.Replace($needle,('if (Test-Path -LiteralPath (Join-Path $Path ''prewalk-marker.txt'')) { throw ''Prewalk entered planted marker directory.'' }' + "`n        " + $needle)))
    try {
        $wrapper=$fault; $testConfig.approvedRoots=@($roots)+@($root); Save-TestConfig
        $r=Run-Case 'prewalk-skip' @('-Artifacts',$root,'-NoGitContext')
        Assert ($r.code -eq 0 -and @($r.manifest.files | Where-Object { $_.sourcePath -like '*prewalk-marker*' }).Count -eq 0) $r.stderr
        Put "$root/prewalk-marker.txt" 'Positive control: this nonexcluded directory must be entered.'
        $r=Run-Case 'prewalk-control' @('-Artifacts',$root,'-NoGitContext')
        Assert ($r.code -eq 1 -and $r.manifest.abortReason -match 'Prewalk entered planted marker' -and $r.manifest.files.Count -eq 0) 'marker injection did not detect traversal'
        Remove-Item -LiteralPath "$root/prewalk-marker.txt"
        $testConfig.deniedRoots=@($denials)+@("$root/build/nested/denied"); Save-TestConfig
        $r=Run-Case 'prewalk-denied' @('-Artifacts',$root,'-NoGitContext')
        Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0 -and $r.manifest.abortReason -notmatch 'planted marker') 'nested denied root did not abort before copying'
    } finally { $wrapper=$savedWrapper; $testConfig.approvedRoots=$roots; $testConfig.deniedRoots=$denials; Save-TestConfig }
    'node_modules/build/dist markers never entered; positive control throws; nonexistent nested denied root still aborts with zero copies'
}
Check 'T-list-whitespace: reject padded entries before packet creation' {
    $before=Snapshot @($runs)
    foreach ($parameter in '-Artifacts','-ContextFiles','-AllowSecretHit') {
        $value=if ($parameter -eq '-AllowSecretHit') { 'files/app.js:1:provider-token' } else { "$fixture/src/app.js" }
        $i=0
        foreach ($entry in @(" $value", "$value ", "$value,`t$value")) {
            $r=Run-Case ('list-whitespace'+$parameter+$i) @($parameter,$entry)
            Assert ($r.code -eq 1 -and $null -eq $r.manifest -and $r.stdout -match 'list entry has leading or trailing whitespace' -and (Read-Ledger)[-1].outcome -eq 'bad-input') 'padded list entry accepted or wrong diagnostic/outcome'
            $i++
        }
    }
    Assert ((Snapshot @($runs)) -eq $before) 'padded list entries changed run storage'
    'leading/trailing spaces and comma-entry tab rejected for all three lists at step 4; no packet writes'
}
Check 'T-adopt: final storage and standalone locations; source aliases remain strict' {
    $letter=@('Z','Y','X','W' | Where-Object { ($_+':\') -notin [IO.Directory]::GetLogicalDrives() }) | Select-Object -First 1
    $mapped=$false; $message='no free drive'
    $oldStandalone=$testConfig.standaloneRoots; $oldLedger=$testConfig.ledgerPath
    $oldApproved=$testConfig.approvedRoots; $oldDenied=$testConfig.deniedRoots
    try {
        if ($letter) { $message=& subst.exe ($letter+':') $testRoot 2>&1; $mapped=$LASTEXITCODE -eq 0 }
        if (-not $mapped) { "SKIP T-adopt subst: $message; desktop app redirection requires install-time check"; return }
        $alias=$letter+':\'
        $finalStandalone=[IO.Path]::GetFullPath($standalone)
        $finalLedger=Join-Path $testRoot 'adopt-ledger/new/runs.jsonl'
        $missingStandalone=Join-Path $testRoot 'missing-standalone/new'
        $testConfig.standaloneRoots=@(($alias+'standalone'),($alias+'missing-standalone\new'))
        $testConfig.ledgerPath=$alias+'adopt-ledger\new\runs.jsonl'; Save-TestConfig
        Put "$standalone/adopt.txt" 'Standalone evidence through a DOS alias.'
        foreach ($name in 'runs','missing-runs/new') {
            $expected=[IO.Path]::GetFullPath((Join-Path $testRoot $name))
            $r=Run-Case ('adopt-'+$name.Replace('/','-')) @('-RunRoot',($alias+$name.Replace('/','\')),'-ContextFiles',($alias+'standalone\adopt.txt'),'-NoGitContext')
            Assert ($r.code -eq 0) ($r.stdout+$r.stderr)
            $m=$r.manifest; $row=(Read-Ledger)[-1]
            foreach ($receipt in @($m,$row)) {
                Assert ($receipt.runRoot -eq $expected -and $receipt.ledgerPath -eq $finalLedger -and $finalStandalone -in $receipt.standaloneRoots -and $missingStandalone -in $receipt.standaloneRoots) 'receipt did not record final storage/standalone paths'
            }
            Assert ($m.packetPath.StartsWith($expected+'\') -and (Test-Path -LiteralPath $m.packetPath)) 'packet not created at adopted RunRoot'
            $context=@($m.context | Where-Object { $_.kind -eq 'standalone' })
            Assert ($context.Count -eq 1 -and $context[0].approval -eq $finalStandalone -and $context[0].sourcePath -eq "$finalStandalone\adopt.txt") 'context final path/approval missing'
        }
        Assert (-not (Test-Path -LiteralPath $missingStandalone)) 'config validation created nonexistent standalone root'
        foreach ($case in @(@('-Brief',($alias+'brief.md')), @('-Artifacts',($alias+'fixture-repo\src\app.js')), @('-ContextFiles',($alias+'fixture-repo\src\app.js')), @('-RepoRoot',($alias+'fixture-repo')))) {
            $r=Run-Case ('adopt-strict'+$case[0]) $case
            Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0 -and $r.manifest.abortReason -match 'Final DOS path differs') 'strict source alias accepted'
        }
        $r=Run-Case 'adopt-strict-out' @('-Out',($alias+'alias-out.json'))
        Assert ($r.code -eq 1 -and $null -eq $r.manifest -and $r.stdout -match 'Final DOS path differs') 'Out alias accepted'
        foreach ($key in 'approvedRoots','deniedRoots') {
            $original=$testConfig[$key]
            try {
                $testConfig[$key]=@($alias+'fixture-repo'); Save-TestConfig
                $r=Invoke-Raw ('adopt-strict-'+$key) @('-Status')
                Assert ($r.code -eq 1 -and $r.text -match 'Invalid config file.*Final DOS path differs') "$key alias accepted"
            } finally { $testConfig[$key]=$original; Save-TestConfig }
        }
        # Standalone overlap never permits a context alias into an approved root.
        $testConfig.standaloneRoots=@($testConfig.standaloneRoots)+@($alias+'fixture-repo'); Save-TestConfig
        $r=Run-Case 'adopt-overlap' @('-ContextFiles',($alias+'fixture-repo\src\app.js'))
        Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0) 'standalone overlap weakened approved-root context rule'
        'subst: existing/missing RunRoot, missing ledger folder and standalone ancestor adopted; final paths in manifest/ledger; context copied from final root; brief/artifact/approved-context/RepoRoot/Out/approved-root/denied-root aliases refused'
    } finally {
        $testConfig.standaloneRoots=$oldStandalone; $testConfig.ledgerPath=$oldLedger
        $testConfig.approvedRoots=$oldApproved; $testConfig.deniedRoots=$oldDenied; Save-TestConfig
        if ($mapped) { & subst.exe ($letter+':') /d | Out-Null }
    }
}
Check 'T-profile: production empty-profile guard and spoof refusal' {
    $savedWrapper=$wrapper
    $before=Snapshot @($runs)
    try {
        $wrapper=$productionWrapper
        $r=Invoke-Raw 'production-profile' @('-Status')
        if (-not $osProfile) {
            Assert ($r.code -eq 1 -and $r.text -match 'Cannot resolve the real user profile') 'empty profile did not fail closed'
            Assert ((Snapshot @($runs)) -eq $before) 'empty profile wrote run files'
            'empty OS profile aborts even with USERPROFILE set to an existing fixture; no run writes'
        } else { Assert ($r.code -eq 0) $r.text; 'production status uses OS profile despite spoofed USERPROFILE' }
    } finally { $wrapper=$savedWrapper }
}
Check 'T-empty: explicit omissions and zero artifacts abort' {
    $env:GROK_STUB_TRACE="$results/empty-trace.jsonl"
    $empty="$other/only-filtered"; [IO.Directory]::CreateDirectory($empty) | Out-Null
    Put "$empty/private.pem" 'omitted'
    try {
        foreach ($case in @(@('-Artifacts',"$fixture/src/blind-fixture-x"), @('-Artifacts',"$fixture/src/private.pem"), @('-ContextFiles',"$fixture/src/private.pem"), @('-Artifacts',$empty))) {
            $r=Run-Case ('empty-'+[guid]::NewGuid().ToString('N')) $case -Review
            Assert ($r.code -eq 1 -and $r.manifest.status -eq 'aborted' -and $r.manifest.outcome -eq 'bad-input') 'omitted explicit input accepted'
            if ($case[1] -like '*blind-fixture-x') { Assert ($r.manifest.abortReason -match 'Name the files explicitly') 'blind directory hint missing' }
            Assert (-not (Test-Path $env:GROK_STUB_TRACE)) 'empty packet launched stub'
        }
    } finally { Remove-Item env:GROK_STUB_TRACE -ErrorAction SilentlyContinue }
    'blind directory, sensitive artifact/context and directory with zero copied files abort without launch'
}
Check 'T-index: blind names collapsed to count' {
    Put "$fixture/src/reviewer-log.txt" 'blind log'
    $r=Run-Case 'index-omissions' @('-Artifacts',"$fixture/src")
    Assert ($r.code -eq 0) $r.stderr
    $text=[IO.File]::ReadAllText("$($r.manifest.packetPath)/_manifest.json")
    $index=$text | ConvertFrom-Json
    Assert (-not $text.Contains('blind-fixture-x') -and -not $text.Contains('reviewer-log') -and $index.blindOmitted -ge 2) 'blind names/patterns leaked in index'
    Assert ($index.blindOmitted -eq @($r.manifest.omissions | Where-Object { $_.reason -match 'blind exclusion:' }).Count) 'blind omission count wrong'
    Assert (@($r.manifest.omissions | Where-Object { $_.path -match 'reviewer-log.txt' }).Count -ge 1) 'external receipt lost blind name'
    'index has count only; external receipt retains paths and reasons'
}
Check 'T-index-scope: unrelated omissions stay out of the packet' {
    $unrelated=@("$fixture/zq7-unrelated-credentials.txt","$fixture/zq7-unrelated-tool")
    [IO.Directory]::CreateDirectory("$fixture/zq7-unrelated-tool/node_modules") | Out-Null
    Put "$fixture/zq7-unrelated-credentials.txt" 'unrelated sensitive file'
    Put "$fixture/zq7-unrelated-tool/node_modules/zq7-dependency.js" 'unrelated excluded file'
    try {
        $r=Run-Case 'index-scope'
        Assert ($r.code -eq 0) $r.stderr
        $packet=$r.manifest.packetPath
        $index=[IO.File]::ReadAllText("$packet/_manifest.json") | ConvertFrom-Json
        Assert (@($index.omissions).Count -eq 0) "unrelated omissions in index: $(@($index.omissions | ForEach-Object { $_.path }) -join ', ')"
        foreach ($file in Get-ChildItem -LiteralPath $packet -Recurse -Force) {
            $text=if ($file.PSIsContainer) { '' } else { [IO.File]::ReadAllText($file.FullName) }
            foreach ($name in '.env','.claude','zq7-unrelated','node_modules','zq7-dependency') {
                Assert (-not $file.Name.Contains($name) -and -not $text.Contains($name)) "unrelated name '$name' in packet file $($file.Name)"
            }
        }
        $receipt=@($r.manifest.omissions)
        Assert (@($receipt | Where-Object { $_.path -match '[\\/]\.env$' -and $_.reason -eq 'excluded sensitive filename' }).Count -eq 1) 'external receipt lost .env'
        Assert (@($receipt | Where-Object { $_.path -match '[\\/]zq7-unrelated-credentials\.txt$' -and $_.reason -eq 'excluded sensitive filename' }).Count -eq 1) 'external receipt lost sensitive file'
        Assert (@($receipt | Where-Object { $_.path -match '[\\/]zq7-unrelated-tool[\\/]node_modules$' -and $_.reason -match 'excluded directory: node_modules' }).Count -eq 1) 'external receipt lost excluded directory'
    } finally { Remove-Item -LiteralPath $unrelated -Recurse -Force -ErrorAction SilentlyContinue }
    'one-file packet, index included, names no unrelated .env, .claude, sensitive file or excluded directory; external receipt keeps them with reasons'
}
Check 'T-index-scope-dir: a requested directory keeps its own omissions' {
    $gitArgs=@('-C',$fixture,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','-c','core.hooksPath=NUL','-c','core.autocrlf=false')
    $tracked="$fixture/src/zq8-tracked-credentials.txt"
    [IO.Directory]::CreateDirectory("$fixture/src2") | Out-Null
    Put "$fixture/src/zq8-inscope-secret.txt" 'in-scope sensitive file'
    Put "$fixture/src2/zq8-sibling-secret.txt" 'prefix-sharing sibling'
    Put $tracked 'tracked before'
    & git @gitArgs add -- src/zq8-tracked-credentials.txt
    & git @gitArgs commit --quiet -m 'Fixture tracked sensitive file'
    if ($LASTEXITCODE -ne 0) { throw 'tracked fixture commit failed' }
    Put $tracked 'tracked after'
    try {
        $r=Run-Case 'index-scope-dir' @('-Artifacts',"$fixture/src")
        Assert ($r.code -eq 0) $r.stderr
        $packet=$r.manifest.packetPath
        $index=[IO.File]::ReadAllText("$packet/_manifest.json") | ConvertFrom-Json
        $shown=@($index.omissions)
        Assert (@($shown | Where-Object { $_.path -eq 'src/zq8-inscope-secret.txt' -and $_.reason -eq 'excluded sensitive filename' }).Count -eq 1) "in-scope inventory omission missing from index: $(@($shown | ForEach-Object { $_.path + '=' + $_.reason }) -join ', ')"
        Assert (@($shown | Where-Object { $_.path -eq 'src/zq8-tracked-credentials.txt' -and $_.reason -eq 'git diff: excluded sensitive filename' }).Count -eq 1) 'in-scope git omission missing from index'
        Assert (@($shown | Where-Object { $_.path -match 'zq8-sibling|src2' }).Count -eq 0) 'prefix-sharing sibling in index'
        foreach ($file in Get-ChildItem -LiteralPath $packet -Recurse -Force) {
            $text=if ($file.PSIsContainer) { '' } else { [IO.File]::ReadAllText($file.FullName) }
            Assert (-not $file.Name.Contains('zq8-sibling') -and -not $text.Contains('zq8-sibling')) "sibling name in packet file $($file.Name)"
        }
        Assert (@($r.manifest.omissions | Where-Object { $_.path -match '[\\/]src2[\\/]zq8-sibling-secret\.txt$' -and $_.reason -eq 'excluded sensitive filename' }).Count -eq 1) 'external receipt lost sibling'
    } finally {
        Remove-Item -LiteralPath "$fixture/src/zq8-inscope-secret.txt","$fixture/src2" -Recurse -Force -ErrorAction SilentlyContinue
        & git @gitArgs rm --quiet --force -- src/zq8-tracked-credentials.txt
        & git @gitArgs commit --quiet -m 'Remove tracked sensitive fixture'
    }
    'directory request: index keeps src/ inventory and git omissions with reasons; src2/ sibling only in the receipt'
}
Check 'T-scope-file: a named file does not admit former descendants' {
    $gitArgs=@('-C',$fixture,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','-c','core.hooksPath=NUL','-c','core.autocrlf=false')
    $item="$fixture/zq9-item"
    [IO.Directory]::CreateDirectory($item) | Out-Null
    Put "$item/zq9-old-child.txt" 'ZQ9-DELETED-MARKER'
    Put "$item/zq9-gone.pem" 'former key'
    & git @gitArgs add -- zq9-item/zq9-old-child.txt zq9-item/zq9-gone.pem
    & git @gitArgs commit --quiet -m 'Fixture directory to become a file'
    if ($LASTEXITCODE -ne 0) { throw 'directory fixture commit failed' }
    Remove-Item -LiteralPath $item -Recurse -Force
    Put $item 'ZQ9-NEW-FILE'
    try {
        $r=Run-Case 'scope-file' @('-Artifacts',$item)
        Assert ($r.code -eq 0) $r.stderr
        $packet=$r.manifest.packetPath
        Assert ([IO.File]::ReadAllText("$packet/files/zq9-item") -eq 'ZQ9-NEW-FILE') 'named file not delivered'
        Assert ([IO.File]::ReadAllText("$packet/_context/git-status.txt").Contains('?? zq9-item')) 'named file status missing'
        foreach ($file in Get-ChildItem -LiteralPath $packet -Recurse -Force) {
            $text=if ($file.PSIsContainer) { '' } else { [IO.File]::ReadAllText($file.FullName) }
            foreach ($name in 'zq9-old-child','zq9-gone','ZQ9-DELETED-MARKER') {
                Assert (-not $file.Name.Contains($name) -and -not $text.Contains($name)) "former descendant '$name' in packet file $($file.Name)"
            }
        }
        Assert (@($r.manifest.omissions | Where-Object { $_.path -eq 'zq9-item/zq9-old-child.txt' -and $_.reason -eq 'git diff: outside the requested paths' }).Count -eq 1) 'external receipt lost out-of-scope git path'
    } finally {
        Remove-Item -LiteralPath $item -Force -ErrorAction SilentlyContinue
        & git @gitArgs rm -r --quiet --cached -- zq9-item
        & git @gitArgs commit --quiet -m 'Remove directory fixture'
    }
    'file replacing a directory: file and its status delivered; deleted children absent from index, status, stat and diff; receipt keeps them'
}
Check 'T-pairhash: packet-only and normal with git context' {
    $a=Run-Case 'pairhash-packet'; $b=Run-Case 'pairhash-review' -Review
    Assert ($a.code -eq 0 -and $b.code -eq 0 -and $a.manifest.context.Count -eq 4 -and $b.manifest.context.Count -eq 4 -and $a.manifest.packetSha256 -eq $b.manifest.packetSha256) 'paired git evidence hash mismatch'
    'four git outputs in each build; hashes equal'
}
Check 'T-purge: unrelated old directories survive' {
    $old="$runs/unrelated-old"; [IO.Directory]::CreateDirectory($old) | Out-Null
    Put "$old/keep.txt" 'keep'
    (Get-Item $old).LastWriteTime=(Get-Date).AddHours(-25)
    $r=Run-Case 'purge-names'
    Assert ($r.code -eq 0 -and [IO.File]::ReadAllText("$old/keep.txt") -eq 'keep') 'unrelated old directory purged'
    'unrelated old folder survives; baseline also proves a matching stale run is removed safely'
}
Check 'T-packetonly-abort: secret packet removed' {
    $r=Run-Case 'packetonly-cleanup' @('-Artifacts',"$fixture/fake-key.txt")
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'secret-hit' -and $r.manifest.files.Count -gt 0 -and -not (Test-Path (Split-Path -Parent $r.manifest.packetPath))) 'aborted packet-only retained copied secret'
    $savedWrapper=$wrapper; $fault=Join-Path $testRoot 'runtime-fault.ps1'
    $source=[IO.File]::ReadAllText($wrapper)
    Put $fault ($source.Replace('Remove-RunFolder $runtime', "throw 'Injected raw capture cleanup failure.'"))
    try {
        $wrapper=$fault; $r=Run-Case 'packetonly-runtime-failure'
        Assert ($r.code -eq 1 -and $r.manifest.status -eq 'aborted' -and $r.manifest.outcome -eq 'bad-input' -and -not (Test-Path (Split-Path -Parent $r.manifest.packetPath))) 'raw cleanup failure retained successful packet status/container'
    } finally { $wrapper=$savedWrapper }
    'secret hit and injected raw-cleanup failure retain receipt/FAILED only; entire run container removed'
}
Check 'T-fix-edges: approval-relative filters, denied descendants and instruction names' {
    Put "$testRoot/outside-context.txt" 'not approved'
    $r=Run-Case 'outside-context' @('-ContextFiles',"$testRoot/outside-context.txt")
    Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0) 'context outside every root accepted'
    $root="$testRoot/out/project"
    foreach ($dir in @($root,"$root/a","$root/b","$root/build/denied")) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    Put "$root/a/AGENTS.md" 'Rule A'; Put "$root/b/AGENTS.md" 'Rule B'; Put "$root/review-card.tsx" 'source component'
    Put "$root/build/denied/work.txt" 'denied under excluded directory'
    $roots=$testConfig.approvedRoots; $denials=$testConfig.deniedRoots
    try {
        $testConfig.approvedRoots=@($roots)+@($root); Save-TestConfig
        $r=Run-Case 'relative-filters' @('-Artifacts',$root)
        Assert ($r.code -eq 0 -and $r.manifest.instructions.Count -eq 2) $r.stderr
        $names=@($r.manifest.instructions.packetName)
        Assert ('_instructions/a__AGENTS.md.txt' -in $names -and '_instructions/b__AGENTS.md.txt' -in $names) 'non-git rules collided'
        Assert (@($r.manifest.files | Where-Object { $_.packetPath -like '*review-card.tsx' }).Count -eq 1) 'source review-card.tsx filtered'
        $testConfig.deniedRoots=@($denials)+@("$root/build/denied"); Save-TestConfig
        $r=Run-Case 'excluded-denied-descendant' @('-Artifacts',$root)
        Assert ($r.code -eq 1 -and $r.manifest.outcome -eq 'not-approved' -and $r.manifest.files.Count -eq 0) 'excluded subtree concealed denied descendant'
    } finally { $testConfig.approvedRoots=$roots; $testConfig.deniedRoots=$denials; Save-TestConfig }
    $r=Run-Case 'missing-parent' @('-Out',"$results/no-parent/review.json")
    Assert ($r.code -eq 1 -and $r.stdout -match 'Output parent does not exist' -and (Read-Ledger)[-1].outcome -eq 'bad-input') 'missing output parent mislabeled'
    'outside context refused; out ancestor harmless; two no-git rules distinct; review-card.tsx copied; denied descendant wins; missing parent bad-input'
}
Check 'T-write-failed: partial review removed and raw output retained' {
    $savedWrapper=$wrapper
    $fault=Join-Path $testRoot 'write-fault.ps1'
    $source=[IO.File]::ReadAllText($wrapper)
    $needle='if ($Review) { $script:reviewFileCreated = $true }'
    Assert ($source.Contains($needle)) 'write fault seam changed'
    Put $fault ($source.Replace($needle, ($needle + "`n        if (`$Review) { `$stream.WriteByte(123); throw 'Injected write failure after partial output.' }")))
    try {
        $wrapper=$fault
        $r=Run-Case 'write-failed' -Review
        Assert ($r.code -eq 1 -and $r.manifest.status -eq 'failed' -and $r.manifest.outcome -eq 'write-failed' -and -not (Test-Path $r.out)) 'partial review survived or wrong receipt'
        $failed=[IO.File]::ReadAllText("$($r.out).FAILED.txt")
        Assert ($failed.Contains('Fixture review.') -and $failed.Contains('Injected write failure')) 'raw output lost'
    } finally { $wrapper=$savedWrapper }
    'test-only fault after file creation: failed/write-failed, no review, raw response in FAILED'
}
Check 'T-cleanup-warning: saved review survives cleanup exceptions' {
    $savedWrapper=$wrapper; $fault=Join-Path $testRoot 'cleanup-fault.ps1'
    $source=[IO.File]::ReadAllText($wrapper)
    $source=$source.Replace('Remove-SafeFolder $session.FullName $p', "throw 'Injected session cleanup failure.'")
    $source=$source.Replace('Remove-RunFolder $runContainer', "throw 'Injected run cleanup failure.'")
    Put $fault $source
    try {
        $wrapper=$fault; $r=Run-Case 'cleanup-warning' -Review
        Assert ($r.code -eq 0 -and $r.manifest.status -eq 'ok' -and $r.manifest.outcome -eq 'completed' -and (Test-Path $r.out) -and $r.stdout -match 'Session cleanup failed' -and $r.stdout -match 'Run cleanup failed') 'cleanup changed saved review outcome'
    } finally { $wrapper=$savedWrapper }
    'both injected cleanup errors warn; saved review remains ok/completed with exit 0'
}
Check 'T-mutex-fallback: lock failure still appends locally' {
    $mutex=New-Object Threading.Mutex($false,'Global\grok-review-ledger')
    $locked=$false
    try {
        $locked=$mutex.WaitOne(1000); Assert $locked 'cannot hold test mutex'
        $r=Run-Case 'mutex-fallback' @('-NoGitContext')
        Assert ($r.code -eq 0) $r.stderr
        $rows=@(Get-Content (Join-Path (Split-Path -Parent $wrapper) 'runs.local.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        Assert ($r.manifest.runId -in $rows.runId -and $r.stdout -match 'trying the local fallback') 'mutex failure skipped fallback'
    } finally { if ($locked) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
    'held global mutex times out; exclusive local append succeeds without changing exit code'
}
Check 'T-canonical-diff: traversal header cannot escape run root' {
    & {
        $ast=[Management.Automation.Language.Parser]::ParseFile($productionWrapper,[ref]$null,[ref]$null)
        foreach ($name in 'Full-Path','Is-Within','Relative-Path','Exclusion-Reason','Decode-GitPath','Filter-GitDiff') {
            $fn=$ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name },$true)
            . ([scriptblock]::Create($fn.Extent.Text))
        }
        $manifest=@{ repoRoot=$fixture }; $approvedRunRoot="$fixture\src"
        $reasons=New-Object 'System.Collections.Generic.List[string]'
        function Assert-NotDenied { param($Path) }
        function Blind-Reason { param($Path) return $null }
        function Has-ReparseAncestor { param($Path) return $false }
        function Add-Omission { param($Path,$Reason) $reasons.Add($Reason) }
        $diff="diff --git a/src/../../outside.txt b/src/../../outside.txt`n--- a/src/../../outside.txt`n+++ b/src/../../outside.txt`n@@ -1 +1 @@`n-old`n+outside"
        Assert (-not (Filter-GitDiff $diff) -and @($reasons | Where-Object { $_ -match 'outside approved run root' }).Count -gt 0) 'traversal header retained'
    }
    'recognized header with dot-dot path normalized and dropped as outside run root'
}
Check 'T-ordinal-hash: packet paths sort ordinally' {
    & {
        $ast=[Management.Automation.Language.Parser]::ParseFile($productionWrapper,[ref]$null,[ref]$null)
        $fn=$ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Save-PacketIndex' },$true)
        . ([scriptblock]::Create($fn.Extent.Text))
        function Write-Utf8 { param($Path,$Text) }
        $manifest=@{ files=@(@{packetPath='a.txt';sha256='a';bytes=1},@{packetPath='Z.txt';sha256='z';bytes=1}); omissions=@(); instructions=@(); context=@(); packetKB=0 }
        $runDir=$runs
        $culture=[Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::GetCultureInfo('en-US')
            Save-PacketIndex
            $sha=[Security.Cryptography.SHA256]::Create()
            try { $expected=([BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes("Z.txt:z`na.txt:a")))).Replace('-','').ToLowerInvariant() } finally { $sha.Dispose() }
            Assert ($manifest.packetSha256 -ceq $expected) 'hash used culture sorting (a before Z)'
        } finally { [Threading.Thread]::CurrentThread.CurrentCulture=$culture }
    }
    'Z precedes a despite en-US collation; hash matches explicit ordinal payload'
}
Check 'T-output-parent: unwritable reservation is bad-input' {
    $savedWrapper=$wrapper; $fault=Join-Path $testRoot 'parent-fault.ps1'
    $source=[IO.File]::ReadAllText($wrapper)
    $needle='function Write-NewUtf8([string]$Path, [string]$Text, [switch]$Review) {'
    Assert ($source.Contains($needle)) 'reservation fault seam changed'
    Put $fault ($source.Replace($needle,($needle+"`n    if (`$Text -eq '' -and `$Path.EndsWith('.manifest.json')) { throw [UnauthorizedAccessException]::new('Injected unwritable parent.') }")))
    try {
        $wrapper=$fault; $r=Run-Case 'parent-unwritable'
        Assert ($r.code -eq 1 -and $null -eq $r.manifest -and $r.stdout -match 'Output parent is not writable' -and (Read-Ledger)[-1].outcome -eq 'bad-input') 'unwritable parent mislabeled'
    } finally { $wrapper=$savedWrapper }
    'test-only access-denied reservation fault reports output parent and bad-input'
}

Check 'T-ledger: fields, all outcomes, concurrent lines and fallback' {
    $rows=Read-Ledger
    $fields=@('runId','timestamp','wrapperVersion','status','outcome','abortReason','pair','category','reason','repo','modelRequested','modelsReported','cliVersion','effort','web','timeoutSec','reviewSec','elapsedSec','packetKB','maxPacketKB','packetSha256','reportedCostUsd','out','retryOf','runRoot','configIsDefault')
    foreach ($row in $rows) {
        Assert (@($fields | Where-Object { $_ -notin $row.PSObject.Properties.Name }).Count -eq 0) 'ledger fields absent'
        Assert (-not $row.configIsDefault) 'test config attribution absent'
    }
    Assert (@($rows.runId | Select-Object -Unique).Count -eq $rows.Count) 'duplicate attempt ledger rows'
    foreach ($row in @($rows | Where-Object { $_.outcome -eq 'packet-only' })) {
        Assert ($null -eq $row.reviewSec -and $null -eq $row.reportedCostUsd -and $null -eq $row.cliVersion -and $null -eq $row.modelsReported) 'unreached CLI telemetry must be null'
    }
    foreach ($outcome in 'bad-input','out-exists','not-approved','secret-hit','too-large','packet-only','preflight-failed','timeout','cli-error','cancelled','empty','completed','write-failed') { Assert ($outcome -in $rows.outcome) "missing outcome ledger row: $outcome" }
    $p1=Start-Parallel 'ledger-a' "$results/ledger-a.json"; $p2=Start-Parallel 'ledger-b' "$results/ledger-b.json"
    Assert ((Finish-Parallel $p1) -eq 0 -and (Finish-Parallel $p2) -eq 0) 'parallel reviews failed'
    $new=Read-Ledger
    Assert ($new.Count -eq $rows.Count+2) 'parallel append lost or split a row'
    $originalLedger=$testConfig.ledgerPath
    $fallback=Join-Path (Split-Path -Parent $wrapper) 'runs.local.jsonl'
    $beforeCount=0; if (Test-Path $fallback) { $beforeCount=@(Get-Content $fallback).Count }
    try {
        Put "$results/ledger-blocker" 'file prevents parent directory creation'
        $testConfig.ledgerPath="$results/ledger-blocker/runs.jsonl"; Save-TestConfig
        $r=Run-Case 'ledger-fallback' @('-NoGitContext','-RetryOf','fixture-earlier-id')
        Assert ($r.code -eq 0 -and $r.manifest.retryOf -eq 'fixture-earlier-id') 'ledger failure changed packet status'
        $lines=@(Get-Content $fallback)
        Assert ($lines.Count -eq $beforeCount+1 -and ($lines[-1] | ConvertFrom-Json).outcome -eq 'packet-only') 'fallback line absent'
    } finally { $testConfig.ledgerPath=$originalLedger; Save-TestConfig }
    'one compressed line per attempt; all fields/outcomes; concurrent appends intact; fallback preserves exit status'
}

$report = "# Acceptance report`n`nPowerShell $($PSVersionTable.PSVersion)`n`n" + ($evidence -join "`n`n") + "`n`nResult: $($evidence.Count - $failures)/$($evidence.Count) checks passed.`n"
Put $ReportPath $report
Write-Output "Result: $($evidence.Count - $failures)/$($evidence.Count) checks passed."
Write-Output "Report: $ReportPath"
} finally {
    foreach ($key in $savedTestEnvironment.Keys) {
        if ($null -eq $savedTestEnvironment[$key]) { Remove-Item "env:$key" -ErrorAction SilentlyContinue }
        else { Set-Item "env:$key" $savedTestEnvironment[$key] }
    }
}
if ($failures) { exit 1 }
exit 0
