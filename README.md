# tcg-monitoring-agent

Cài [Node Exporter](https://github.com/prometheus/node_exporter) trên một máy Linux để máy giám sát (Prometheus) đọc CPU, RAM, đĩa và mạng.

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

Chỉ có số liệu hệ điều hành. Script không thu log, số liệu container, số liệu backup, và không đăng ký vào Target Registry.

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
sudo ufw status numbered                                  # nếu UFW bật: xóa rule cổng 9100 bằng: sudo ufw delete SO_THU_TU
```

Trên máy giám sát, xóa mục của máy này khỏi `central/prometheus/targets/linux.json`, nếu không cảnh báo "Target down" sẽ kêu mãi. Khi đăng ký lại với nhãn khác cũng cần xóa mục cũ trước.
