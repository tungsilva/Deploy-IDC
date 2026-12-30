# Bizfly Server Monitor — chạy bằng Docker

Chỉ cần Docker (Engine 24+ và plugin `docker compose` v2). Không cần mã nguồn, không build gì.

## Cài đặt

```bash
git clone https://github.com/tungsilva/Deploy-IDC.git monitor
cd monitor
cp .env.example .env

# sinh mọi mật khẩu/khoá còn trống
for k in POSTGRES_PASSWORD REDIS_PASSWORD JWT_SECRET BMC_CREDENTIALS_ENCRYPTION_KEY MFA_ENCRYPTION_KEY ADMIN_PASSWORD; do
  sed -i "s|^$k=$|$k=$(openssl rand -hex 32)|" .env; done

# sửa trong .env: CORE_EXTERNAL_HOST (IP máy này), CERT_EXTRA_SANS, ADMIN_EMAIL,
# WEBHOOK_ALLOWED_HOSTS (nếu gửi cảnh báo qua webhook/Slack — trống = không tạo được webhook),
# EMAIL_ALLOWED_DOMAINS (miền email nhận cảnh báo/báo cáo — trống = không thêm được người nhận),
# MANAGEMENT_ALLOWED_CIDRS (dải mạng BMC/ESXi — nên khai)
nano .env

docker compose up -d
```

Image để public trên Docker Hub (`tungsilva10/monitor-hardware-*`), nên không cần `docker login`.

Mở `https://<CORE_EXTERNAL_HOST>:8443/`. Đăng nhập bằng `ADMIN_EMAIL` và `ADMIN_PASSWORD` trong `.env`, rồi nhập mã thiết lập 2FA (hạn 72 giờ) in ở bước migrate:

```bash
docker compose logs migrate | grep "setup code"
```

Lần đầu `up`, compose tự làm hết: kéo image → sinh chứng chỉ TLS (`certs`) → dựng CSDL và tạo tài khoản quản trị (`migrate`) → phát runtime cho worker node (`runtime`) → chạy api, worker, ml, web.

**Sao lưu ngay** `.env` và khoá CA: `docker compose run --rm certs cat /ca/ca.key > ca.key.backup`.
- Mất `BMC_CREDENTIALS_ENCRYPTION_KEY` là mất mọi mật khẩu BMC/ESXi đã lưu.
- Mất `MFA_ENCRYPTION_KEY` là mọi người phải được admin đặt lại 2FA.
- Mất khoá CA là phải cài lại mọi agent.

## Sửa cấu hình

- **Mọi tuỳ chỉnh thường gặp nằm trong `.env`**: cổng, bind address, cỡ máy, số worker, thời gian lưu dữ liệu. Sửa xong thì `docker compose up -d`.
- **Thứ `.env` không có** (thêm volume, đổi giới hạn bộ nhớ…): đừng sửa `docker-compose.yml`. Tạo `docker-compose.override.yml` cạnh nó — compose tự gộp hai tệp, còn git bỏ qua tệp override nên `git pull` về sau không bị xung đột. Ví dụ:
  ```yaml
  services:
    worker:
      deploy:
        resources:
          limits: { memory: 2g }
  ```
- `.env` không bao giờ bị commit (đã có trong `.gitignore`).

## WAF (CrowdSec AppSec)

Tuỳ chọn. Máy chủ đã chạy CrowdSec (agent) thì Monitor-Hardware hỏi AppSec của nó ở hai chỗ: nginx (container web) soi phương thức, URL, tham số và header của MỌI request; API soi thêm **body** của request ghi (POST/PUT/PATCH/DELETE). Request mang mã khai thác (chèn lệnh shell, reverse shell, SQLi, path traversal, Log4Shell, CVE đã biết…) bị trả 403.

Bộ luật: vá ảo theo CVE + OWASP CRS đã tinh chỉnh cho Monitor-Hardware và Passbolt. Đo với CrowdSec 1.8.2 (28-11-2026): chặn 10/13 payload thử; 0 request hợp lệ bị chặn nhầm qua 11 trang giao diện và các thao tác thêm/sửa/xoá.

