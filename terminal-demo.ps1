# Runs the actual lab commands in a visible PowerShell console.
# Capture mode waits for a file gate between stages so screenshots can be taken.
param([switch]$Capture)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$Host.UI.RawUI.WindowTitle = 'PostgreSQL HA - LIVE PowerShell Demo'
try {
    $buffer = $Host.UI.RawUI.BufferSize
    $buffer.Width = 140
    $buffer.Height = 3000
    $Host.UI.RawUI.BufferSize = $buffer
    $size = $Host.UI.RawUI.WindowSize
    $size.Width = 140
    $size.Height = 40
    $Host.UI.RawUI.WindowSize = $size
} catch { Write-Verbose $_ }
$captureRoot = Join-Path $PSScriptRoot 'docs/evidence/terminal'
New-Item -ItemType Directory -Force -Path $captureRoot | Out-Null
$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
$runRoot = Join-Path $captureRoot $runId
New-Item -ItemType Directory -Path $runRoot | Out-Null
Set-Content -LiteralPath (Join-Path $captureRoot 'current-run.txt') -Value $runId

function Show-Stage([string]$Name) {
    Clear-Host
    Write-Host "POSTGRESQL HA | LIVE POWERSHELL | $Name" -ForegroundColor Cyan
    Write-Host (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')
    Write-Host "Working directory: $PSScriptRoot"
    Write-Host ''
}
function Wait-Capture([string]$Name) {
    Set-Content -LiteralPath (Join-Path $runRoot 'stage.txt') -Value $Name
    if ($Capture) {
        Write-Host "`n[Paused for screenshot: $Name]" -ForegroundColor DarkGray
        $gate = Join-Path $runRoot "$Name.continue"
        while (-not (Test-Path -LiteralPath $gate)) { Start-Sleep -Milliseconds 500 }
    } else { Read-Host 'Press Enter to continue' | Out-Null }
}
function Run-Checked([string[]]$DockerArgs) {
    & docker @DockerArgs
    if ($LASTEXITCODE -ne 0) { throw 'Docker command failed.' }
}
try {
    Start-Transcript -LiteralPath (Join-Path $runRoot 'transcript.txt') | Out-Null
    Show-Stage '01 - CLUSTER BEFORE FAILOVER'
    Write-Host 'PS> docker compose ps --format "table {{.Service}}\t{{.Status}}"' -ForegroundColor Yellow
    Run-Checked -DockerArgs @('compose', 'ps', '--format', 'table {{.Service}}\t{{.Status}}')
    Write-Host 'PS> docker compose exec -T pg1 patronictl -c /etc/patroni/patroni.yml list' -ForegroundColor Yellow
    Run-Checked -DockerArgs @('compose','exec','-T','pg1','patronictl','-c','/etc/patroni/patroni.yml','list')
    Wait-Capture '01-before'

    Show-Stage '02 - SQL THROUGH HAPROXY'
    $query = "SELECT now(), inet_server_addr(), pg_is_in_recovery(); CREATE TABLE IF NOT EXISTS public.teacher_demo(id int PRIMARY KEY, note text); INSERT INTO public.teacher_demo VALUES (1, 'hello from LIVE terminal') ON CONFLICT (id) DO UPDATE SET note=EXCLUDED.note; SELECT * FROM public.teacher_demo;"
    Write-Host 'PS> .\lab.ps1 sql -Query $query' -ForegroundColor Yellow
    Write-Host ('$query = ' + $query)
    Write-Host ''
    & ./lab.ps1 sql -Query $query
    Wait-Capture '02-sql'

    Show-Stage '03 - FAILOVER TEST'
    Write-Host 'PS> .\lab.ps1 test-failover' -ForegroundColor Yellow
    Write-Host '(Docker container progress lines are hidden; complete output is saved.)' -ForegroundColor DarkGray
    & ./lab.ps1 test-failover *>&1 |
        Tee-Object -FilePath (Join-Path $runRoot 'failover-full.txt') |
        Where-Object { "$_" -notmatch '^\s*Container ' } |
        Out-Host
    $fullLog = Get-Content -LiteralPath (Join-Path $runRoot 'failover-full.txt') -Raw
    if ($fullLog -notmatch 'PASS: old record survived') { throw 'Failover did not pass.' }
    Wait-Capture '03-failover'

    Show-Stage '04 - RECOVERED CLUSTER AND DATA'
    Write-Host 'PS> docker compose exec -T pg1 patronictl -c /etc/patroni/patroni.yml list' -ForegroundColor Yellow
    Run-Checked -DockerArgs @('compose','exec','-T','pg1','patronictl','-c','/etc/patroni/patroni.yml','list')
    Write-Host ''
    $query = 'SELECT inet_server_addr(), pg_is_in_recovery(); SELECT * FROM public.teacher_demo;'
    Write-Host ('PS> .\lab.ps1 sql -Query "' + $query + '"') -ForegroundColor Yellow
    & ./lab.ps1 sql -Query $query
    Wait-Capture '04-after'

    Write-Host 'PS> .\lab.ps1 stop' -ForegroundColor Yellow
    & ./lab.ps1 stop
    Set-Content -LiteralPath (Join-Path $runRoot 'stage.txt') -Value 'complete'
    Write-Host 'Demo completed; lab stopped, data preserved.' -ForegroundColor Green
} catch {
    Set-Content -LiteralPath (Join-Path $runRoot 'stage.txt') -Value 'failed'
    Write-Host $_ -ForegroundColor Red
    throw
} finally {
    Stop-Transcript -ErrorAction SilentlyContinue | Out-Null
}

