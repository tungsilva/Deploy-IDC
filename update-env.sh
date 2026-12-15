#!/usr/bin/env bash
# Cập nhật .env khi nâng cấp: đặt MH_VERSION mới, sinh khoá còn thiếu, và điền
# các biến an ninh (pentest 14-12-2026) TỪ DỮ LIỆU ĐANG CHẠY — để bật danh sách
# cho phép mà không tắt nhầm đích cảnh báo / BMC nào đang dùng.
#
# Chạy trong thư mục deploy (cạnh .env), SAU `git pull`, TRƯỚC `docker compose up -d`:
#   ./update-env.sh                  hỏi từng mục (Enter = nhận gợi ý)
#   ./update-env.sh --dry-run        chỉ in thay đổi, không ghi gì
#   ./update-env.sh --yes            nhận mọi gợi ý, không hỏi
#   ./update-env.sh --enforce-ip-binding
#                                    (≥ 1 ngày sau nâng cấp) bật WORKER_NODE_IP_BINDING=enforce
#                                    nếu sổ không có lượt gọi node nào từ IP lạ
# Tuỳ chọn khác: --version X (mặc định: MH_VERSION trong .env.example),
#   --cidr-prefix 16|24 (độ rộng dải gợi ý cho MANAGEMENT_ALLOWED_CIDRS, mặc định 16),
#   --syslog udp://host:514 (đặt AUDIT_SYSLOG_TARGET).
#
# An toàn: chỉ ĐỌC CSDL (SELECT); sao lưu .env thành .env.bak-<giờ> trước khi
# ghi; giữ nguyên quyền/chủ của .env; không in giá trị bí mật.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="${ENV_FILE:-$DIR/.env}"
EXAMPLE="${ENV_EXAMPLE:-$DIR/.env.example}"

YES=0 DRY=0 ENFORCE=0 VERSION="" PREFIX=16 SYSLOG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y) YES=1 ;;
    --dry-run|-n) DRY=1 ;;
    --enforce-ip-binding) ENFORCE=1 ;;
    --version) VERSION="${2:?--version cần giá trị}"; shift ;;
    --cidr-prefix) PREFIX="${2:?--cidr-prefix cần 16 hoặc 24}"; shift ;;
    --syslog) SYSLOG="${2:?--syslog cần giá trị}"; shift ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Không hiểu tham số: $1 (xem --help)" >&2; exit 2 ;;
  esac
  shift
done
case "$PREFIX" in 8|16|24) ;; *) echo "--cidr-prefix chỉ nhận 8, 16 hoặc 24" >&2; exit 2 ;; esac
if [ "$YES" = 0 ] && [ "$DRY" = 0 ] && ! [ -t 0 ]; then
  echo "Không có terminal để hỏi — chạy lại với --yes (nhận gợi ý) hoặc --dry-run." >&2
  exit 2
fi

[ -f "$ENV_FILE" ] || { echo "Không thấy $ENV_FILE (chạy trong thư mục deploy, cạnh .env)." >&2; exit 1; }
[ -f "$EXAMPLE" ] || { echo "Không thấy $EXAMPLE — chạy git pull trước." >&2; exit 1; }
cd "$DIR"

WORK="$(mktemp "$DIR/.env.update.XXXXXX")"
trap 'rm -f "${WORK:?}" "$WORK.t" "$WORK.err"' EXIT
trap 'exit 130' INT TERM HUP
cat "$ENV_FILE" > "$WORK"

say()  { printf '%s\n' "$*"; }
head_() { printf '\n== %s\n' "$*"; }
warn() { printf '  ! %s\n' "$*"; }

