#!/bin/bash
# S3-хранилище Garage для резервных копий разработок (cai-cm и Гридень/lk).
# Контейнер «s3» на Proxmox, данные на диске копий /srv/backup (USB 320), наружу — https://s3.reoni.ru
# только для перечисленных адресов серверов. Инструкция — docs/s3.md.
#
# Запускать на pve от root:
#   bash install.sh АДРЕС_СЕРВЕРА_CAI АДРЕС_СЕРВЕРА_LK      (внешние IPv4 серверов, можно больше двух)
#   bash install.sh                                          (без адресов — S3 только внутри дома)
# Повторный запуск ничего не портит: контейнер, ключи и бакеты не пересоздаются, адреса в Caddy обновляются.
# Настройки (по желанию, перед командой): CAP=250G — место под S3, QUOTA=100GiB — предел одного бакета.
set -euo pipefail
GV=v2.6.0                       # версия Garage (https://garagehq.deuxfleurs.fr/_releases.html)
BIN=https://garagehq.deuxfleurs.fr/_releases/$GV/x86_64-unknown-linux-musl/garage
DATA=/srv/backup/s3             # на pve; в контейнере это /var/lib/garage
CAP=${CAP:-250G}
QUOTA=${QUOTA:-100GiB}
BUCKETS="cai lk"
CADDY_CT=101
DOMAIN=s3.reoni.ru
IPS=("$@")

command -v pct >/dev/null || { echo "Запускать на pve (Proxmox) от root"; exit 1; }
for ip in "${IPS[@]}"; do
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]] || { echo "Не похоже на IPv4: $ip"; exit 1; }
done

# 1. место: только на смонтированном диске копий, иначе писали бы на системный диск
mountpoint -q /srv/backup || { echo "/srv/backup не смонтирован (диск копий 320). Подключи диск: mount /srv/backup"; exit 1; }
mkdir -p "$DATA"
chown 100000:100000 "$DATA"     # root непривилегированного контейнера
echo "== Диск копий: $(df -h --output=avail /srv/backup | tail -1 | tr -d ' ') свободно"

# 2. контейнер (ищем по имени s3, чтобы не создать второй)
CT=$(pct list | awk 'NR>1 && $NF=="s3"{print $1}')
if [ -z "$CT" ]; then
  CT=$(pvesh get /cluster/nextid)
  pveam update >/dev/null || true
  TPL=$(pveam available --section system | awk '/debian-13-standard/{print $2}' | sort -V | tail -1)
  [ -n "$TPL" ] || { echo "Нет шаблона debian-13-standard в pveam"; exit 1; }
  pveam list local | grep -q "$TPL" || pveam download local "$TPL"
  echo "== Создаю контейнер $CT (s3)"
  pct create "$CT" "local:vztmpl/$TPL" --hostname s3 --cores 1 --memory 384 --swap 256 \
    --rootfs local-lvm:4 --net0 name=eth0,bridge=vmbr0,ip=dhcp --unprivileged 1 --onboot 1 \
    --features nesting=1 --mp0 "$DATA,mp=/var/lib/garage"
fi
pct status "$CT" | grep -q running || pct start "$CT"
for i in $(seq 30); do IP=$(pct exec "$CT" -- hostname -I 2>/dev/null | awk '{print $1}'); [ -n "$IP" ] && break; sleep 2; done
[ -n "${IP:-}" ] || { echo "Контейнер $CT не получил адрес"; exit 1; }
echo "== Контейнер $CT s3, адрес $IP (закрепи в роутере)"

# 3. Garage внутри контейнера
pct exec "$CT" -- env GV="$GV" BIN="$BIN" CAP="$CAP" QUOTA="$QUOTA" BUCKETS="$BUCKETS" bash -s <<'IN'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
command -v curl >/dev/null || { apt-get update -q; apt-get install -yq curl ca-certificates openssl; }
if ! /usr/local/bin/garage --version 2>/dev/null | grep -q "${GV#v}"; then
  curl -fsSL "$BIN" -o /usr/local/bin/garage.new
  chmod +x /usr/local/bin/garage.new
  /usr/local/bin/garage.new --version
  mv /usr/local/bin/garage.new /usr/local/bin/garage
  systemctl restart garage 2>/dev/null || true