1. Trên máy chủ, cài bộ luật và hai cấu hình (theo dõi / chặn), cho AppSec nghe ở IP `docker0` (container đi tới máy chủ qua IP này), rồi tạo khoá:
   ```bash
   cscli collections install crowdsecurity/appsec-virtual-patching crowdsecurity/appsec-generic-rules crowdsecurity/appsec-crs
   mkdir -p /etc/crowdsec/appsec-rules /etc/crowdsec/appsec-configs
   cat > /etc/crowdsec/appsec-rules/sitekit-crs-exclusions.yaml <<'YAML'
   name: local/crs-site-exclusions
   seclang_rules:
     - SecRuleUpdateTargetById 932130 "!ARGS:json.password"
     - SecRuleUpdateTargetById 931100 "!ARGS:json.uri"
   YAML
   for mode in observe block; do
     rem=allow; [ $mode = block ] && rem=ban
     cat > /etc/crowdsec/appsec-configs/sitekit-appsec-$mode.yaml <<YAML
   name: local/appsec-site-$mode
   default_remediation: $rem
   inband_rules:
     - crowdsecurity/base-config
     - crowdsecurity/vpatch-*
     - crowdsecurity/generic-*
     - crowdsecurity/crs
     - local/crs-site-exclusions
   on_load:
     - apply:
         - RemoveInBandRuleByID(911100)
         - RemoveInBandRuleByID(920180)
         - RemoveInBandRuleByID(920350)
   YAML
   done
   # IP của docker0 — KHÔNG phải lúc nào cũng là 172.17.0.1 (máy đặt "bip"/address pool riêng, ví dụ 10.200.0.1)
   D0=$(ip -4 -o addr show docker0 | awk '{print $4}' | cut -d/ -f1); echo "docker0: $D0"
   printf 'source: appsec\nlisten_addr: %s:7422\nappsec_config: local/appsec-site-observe\nname: web-appsec\nlabels:\n  type: appsec\n' "$D0" > /etc/crowdsec/acquis.d/web-appsec.yaml
   # AppSec không mở được cổng thì CẢ CrowdSec dừng (đo trên 1.8.2) — mà docker0
   # chỉ có sau khi Docker chạy. Bắt CrowdSec khởi động SAU Docker:
   mkdir -p /etc/systemd/system/crowdsec.service.d
   printf '[Unit]\nAfter=docker.service\n' > /etc/systemd/system/crowdsec.service.d/after-docker.conf
   systemctl daemon-reload && systemctl restart crowdsec && cscli bouncers add waf-web -o raw
   ```
   Năm luật CRS bị bỏ/thu hẹp vì bắn nhầm lưu lượng thật (đã đo): 911100 (coi PUT/PATCH/DELETE là sai), 920180 (request kiểm tra của nginx cố ý không mang body), 920350 (vào bằng IP), 932130 trên trường mật khẩu, 931100 trên trường `uri` của Passbolt (URL BMC dạng IP).
2. Trong `.env`: `CROWDSEC_APPSEC_URL=http://<IP docker0>:7422` và `CROWDSEC_APPSEC_KEY=<khoá vừa tạo>`. Docker dùng dải khác `172.16.0.0/12` (xem `docker network inspect <dự án>_default`) thì đặt thêm `TRUSTED_PROXY=<dải mạng compose>`: thiếu nó API coi mọi request đến từ IP của nginx — nhật ký truy cập bí mật ghi sai IP, cảnh báo WAF mang IP nginx, và một lần cấm có thể chặn luôn nginx. Rồi `docker compose up -d api web`.
3. Kiểm:
   - `docker compose logs web | grep crowdsec-appsec` ra `WAF enabled`; `docker compose logs api | grep CrowdSecAppSec` ra `Request bodies are checked`.
   - `docker compose exec web wget -qO- -T 3 http://<IP docker0>:7422/ ; echo $?` phải trả về NGAY (lỗi 401 là đúng — chưa gửi khoá). Treo tới hết 3 giây là tường lửa máy chủ (ufw) chặn container: `ufw allow from <dải mạng compose> to <IP docker0> port 7422 proto tcp`. Không sửa thì WAF lặng lẽ cho qua mọi request.
