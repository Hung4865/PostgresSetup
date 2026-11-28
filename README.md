# Lab PostgreSQL High Availability trên máy RAM 8 GB

Lab mô phỏng cụm PostgreSQL có khả năng tự chuyển primary khi node chính bị dừng.
Triển khai bằng Docker Compose trên Windows/WSL2, dựa trên mô hình PostgreSQL,
Patroni, etcd và HAProxy trong tài liệu thực hành RHEL 9.

**Kết quả đã đạt:** chạy 1 primary và 2 replica; kết nối qua HAProxy; dừng primary,
kiểm tra dữ liệu và ghi mới thành công sau failover; đưa node cũ trở lại làm replica.

> Phạm vi: lab học tập trên một máy. Chưa triển khai đủ hạ tầng production,
> chưa có hai proxy dự phòng và Keepalived/VIP.

## 1. Mục tiêu thực hành

- Hiểu vai trò của PostgreSQL, Patroni, etcd và HAProxy trong một cụm HA.
- Thiết lập streaming replication giữa 1 primary và 2 replica.
- Quan sát quá trình failover khi dừng PostgreSQL primary.
- Kiểm tra client tiếp tục đọc/ghi qua cùng một điểm kết nối sau failover.
- Giảm tài nguyên để thử nghiệm trên máy cá nhân RAM 8 GB.

## 2. Kiến trúc

```mermaid
flowchart TB
    Client["Client: PowerShell / DBeaver / pgAdmin"]
    subgraph Host["Một máy Windows - Docker Desktop trên WSL2"]
        Proxy["HAProxy<br/>localhost:5000 - primary<br/>localhost:5001 - replica"]
        PG1["pg1<br/>PostgreSQL + Patroni"]
        PG2["pg2<br/>PostgreSQL + Patroni"]
        PG3["pg3<br/>PostgreSQL + Patroni"]
        DCS["etcd1 + etcd2 + etcd3<br/>Trạng thái cụm và khóa leader"]
        Proxy --> PG1
        Proxy --> PG2
        Proxy --> PG3
        PG1 -.-> DCS
        PG2 -.-> DCS
        PG3 -.-> DCS
    end
    Client --> Proxy
```

Đường liền thể hiện kết nối SQL; đường nét đứt thể hiện Patroni trao đổi trạng thái
với etcd. PostgreSQL sao chép dữ liệu trực tiếp từ primary đến các replica bằng WAL;
luồng replication được lược bỏ trong sơ đồ. Vai trò primary có thể chuyển giữa ba node.

| Thành phần | Số lượng | Vai trò |
|---|---:|---|
| PostgreSQL 17 | 3 | Lưu dữ liệu; 1 primary nhận ghi, 2 replica đồng bộ từ primary |
| Patroni | 3, cùng container PostgreSQL | Quản lý PostgreSQL, vai trò và quá trình failover |
| etcd | 3 | Giữ trạng thái điều phối; cụm cần ít nhất 2 thành viên để có quorum |
| HAProxy | 1 | Kiểm tra API Patroni và chuyển kết nối đến primary hoặc replica |

etcd không chứa bảng dữ liệu nghiệp vụ. HAProxy không thực hiện replication hoặc bầu primary.

### So với mô hình gốc

| Nội dung | Mô hình trong tài liệu | Lab thu nhỏ |
|---|---|---|
| Môi trường | 3 VM database + 2 VM HA, RHEL 9 | 7 container trên một máy |
| PostgreSQL / Patroni / etcd | 3 node mỗi thành phần | Giữ số lượng |
| HAProxy | 2 | 1 |
| Keepalived / VIP | Có | Chưa triển khai |
| Điểm kết nối ghi | VIP | `127.0.0.1:5000` |
| `shared_buffers` | 4 GB mỗi PostgreSQL | 64 MB mỗi PostgreSQL |
| `max_connections` | 10000 | 30 |
| Quản lý dịch vụ | systemd trên RHEL | Docker Compose |

## 3. Kết quả đã kiểm chứng

### 3.1. Cụm đã khởi động và có replication

![Trạng thái các container và vai trò PostgreSQL trong PowerShell](docs/images/terminal-01-cluster-ready.png)