fi
mkdir -p /var/lib/garage/meta /var/lib/garage/data
if [ ! -f /etc/garage.toml ]; then      # секреты создаются один раз
  umask 077
  cat > /etc/garage.toml <<CFG
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "sqlite"
metadata_auto_snapshot_interval = "6h"
replication_factor = 1

rpc_bind_addr = "127.0.0.1:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(openssl rand -hex 32)"

[s3_api]
s3_region = "garage"
api_bind_addr = "0.0.0.0:3900"

[admin]
api_bind_addr = "127.0.0.1:3903"
admin_token = "$(openssl rand -base64 32)"
CFG
fi
cat > /etc/systemd/system/garage.service <<'U'
[Unit]
Description=Garage S3
After=network-online.target
Wants=network-online.target
RequiresMountsFor=/var/lib/garage
[Service]
Environment=RUST_LOG=garage=info
ExecStart=/usr/local/bin/garage -c /etc/garage.toml server
Restart=always
RestartSec=5
LimitNOFILE=42000
[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload
systemctl enable -q garage
systemctl start garage
G="garage -c /etc/garage.toml"
for i in $(seq 20); do $G status >/dev/null 2>&1 && break; sleep 1; done
# раскладка: один узел; метка в папке данных — второй запуск её не трогает
if [ ! -f /var/lib/garage/.layout-done ]; then
  NODE=$($G node id -q | cut -d@ -f1)
  $G layout assign -z dom -c "$CAP" "$NODE"
  $G layout apply --version 1
  touch /var/lib/garage/.layout-done
fi
for b in $BUCKETS; do
  $G bucket info "$b" >/dev/null 2>&1 || $G bucket create "$b"
  $G key info "$b-backup" >/dev/null 2>&1 || $G key create "$b-backup"
  $G bucket allow --read --write "$b" --key "$b-backup" >/dev/null
  $G bucket set-quotas "$b" --max-size "$QUOTA" >/dev/null || echo "   (предел для $b не задан)"
done
echo "== Garage: $($G --version 2>/dev/null | head -1)"
$G bucket list
IN

# 4. снаружи: блок s3.reoni.ru в Caddy (101), только с адресов серверов; без адресов — блок убирается
CF=/etc/caddy/Caddyfile
pct exec "$CADDY_CT" -- env DOMAIN="$DOMAIN" UP="$IP:3900" ALLOW="${IPS[*]:-}" CF="$CF" bash -s <<'IN'
set -euo pipefail
cp "$CF" "$CF.bak-s3"
# старый блок s3 (наш, от прошлого запуска) — убрать: от строки "DOMAIN {" до строки "}"
awk -v d="$DOMAIN {" '$0==d{skip=1;next} skip&&$0=="}"{skip=0;next} !skip' "$CF.bak-s3" > "$CF.new"
if [ -n "$ALLOW" ]; then
  cat >> "$CF.new" <<B

$DOMAIN {
	# S3 Garage (контейнер s3) — только серверы разработок: home_smart server/s3, docs/s3.md
	@chuzhie not remote_ip $ALLOW
	respond @chuzhie 403
	reverse_proxy $UP
}
B
fi
if caddy validate --config "$CF.new" --adapter caddyfile >/dev/null 2>&1; then
  mv "$CF.new" "$CF"; systemctl reload caddy
  [ -n "$ALLOW" ] && echo "== Caddy: https://$DOMAIN открыт для: $ALLOW" || echo "== Caddy: $DOMAIN снаружи закрыт"
else
  rm -f "$CF.new"; echo "!! Caddy не принял новый блок — Caddyfile не изменён"; caddy validate --config "$CF" --adapter caddyfile 2>&1 | tail -3; exit 1
fi
IN

cat <<T

Готово. S3 дома: http://$IP:3900   снаружи: https://$DOMAIN   регион: garage
Ключи для серверов (держать в секрете, только в rclone.conf сервера):
  pct exec $CT -- garage key info cai-backup --show-secret
  pct exec $CT -- garage key info lk-backup --show-secret
Сколько занято:  pct exec $CT -- garage bucket info cai
Не забудь: A-запись s3 → домашний IP в рег.ру, адрес $IP закрепить в роутере.
T
