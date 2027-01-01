# Whether a repository's own workflows run clippy and the tests on every pull request, so that a local build may leave them out.
#
# Read are the workflow files, line by line: Windows PowerShell has no YAML reader. Whatever this reader is not sure of
# counts as "no", because a wrong "no" costs a build some time and a wrong "yes" costs a check that nobody misses.

function Read-WorkflowBlock {
    <#
    .SYNOPSIS
    The keys at the top of a block of YAML lines, in order: Key, Value (behind the colon) and Lines (what is indented below).
    .DESCRIPTION
    A line in a key's place that is not understood ends the reading of the file: it could be a condition. So does a value that
    goes on in the next line, which YAML adds to it: an option there can change what a command does.
    #>
    param([string[]]$Lines)
    $found = New-Object System.Collections.Generic.List[object]
    $depth = -1; $entry = $null
    foreach ($line in $Lines) {
        if ($line -notmatch '\S') { if ($entry) { $entry.Lines.Add('') }; continue }
        $indent = $line.Length - $line.TrimStart(' ').Length
        if ($depth -lt 0) { $depth = $indent }
        # The items of a list may stand below their key without an indent of their own.
        if ($indent -le $depth -and -not ($entry -and $indent -eq $depth -and $line -match '^ *- ')) {
            $entry = $null
            if ($line -match '^ *(["'']?)([\w.-]+)\1:(?: +(.*?))? *$') {
                $entry = [pscustomobject]@{ Key = $Matches[2]; Value = [string]$Matches[3]; Lines = New-Object System.Collections.Generic.List[string] }
                $found.Add($entry)
            } elseif ($line -notmatch '^(---|\.\.\.) *$') { throw "not understood: $line" }
        } elseif ($entry) { $entry.Lines.Add($line) }
    }
    foreach ($entry in $found) {
        if ($entry.Value -and $entry.Value -notmatch '^([|>][+\d-]*$|[\[{])' -and @($entry.Lines -match '\S').Count) { throw "not understood: $($entry.Key)" }
    }
    return $found.ToArray()
}

function Get-GateCommandKind {
    <#
    .SYNOPSIS
    'clippy' or 'tests' for a cargo command that judges the whole workspace, else nothing.
    .DESCRIPTION
    Every word must be known here, and plain: a variable could hold any option. A filter, one package, one target or --no-run
    would leave something out, and a variable set in front of cargo could allow the warnings again.
    #>
    param([string]$Command)
    if ($Command -notmatch '^\s*cargo(\.exe)?\s+(\+[\w.-]+\s+)?(clippy|test|nextest\s+run)(\s.*)?$') { return }
    $kind = if ($Matches[3] -eq 'clippy') { 'clippy' } else { 'tests' }
    $own, $behind = "$($Matches[4]) " -split '\s--\s', 2
    $known = '--(workspace|all|locked|frozen|offline|all-targets|all-features|tests|no-fail-fast|keep-going|no-deps|release|quiet|verbose)|-q|-v+' +
        '|(--(features|manifest-path|profile|jobs|test-threads|color|message-format)|-F|-j)(=|\s+)[\w./][\w.,/:+-]*'
    if ($own -notmatch "^(\s+($known))*\s*$") { return }
    if ($kind -eq 'clippy' -and $behind -match '(-[WA]|--(warn|allow))\s*(warnings|clippy::all)\b') { return }
    if ($kind -eq 'clippy') { if ($behind -notmatch '^\s*((-[DWA]|--(deny|warn|allow))\s*[\w:-]+\s+)*(-D|--deny)\s*warnings(\s+(-[DWA]|--(deny|warn|allow))\s*[\w:-]+)*\s*$') { return } }
    elseif ("$behind" -notmatch '^\s*((--nocapture|--test-threads(=|\s+)\d+)\s*)*$') { return }
    return $kind
}