Ảnh chụp terminal lúc **16:55 ngày 28/11/2026**: cả 7 container đang chạy.
Ba etcd và ba PostgreSQL có trạng thái `healthy`. Bảng Patroni cho thấy `pg3`
là **Leader**, `pg1` và `pg2` là **Replica** đang `streaming` trên timeline 6.
Hai replica báo lag 0 tại thời điểm kiểm tra.

### 3.2. Ghi và đọc dữ liệu qua HAProxy

![Tạo bảng demo, ghi và đọc một bản ghi qua HAProxy](docs/images/terminal-02-sql-before.png)

Ảnh lúc **17:04** ghi lại lệnh SQL thực thi qua script `lab.ps1`, kết nối đến
HAProxy. Kết quả `172.26.0.7|f` nghĩa là backend xử lý truy vấn có địa chỉ
`172.26.0.7`, và `pg_is_in_recovery()` trả về `false`: kết nối đang tới primary.
`CREATE TABLE`, `INSERT 0 1` và dòng `1|Du lieu truoc failover` xác nhận tạo bảng
`demo`, ghi một bản ghi và đọc lại thành công.

### 3.3. Cụm phục hồi và dữ liệu còn sau failover

![Các dịch vụ healthy, replica streaming và dữ liệu sau bài failover](docs/images/terminal-03-after-failover.png)

Ảnh lúc **17:29** cho thấy cả 7 container đã `healthy`. `pg3` là Leader,
`pg1` và `pg2` là Replica streaming trên **timeline 9**, lag 0 tại thời điểm
kiểm tra. Truy vấn tiếp theo qua HAProxy vẫn trả về `f` và đọc được dòng
`1|Du lieu truoc failover` đã tạo trước bài thử.

[Log failover đầy đủ do người thực hiện cung cấp](docs/evidence/user-failover.txt)
ghi nhận script dừng primary `pg1`, `pg3` trở thành Leader, xuất hiện dòng
`PASS: old record survived and a new write succeeded through HAProxy.`,
rồi `pg1` gia nhập lại làm replica. Dòng timeout trong khoảng chuyển đổi là
lỗi kết nối tạm thời; script đã thử lại và xác minh ghi thành công.

**Cách đọc bằng chứng:** ba ảnh được chụp ở các thời điểm khác nhau, trong quá
trình có nhiều lần chạy thử. Không coi ảnh timeline 6 và timeline 9 là hai đầu
của một lần failover duy nhất; chuyển đổi `pg1` → `pg3` được đối chiếu bằng log.
IP backend có thể giữ nguyên khi quay lại một node từng làm primary, nên cần
đọc cùng vai trò Patroni và timeline, thay vì chỉ so sánh IP.

### 3.4. Các lần kiểm thử trước và số đo tài nguyên

[Bộ ảnh Docker Desktop và log bổ sung](docs/DEMO.md) ghi lại lần thử trước đó,
trong đó primary chuyển từ `pg2` sang `pg3`. Bảng dưới tổng hợp một lần kiểm thử
ban đầu và số đo ở tải nhẹ; vai trò/timeline khác với ba ảnh terminal phía trên.

Kiểm thử trên máy Intel Core i5-13420H, RAM khoảng 8 GB, Docker Desktop/WSL2,
hoàn tất ngày **28/11/2026**.

| Hạng mục | Kết quả quan sát |
|---|---|
| Build và khởi động | PostgreSQL 17.12, Patroni 4.1.5, etcd 3.5.17 chạy thành công |
| Trạng thái bình thường | 1 Leader, 2 Replica ở trạng thái `streaming` |
| Kết nối SQL | Truy vấn thành công qua HAProxy |
| Dừng primary `pg1` | `pg2` trở thành primary, timeline tăng lên 3 |
| Dữ liệu sau failover | Bản ghi thử cũ còn và ghi mới qua HAProxy thành công |
| Khởi động lại `pg1` | Trở thành replica; cả hai replica báo lag 0 tại thời điểm kiểm tra |
| Bộ nhớ ở tải nhẹ | Khoảng 281 MiB cho 7 container theo `docker stats` |

Ví dụ đầu ra từ bài thử đã chạy:

```text
PASS: old record survived and a new write succeeded through HAProxy.

Member    Role       State       TL
pg1       Replica    streaming    3
pg2       Leader     running      3
pg3       Replica    streaming    3
```

Tên primary và timeline có thể khác khi chạy lại. Số đo RAM trên chưa tính Docker
Desktop, VM/WSL và cache/build. Windows từng chỉ còn khoảng 0,36 GiB RAM trống;
lab chạy được nhưng máy vẫn sát bộ nhớ. Chưa đo thời gian phục hồi hoặc sức chịu tải.

