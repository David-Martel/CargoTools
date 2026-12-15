#Requires -Modules Pester
<#
.SYNOPSIS
Contract tests for GitHub Actions workflow concurrency groups on push-triggered workflows.
.DESCRIPTION
Protects: main and tag push workflow runs in CargoTools from being cancelled by concurrent merges or rapid pushes
(merge-autopilot Failure Mode #1).
Detects: a workflow triggered on `push` that uses `cancel-in-progress: true` or shares a `github.ref` concurrency
group across pushes (which makes GitHub Actions cancel pending push runs even when `cancel-in-progress` is false).
Needs: only the repository's `.github/workflows/*.yml` files; no network or GitHub API.
Breadcrumb: .github/workflows/pester.yml.
#>

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:WorkflowDir = Join-Path $script:RepoRoot '.github\workflows'

    function script:Test-PushWorkflowConcurrencyContract {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)]
            [string]$YamlText
        )

        $reasons = [System.Collections.Generic.List[string]]::new()

        $triggersOnPush = $YamlText -match '(?ms)^on:\s*$.*?^\s{2}push:'
        if (-not $triggersOnPush) {
            return [pscustomobject]@{ Valid = $true; Reasons = @() }
        }

        if ($YamlText -notmatch '(?ms)^concurrency:\s*\r?\n(?<body>(?:[ \t]+[^\r\n]*\r?\n?)*)') {
            return [pscustomobject]@{ Valid = $true; Reasons = @() }
        }

        $body = $Matches['body']
        $groupMatch = [regex]::Match($body, '(?m)^\s+group:\s*(.+?)\s*$')
        $cancelMatch = [regex]::Match($body, '(?m)^\s+cancel-in-progress:\s*(.+?)\s*$')

        if (-not $groupMatch.Success) {
            $reasons.Add('concurrency block is missing a group expression')
        } else {
            $groupExpr = $groupMatch.Groups[1].Value.Trim()
            if ($groupExpr -match 'github\.ref\b' -and $groupExpr -notmatch "github\.event_name\s*==\s*'pull_request'") {
                $reasons.Add("push workflow concurrency group '$groupExpr' shares github.ref across pushes (cancels pending main runs)")
            }
            if ($groupExpr -notmatch 'github\.sha\b' -and $groupExpr -notmatch 'github\.run_id\b') {
                $reasons.Add("push workflow concurrency group '$groupExpr' must isolate non-PR runs with github.sha or github.run_id")
            }
        }

        if (-not $cancelMatch.Success) {
            $reasons.Add('concurrency block is missing cancel-in-progress')
        } else {
            $cancelExpr = $cancelMatch.Groups[1].Value.Trim()
            if ($cancelExpr -match '^true\b') {
                $reasons.Add('push workflow must not set unconditional cancel-in-progress: true')
            }
            if ($cancelExpr -notmatch "github\.event_name\s*==\s*'pull_request'" -and $cancelExpr -notmatch '^false\b') {
                $reasons.Add("push workflow cancel-in-progress '$cancelExpr' must scope cancellation to pull_request events")
            }
        }

        return [pscustomobject]@{
            Valid   = ($reasons.Count -eq 0)
            Reasons = @($reasons)
        }
    }
}

Describe 'GitHub Actions push workflow concurrency contract' {
    Context 'Contract evaluator controls' {
        It 'Rejects unconditional cancel-in-progress: true with github.ref (negative control)' {
            $bad = @'
name: Bad
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
concurrency:
  group: pester-${{ github.ref }}
  cancel-in-progress: true
'@
            $res = Test-PushWorkflowConcurrencyContract -YamlText $bad
            $res.Valid | Should -BeFalse
            ($res.Reasons -join '; ') | Should -Match 'github\.ref'
            ($res.Reasons -join '; ') | Should -Match 'cancel-in-progress: true'
        }

        It 'Rejects shared github.ref fallback even when cancel-in-progress is PR-scoped (negative control)' {
            $badRef = @'
name: BadRef
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
concurrency:
  group: pester-${{ github.event.pull_request.number || github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
'@
            $res = Test-PushWorkflowConcurrencyContract -YamlText $badRef
            $res.Valid | Should -BeFalse
            ($res.Reasons -join '; ') | Should -Match 'github\.ref'
        }

        It 'Accepts PR-scoped cancellation with github.sha push isolation (positive control)' {
            $good = @'
name: Good
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
concurrency:
  group: pester-${{ github.event.pull_request.number || github.sha }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
'@
            $res = Test-PushWorkflowConcurrencyContract -YamlText $good
            $res.Valid | Should -BeTrue
            $res.Reasons | Should -BeNullOrEmpty
        }
    }

    Context 'Repository workflows' {
        It 'Finds at least one workflow file under .github/workflows (non-vacuous positive control)' {
            $files = @(Get-ChildItem -LiteralPath $script:WorkflowDir -Filter '*.y*ml' -File)
            $files.Count | Should -BeGreaterThan 0
        }

        It 'Never cancels main or tag push runs in any push-triggered workflow' {
            $files = @(Get-ChildItem -LiteralPath $script:WorkflowDir -Filter '*.y*ml' -File)
            foreach ($wf in $files) {
                $yaml = Get-Content -LiteralPath $wf.FullName -Raw -Encoding UTF8
                $res = Test-PushWorkflowConcurrencyContract -YamlText $yaml
                $res.Valid | Should -BeTrue -Because "$($wf.Name): $($res.Reasons -join '; ')"
            }
        }
    }
}