# ── Đọc / ghi .env ─────────────────────────────────────────────────────────
# Giá trị dòng KEY= cuối cùng (bỏ dòng comment, bỏ ngoặc kép/đơn bao ngoài và
# comment cuối dòng " # …" của giá trị không ngoặc).
env_get() {
  awk -v k="$1" -v sq="'" '
    index($0, k "=") == 1 { v = substr($0, length(k) + 2); found = 1 }
    END {
      if (!found) exit
      sub(/^[ \t]+/, "", v)
      f = substr(v, 1, 1)
      if (f == "\"" || f == sq) {
        rest = substr(v, 2); e = index(rest, f)
        v = e ? substr(rest, 1, e - 1) : rest
      } else sub(/[ \t]+#.*$/, "", v)
      gsub(/^[ \t]+|[ \t]+$/, "", v)
      print v
    }' "$WORK"
}
env_has() { grep -q "^$1=" "$WORK"; }

# Đoạn chú thích ngay trên dòng KEY (hoặc "# KEY=") trong .env.example, để
# dòng thêm mới có giải thích. Dòng mẫu bị comment của khoá KHÁC cắt đoạn.
example_doc() {
  awk -v k="$1" '
    index($0, k "=") == 1 || $0 ~ ("^#[ \t]*" k "=") { printf "%s", buf; exit }
    /^#[ \t]*[A-Z][A-Z0-9_]*=/ { buf = ""; next }
    /^#/ { buf = buf $0 "\n"; next }
    { buf = "" }' "$EXAMPLE"
}

CHANGES=()
SECRET_KEYS=" MFA_ENCRYPTION_KEY "
env_set() {
  local key="$1" val="$2" old shown_old shown_new had=1
  old="$(env_get "$key")"
  env_has "$key" || had=0
  if [ "$had" = 1 ] && [ "$old" = "$val" ]; then return 0; fi
  if [ "$had" = 1 ]; then
    KEY="$key" VAL="$val" awk 'index($0, ENVIRON["KEY"] "=") == 1 { print ENVIRON["KEY"] "=" ENVIRON["VAL"]; next } { print }' \
      "$WORK" > "$WORK.t"
  elif grep -qE "^#[[:space:]]*$key=" "$WORK"; then
    # Dòng mẫu đang bị comment ("# KEY=…") → bỏ comment tại chỗ, giữ vị trí + giải thích.
    KEY="$key" VAL="$val" awk '
      !done && $0 ~ "^#[ \t]*" ENVIRON["KEY"] "=" { print ENVIRON["KEY"] "=" ENVIRON["VAL"]; done = 1; next } { print }' \
      "$WORK" > "$WORK.t"
  else
    { cat "$WORK"; printf '\n'; example_doc "$key"; printf '%s=%s\n' "$key" "$val"; } > "$WORK.t"
  fi
  cat "$WORK.t" > "$WORK"; rm -f "$WORK.t"
  if [[ "$SECRET_KEYS" == *" $key "* ]]; then shown_old="${old:+(đã có)}"; shown_new="(sinh mới — không in)"
  else shown_old="$old"; shown_new="$val"; fi
  [ "$had" = 1 ] || shown_old="(chưa có dòng)"
  CHANGES+=("$key: ${shown_old:-(trống)} → ${shown_new:-(trống)}")
}

# ── Danh sách ──────────────────────────────────────────────────────────────
split_list() { printf '%s\n' "$1" | tr ',; \t' '\n' | sed '/^$/d'; }
join_list() { paste -sd, - | sed 's/,$//'; }
uniq_keep() { awk 'NF && !seen[$0]++'; }

# Mục $1 có nằm trong danh sách (dòng) $2 không — so khớp đúng hoặc "*.miền".
covered() {
  local it="$1" p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ "$it" = "$p" ] && return 0
    case "$p" in \*.*) case "$it" in *"${p#\*}") return 0 ;; esac ;; esac
  done <<< "$2"
  return 1
}

