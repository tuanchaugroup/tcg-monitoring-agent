# tcg-monitoring-agent

Bộ cài cho máy cần giám sát. Mỗi script làm một việc, chạy trên chính máy đó:

| Script | Thu gì |
|---|---|
| `add-agent.sh` | CPU, RAM, đĩa, mạng ([Node Exporter](https://github.com/prometheus/node_exporter)); thêm `--docker` để thu từng container |
| `add-postgres.sh` | PostgreSQL cài trực tiếp trên máy |
| `add-datastores.sh` | PostgreSQL, MariaDB/MySQL, Redis/Valkey, RabbitMQ chạy trong Docker |
| `add-logs.sh` | Log hệ điều hành, PostgreSQL và container ([Grafana Alloy](https://github.com/grafana/alloy)) |
| `add-cleanup.sh` | Không thu gì: cài lịch dọn đĩa hằng tuần |

## Cần có

- Linux có `bash`, `curl`, `ss`, `ip`, `iptables` và quyền `sudo`. Viết cho Ubuntu/Debian.
- Docker. Trên Ubuntu/Debian, nếu chưa có, script sẽ hỏi trước khi cài gói `docker.io`.
- Máy giám sát kết nối được tới cổng 9100 của máy này qua mạng nội bộ.

## Cài

Thay `MA_COMMIT` bằng mã commit bạn đã xem và tin dùng, rồi đọc script trước khi chạy:

```bash
curl -fsSL https://raw.githubusercontent.com/tuanchaugroup/tcg-monitoring-agent/MA_COMMIT/add-agent.sh -o add-agent.sh
less add-agent.sh
sudo bash add-agent.sh
```

Script hỏi IP của máy giám sát. Có thể truyền sẵn:

```bash
sudo bash add-agent.sh --monitor IP_MAY_GIAM_SAT --name app-01 --env production --site HO --role application
```

Script chỉ cho máy giám sát đọc cổng 9100, chạy container `tcg-node-exporter`, rồi in hai lệnh để chạy trên máy giám sát: kiểm tra đọc được số liệu, và đăng ký. Mặc định `--env production`, `--role application`.

`add-agent.sh` không thu log (dùng `add-logs.sh`), không thu số liệu backup, và không đăng ký vào Target Registry.

## Số liệu từng container Docker

Thêm `--docker` để cài thêm [cAdvisor](https://github.com/google/cadvisor) (container `tcg-cadvisor`, cổng 9338, giới hạn 384 MB RAM):

```bash
sudo bash add-agent.sh --monitor IP_MAY_GIAM_SAT --docker
```

cAdvisor chạy `--privileged` và đọc được cấu hình, tiến trình của mọi container trên máy. Cổng 9338 cũng chỉ mở cho máy giám sát.

## PostgreSQL

Chạy trên chính máy database. Không cần Docker. Cần PostgreSQL 13 trở lên, `systemd` và kết nối tới GitHub để tải chương trình:

```bash
curl -fsSL https://raw.githubusercontent.com/tuanchaugroup/tcg-monitoring-agent/MA_COMMIT/add-postgres.sh -o add-postgres.sh
less add-postgres.sh
sudo bash add-postgres.sh --monitor IP_MAY_GIAM_SAT
```

Script làm những việc sau:

- Tải [Postgres Exporter](https://github.com/prometheus-community/postgres_exporter) đúng phiên bản, kiểm tra SHA256, chạy bằng service `tcg-postgres-exporter` ở cổng 9187.
- Tạo user Linux và role PostgreSQL `tcg_monitor`: không mật khẩu, chỉ có quyền `pg_monitor` (đọc số liệu, không đọc dữ liệu trong bảng), tối đa 5 kết nối. Đăng nhập qua socket bằng `peer`.
- Chỉ cho máy giám sát đọc cổng 9187.

Script không sửa `postgresql.conf`, `pg_hba.conf` và không khởi động lại PostgreSQL.

## Database và cache trong Docker

Chạy trên máy có các container database. Máy giám sát ở máy khác:

```bash
curl -fsSL https://raw.githubusercontent.com/tuanchaugroup/tcg-monitoring-agent/MA_COMMIT/add-datastores.sh -o add-datastores.sh
less add-datastores.sh
sudo bash add-datastores.sh --monitor IP_MAY_GIAM_SAT
```

Máy giám sát chạy ngay trên máy này (mạng `tcg-monitoring-network`): không mở cổng nào, tự đăng ký đích:

```bash
sudo bash add-datastores.sh --register /thu/muc/cai/central
```

Script tìm container theo tên image và với mỗi database:

- Tạo tài khoản `tcg_monitor` chỉ đọc số liệu vận hành, không đọc dữ liệu ứng dụng. Với PostgreSQL và MariaDB/MySQL, script dùng tài khoản quản trị sẵn có **bên trong** container; mật khẩu quản trị không ra khỏi container.
- Redis: exporter dùng chính mật khẩu Redis của ứng dụng (lấy từ `REDIS_PASSWORD` hoặc `--requirepass`), lưu trong `/etc/tcg-exporters` chỉ root đọc được.
- RabbitMQ: bật plugin `rabbitmq_prometheus` và chạy một nginx chuyển tiếp. Tạo lại container RabbitMQ thì chạy lại script.
- Chạy exporter `tcg-exp-<tên container>`; khi máy giám sát ở máy khác, cổng chỉ mở cho máy đó.

Exporter nối vào mạng Docker của database. Trước khi `docker compose down` hay tạo lại mạng của một stack, gỡ exporter của stack đó (`docker rm -f tcg-exp-<tên>`), rồi chạy lại script sau khi stack lên.

Chạy lại khi có thêm database. Database không đăng nhập được thì script báo tên và lý do, các database khác vẫn được cài.

## Log

```bash
curl -fsSL https://raw.githubusercontent.com/tuanchaugroup/tcg-monitoring-agent/MA_COMMIT/add-logs.sh -o add-logs.sh
less add-logs.sh
sudo bash add-logs.sh --monitor IP_MAY_GIAM_SAT
```

Script tải gói Alloy đúng phiên bản, kiểm tra SHA256, rồi gửi về cổng 3100 của máy giám sát: syslog (hoặc journal), `auth.log`, `kern.log`, `/var/log/postgresql/*.log` và log container nếu máy có Docker. Bỏ DEBUG/TRACE, bỏ log cũ hơn 24 giờ và giới hạn tốc độ mỗi nguồn.

Trước khi cài nên biết:

- Log đi qua HTTP không mã hóa. Log ứng dụng và log lỗi PostgreSQL có thể chứa câu lệnh, dữ liệu người dùng hoặc token. Chỉ dùng trong mạng nội bộ tin cậy.
- Khi máy có Docker, user `alloy` được thêm vào nhóm `docker`, tương đương quyền root.
- Muốn một container không gửi log: gắn label Docker `tcg.monitoring.logs=off`.
- Máy giám sát phải mở cổng 3100 cho IP của máy này.

## Dọn đĩa hằng tuần

```bash
curl -fsSL https://raw.githubusercontent.com/tuanchaugroup/tcg-monitoring-agent/MA_COMMIT/add-cleanup.sh -o add-cleanup.sh
less add-cleanup.sh
sudo bash add-cleanup.sh --image-prefix ghcr.io/TO_CHUC/
sudo tcg-cleanup --dry-run
```

`--dry-run` chỉ in ra, không xoá. Volume và image chưa đủ 6 ngày sẽ chưa hiện trong danh sách.

Script cài `/usr/local/sbin/tcg-cleanup`, một timer dọn chạy 02:00 Chủ nhật (đổi bằng `--schedule`) và một timer chạy hằng giờ chỉ để ghi sổ xem volume, image nào đang không ai dùng. Mỗi lần dọn:

| Xoá gì | Điều kiện |
|---|---|
| Cache build | không dùng trong 7 ngày |
| Volume không tên | không container nào gắn, ở mọi lần kiểm tra trong 6 ngày; sao lưu trước khi xoá |
| Image không còn tên | không container nào dùng, ở mọi lần kiểm tra trong 6 ngày |
| Image thuộc `--image-prefix` | như trên |
| Thư mục tạm của job và cache npm của GitHub runner | mỗi lần dọn |
| Log hệ thống của ClickHouse (`--clickhouse TEN_CONTAINER`) | mỗi lần dọn |
| Cache `apt` | mỗi lần dọn |

Trước khi cài nên biết:

- Volume không tên của một database đã gỡ container quá 6 ngày cũng bị xoá, chỉ còn bản sao trong 30 ngày. Database cần giữ phải dùng volume có tên, script không đụng tới.
- Image, cache build, thư mục tạm và log đã xoá thì không có bản sao.
- Kiểm tra mỗi giờ một lần, nên container chỉ sống vài phút giữa hai lần kiểm tra không được tính là đã dùng.
- Chỉ khai `--image-prefix` cho image kéo lại được từ registry.
- Runner đang build thì script chờ tối đa 2 giờ, quá thì bỏ qua phần dọn của build. Trước mỗi lần xoá đều kiểm tra lại.
- Không đụng tới volume có tên, image còn tên hoặc ghim digest nằm ngoài tiền tố đã khai, và thư mục mã nguồn của runner.

### Sao lưu và khôi phục volume

Trước khi xoá, mỗi volume được nén vào `/var/backups/tcg-cleanup` (chỉ root đọc được) và giữ ít nhất 30 ngày. Nén không xong, hoặc ổ trống không đủ chứa dữ liệu (tính chưa nén) cộng thêm 2 GiB, thì volume được giữ nguyên.

```bash
sudo ls -lh /var/backups/tcg-cleanup
sudo tcg-cleanup --restore MA_VOLUME
```

`MA_VOLUME` là ít nhất 12 ký tự đầu của tên tệp. Dữ liệu được khôi phục vào volume mới `tcg-restore-<12 ký tự>`; volume có tên nên lịch dọn không đụng tới. Ghi nhớ: bản sao nằm cùng ổ đĩa, chỉ để lấy lại khi xoá nhầm, không thay cho sao lưu database.

Xem lần chạy gần nhất: `sudo journalctl -u tcg-cleanup -n 50`. Gỡ: `sudo bash add-cleanup.sh --remove` (bản sao volume được giữ lại, khi đó không còn tự xoá).

## Lưu ý

- Số liệu ở cổng 9100 không có xác thực. Đừng mở cổng này ra Internet.
- Script luôn thêm rule `iptables` chặn mọi nguồn khác, giữ qua khởi động lại bằng unit `tcg-node-exporter-firewall`.
- UFW đang bật: thêm cả rule `ufw allow` cho máy giám sát. Script không bật hay tắt UFW.
- Bật UFW sau khi cài: chạy lại script để thêm rule `ufw allow`.
- UFW đã có rule `deny` cho cổng 9100 đứng trước thì máy giám sát vẫn bị chặn: xóa rule đó.
- Tường lửa khác (firewalld, chính sách `INPUT DROP` tự viết) phải tự mở cho máy giám sát.
- Script không dùng cho chính máy giám sát.

## Gỡ

```bash
sudo docker rm -f tcg-node-exporter
sudo systemctl disable --now tcg-node-exporter-firewall
sudo rm -f /etc/systemd/system/tcg-node-exporter-firewall.service
sudo docker rm -f tcg-cadvisor                            # nếu đã cài --docker
sudo systemctl disable --now tcg-cadvisor-firewall
sudo rm -f /etc/systemd/system/tcg-cadvisor-firewall.service
sudo ufw status numbered                                  # nếu UFW bật: xóa rule cổng 9100, 9338 bằng: sudo ufw delete SO_THU_TU
```

Trên máy giám sát, xóa mục của máy này khỏi `central/prometheus/targets/linux.json`, nếu không cảnh báo "Target down" sẽ kêu mãi. Khi đăng ký lại với nhãn khác cũng cần xóa mục cũ trước.

## Gỡ Postgres Exporter

```bash
sudo systemctl disable --now tcg-postgres-exporter tcg-postgres-exporter-firewall
sudo rm -f /etc/systemd/system/tcg-postgres-exporter.service /etc/systemd/system/tcg-postgres-exporter-firewall.service
sudo rm -f /usr/local/bin/tcg-postgres-exporter
sudo -u postgres psql -c 'DROP ROLE IF EXISTS tcg_monitor'
sudo userdel tcg_monitor
sudo ufw status numbered                                  # nếu UFW bật: xóa rule cổng 9187
```

Trên máy giám sát, xóa mục của máy này khỏi `central/prometheus/targets/postgres.json`.

## Gỡ exporter của database

```bash
sudo docker ps -aq --filter name=tcg-exp- | xargs -r sudo docker rm -f
sudo systemctl disable --now tcg-datastores-firewall
sudo rm -f /etc/systemd/system/tcg-datastores-firewall.service
sudo rm -rf /etc/tcg-exporters
```

Rule `iptables` đang có mất sau khi khởi động lại. Trong database, xóa tài khoản `tcg_monitor` nếu không dùng nữa. Trên máy giám sát, xóa các đích tương ứng.

## Gỡ Alloy

```bash
sudo apt-get remove -y alloy
sudo rm -rf /etc/alloy /var/lib/alloy /etc/systemd/system/alloy.service.d
sudo systemctl daemon-reload
```