function Get-EnforcedStatement {
    <#
    .SYNOPSIS
    The commands of a step's script that run in any case and whose failure fails the step. Nothing when that is not sure.
    .DESCRIPTION
    The last statement counts in every shell, with each part of an && chain: its exit code is the step's. One before it counts
    only in a shell that stops at the first error, and not as a part of a chain: there a failure on the left of && goes unseen.
    #>
    param([string]$Script, [bool]$StopsAtError)
    $lines = @($Script -split "`n" -match '\S')
    # Programs, which cannot change the shell that runs the next line, and the few commands of the shell that leave it as it is.
    # Every other word ends the reading: a list of the harmful ones is never whole.
    $harmless = 'cargo(\.exe)?|rustup|rustc|echo|printf|true|test|\[|mkdir|cp|ls|cat|git(?=\s+(config|diff|log|status|rev-parse|ls-files|--version)\b)|sudo|apt-get|curl|uv|python3?|npm|node|cmake|' +
        'Write-Host|set(\s+-([eux]+|[eux]*o\s+pipefail))+(?=\s*$)'
    $sure = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $lines.Count; $i++) {
        # Text over several lines, a document in the script, a function, a block.
        if (@($lines[$i] -split '"').Count % 2 -eq 0 -or @($lines[$i] -split "'").Count % 2 -eq 0 -or $lines[$i] -match '<<|@["'']|[{}()]') { return }
        # A ; or && inside quotes parts nothing, and nobody here knows what an escape makes of the sign behind it.
        if ($lines[$i] -match '[\\`]' -or @([regex]::Matches($lines[$i], '"[^"]*"|''[^'']*''') -match '[;&|]').Count) { return }
        $statements = @($lines[$i] -split ';' -match '\S')
        for ($j = 0; $j -lt $statements.Count; $j++) {
            foreach ($part in $statements[$j] -split '&&|\|\|') {
                if ($part -cnotmatch "^\s*($harmless)(\s|$)") { return }
            }
            $last = $i -eq $lines.Count - 1 -and $j -eq $statements.Count - 1
            # Behind || a failure is forgiven, and behind a single & it is never seen.
            if ($statements[$j] -match '\|\||(?<!&)&(?!&)') { continue }
            [string[]]$parts = $statements[$j] -split '&&'
            if ($last -or ($StopsAtError -and $parts.Count -eq 1)) { $sure.AddRange($parts) }
        }
    }
    return $sure.ToArray()
}

