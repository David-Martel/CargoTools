#Requires -Modules Pester
# Use only TestDrive. Never import the user's queue or launch a compiler.
BeforeAll {
    $script:queue = New-Module -ArgumentList (Join-Path $PSScriptRoot '../Private/BuildQueue.ps1') -ScriptBlock {
        param($Source)
        Set-StrictMode -Version Latest
        . $Source
    }
    function New-TicketFixture([int]$Owner, [datetime]$Created, [switch]$Old, [switch]$Broken) {
        $path = Join-Path $TestDrive "tickets/request_${Owner}_$([guid]::NewGuid()).json"
        $content = if ($Broken) { '{' } else {
            @{
                CreatedUtc = $Created.ToUniversalTime().ToString('o')
                Pid = $Owner
                Command = 'test'
                WorkingDir = $TestDrive
                Hostname = [Environment]::MachineName
                Args = @('test')
            } | ConvertTo-Json
        }
        [IO.File]::WriteAllText($path, $content)
        if ($Old) { [IO.File]::SetLastWriteTimeUtc($path, [datetime]::UtcNow.AddHours(-6)) }
        $path
    }
}

Describe 'Build queue owner lifetime' {
    BeforeEach {
        $null = [IO.Directory]::CreateDirectory((Join-Path $TestDrive 'tickets'))
    }

    # Protects long builds. Detects overbooking from mtime alone and leaks after owner exit.
    # Needs Pester TestDrive and the current PID. Breadcrumb: Private/BuildQueue.ps1 Remove-StaleCargoQueueTickets.
    It 'keeps an old live ticket while pruning an exited owner' {
        $held = New-TicketFixture $PID ([datetime]::UtcNow) -Old
        $dead = New-TicketFixture ([int]::MaxValue) ([datetime]::UtcNow)
        & $script:queue { param($Root) Remove-StaleCargoQueueTickets $Root } $TestDrive | Should -Be 1
        Test-Path -LiteralPath $held | Should -BeTrue
        Test-Path -LiteralPath $dead | Should -BeFalse
    }

    # Protects queue progress after PID reuse. Detects an unrelated newer process inheriting a reservation.
    # Needs the current process start time. Breadcrumb: Private/BuildQueue.ps1 Test-CargoQueuePidActive.
    It 'rejects an owner that started after ticket creation' {
        $past = (Get-Process -Id $PID).StartTime.ToUniversalTime().AddHours(-1)
        $orphan = New-TicketFixture $PID $past
        & $script:queue { param($Root) Remove-StaleCargoQueueTickets $Root } $TestDrive | Should -Be 1
        Test-Path -LiteralPath $orphan | Should -BeFalse
    }

    # Protects head-of-line progress. Detects a partial ticket blocking the queue after the writer exits.
    # Needs TestDrive and a nonexistent PID. Breadcrumb: Private/BuildQueue.ps1 Remove-StaleCargoQueueTickets.
    It 'releases a truncated ticket immediately when its filename identifies an exited writer' {
        $abandoned = New-TicketFixture ([int]::MaxValue) ([datetime]::UtcNow) -Broken
        & $script:queue { param($Root) Remove-StaleCargoQueueTickets $Root } $TestDrive | Should -Be 1
        Test-Path -LiteralPath $abandoned | Should -BeFalse
    }

    # Protects concurrent writers. Detects premature removal of partial JSON and indefinite orphan retention.
    # Needs only TestDrive. Breadcrumb: Private/BuildQueue.ps1 Read-CargoQueueTicket.
    It 'keeps a live malformed ticket and grants unknown owners only the stale grace period' {
        $partial = New-TicketFixture $PID ([datetime]::UtcNow) -Broken
        $active = New-TicketFixture $PID ([datetime]::UtcNow) -Broken -Old
        $unknown = New-TicketFixture 0 ([datetime]::UtcNow) -Broken
        $broken = New-TicketFixture 0 ([datetime]::UtcNow) -Broken -Old
        & $script:queue { param($Root) Remove-StaleCargoQueueTickets $Root } $TestDrive | Should -Be 1
        Test-Path -LiteralPath $partial | Should -BeTrue
        Test-Path -LiteralPath $active | Should -BeTrue
        Test-Path -LiteralPath $unknown | Should -BeTrue
        Test-Path -LiteralPath $broken | Should -BeFalse
    }
}