4. Chạy chế độ theo dõi (request khớp luật vẫn đi qua, chỉ ghi cảnh báo) ít nhất một tuần, xem `cscli alerts list`, rồi chuyển sang chặn:
   ```bash
   sed -i 's|^appsec_config: .*|appsec_config: local/appsec-site-block|' /etc/crowdsec/acquis.d/web-appsec.yaml
   systemctl restart crowdsec
   ```

Hỏng thì cho qua: AppSec chết, chậm (nginx 2 giây, API 1,5 giây) hay khoá sai đều không làm sập trang. Không soi: tệp tĩnh `/assets/`, báo cáo agent (`/api/agent/*`) và endpoint của worker node (đã có xác thực token riêng; log hệ thống trong đó báo oan chắc chắn), tệp tải lên (multipart), body quá 256 KB. Cookie, header `Authorization` và giá trị các trường mật khẩu / token / OTP / secret được che trước khi gửi sang AppSec, nên không lọt vào cảnh báo của CrowdSec.

## Nâng cấp

```bash
docker compose exec postgres sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > backup-$(date +%F).dump
git pull                     # docker-compose.yml, .env.example, update-env.sh mới
./update-env.sh              # sửa .env: phiên bản mới + các dòng còn thiếu (hỏi từng mục)
docker compose up -d
```

`update-env.sh` (chạy trước `up -d`, khi postgres còn chạy):
- đặt `MH_VERSION` = bản trong `.env.example` (hoặc `--version 2026.11.05.1` để ghim bản khác);
- sinh `MFA_ENCRYPTION_KEY` nếu còn trống;
- gợi ý `WEB_HOSTNAMES`, VIP còn thiếu trong `CERT_EXTRA_SANS`, `WEBHOOK_ALLOWED_HOSTS`, `EMAIL_ALLOWED_DOMAINS`, `TELEGRAM_ALLOWED_CHATS`, `MANAGEMENT_ALLOWED_CIDRS` **từ dữ liệu đang chạy** (đích cảnh báo đang bật, IP BMC/ESXi đã lưu). Nhờ vậy bật danh sách cho phép mà không tắt nhầm đích nào;
- hỏi `AUDIT_SYSLOG_TARGET` (Enter = bỏ qua).

Enter = nhận gợi ý, `-` = để trống. `--dry-run` chỉ in thay đổi; `--yes` nhận hết gợi ý. Script chỉ đọc CSDL, sao lưu `.env` thành `.env.bak-<giờ>` trước khi ghi, không in khoá. Sau đó sao lưu `.env` ra nơi an toàn.

Sau khi lên 2026.12.14.x ít nhất 1 ngày: `./update-env.sh --enforce-ip-binding && docker compose up -d api`. Script tự kiểm sổ 7 ngày gần nhất (dòng "Worker node token used from an unexpected address" trên trang Audit log); còn lượt gọi từ IP lạ, hoặc bản mới chạy chưa đủ 24 giờ, thì không bật.

Compose kéo image bản mới, migrate, rồi chỉ tạo lại các service ứng dụng; postgres và redis giữ nguyên. Worker node tự lên bản mới trong khoảng 2 phút.

Từ 2026.12.15.2, api tự siết quyền của worker node có nhóm ngay khi khởi động. Không cần làm gì thêm.
- Postgres: chỉ ghi dữ liệu đo, chỉ đọc cấu hình, không chạm bảng người dùng/kênh nhận/phân quyền.
- Redis: chỉ hàng đợi của nhóm mình, không PSYNC/MONITOR.