function Test-OwnCheckout {
    <#
    .SYNOPSIS
    False when a step of this action puts other files than those of the pull request on the machine.
    .DESCRIPTION
    actions/checkout takes the pull request unless it is told otherwise, by a ref or a repository. A folder of its own for the other files
    is no excuse: it can be the folder of the workspace.
    #>
    param([object[]]$Keys)
    $action = [string]($Keys | Where-Object { $_.Key -ceq 'uses' } | ForEach-Object { $_.Value })
    if ($action -notmatch '^["'']?actions/checkout@') { return $true }
    $with = [string]($Keys | Where-Object { $_.Key -ceq 'with' } | ForEach-Object { "$($_.Value)`n$($_.Lines -join "`n")" })
    # No name of a branch: the base repository can have one of the same name, and a pull request from a fork then checks that.
    $known = 'github\.(event\.pull_request\.head\.(sha|repo\.full_name)|sha|ref|repository)'
    foreach ($value in [regex]::Matches($with, '(?m)(?:^|[\s{,"''])(?:ref|repository)["'']?\s*:[ ]*(.*)$')) {
        if ($value.Groups[1].Value -cnotmatch "^[`"']?\`$\{\{\s*$known(\s*\|\|\s*$known)*\s*\}\}[`"']?\s*$") { return $false }
    }
    # Without a ref, another repository gives its default branch.
    if ($with -cmatch 'head\.repo\.full_name' -and $with -cnotmatch '(?m)(^|[\s{,"''])ref["'']?\s*:') { return $false }
    return $true
}

function Get-RunDefault {
    <#
    .SYNOPSIS
    The shell and the working-directory that a workflow or a job sets for all its steps. What stands in one line ends the reading.
    #>
    param([object[]]$Keys)
    $found = @{}
    foreach ($default in $Keys | Where-Object { $_.Key -ceq 'defaults' }) {
        if ($default.Value) { throw 'not understood: defaults' }
        foreach ($run in Read-WorkflowBlock $default.Lines) {
            if ($run.Value) { throw 'not understood: defaults' }
            foreach ($setting in Read-WorkflowBlock $run.Lines) {
                if (@($setting.Lines -match '\S').Count) { throw "not understood: $($setting.Key)" }
                $found[$setting.Key] = $setting.Value
            }
        }
    }
    return $found
}

function Get-WorkflowGateStep {
    <#
    .SYNOPSIS
    The clippy and test runs of a workflow file on every pull request to the main branch: Kind, Command, Folder in the repository.
    .DESCRIPTION
    Left out is everything that may not run or may not fail: a trigger with paths or types, a job or step with a condition or
    with continue-on-error, a job that needs such a job, a called workflow, a shell of its own, and a command in a script with
    control flow, in a job that checks out something else, in a pipe, behind ||, or with a value that only the run knows. Two conditions of a job are known to be harmless: one that keeps
    out pull requests from forks, and one that lets it run after a failed job.
    #>
    param([string]$Path)
    $text = [IO.File]::ReadAllLines($Path)
    if (@($text -match "`t").Count -or @($text -match 'FLAGS.*(cap-lints|-A|--allow|\$)').Count) { return }
    # An alias stands for text from another place.
    if (@($text -match '(^ *|[:,\[{-] +)[&*][\w-]+ *($|[,\]}{#])').Count) { return }
    # Flags that go on in the next line: what stands there could allow the warnings.
    $plain = @($text -match '\S')
    for ($i = 0; $i -lt $plain.Count - 1; $i++) {
        if ($plain[$i] -match '^( *).*FLAGS' -and $plain[$i + 1] -match "^$($Matches[1]) +\S") { return }
    }
    $workflow = @(Read-WorkflowBlock (@($text) -replace '(^|\s)#.*$', ''))
    $on = @($workflow | Where-Object { $_.Key -ceq 'on' }); $jobs = @($workflow | Where-Object { $_.Key -ceq 'jobs' })
    if ($on.Count -ne 1 -or $jobs.Count -ne 1) { return }

    if ($on[0].Value) { if ($on[0].Value -cnotmatch '^\[?([\w ,-]*[ ,])?pull_request([ ,][\w ,-]*)?\]?$') { return } }
    elseif (-not @($on[0].Lines -cmatch '^ *- +pull_request *$').Count) {
        $trigger = @((Read-WorkflowBlock $on[0].Lines) | Where-Object { $_.Key -ceq 'pull_request' })
        if ($trigger.Count -ne 1 -or $trigger[0].Value) { return }
        foreach ($filter in Read-WorkflowBlock $trigger[0].Lines) {
            if ($filter.Key -cne 'branches' -or "$($filter.Value) $($filter.Lines -join ' ')" -match '!') { return }
            if ("$($filter.Value) $($filter.Lines -join ' ')" -cnotmatch '(^|[\s\[,"''])(main|master|\*\*?)($|[\s\],"''])') { return }
        }
    }

    $defaults = Get-RunDefault $workflow
    $ownPullRequest = "github.event_name!='pull_request'||github.event.pull_request.head.repo.full_name==github.repository"
    $sure = @{}; $needs = @{}; $steps = @{}; $folders = @{}; $shells = @{}; $linux = @{}
    foreach ($job in Read-WorkflowBlock $jobs[0].Lines) {
        # A job in one line: its condition would go unseen, and so would the jobs that need it.
        if ($job.Value) { return }
        $keys = @(Read-WorkflowBlock $job.Lines)
        $when = [string]($keys | Where-Object { $_.Key -ceq 'if' } | ForEach-Object { "$($_.Value)$($_.Lines -join ' ')" -replace '^\$\{\{|\}\}$|\s', '' })
        $always = $when -cin 'always()', '!cancelled()'
        $sure[$job.Key] = ($always -or -not $when -or $when -ceq $ownPullRequest) -and -not @($keys | Where-Object { $_.Key -cin 'continue-on-error', 'uses', 'environment' }).Count
        $needs[$job.Key] = @($keys | Where-Object { $_.Key -ceq 'needs' -and -not $always } | ForEach-Object { "$($_.Value) $($_.Lines -join ' ')" -split '[^\w-]+' -ne '' -ne '-' })
        $steps[$job.Key] = @($keys | Where-Object { $_.Key -ceq 'steps' } | ForEach-Object { $_.Lines })
        $own = Get-RunDefault $keys
        $shells[$job.Key] = @($own['shell'], $defaults['shell'], '' -ne $null)[0]
        # GitHub takes bash -e where nothing else is said, but PowerShell on Windows, which goes on after a failed program.
        $on = [string]($keys | Where-Object { $_.Key -ceq 'runs-on' } | ForEach-Object { "$($_.Value) $($_.Lines -join ' ')" })
        $linux[$job.Key] = $on -match '\b(ubuntu|linux)\b' -and $on -notmatch '\$|windows'
        $folders[$job.Key] = @($own['working-directory'], $defaults['working-directory'], '.' -ne $null)[0]
    }
    do {
        $dropped = @($sure.Keys | Where-Object { $sure[$_] -and @($needs[$_] | Where-Object { -not $sure[$_] }).Count })
        foreach ($name in $dropped) { $sure[$name] = $false }
    } while ($dropped.Count)

    foreach ($name in $sure.Keys | Where-Object { $sure[$_] }) {
        $items = New-Object System.Collections.Generic.List[object]; $depth = -1
        foreach ($line in $steps[$name]) {
            if ($line -match '^( *)- (.*)$' -and ($depth -lt 0 -or $Matches[1].Length -eq $depth)) {
                $depth = $Matches[1].Length; $items.Add((New-Object System.Collections.Generic.List[string])); $line = "$($Matches[1])  $($Matches[2])"
            }
            if ($items.Count) { $items[$items.Count - 1].Add($line) }
        }
        if (@($items | Where-Object { -not (Test-OwnCheckout @(Read-WorkflowBlock $_)) }).Count) { continue }
        # A script of any step can put other files there for the ones behind it: every git in the job is one that only looks.
        if (@($steps[$name] -cnotmatch '^ *(- +)?name: ' -cmatch '(^|[^\w./-])git(\.exe)?(?=["'']?(\s|$))(?!\s+(config|diff|log|status|rev-parse|ls-files|fetch|--version)\b)').Count) { continue }
        foreach ($item in $items) {
            $keys = @(Read-WorkflowBlock $item)
            $run = @($keys | Where-Object { $_.Key -ceq 'run' })
            if ($run.Count -ne 1 -or @($keys | Where-Object { $_.Key -cin 'if', 'continue-on-error' }).Count) { continue }
            $in = @($keys | Where-Object { $_.Key -ceq 'working-directory' } | ForEach-Object { $_.Value })
            $folder = (@($in) + $folders[$name])[0].Trim('"', "'")
            $script = if ($run[0].Value -match '^\|') { ($run[0].Lines -join "`n") -replace '[\\`]\n', ' ' }
            elseif ($run[0].Value -match '^>') { $run[0].Lines -join ' ' } else { $run[0].Value.Trim('"', "'") }
            $shell = (@($keys | Where-Object { $_.Key -ceq 'shell' } | ForEach-Object { $_.Value }) + $shells[$name])[0].Trim('"', "'")
            if ($shell -cnotin '', 'bash', 'sh', 'pwsh', 'powershell') { continue }
            foreach ($command in Get-EnforcedStatement $script ($shell -cin 'bash', 'sh' -or (-not $shell -and $linux[$name]))) {
                $kind = Get-GateCommandKind $command
                if ($kind) { [pscustomobject]@{ Kind = $kind; Command = $command.Trim(); Folder = $folder } }
            }
        }
    }
}

function Get-ActiveWorkflow {
    <#
    .SYNOPSIS
    What GitHub says of a repository's workflows: @{ Active = paths }, or nothing without an answer.
    .DESCRIPTION
    A workflow that is switched off on GitHub looks the same in a checkout, and so does a repository without Actions. The answer
    is kept for a day, so at most one build a day waits for it, and never longer than five seconds.
    #>
    param([string]$Root)
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $gh = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git -or -not $gh -or -not $env:LOCALAPPDATA) { return $null }
    $url = [string](& $git.Source -C $Root config --get remote.origin.url 2>$null)
    if ($url -notmatch 'github\.com[:/]([\w.-]+/[\w.-]+?)(\.git)?/?$') { return $null }
    $repository = $Matches[1]
    $file = [IO.Path]::Combine($env:LOCALAPPDATA, 'CargoTools', 'workflows', ($repository -replace '/', '.') + '.txt')
    if ([IO.File]::Exists($file) -and [IO.File]::GetLastWriteTimeUtc($file) -gt [datetime]::UtcNow.AddDays(-1)) {
        return @{ Active = [string[]][IO.File]::ReadAllLines($file) }
    }
    $questions = "api repos/$repository/actions/permissions --jq .enabled",
    "api `"repos/$repository/actions/workflows?per_page=100`" --jq `".workflows[]|select(.state==\`"active\`")|.path`""
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $answers = New-Object System.Collections.Generic.List[string]
        foreach ($question in $questions) {
            $start = New-Object System.Diagnostics.ProcessStartInfo $gh.Source, $question
            $start.UseShellExecute = $false; $start.CreateNoWindow = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
            $process = [System.Diagnostics.Process]::Start($start)
            $answer = $process.StandardOutput.ReadToEndAsync(); $null = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit([Math]::Max(1, 5000 - $clock.ElapsedMilliseconds))) { $process.Kill(); return $null }
            if ($process.ExitCode -ne 0 -or -not $answer.Wait(1000)) { return $null }
            $answers.Add($answer.Result.Trim())
        }
        [string[]]$active = @(if ($answers[0] -ceq 'true') { $answers[1] -split '\r?\n' -ne '' })
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
        [IO.File]::WriteAllLines($file, $active)
        return @{ Active = $active }
    } catch { return $null }
}