# Hỏi người vận hành. In câu hỏi ra stderr; trả lời ra stdout.
# Enter = gợi ý; "-" = để trống.
ask() {
  local q="$1" def="$2" ans
  if [ "$YES" = 1 ] || [ "$DRY" = 1 ]; then printf '%s' "$def"; return; fi
  read -r -p "  $q [${def:-trống}] (Enter = nhận, - = để trống): " ans < /dev/tty || ans=""
  ans="$(printf '%s' "$ans" | tr -d '[:space:]')"
  if [ -z "$ans" ]; then printf '%s' "$def"; elif [ "$ans" = "-" ]; then printf ''; else printf '%s' "$ans"; fi
}

# Chỉ nhận ký tự của tên/IP/CIDR/URL — không có dấu nháy, khoảng trắng, xuống dòng.
safe_value() { [[ "$1" =~ ^[][A-Za-z0-9.*:_@/,+-]*$ ]]; }
ask_list() {
  local q="$1" def="$2" ans
  while :; do
    ans="$(ask "$q" "$def")"
    ans="$(split_list "$ans" | uniq_keep | join_list)"
    if safe_value "$ans"; then printf '%s' "$ans"; return; fi
    echo "  $q: giá trị có ký tự lạ — chỉ dùng chữ, số và . * : _ @ / , - [ ]" >&2
    if [ "$YES" = 1 ] || [ "$DRY" = 1 ]; then echo "  Sửa tay dòng $q trong .env rồi chạy lại." >&2; exit 1; fi
  done
}

# ── CSDL (chỉ đọc) ─────────────────────────────────────────────────────────
DB_OK=0
q() {
  docker compose exec -T postgres sh -c \
    'psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "$1"' _ "$1" < /dev/null 2>/dev/null
}
if q 'select 1' > /dev/null; then DB_OK=1; fi

say "Tệp: $ENV_FILE"
[ "$DB_OK" = 1 ] || warn "Không đọc được CSDL (postgres chưa chạy?) — bỏ qua phần gợi ý từ dữ liệu, chỉ sửa phiên bản/khoá."