## 4. Yêu cầu và tài nguyên

- Windows có Docker Desktop, Linux containers và backend WSL2 đang hoạt động.
- PowerShell để chạy script; môi trường đã dùng Docker Compose v2.
- Internet cho lần tải image và build đầu tiên.
- Không cần cài riêng PostgreSQL hay Python trên Windows.

| Container | Số lượng | Giới hạn RAM mỗi container |
|---|---:|---:|
| PostgreSQL + Patroni | 3 | 512 MiB |
| etcd | 3 | 160 MiB |
| HAProxy | 1 | 64 MiB |
| **Tổng giới hạn** | **7** | **2080 MiB, khoảng 2,03 GiB** |

Giới hạn container khác với RAM thực dùng. Dự trù khoảng 3–4 GB cho môi trường Docker
và 5–8 GB ổ đĩa lúc đầu là ước lượng, chưa đo đầy đủ. Cần đóng bớt ứng dụng trên máy
8 GB; dữ liệu và cache có thể tiếp tục tăng. Volume có thể nằm trên ổ đĩa khác mã nguồn.

## 5. Chạy và demo

Để trình bày trực tiếp trong PowerShell với các lệnh thực thi thật, chạy
`.\terminal-demo.ps1` sau khi lab đã khởi động. Script lần lượt hiển thị trạng
thái cụm, SQL, failover và dữ liệu sau phục hồi; nhấn Enter để chuyển bước.
Script ghi transcript vào `docs/evidence/terminal/` và dừng lab khi kết thúc.
Ảnh chụp PowerShell thực tế nằm ở mục 3; bộ ảnh Docker Desktop và Notepad
bổ sung nằm trong `docs/DEMO.md`.

Mở PowerShell trong thư mục chứa `compose.yaml` và `lab.ps1`.
Nếu đang đứng ở thư mục cha của project, chạy `cd .\lab-mini` trước.

### Bước 1 — Chuẩn bị và khởi động

```powershell
.\lab.ps1 prepare
.\lab.ps1 up
.\lab.ps1 status
```

`prepare` tạo mật khẩu ngẫu nhiên trong `.env` nếu chưa có và kiểm tra Compose.
`up` build image chung, tạo container và chờ dịch vụ sẵn sàng.
Trong bảng Patroni, cần thấy 1 `Leader` và 2 `Replica` đang `streaming`.

### Bước 2 — Kiểm tra kết nối đến primary

```powershell
.\lab.ps1 sql -Query "SELECT inet_server_addr(), pg_is_in_recovery();"
```

Truy vấn đi qua HAProxy bằng client có sẵn trong container. `pg_is_in_recovery()`
trả về `f` trên primary; địa chỉ trả về là node thực sự xử lý truy vấn.

Có thể kết nối bằng DBeaver hoặc pgAdmin:

| Thuộc tính | Giá trị |
|---|---|
| Host | `127.0.0.1` |
| Cổng primary, đọc/ghi | `5000` |
| Cổng replica, đọc | `5001` |
| Database / user | `postgres` / `postgres` |
| Mật khẩu | Giá trị `LAB_DB_PASSWORD` trong `.env` |

### Bước 3 — Thử failover

```powershell
.\lab.ps1 test-failover
.\lab.ps1 status
```

Script thực hiện tuần tự:

1. Tạo bảng `public.lab_failover_probe` và ghi một mã thử duy nhất qua HAProxy.
2. Chờ cả hai replica đọc được bản ghi đó.
3. Dừng container đang giữ vai trò primary.
4. Thử lại kết nối, kiểm tra bản ghi cũ và ghi bản ghi mới qua HAProxy.
5. In `PASS` nếu kiểm tra đạt, rồi khởi động lại node cũ trong `finally`.
6. Chờ cụm sẵn sàng và hiển thị lại bảng vai trò.

Khi demo, chỉ ra primary trước và sau, dòng `PASS`, cùng trạng thái node cũ khi gia
nhập lại. Kết nối có thể báo lỗi tạm thời trong lúc chuyển đổi; client có timeout
và thử lại. Không chạy đồng thời với bài thử dừng node khác.

### Bước 4 — Dừng lab để trả RAM

```powershell
.\lab.ps1 stop
```