function Find-RepositoryGate {
    <#
    .SYNOPSIS
    The workflow files that run clippy and the tests of this workspace on every pull request, or why there is no such file.
    .OUTPUTS
    @{ Files = the files, empty when in doubt; Why = the reason in words }
    #>
    param([string]$Workspace, [string]$Root)
    $none = 'no workflow here is known to run clippy and the tests on every pull request'
    $folder = [IO.Path]::Combine($Root, '.github', 'workflows')
    if (-not [IO.Directory]::Exists($folder)) { return @{ Files = @(); Why = $none } }
    $manifest = [IO.File]::ReadAllText([IO.Path]::Combine($Workspace, 'Cargo.toml'))
    # At a workspace with a package of its own, cargo takes only that package unless it is told otherwise.
    $all = $manifest -match '(?m)^\s*\[workspace\]' -and $manifest -match '(?m)^\s*(\[package\]|default-members\s*=)'
    $nextest = [IO.Path]::Combine($Workspace, '.config', 'nextest.toml')
    $filtered = [IO.File]::Exists($nextest) -and [IO.File]::ReadAllText($nextest) -match '(?m)^\s*default-filter\s*='
    $clippy = @(); $tests = @()
    foreach ($file in [IO.Directory]::GetFiles($folder)) {
        if ($file -notmatch '\.ya?ml$') { continue }
        try { $commands = @(Get-WorkflowGateStep $file) } catch { continue }
        foreach ($step in $commands) {
            $in = [IO.Path]::Combine($Root, $step.Folder)
            if ($step.Command -match '\s--manifest-path(=|\s+)(\S+)') { $in = [IO.Path]::GetDirectoryName([IO.Path]::Combine($in, $Matches[2].Trim('"', "'"))) }
            if ([IO.Path]::GetFullPath($in).TrimEnd('\', '/') -ne $Workspace -or ($all -and $step.Command -notmatch '\s--(workspace|all)(\s|$)')) { continue }
            if ($step.Command -match '\snextest\s' -and $filtered) { continue }
            $name = '.github/workflows/' + [IO.Path]::GetFileName($file)
            if ($step.Kind -eq 'clippy') { $clippy += $name } else { $tests += $name }
        }
    }
    if (-not $clippy.Count -or -not $tests.Count) { return @{ Files = @(); Why = $none } }
    $state = Get-ActiveWorkflow $Root
    if (-not $state) { return @{ Files = @(); Why = 'GitHub did not say whether the workflows are switched on' } }
    $clippy = @($clippy | Where-Object { $_ -cin $state.Active }); $tests = @($tests | Where-Object { $_ -cin $state.Active })
    if (-not $clippy.Count -or -not $tests.Count) { return @{ Files = @(); Why = 'the workflow with clippy or the tests is not active on GitHub' } }
    $both = @($clippy | Where-Object { $_ -cin $tests })
    [string[]]$files = if ($both.Count) { $both[0] } else { $clippy[0], $tests[0] }
    return @{ Files = $files; Why = "$($files -join ' and ') runs clippy and the tests on every pull request" }
}
