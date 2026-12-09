#!/bin/bash
# Автораскладка кино: Облако → «Входящие» → сериалы в «Сериалы», фильмы в «Фильмы/<Жанр>».
# Запускать на pve от root:  bash install.sh КЛЮЧ_JELLYFIN
set -e
SRC=https://raw.githubusercontent.com/Reonimator/home_smart/main/server/media
OCC="pct exec 102 -- runuser -u www-data -- php /var/www/nextcloud/occ"
KEY="$1"
[ -n "$KEY" ] || [ -f /etc/media-sort.conf ] || { echo "Нужен ключ: bash install.sh КЛЮЧ_JELLYFIN"; exit 1; }

# 1. ключ Jellyfin (только для root)
if [ -n "$KEY" ]; then echo "JELLYFIN_KEY=$KEY" > /etc/media-sort.conf; chmod 600 /etc/media-sort.conf; fi

# 2. папки с теми же правами, что у фильмов (Облако 100033, Jellyfin 100107)
for d in incoming serials cartoons cartoon-films; do
  if [ ! -d /srv/media/$d ]; then
    mkdir /srv/media/$d
    chown --reference=/srv/media/films /srv/media/$d
    getfacl -p /srv/media/films | setfacl --set-file=- /srv/media/$d
  fi
done

# 3. скрипт
curl -fsSL $SRC/media-sort -o /usr/local/sbin/media-sort
chmod +x /usr/local/sbin/media-sort

# 4. Облако: одна папка «Кино» (= /srv/media: incoming, films, serials, cartoons, downloads)
#    старые отдельные Films/Входящие/Сериалы/Мультики убираем (файлы на диске не трогаются)
MOUNTS_JSON=$($OCC files_external:list --output=json)
for id in $(echo "$MOUNTS_JSON" | python3 -c 'import json,sys;[print(m["mount_id"]) for m in json.load(sys.stdin) if m["mount_point"] in ("/Films","/Входящие","/Сериалы","/Мультики")]'); do $OCC files_external:delete -y $id; done
echo "$MOUNTS_JSON" | python3 -c 'import json,sys;sys.exit(0 if any(m["mount_point"]=="/Кино" for m in json.load(sys.stdin)) else 1)' || $OCC files_external:create Кино local null::null -c datadir=/mnt/media
$OCC files:scan --path=/reoni/files/Кино >/dev/null 2>&1 || true

# 5. Jellyfin: медиатеки «Входящие» (скрытая), «Сериалы», «Мультики», русские жанры у «Фильмов»
/usr/local/sbin/media-sort setup

# 6. запуск раз в 5 минут
cat > /etc/systemd/system/media-sort.service <<'U'
[Unit]
Description=Раскладка кино из «Входящих»
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/media-sort
U
cat > /etc/systemd/system/media-sort.timer <<'U'
[Unit]
Description=Раскладка кино раз в 5 минут
[Timer]
OnBootSec=3min
OnUnitActiveSec=5min
[Install]
WantedBy=timers.target
U
systemctl daemon-reload
systemctl enable --now media-sort.timer
systemctl restart media-sort.timer
echo "Готово. Кидай фильмы и сериалы в Облако → Кино → incoming. Журнал: journalctl -u media-sort -n 30"