Kiểm tra: `docker compose logs api | grep "quyền CSDL tối thiểu"`. Nếu một node báo lỗi `permission denied`, gửi dòng đó để bổ sung quyền.

Riêng khi `docker-compose.yml` mới đổi image postgres (vd. 2026.11.28.4: `timescaledb:2.29.3-pg16` — PostgreSQL 16.16, vá CVE): `up -d` tạo lại postgres (mất kết nối CSDL ~10–30 giây, dữ liệu giữ nguyên trong volume), rồi `migrate` tự chạy `ALTER EXTENSION timescaledb UPDATE`. Luôn chạy dòng `pg_dump` ở trên trước. Kiểm sau nâng cấp: `docker compose exec postgres psql -U monitor -d monitor_hardware -Atc "show server_version; select extversion from pg_extension where extname='timescaledb'"`.

### Lên 2026.12.30.x: agent FreeBSD 1.0.3, bỏ giới hạn xem bí mật

- **2026.12.30.2:** lấy lệnh cài agent, xem mật khẩu BMC / token agent / mở console không còn giới hạn 30 máy mỗi giờ và không còn tin "Many BMC credentials viewed". Vẫn hỏi mật khẩu + 2FA mỗi lần xem và vẫn ghi Secret access log. Muốn bật lại: thêm `SECRET_REVEAL_MAX_SERVERS_PER_HOUR=30` và `SECRET_REVEAL_NOTIFY_SERVERS=10` vào `.env` rồi `docker compose up -d`.

Agent FreeBSD: máy không ra Internet (pkg không cài được smartmontools) vẫn có model/serial của mọi ổ và SMART của ổ NVMe; ổ trong pool ZFS ghi bằng nhãn (`gpt/…`, `diskid/…`) nay ghép đúng ổ. Ổ SATA/SAS vẫn cần smartmontools mới có SMART. Máy FreeBSD phải **cài lại agent** (lệnh cài ở tab *Overview*) mới lên 1.0.3. Linux/Windows không đổi.

### Lên 2026.12.29.x: 2FA bắt buộc cho mọi tài khoản

Từ bản này không ai đăng nhập được bằng mật khẩu suông, kể cả tài khoản từng tắt 2FA.
- **Trước khi nâng cấp:** đảm bảo ít nhất một admin đã bật 2FA.
- **Sau khi nâng cấp:** ai chưa có 2FA phải nhận mã thiết lập từ admin: Users → tài khoản đó → **Issue setup code**. Mã chỉ hiện một lần, hạn 72 giờ. Người dùng nhập mã này ở trang đăng nhập rồi quét QR.
- **Không còn admin nào vào được:** cấp mã ngay trên máy Core (không đổi mật khẩu, đăng xuất mọi phiên của tài khoản đó, ghi vào Secret access log):

  ```bash
  docker compose run --rm migrate node dist/apps/migrate/main.js --mfa-setup-code admin@example.com
  ```

Cũng trong bản này:
- Mọi thao tác ghi trên web (kể cả lần bị từ chối 403) đều vào Secret access log.
- Viewer không còn đọc được danh mục IDC/tầng/tủ, luật cảnh báo, Forecast.
- Agent Linux 2.2.18 kiểm chữ ký công cụ (HDSentinel/StorCLI/…) do Core ký. Agent cũ vẫn chạy, nhưng chỉ kiểm chữ ký sau khi cài lại.
- Tuỳ chọn `AGENT_INSTALL_ALLOWED_CIDRS` (trống = như cũ): giới hạn dải IP tải được script cài agent.

Quay về bản cũ: đặt lại `MH_VERSION` cũ rồi `docker compose up -d`. Migrate chỉ thêm bảng/cột, nên bản cũ vẫn chạy được trên CSDL đã nâng.

> Không chạy `docker compose down -v`: cờ `-v` xoá sạch CSDL và chứng chỉ.

## Agent, ESXi, worker node

