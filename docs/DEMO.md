# Bằng chứng chạy lab và demo failover

**Ảnh terminal PowerShell do người thực hiện chụp:** xem
[mục 3 trong README](../README.md#3-kết-quả-đã-kiểm-chứng).
Trang này giữ bộ ảnh Docker Desktop/Notepad và log của lần demo trước để đối chiếu.

Thực hiện trên máy cá nhân ngày **28/11/2026**, khoảng **16:32–16:35, UTC+7**.
Các ảnh được chụp trực tiếp từ Docker Desktop và Notepad trên Windows.
Ảnh Notepad hiển thị log của lần chạy này; tiêu đề, thời gian và chú thích được
thêm vào file văn bản để dễ đọc, phần kết quả lệnh lấy từ thực thi thật.
Ảnh failover hiển thị phần trích kết quả; log đầy đủ được lưu riêng bên dưới.

## 1. Các container hoạt động trên Docker Desktop

![Bảy container của lab trên Docker Desktop](images/01-docker-containers.jpg)

Cụm `pg-mini` gồm 3 PostgreSQL/Patroni, 3 etcd và 1 HAProxy.
Ảnh được chụp đầu bài thử khi các container còn hiển thị đang chạy.
Bộ nhớ container và tổng bộ nhớ engine/WSL là hai số đo khác nhau trong giao diện.

## 2. Trạng thái trước failover

![Primary pg2 trước failover](images/02-before-failover.jpg)

`pg2` giữ vai trò Leader; `pg1` và `pg3` là Replica đang streaming, timeline 4.
Hai replica báo lag 0 ở thời điểm lấy trạng thái.

Log: [01-before.txt](evidence/01-before.txt).

## 3. Tạo bảng, ghi và đọc qua HAProxy

![Kết quả SQL qua HAProxy](images/03-sql-demo.jpg)

Truy vấn đi qua HAProxy, tương ứng cổng `127.0.0.1:5000` trên Windows.

- Backend trước failover: `172.26.0.7`.
- `pg_is_in_recovery()` trả về `f`: backend là primary.
- Tạo bảng `public.teacher_demo`, ghi một dòng và đọc được `1|hello from HA lab`.
- Timestamp từ PostgreSQL hiển thị UTC (`+00`); thời gian chú thích dùng UTC+7.

Log: [02-sql.txt](evidence/02-sql.txt), [đầu ra SQL gốc](evidence/sql-raw.txt).

## 4. Demo failover đạt

![Dừng pg2 và kiểm chứng failover thành công](images/04-failover-pass.jpg)

Lệnh thực thi:

```powershell
.\lab.ps1 test-failover
```

Script ghi một mã thử và đợi cả hai replica nhận được, sau đó dừng primary `pg2`.
`pg3` lên làm primary trên timeline 5. Script xác nhận bản ghi thử còn nguyên và
ghi thêm một bản ghi thành công qua HAProxy, rồi in:

```text
PASS: old record survived and a new write succeeded through HAProxy.
```

Ảnh trích các dòng kết quả và bảng trạng thái cuối từ cùng một log.
Không dùng kết quả này để kết luận mọi lỗi đều không mất dữ liệu:
replication đang bất đồng bộ và bản ghi thử đã được chờ đồng bộ trước khi dừng node.

Log: [03-failover.txt](evidence/03-failover.txt),
[toàn bộ đầu ra bài failover](evidence/failover-full.txt).

## 5. Node cũ gia nhập lại và dữ liệu vẫn đọc được

![Cụm đã phục hồi và dữ liệu sau failover](images/05-recovered-and-data.jpg)

- `pg3` là Leader; `pg1` và `pg2` đều trở thành Replica streaming trên timeline 5.
- Truy vấn mới qua HAProxy trả về backend `172.26.0.6`, khác backend trước failover.
- `pg_is_in_recovery()` vẫn là `f`; dòng `1|hello from HA lab` vẫn đọc được.
- Client giữ nguyên điểm kết nối HAProxy dù primary phía sau đã đổi.

Log: [04-after.txt](evidence/04-after.txt).

## Trạng thái sau demo

Đã dừng cả 7 container để trả RAM; giữ nguyên volume, `.env`, ảnh và log.
Log thao tác: [khởi động](evidence/startup.txt), [dừng lab](evidence/shutdown.txt).
Đây là kiểm thử dừng container có chủ đích; chưa mô phỏng mất điện, lỗi mạng
hoặc hỏng cả máy. Chưa thử riêng failover HAProxy/VIP.

Để chạy lại, mở PowerShell tại thư mục project:

```powershell
.\lab.ps1 up
.\lab.ps1 status
.\lab.ps1 sql
.\lab.ps1 test-failover
.\lab.ps1 stop
```

Quay lại [README](../README.md).
