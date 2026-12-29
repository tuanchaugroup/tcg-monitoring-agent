# tcg-monitoring-agent

Cài [Node Exporter](https://github.com/prometheus/node_exporter) trên một máy Linux để máy giám sát (Prometheus) đọc CPU, RAM, đĩa và mạng.

## Cần có

- Linux có `bash`, `curl`, `ss`, `ip` và quyền `sudo`.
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
sudo bash add-agent.sh --monitor IP_MAY_GIAM_SAT --name app-01 --env dev --site HO
```

Script chỉ cho máy giám sát đọc cổng 9100, chạy container `tcg-node-exporter`, rồi in lệnh đăng ký để chạy trên máy giám sát.

## Lưu ý

- Số liệu ở cổng 9100 không có xác thực. Đừng mở cổng này ra Internet.
- UFW đang bật: script thêm một rule `ufw allow`. Script không bật hay tắt UFW.
- UFW đang tắt: script thêm rule `iptables`, giữ qua khởi động lại bằng unit `tcg-node-exporter-firewall`.
- Script không dùng cho chính máy giám sát.

## Gỡ

```bash
sudo docker rm -f tcg-node-exporter
sudo systemctl disable --now tcg-node-exporter-firewall   # nếu UFW tắt lúc cài
sudo rm -f /etc/systemd/system/tcg-node-exporter-firewall.service
sudo ufw status numbered                                  # nếu UFW bật: xóa rule cổng 9100 bằng: sudo ufw delete SO_THU_TU
```