Để gỡ container và mạng nhưng giữ dữ liệu:

```powershell
.\lab.ps1 down
```

Cả hai lệnh đều giữ volume và `.env`. Không xóa `.env` khi còn dùng dữ liệu cũ,
vì mật khẩu trong database vẫn là mật khẩu lúc bootstrap.

## 6. Giới hạn và bài học

- Replication đang bất đồng bộ. Có thể mất giao dịch chưa tới replica khi primary
  lỗi; bài thử đợi bản ghi có trên cả hai replica trước khi dừng node, nên kết quả
  không chứng minh hệ thống luôn không mất dữ liệu.
- HAProxy là một điểm lỗi duy nhất. Chưa có proxy dự phòng và Keepalived/VIP.
- Các container cùng nằm trên một máy. Máy thật hoặc Docker dừng thì toàn bộ lab dừng.
- Bài thử dừng container chưa bao quát lỗi mạng, mất điện hoặc lỗi ổ đĩa.
- Chưa kiểm chứng bài dừng etcd, benchmark, backup/restore và cổng đọc `5001` bằng
  một bài kiểm thử riêng. Chưa mô phỏng systemd, SELinux và firewall của RHEL 9.
- Chỉ công bố cổng trên localhost; etcd và Patroni nằm trong mạng Docker. Lab chưa
  cấu hình TLS/xác thực etcd. Không dùng cấu hình này trực tiếp cho production.

Hướng phát triển: thử mất một node etcd; đo thời gian phục hồi và tải; thực hành
backup/restore; bổ sung hai proxy và VIP trong môi trường VM phù hợp.

## 7. Cấu trúc mã nguồn

| File | Nội dung |
|---|---|
| [compose.yaml](compose.yaml) | Khai báo 7 container, mạng, volume và giới hạn tài nguyên |
| [Dockerfile](Dockerfile) | Build image PostgreSQL 17 cùng Patroni |
| [patroni.yml](patroni.yml) | Bootstrap cụm, replication và tham số PostgreSQL |
| [haproxy.cfg](haproxy.cfg) | Định tuyến theo health check `/primary` và `/replica` |
| [lab.ps1](lab.ps1) | Chuẩn bị, khởi động, xem trạng thái, chạy SQL và thử failover |
| [terminal-demo.ps1](terminal-demo.ps1) | Chạy demo theo từng bước trong PowerShell và lưu transcript cục bộ |
| [.gitignore](.gitignore) | Loại `.env` và log khỏi Git |
| [.dockerignore](.dockerignore) | Giới hạn nội dung gửi vào Docker build context |

Mật khẩu `.env` được sinh tại máy chạy, không đưa lên GitHub. Log kiểm thử có thể
lưu cục bộ; kết quả tiêu biểu đã trích ở mục 3 để README đọc được độc lập.

Image `postgres:17-bookworm` và `haproxy:3.0-alpine` có thể cập nhật bản vá ở lần
build/pull sau. Phần `bootstrap.dcs` chỉ áp dụng lúc tạo cụm lần đầu; cấu hình cụm
đã tồn tại cần chỉnh bằng `patronictl edit-config`.

## 8. Xử lý lỗi thường gặp

| Hiện tượng | Kiểm tra |
|---|---|
| Không kết nối được Docker engine | Mở Docker Desktop, kiểm tra Linux containers và backend WSL2 |
| Container không sẵn sàng | Chạy `docker compose ps -a` và `docker compose logs --tail 80` |
| Muốn kiểm tra riêng HAProxy | Chạy `.\lab.ps1 check`; có thể tải image nếu chưa có |
| Script bị execution policy chặn | Chạy `powershell -ExecutionPolicy Bypass -File .\lab.ps1 prepare`, thay action tương ứng; không cần đổi policy toàn máy |
| Máy chậm hoặc thiếu RAM | Đóng bớt ứng dụng; dùng `.\lab.ps1 stop` sau khi thực hành |

## 9. Tài liệu tham khảo

- [Cấu hình Patroni](https://patroni.readthedocs.io/en/latest/yaml_configuration.html)
- [REST API và health check Patroni](https://patroni.readthedocs.io/en/latest/rest_api.html)
- [Chạy etcd bằng container](https://etcd.io/docs/v3.5/op-guide/container/)
- [PostgreSQL Official Docker Image](https://hub.docker.com/_/postgres)