- **Agent**: mở máy chủ → tab *Overview* → chạy lệnh cài trên máy đó. Hỗ trợ Linux có Python 3.5+ (Ubuntu 16.04→24.04, Debian 11–13, CentOS/Rocky/Alma 7–9), Windows Server 2016+ và FreeBSD (đã thử 14.5; cần python3 — máy không ra Internet thì phải có sẵn hoặc có mirror pkg nội bộ).
- **VMware ESXi**: không cài gì lên host. Dùng thẻ *VMware ESXi (vSphere API)* ở tab *Overview*.
- **Worker node** ở site khác:
  1. Trong `.env`, đặt `POSTGRES_BIND_ADDRESS` và `REDIS_BIND_ADDRESS` bằng IP mạng riêng của máy này, rồi `docker compose up -d`. Postgres và Redis khởi động lại vài giây.
  2. Vào *Worker Groups* → thêm node → chạy lệnh cài trên node.
  3. Chỉ mở cổng 3000/5432/6379 cho IP các node: `sudo COMPOSE_DIR=$PWD bash firewall/sync-worker-firewall.sh`. Nên đặt chạy định kỳ.

## Công cụ agent (HDSentinel, StorCLI, SMCIPMITool)

Ba công cụ này của hãng thứ ba có giấy phép riêng, nên **không nằm trong image** (image để public). Site mới bắt đầu với kho công cụ trống. Có hai cách nạp:

- **Tải lên qua giao diện**: *Servers → Agent Tools*.
- **Chép nguyên kho từ site cũ** (khoảng 220 MB). Gửi tệp này qua kênh riêng, không đưa lên Docker Hub:
  ```bash
  # trên site cũ (cùng thư mục với docker-compose.yml của site đó)
  docker compose run --rm --no-deps -v "$PWD":/out --entrypoint sh api -c 'tar czf /out/agent-tools.tgz -C /data/agent-tools .'
  # trên site mới
  docker compose run --rm --no-deps -v "$PWD":/in --entrypoint sh api -c 'tar xzf /in/agent-tools.tgz -C /data/agent-tools'
  ```

Worker node tự đồng bộ công cụ từ Core. Còn MegaCLI do agent tự tải từ Broadcom, và smartmontools/mdadm lấy từ kho gói của hệ điều hành.

Thiếu công cụ nào thì mất phần dữ liệu tương ứng:

| Công cụ | Thiếu thì |
|---|---|
| HDSentinel | Không có "số ngày còn lại" của ổ đĩa; SMART qua smartctl vẫn có. |
| StorCLI | Không có dữ liệu RAID LSI/Dell trên máy không tải được MegaCLI. |
| SMCIPMITool | Máy Supermicro đặt giao thức SMCIPMI không poll được; chuyển sang Redfish/IPMI. |

## Chẩn đoán BMC không kết nối được (iLO / iDRAC)

Máy hiện `unreachable` / `auth_error` mà không rõ vì sao:

```bash
sudo bash tools/diagnose-bmc.sh <IP-của-iLO>
```

Script hỏi tài khoản iLO (Enter để bỏ qua; mật khẩu không ghi vào báo cáo),
rồi thử từ BÊN TRONG container worker: mạng, bắt tay TLS (cấu hình hiện tại và
cấu hình cho firmware cũ), Redfish theo đúng đường quét của hệ thống, IPMI, và
gom lỗi thật trong log worker. Sai mật khẩu thì dừng sau một lần để không khoá
tài khoản. Báo cáo lưu ở `./bmc-diag-<ip>-<thời-gian>.txt`. Máy thuộc worker
group thì chạy trên node của group đó.

## Những gì KHÔNG nằm trong image