# ── WORKER_NODE_IP_BINDING (chạy riêng, ≥ 1 ngày sau nâng cấp) ────────────
# 1 ngày là đủ: mỗi node gọi core ~2 phút/lần (đồng bộ runtime) + mỗi giờ
# (token) + 15 phút (mật khẩu) — node nào đi qua NAT/IP lệch đã hiện trong sổ.
if [ "$ENFORCE" = 1 ]; then
  head_ "WORKER_NODE_IP_BINDING"
  [ "$DB_OK" = 1 ] || { echo "Cần CSDL để kiểm sổ — dừng." >&2; exit 1; }
  if [ "$(env_get WORKER_NODE_IP_BINDING)" = "enforce" ]; then
    say "  Đã là enforce — không đổi."
  else
    foreign="$(q "select n || ' từ ' || ip || ' (' || c || ' lần, gần nhất ' || t || ' UTC)' from (
                    select coalesce(w.name, l.\"subjectName\", '?') as n, coalesce(l.\"sourceIp\", '?') as ip,
                           sum(l.\"accessCount\") as c, to_char(max(l.\"lastAccessedAt\"), 'YYYY-MM-DD HH24:MI') as t
                    from credential_access_logs l left join workers w on w.id = l.\"workerId\"
                    where l.kind = 'worker-node-foreign-ip' and l.\"lastAccessedAt\" > now() - interval '7 days'
                    group by 1, 2) s order by n, ip")" || { echo "Không đọc được sổ (bản đang chạy cũ hơn 2026.12.14?) — dừng." >&2; exit 1; }
    # Số giờ kể từ lượt xoay token đầu tiên = bản mới đã chạy bao lâu.
    hours="$(q "select coalesce(floor(extract(epoch from now() - min(\"accessedAt\")) / 3600), -1)::int
                from credential_access_logs where kind = 'worker-node-token-rotated'")"
    # Node chưa gọi về trong 24 giờ qua thì chưa kiểm được IP của nó.
    silent="$(q "select name || ' (' || coalesce(ip, '?') || ', lần cuối ' || coalesce(to_char(\"runtimeSeenAt\", 'YYYY-MM-DD HH24:MI') || ' UTC', 'chưa bao giờ') || ')'
                 from workers where \"nodeTokenCiphertext\" is not null
                   and (\"runtimeSeenAt\" is null or \"runtimeSeenAt\" < now() - interval '24 hours') order by name" || true)"
    nodes="$(q "select count(*) from workers where \"nodeTokenCiphertext\" is not null" || echo '?')"
    if [ -n "$foreign" ]; then
      say "  Có lượt gọi node từ IP KHÁC IP đã khai (7 ngày qua):"
      printf '%s\n' "$foreign" | sed 's/^/    /'
      say "  Sửa IP của node trên trang Workers (hoặc bỏ NAT) rồi chạy lại. Chưa bật."
      exit 1
    fi
    if [ "$nodes" != "0" ] && [ "${hours:--1}" -lt 24 ]; then
      if [ "${hours:--1}" -lt 0 ]; then say "  Chưa node nào xoay token (bản 2026.12.14.x chưa chạy?) — đợi rồi chạy lại."
      else say "  Bản mới mới chạy $hours giờ, cần ≥ 24 giờ để mọi node kịp gọi về — chạy lại sau $((24 - hours)) giờ nữa."; fi
      exit 1
    fi
    if [ -n "$silent" ]; then
      warn "Node không gọi về trong 24 giờ qua — chưa kiểm được IP, nếu nó đi qua NAT sẽ bị từ chối khi chạy lại:"
      printf '%s\n' "$silent" | sed 's/^/      /'
    fi
    env_set WORKER_NODE_IP_BINDING enforce
  fi
fi

if [ "$ENFORCE" = 0 ]; then
# ── 1. Phiên bản ───────────────────────────────────────────────────────────
head_ "MH_VERSION"
[ -n "$VERSION" ] || VERSION="$(awk -F= '/^MH_VERSION=/{print $2}' "$EXAMPLE" | tail -n1)"
[[ "$VERSION" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}\.[0-9]+$|^latest$ ]] || { echo "Phiên bản lạ: '$VERSION'" >&2; exit 1; }
if [ "$(env_get MH_VERSION)" = "$VERSION" ]; then say "  Đã là $VERSION."; else say "  $(env_get MH_VERSION) → $VERSION"; fi
env_set MH_VERSION "$VERSION"

# ── 2. Khoá 2FA riêng ──────────────────────────────────────────────────────
head_ "MFA_ENCRYPTION_KEY"
if [ -n "$(env_get MFA_ENCRYPTION_KEY)" ]; then
  say "  Đã có — giữ nguyên."
else
  command -v openssl > /dev/null || { echo "Cần openssl để sinh khoá." >&2; exit 1; }
  key="$(openssl rand -hex 32)"
  [ "${#key}" = 64 ] || { echo "openssl không sinh được khoá." >&2; exit 1; }
  env_set MFA_ENCRYPTION_KEY "$key"; key=""
  say "  Đã sinh khoá mới. SAO LƯU .env ra nơi an toàn sau khi chạy xong."
fi

# ── 3. Dữ liệu đang chạy ───────────────────────────────────────────────────
VIPS="" WORKER_IPS=""
if [ "$DB_OK" = 1 ]; then
  VIPS="$(q "select distinct lower(x) from (
             select split_part(\"vipAddress\", '/', 1) as x from worker_groups where coalesce(\"vipAddress\", '') <> ''
             union select substring(\"ingestAddress\" from '^(?:[A-Za-z][A-Za-z0-9+.-]*://)?\\[?([^]/:]+)') from worker_groups
               where coalesce(\"ingestAddress\", '') <> '') s where x is not null" || true)"
  WORKER_IPS="$(q "select distinct ip from workers where coalesce(ip, '') <> ''" || true)"
fi
# IP của máy Core (để nhận ra tên trỏ về Core).
CORE_HOST="$(env_get CORE_EXTERNAL_HOST)"
LOCAL_IPS="$( { hostname -I 2>/dev/null | tr ' ' '\n'; printf '%s\n' "$CORE_HOST"; } | sed '/^$/d')"
resolve4() { { getent ahostsv4 "$1" 2>/dev/null || true; } | awk '{print $1}' | sort -u; }
is_ip() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$1" == *:* ]]; }

# ── 4. WEB_HOSTNAMES ───────────────────────────────────────────────────────
head_ "WEB_HOSTNAMES (tên/IP người dùng gõ vào trình duyệt)"
cur="$(env_get WEB_HOSTNAMES)"
if [ -n "$cur" ]; then
  say "  Đã có: $cur — giữ nguyên."
else
  # Ứng viên: tên trong CERT_EXTRA_SANS + tên trong chứng chỉ web đang chạy.
  # CHỈ gợi ý tên phân giải về chính máy Core — tên của VIP/worker node mà lọt
  # vào đây sẽ bị rút khỏi chứng chỉ node → agent sau VIP đó đứt TLS.
  cands="$(split_list "$(env_get CERT_EXTRA_SANS)")"
  if command -v openssl > /dev/null; then
    port="$(env_get WEB_PORT)"; port="${port:-8443}"
    live="$(echo | timeout 5 openssl s_client -connect "127.0.0.1:$port" -servername localhost 2>/dev/null \
      | openssl x509 -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr -d ' ' | tr ',' '\n' \
      | sed -n -e 's/^DNS://p' -e 's/^IPAddress://p' || true)"
    cands="$(printf '%s\n%s\n' "$cands" "$live")"
  fi
  sugg="" unsure=""
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    case " localhost api web server 127.0.0.1 ::1 $CORE_HOST " in *" $n "*) continue ;; esac
    if printf '%s\n%s\n' "$VIPS" "$WORKER_IPS" | grep -qxF -- "$n"; then continue; fi
    if is_ip "$n"; then
      printf '%s\n' "$LOCAL_IPS" | grep -qxF -- "$n" && sugg="$sugg,$n" || unsure="$unsure $n"
      continue
    fi
    ips="$(resolve4 "$n")"
    if [ -n "$ips" ] && ! printf '%s\n' "$ips" | grep -qvxFf <(printf '%s\n' "$LOCAL_IPS"); then
      sugg="$sugg,$n"
    elif [ -n "$ips" ] && printf '%s\n' "$ips" | grep -qxFf <(printf '%s\n%s\n' "$VIPS" "$WORKER_IPS"); then
      continue
    else
      unsure="$unsure $n"
    fi
  done <<< "$(printf '%s\n' "$cands" | uniq_keep)"
  sugg="$(split_list "$sugg" | uniq_keep | join_list)"
  [ -z "$unsure" ] || warn "Không rõ là tên web hay tên VIP (không phân giải về Core), KHÔNG tự thêm:$unsure"
  say "  Thêm mọi tên người dùng đang gõ để mở web (kể cả tên chưa có trong chứng chỉ)."
  val="$(ask_list "WEB_HOSTNAMES" "$sugg")"
  if [ -z "$val" ]; then
    warn "Để trống: chứng chỉ chỉ mang CORE_EXTERNAL_HOST + CERT_EXTRA_SANS (như cũ)."
    env_has WEB_HOSTNAMES || env_set WEB_HOSTNAMES ""
  else
    env_set WEB_HOSTNAMES "$val"
  fi
fi

# ── 5. CERT_EXTRA_SANS phải có VIP của mọi nhóm ────────────────────────────
if [ -n "$VIPS" ]; then
  head_ "CERT_EXTRA_SANS (VIP/ingest của mọi Worker Group)"
  cur="$(split_list "$(env_get CERT_EXTRA_SANS)")"
  miss=""
  while IFS= read -r v; do [ -n "$v" ] && ! covered "$v" "$cur" && miss="$miss,$v"; done <<< "$VIPS"
  if [ -z "$miss" ]; then
    say "  Đủ VIP — giữ nguyên."
  else
    say "  Thiếu VIP:${miss//,/ }"
    val="$(ask_list "CERT_EXTRA_SANS" "$(printf '%s\n%s\n' "$cur" "$(split_list "$miss")" | uniq_keep | join_list)")"
    if [ -n "$val" ]; then env_set CERT_EXTRA_SANS "$val"; else warn "Không để trống CERT_EXTRA_SANS khi có Worker Group — giữ nguyên."; fi
  fi
fi

# ── 6. Danh sách đích cảnh báo ─────────────────────────────────────────────
# $1 khoá, $2 nhãn, $3 các mục đang được dùng (dòng). Gợi ý = đang khai ∪ đang dùng.
allowlist_step() {
  local key="$1" label="$2" used="$3" cur miss="" it val
  head_ "$key ($label)"
  cur="$(split_list "$(env_get "$key")")"
  if [ -z "$used" ]; then
    say "  Không có $label nào đang bật."
    if [ -z "$cur" ]; then env_has "$key" || env_set "$key" ""; say "  Để trống = không thêm được đích mới cho tới khi khai."; fi
    return 0
  fi
  say "  Đang dùng: $(printf '%s\n' "$used" | join_list)"
  while IFS= read -r it; do [ -n "$it" ] && ! covered "$it" "$cur" && miss="$miss,$it"; done <<< "$used"
  if [ -n "$cur" ] && [ -z "$miss" ]; then say "  Đã khai đủ — giữ nguyên."; return 0; fi
  [ -z "$cur" ] || say "  Thiếu trong danh sách đang khai:${miss//,/ } → sẽ bị TẮT khi api khởi động nếu không thêm."
  val="$(ask_list "$key" "$(printf '%s\n%s\n' "$cur" "$(split_list "$miss")" | uniq_keep | join_list)")"
  local left=""
  while IFS= read -r it; do [ -n "$it" ] && ! covered "$it" "$(split_list "$val")" && left="$left $it"; done <<< "$used"
  [ -z "$val" ] || [ -z "$left" ] || warn "Các đích sau sẽ bị TẮT khi api khởi động:$left"
  [ -n "$val" ] || warn "Để trống: đích cũ vẫn nhận, nhưng không thêm/sửa đích nào được."
  if [ -z "$val" ]; then env_has "$key" || env_set "$key" ""; else env_set "$key" "$val"; fi
}

if [ "$DB_OK" = 1 ]; then
  hooks="$(q "select distinct rtrim(lower(trim(both '[]' from substring(url from '^[A-Za-z][A-Za-z0-9+.-]*://(?:[^@/?#]*@)?(\\[[^]]+\\]|[^:/?#]+)'))), '.')
              from webhook_targets where enabled" | sed '/^$/d' || true)"
  allowlist_step WEBHOOK_ALLOWED_HOSTS "host webhook/Slack" "$hooks"

  mails="$(q "select distinct rtrim(lower(trim(regexp_replace(trim(coalesce(substring(a from '<([^>]*)>'), a)), '^.*@', ''))), '.')
              from (select email as a from email_recipients where enabled
                    union all select unnest(recipients) from report_schedules where enabled) s
              where a like '%@%'" | sed '/^$/d' || true)"
  allowlist_step EMAIL_ALLOWED_DOMAINS "miền email nhận cảnh báo/báo cáo" "$mails"

  chats="$(q "select distinct trim(\"chatId\") from telegram_targets where enabled" | while IFS= read -r c; do
            if [[ "$c" =~ ^-?[0-9]{1,20}$ ]]; then printf '%s\n' "$c" | sed -E 's/^(-?)0+([0-9])/\1\2/'
            elif [[ "$c" =~ ^@[A-Za-z][A-Za-z0-9_]{3,31}$ ]]; then printf '%s\n' "${c,,}"
            elif [ -n "$c" ]; then echo "  ! chat Telegram không hợp lệ, bỏ qua: $c" >&2; fi
          done | sort -u || true)"
  allowlist_step TELEGRAM_ALLOWED_CHATS "chat Telegram" "$chats"
fi

# ── 7. MANAGEMENT_ALLOWED_CIDRS ────────────────────────────────────────────
if [ "$DB_OK" = 1 ]; then
  head_ "MANAGEMENT_ALLOWED_CIDRS (dải mạng BMC/ESXi)"
  addrs="$(q "select distinct x from (select trim(\"bmcIp\") as x from servers
                union select trim(\"esxiHost\") from servers) s where coalesce(x, '') <> ''" || true)"
  ips="" bad=""
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    a="${a#[}"; a="${a%]}"
    if [[ "$a" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)(:[0-9]+)?$ ]]; then ips="$ips ${BASH_REMATCH[1]}"
    elif [[ "$a" == *:* ]]; then bad="$bad $a(IPv6)"
    else r="$(resolve4 "$a" | tr '\n' ' ')"; [ -n "$r" ] && ips="$ips $r" || bad="$bad $a"; fi
  done <<< "$addrs"
  # Gom theo /PREFIX, kèm số địa chỉ mỗi dải.
  nets="$(for ip in $ips; do
            IFS=. read -r o1 o2 o3 _ <<< "$ip"
            case "$PREFIX" in 8) echo "$o1.0.0.0/8" ;; 16) echo "$o1.$o2.0.0/16" ;; 24) echo "$o1.$o2.$o3.0/24" ;; esac
          done | sort | uniq -c | sort -k2 -V)"
  [ -z "$bad" ] || warn "Không đổi được ra IPv4, tự thêm tay nếu cần:$bad"
  cur="$(env_get MANAGEMENT_ALLOWED_CIDRS)"
  if [ -z "$nets" ]; then
    say "  Chưa có BMC/ESXi nào."
    env_has MANAGEMENT_ALLOWED_CIDRS || env_set MANAGEMENT_ALLOWED_CIDRS ""
  else
    say "  $(printf '%s\n' "$ips" | wc -w) địa chỉ BMC/ESXi đang lưu, gom theo /$PREFIX:"
    printf '%s\n' "$nets" | awk '{printf "    %-20s %s địa chỉ\n", $2, $1}'
    sugg="$(printf '%s\n' "$nets" | awk '{print $2}' | join_list)"
    if [ -n "$cur" ]; then
      # Đã khai: chỉ báo địa chỉ nằm ngoài (bash không tự so CIDR được → dùng python3 nếu có).
      if command -v python3 > /dev/null; then
        outside="$(CIDRS="$cur" ADDRS="$ips" python3 -I -c '
import ipaddress, os
nets = []
for c in os.environ["CIDRS"].replace(";", ",").replace(" ", ",").split(","):
    if c.strip():
        try: nets.append(ipaddress.ip_network(c.strip(), strict=False))
        except ValueError: pass
print(" ".join(a for a in os.environ["ADDRS"].split() if not any(ipaddress.ip_address(a) in n for n in nets)))')"
        if [ -z "$outside" ]; then say "  Đã khai ($cur) và phủ hết — giữ nguyên."
        else
          warn "Đã khai ($cur) nhưng các địa chỉ sau nằm NGOÀI → sẽ ngừng poll:$outside"
          val="$(ask_list MANAGEMENT_ALLOWED_CIDRS "$(printf '%s,%s' "$cur" "$sugg" | tr ',' '\n' | uniq_keep | join_list)")"
          env_set MANAGEMENT_ALLOWED_CIDRS "$val"
        fi
      else
        say "  Đã khai: $cur — giữ nguyên (không có python3 để kiểm phủ)."
      fi
    else
      say "  Khai = BMC/ESXi ngoài các dải này bị chặn (cả lúc poll); dải hẹp hơn: --cidr-prefix 24."
      val="$(ask_list MANAGEMENT_ALLOWED_CIDRS "$sugg")"
      [[ -z "$val" || "$val" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?,?)+$ ]] || warn "Có mục không giống CIDR IPv4 — api sẽ bỏ qua mục hỏng."
      if [ -z "$val" ]; then env_has MANAGEMENT_ALLOWED_CIDRS || env_set MANAGEMENT_ALLOWED_CIDRS ""; else env_set MANAGEMENT_ALLOWED_CIDRS "$val"; fi
    fi
    say "  Worker node KHÔNG đọc dòng này: node ở máy khác đặt MANAGEMENT_ALLOWED_CIDRS trong /etc/monitor-worker.env của nó."
  fi
fi

# ── 8. AUDIT_SYSLOG_TARGET ─────────────────────────────────────────────────
head_ "AUDIT_SYSLOG_TARGET (bản sao sổ ra syslog/SIEM ngoài)"
cur="$(env_get AUDIT_SYSLOG_TARGET)"
val="${SYSLOG:-}"
if [ -z "$val" ] && [ -n "$cur" ]; then say "  Đã có: $cur — giữ nguyên."
else
  [ -n "$val" ] || val="$(ask "AUDIT_SYSLOG_TARGET (udp://host:514 | tcp://host:514 | tls://host:6514)" "$cur")"
  if [ -n "$val" ]; then
    [[ "$val" =~ ^(udp|tcp|tls)://[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || { echo "AUDIT_SYSLOG_TARGET sai dạng: $val" >&2; exit 1; }
    env_set AUDIT_SYSLOG_TARGET "$val"
  else
    say "  Bỏ trống — sổ chỉ nằm trong CSDL + log api."
  fi
fi
fi  # ENFORCE = 0

# ── Kiểm + ghi ─────────────────────────────────────────────────────────────
head_ "Kết quả"
if [ ${#CHANGES[@]} -eq 0 ]; then say "  Không có gì cần đổi."; exit 0; fi
printf '  %s\n' "${CHANGES[@]}"

if ! docker compose --env-file "$WORK" config -q < /dev/null 2> "$WORK.err"; then
  echo "docker compose không đọc được .env mới — KHÔNG ghi:" >&2; sed 's/^/  /' "$WORK.err" >&2; rm -f "$WORK.err"; exit 1
fi
rm -f "$WORK.err"

if [ "$DRY" = 1 ]; then say ""; say "(--dry-run: chưa ghi gì)"; exit 0; fi

BACKUP="$ENV_FILE.bak-$(date +%Y%m%d-%H%M%S)"
cp -p "$ENV_FILE" "$BACKUP"
# Ghi đè nội dung tại chỗ → giữ nguyên quyền + chủ của .env.
cat "$WORK" > "$ENV_FILE"
say ""
say "Đã ghi $ENV_FILE (bản cũ: $BACKUP)."
perm="$(stat -c %a "$ENV_FILE" 2>/dev/null || echo '')"
case "$perm" in *[1-7]) warn ".env đang cho mọi user đọc ($perm) — nên: chmod 600 .env (nếu docker compose chạy bằng chính chủ tệp).";; esac
if [ "$ENFORCE" = 1 ]; then
  say "Tiếp theo: docker compose up -d api"
else
  say "Tiếp theo: docker compose up -d   (tự kéo image bản mới)"
  say "Rồi sao lưu .env ra nơi an toàn (có MFA_ENCRYPTION_KEY) và xoá các tệp .env.bak-* cũ khi không cần."
fi
