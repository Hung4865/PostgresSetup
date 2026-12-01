<#
.SYNOPSIS
    Điều khiển và kiểm thử lab PostgreSQL HA bằng Docker Compose.
.DESCRIPTION
    Lab gồm 3 PostgreSQL/Patroni, 3 etcd và 1 HAProxy.
    Script gọi công cụ quản lý và kiểm tra kết quả; Patroni điều phối failover,
    còn PostgreSQL thực hiện replication giữa primary và các replica.
.EXAMPLE
    .\lab.ps1 up
.EXAMPLE
    .\lab.ps1 sql -Query "SELECT inet_server_addr(), pg_is_in_recovery();"
.EXAMPLE
    .\lab.ps1 test-failover
.NOTES
    Chạy khi Docker Desktop đang dùng Linux containers.
    Mật khẩu nằm trong .env; stop và down đều giữ volume dữ liệu.
#>
param(
    # Chọn thao tác; nếu không truyền tham số, mặc định xem trạng thái cụm.
    [ValidateSet('prepare', 'check', 'up', 'status', 'sql', 'test-failover', 'stop', 'down')]
    [string]$Action = 'status',
    # Câu SQL chỉ được dùng khi Action là sql.
    [string]$Query = 'SELECT inet_server_addr(), pg_is_in_recovery(), version();'
)

# Dừng khi gặp lỗi PowerShell và dùng thư mục script làm gốc cho Compose/.env.
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# Truyền tham số cho Docker Compose và kiểm tra mã thoát của chương trình ngoài.
function Invoke-Compose {
    & docker compose @args
    if ($LASTEXITCODE -ne 0) { throw "docker compose failed (exit $LASTEXITCODE)." }
}

function Initialize-Lab {
    # Chỉ sinh mật khẩu lần đầu; giữ mật khẩu cũ để khớp database trong volume.
    if (-not (Test-Path -LiteralPath '.env')) {
        $db = [guid]::NewGuid().ToString('N')
        $replication = [guid]::NewGuid().ToString('N')
        "LAB_DB_PASSWORD=$db`nLAB_REPLICATION_PASSWORD=$replication" |
            Set-Content -LiteralPath '.env' -Encoding ascii
        Write-Host 'Created local credentials in .env. Keep this file private.'
    }
}

function Assert-Engine {
    # Có docker.exe chưa đủ: engine phải đang chạy và hỗ trợ container Linux.
    $engineOs = & docker info --format '{{.OSType}}' 2>$null
    if ($LASTEXITCODE -ne 0 -or $engineOs -ne 'linux') {
        throw 'Docker Linux engine is unavailable. Start Docker Desktop with the WSL2 backend, then retry.'
    }
}

function Get-LabClient {
    # Chọn một container có sẵn psql để làm client; không nhất thiết là primary.
    # Vai trò nhận truy vấn được HAProxy quyết định khi kết nối đến host haproxy.
    $running = @(Invoke-Compose ps --services --status running)
    foreach ($node in @('pg1', 'pg2', 'pg3')) {
        if ($node -in $running) { return $node }
    }
    throw 'No running PostgreSQL container. Run: .\lab.ps1 up'
}

function Invoke-Sql {
    param([string]$Client, [string]$Sql, [string]$HostName = 'haproxy')
    # PowerShell 5.1 có thể làm mất dấu nháy khi truyền tham số cho chương trình ngoài.
    # Gửi SQL qua stdin UTF-8; Python trong container dựng tham số psql trực tiếp.
    # Client là container chạy lệnh; HostName là đích kết nối (mặc định HAProxy).
    $previousOutputEncoding = $global:OutputEncoding
    $global:OutputEncoding = New-Object System.Text.UTF8Encoding $false
    # Lấy mật khẩu từ môi trường container, không in mật khẩu ra terminal.
    # Timeout kết nối và câu lệnh là 5 giây; ON_ERROR_STOP dừng khi SQL lỗi.
    # -At cho đầu ra gọn, các cột cách nhau bằng |; -T của Docker bỏ pseudo-TTY.
    $runner = "import os,sys; os.environ['PGPASSWORD']=os.environ['PATRONI_SUPERUSER_PASSWORD']; os.environ['PGCONNECT_TIMEOUT']='5'; os.environ['PGOPTIONS']='-c statement_timeout=5000'; os.execvp('psql', ['psql','-h',sys.argv[1],'-p','5432','-U','postgres','-d','postgres','-v','ON_ERROR_STOP=1','-At','-c',sys.stdin.read()])"
    try {
        $Sql | & docker compose exec -T $Client python3 -c $runner $HostName
        if ($LASTEXITCODE -ne 0) { throw "SQL execution failed (exit $LASTEXITCODE)." }
    } finally {
        # Luôn khôi phục mã hóa của phiên PowerShell, kể cả khi truy vấn thất bại.
        $global:OutputEncoding = $previousOutputEncoding
    }
}

# Mọi thao tác đều cần .env; hàm không ghi đè file đã tồn tại.
Initialize-Lab

