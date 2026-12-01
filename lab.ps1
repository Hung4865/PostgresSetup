param(
    [ValidateSet('prepare', 'check', 'up', 'status', 'sql', 'test-failover', 'stop', 'down')]
    [string]$Action = 'status',
    [string]$Query = 'SELECT inet_server_addr(), pg_is_in_recovery(), version();'
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

function Invoke-Compose {
    & docker compose @args
    if ($LASTEXITCODE -ne 0) { throw "docker compose failed (exit $LASTEXITCODE)." }
}

function Initialize-Lab {
    if (-not (Test-Path -LiteralPath '.env')) {
        $db = [guid]::NewGuid().ToString('N')
        $replication = [guid]::NewGuid().ToString('N')
        "LAB_DB_PASSWORD=$db`nLAB_REPLICATION_PASSWORD=$replication" |
            Set-Content -LiteralPath '.env' -Encoding ascii
        Write-Host 'Created local credentials in .env. Keep this file private.'
    }
}

function Assert-Engine {
    $engineOs = & docker info --format '{{.OSType}}' 2>$null
    if ($LASTEXITCODE -ne 0 -or $engineOs -ne 'linux') {
        throw 'Docker Linux engine is unavailable. Start Docker Desktop with the WSL2 backend, then retry.'
    }
}

function Get-LabClient {
    $running = @(Invoke-Compose ps --services --status running)
    foreach ($node in @('pg1', 'pg2', 'pg3')) {
        if ($node -in $running) { return $node }
    }
    throw 'No running PostgreSQL container. Run: .\lab.ps1 up'
}

function Invoke-Sql {
    param([string]$Client, [string]$Sql, [string]$HostName = 'haproxy')
    # Windows PowerShell 5.1 strips embedded double quotes from native arguments.
    # Send SQL over UTF-8 stdin, then construct psql's argv inside the container.
    # The Python code deliberately uses only single-quoted string literals.
    $previousOutputEncoding = $global:OutputEncoding
    $global:OutputEncoding = New-Object System.Text.UTF8Encoding $false
    $runner = "import os,sys; os.environ['PGPASSWORD']=os.environ['PATRONI_SUPERUSER_PASSWORD']; os.environ['PGCONNECT_TIMEOUT']='5'; os.environ['PGOPTIONS']='-c statement_timeout=5000'; os.execvp('psql', ['psql','-h',sys.argv[1],'-p','5432','-U','postgres','-d','postgres','-v','ON_ERROR_STOP=1','-At','-c',sys.stdin.read()])"
    try {
        $Sql | & docker compose exec -T $Client python3 -c $runner $HostName
        if ($LASTEXITCODE -ne 0) { throw "SQL execution failed (exit $LASTEXITCODE)." }
    } finally {
        $global:OutputEncoding = $previousOutputEncoding
    }
}

Initialize-Lab

switch ($Action) {
    'prepare' {
        Invoke-Compose config --quiet
        Write-Host 'Compose configuration is valid.'
    }
    'check' {
        Invoke-Compose config --quiet
        Assert-Engine
        Invoke-Compose run --rm --no-deps --entrypoint haproxy haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg
    }
    'up' {
        Assert-Engine
        Invoke-Compose config --quiet
        Invoke-Compose build pg1
        Invoke-Compose up -d --no-build --wait --wait-timeout 300
        Invoke-Compose exec -T pg1 patronictl -c /etc/patroni/patroni.yml list
        Write-Host 'Write endpoint: 127.0.0.1:5000 | Replica endpoint: 127.0.0.1:5001'
    }
    'status' {
        Assert-Engine
        Invoke-Compose ps -a
        $client = Get-LabClient
        Invoke-Compose exec -T $client patronictl -c /etc/patroni/patroni.yml list
        & docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(Invoke-Compose ps -q)
        if ($LASTEXITCODE -ne 0) { throw 'docker stats failed.' }
    }
    'sql' {
        Assert-Engine
        Invoke-Sql -Client (Get-LabClient) -Sql $Query
    }
    'test-failover' {
        Assert-Engine
        $client = Get-LabClient
        $json = Invoke-Compose exec -T $client patronictl -c /etc/patroni/patroni.yml list -f json
        # PowerShell 5.1 emits a JSON array as one pipeline item; enumerate it
        # explicitly so Count and filtering match PowerShell 7 behavior.
        $members = @(($json -join "`n") | ConvertFrom-Json | ForEach-Object { $_ })
        $leaders = @($members | Where-Object { $_.Role -eq 'Leader' })
        if ($members.Count -ne 3 -or $leaders.Count -ne 1) {
            throw 'Expected a healthy cluster with 3 members and 1 leader.'
        }
        $leader = $leaders[0].Member
        $client = @('pg1', 'pg2', 'pg3') | Where-Object { $_ -ne $leader } | Select-Object -First 1
        $marker = [guid]::NewGuid().ToString('N')
        Invoke-Sql -Client $client -Sql "CREATE TABLE IF NOT EXISTS public.lab_failover_probe (id text PRIMARY KEY, created_at timestamptz DEFAULT now()); INSERT INTO public.lab_failover_probe(id) VALUES ('$marker');"
        # Wait for the probe on both replicas before stopping the primary.
        foreach ($replica in @('pg1', 'pg2', 'pg3') | Where-Object { $_ -ne $leader }) {
            $caughtUp = $false
            for ($i = 0; $i -lt 30; $i++) {
                try {
                    $count = Invoke-Sql -Client $client -HostName $replica -Sql "SELECT count(*) FROM public.lab_failover_probe WHERE id='$marker';"
                    if ($count -eq '1') { $caughtUp = $true; break }
                } catch { Write-Verbose $_ }
                Start-Sleep -Seconds 1
            }
            if (-not $caughtUp) { throw "Replica $replica has not replayed the probe. No node was stopped." }
        }
        try {
            Write-Host "Stopping current primary: $leader"
            Invoke-Compose stop -t 10 $leader
            $passed = $false
            for ($i = 0; $i -lt 30; $i++) {
                try {
                    $result = Invoke-Sql -Client $client -Sql "INSERT INTO public.lab_failover_probe(id) VALUES ('$marker-after') ON CONFLICT DO NOTHING; SELECT count(*) FROM public.lab_failover_probe WHERE id IN ('$marker', '$marker-after');"
                    if (@($result)[-1] -eq '2') { $passed = $true; break }
                } catch { Write-Verbose $_ }
                Start-Sleep -Seconds 2
            }
            if (-not $passed) { throw 'Failover/write verification failed after approximately 60 seconds.' }
            Write-Host 'PASS: old record survived and a new write succeeded through HAProxy.'
            Invoke-Compose exec -T $client patronictl -c /etc/patroni/patroni.yml list
        } finally {
            Write-Host "Starting former primary again: $leader"
            Invoke-Compose start $leader
        }
        Invoke-Compose up -d --wait --wait-timeout 180
        Invoke-Compose exec -T $client patronictl -c /etc/patroni/patroni.yml list
    }
    'stop' {
        Assert-Engine
        Invoke-Compose stop
    }
    'down' {
        Assert-Engine
        Invoke-Compose down
        Write-Host 'Containers removed. Data volumes and credentials were preserved.'
    }
}