| Thứ | Ở site mới |
|---|---|
| Dữ liệu và cấu hình nhập trên giao diện: tài khoản, máy chủ và mật khẩu BMC, luật cảnh báo đã sửa, SMTP/Telegram/webhook, báo cáo định kỳ, IDC/tầng/tủ rack, nhóm máy, phân quyền | Tạo lại trên giao diện, **hoặc** chuyển CSDL cũ sang (xem mục Khôi phục) kèm đúng `BMC_CREDENTIALS_ENCRYPTION_KEY` cũ |
| Công cụ agent (HDSentinel, StorCLI, SMCIPMITool) | Tải lên qua *Servers → Agent Tools*, hoặc chép kho (mục trên) |
| Agent đã cài trên máy chủ, worker node đã cài | Vẫn trỏ về Core cũ và tin CA cũ → cài lại bằng lệnh của site mới |
| Firewall cho worker node | Chạy `firewall/sync-worker-firewall.sh` bằng root, đặt chạy định kỳ (systemd timer hoặc cron) |
| Siết `pg_hba` (Postgres chỉ nhận IP worker) | Mặc định Postgres nhận mọi IP có mật khẩu; được che bởi bind address, firewall và mật khẩu ngẫu nhiên |
| Trình duyệt tin chứng chỉ | CA tự sinh nên trình duyệt sẽ cảnh báo. Nhập `ca.crt` vào máy người dùng, hoặc đặt chứng chỉ thật vào volume `certs` |
| Chứng chỉ của worker node | `certs` tự sinh `ingest.crt`/`ingest.key` (cùng CA, chỉ mang VIP trong `CERT_EXTRA_SANS`, KHÔNG mang tên Core); node tải cặp này, không còn nhận khoá của Core. Tự đặt chứng chỉ riêng (không có khoá CA) thì phải tự đặt cả `ingest.crt`/`ingest.key` |
| Đồng bộ giờ (NTP), Docker, mạng ra Internet (Docker Hub, MegaCLI) | Chuẩn bị trên máy host |

## Cỡ máy

| Quy mô | Máy Core | Thêm vào `.env` |
|---|---|---|
| ≤ 200 máy chủ | 8 vCPU, 16 GB, SSD 100 GB | (mặc định) |
| ~1000 | 16 vCPU, 64 GB, NVMe 500 GB | `PG_SHARED_BUFFERS=16GB` `PG_EFFECTIVE_CACHE_SIZE=40GB` `PG_SHM_SIZE=4g` `WORKER_REPLICAS=10` |
| ~2500 | 32 vCPU, 128 GB, NVMe 1 TB | `PG_SHARED_BUFFERS=32GB` `PG_EFFECTIVE_CACHE_SIZE=80GB` `PG_WORK_MEM=32MB` `PG_MAINTENANCE_WORK_MEM=2GB` `PG_MAX_WAL_SIZE=32GB` `PG_SHM_SIZE=8g` `WORKER_REPLICAS=12` `WORKER_CONCURRENCY=80` `WORKER_RATE_LIMIT_PER_SECOND=300` `DB_POOL_MAX=12` `AGENT_ALERTS_CONCURRENCY=20` |

## Khôi phục từ bản sao lưu

TimescaleDB cần hai bước *pre/post restore*:

```bash
docker compose stop api worker ml web
docker compose exec -T postgres sh -c 'dropdb -U "$POSTGRES_USER" "$POSTGRES_DB" && createdb -U "$POSTGRES_USER" "$POSTGRES_DB"'
docker compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "CREATE EXTENSION IF NOT EXISTS timescaledb; SELECT timescaledb_pre_restore();"'
docker compose exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner' < backup-YYYY-MM-DD.dump
docker compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT timescaledb_post_restore();"'
docker compose up -d
```

## Phát hành image (cho người phát triển)

Trên máy có mã nguồn (không phải repo này — repo này chỉ chứa phần triển khai):

```bash
cp docker/release.env.example docker/release.env   # REGISTRY=docker.io/<tổ-chức>  (KHÔNG có / cuối)
docker login                                        # token có quyền Read & Write
./scripts/release.sh                                # test → build → soát bí mật → đẩy :<phiên-bản> và :latest
```

Mỗi phiên bản (`YYYY.MM.DD.N`) chỉ phát hành một lần; script từ chối đẩy đè một số đã có.