switch ($Action) {
    'prepare' {
        # Kiểm tra cấu hình mà chưa cần khởi động container.
        Invoke-Compose config --quiet
        Write-Host 'Compose configuration is valid.'
    }
    'check' {
        # Chạy HAProxy ở chế độ kiểm tra cú pháp, không bật các dịch vụ phụ thuộc.
        Invoke-Compose config --quiet
        Assert-Engine
        Invoke-Compose run --rm --no-deps --entrypoint haproxy haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg
    }
    'up' {
        Assert-Engine
        Invoke-Compose config --quiet
        # Build một image chung cho 3 PostgreSQL để tránh build trùng tên image.
        Invoke-Compose build pg1
        # Chờ các health check đạt; haproxy chỉ có kiểm tra trạng thái chạy.
        Invoke-Compose up -d --no-build --wait --wait-timeout 300
        Invoke-Compose exec -T pg1 patronictl -c /etc/patroni/patroni.yml list
        Write-Host 'Write endpoint: 127.0.0.1:5000 | Replica endpoint: 127.0.0.1:5001'
    }
    'status' {
        # Xem container, vai trò Patroni và một lần đo tài nguyên (không chạy liên tục).
        Assert-Engine
        Invoke-Compose ps -a
        $client = Get-LabClient
        Invoke-Compose exec -T $client patronictl -c /etc/patroni/patroni.yml list
        & docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(Invoke-Compose ps -q)
        if ($LASTEXITCODE -ne 0) { throw 'docker stats failed.' }
    }
    'sql' {
        # Dùng một PostgreSQL container làm client, gửi SQL qua HAProxy tới primary.
        Assert-Engine
        Invoke-Sql -Client (Get-LabClient) -Sql $Query
    }
    'test-failover' {
        # Bước 1: đọc danh sách thành viên và xác định primary hiện tại từ Patroni.
        Assert-Engine
        $client = Get-LabClient
        $json = Invoke-Compose exec -T $client patronictl -c /etc/patroni/patroni.yml list -f json
        # PowerShell 5.1 có thể xuất cả mảng JSON thành một phần tử pipeline.
        # Duyệt rõ từng phần tử để đếm node giống PowerShell 7.
        $members = @(($json -join "`n") | ConvertFrom-Json | ForEach-Object { $_ })
        $leaders = @($members | Where-Object { $_.Role -eq 'Leader' })
        if ($members.Count -ne 3 -or $leaders.Count -ne 1) {
            throw 'Expected a healthy cluster with 3 members and 1 leader.'
        }
        $leader = $leaders[0].Member
        # Chạy client trên node khác primary để client vẫn sống khi dừng primary.
        $client = @('pg1', 'pg2', 'pg3') | Where-Object { $_ -ne $leader } | Select-Object -First 1
        # Bước 2: tạo mã duy nhất cho lần thử, tránh nhầm với dữ liệu lần chạy trước.
        $marker = [guid]::NewGuid().ToString('N')
        Invoke-Sql -Client $client -Sql "CREATE TABLE IF NOT EXISTS public.lab_failover_probe (id text PRIMARY KEY, created_at timestamptz DEFAULT now()); INSERT INTO public.lab_failover_probe(id) VALUES ('$marker');"
        # Bước 3: đọc trực tiếp từng replica, chờ bản ghi đã được replay ở cả hai.
        # Replication là bất đồng bộ; bài thử này không chứng minh luôn không mất dữ liệu.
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
            # Bước 4: dừng primary để Patroni điều phối bầu primary mới.
            Write-Host "Stopping current primary: $leader"
            Invoke-Compose stop -t 10 $leader
            $passed = $false
            # Bước 5: thử lại qua HAProxy vì kết nối có thể lỗi trong lúc chuyển đổi.
            # Mỗi vòng có thể tốn thêm thời gian kết nối/SQL ngoài 2 giây chờ.
            for ($i = 0; $i -lt 30; $i++) {
                try {
                    $result = Invoke-Sql -Client $client -Sql "INSERT INTO public.lab_failover_probe(id) VALUES ('$marker-after') ON CONFLICT DO NOTHING; SELECT count(*) FROM public.lab_failover_probe WHERE id IN ('$marker', '$marker-after');"
                    # Chỉ đạt khi vừa còn bản ghi cũ, vừa ghi được bản ghi mới.
                    if (@($result)[-1] -eq '2') { $passed = $true; break }
                } catch { Write-Verbose $_ }
                Start-Sleep -Seconds 2
            }
            if (-not $passed) { throw 'Failover/write verification failed after approximately 60 seconds.' }
            Write-Host 'PASS: old record survived and a new write succeeded through HAProxy.'
            Invoke-Compose exec -T $client patronictl -c /etc/patroni/patroni.yml list
        } finally {
            # Bước 6: luôn bật lại node cũ sau khi đã thử dừng, kể cả kiểm tra bị lỗi.
            Write-Host "Starting former primary again: $leader"
            Invoke-Compose start $leader
        }
        # Chờ dịch vụ sẵn sàng rồi xem node cũ đã gia nhập lại cụm ở vai trò nào.
        Invoke-Compose up -d --wait --wait-timeout 180
        Invoke-Compose exec -T $client patronictl -c /etc/patroni/patroni.yml list
    }
    'stop' {
        # Dừng dịch vụ để trả RAM; giữ container, mạng và volume dữ liệu.
        Assert-Engine
        Invoke-Compose stop
    }
    'down' {
        # Gỡ container và mạng; không có --volumes nên vẫn giữ dữ liệu.
        Assert-Engine
        Invoke-Compose down
        Write-Host 'Containers removed. Data volumes and credentials were preserved.'
    }
}
