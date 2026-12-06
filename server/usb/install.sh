#!/bin/bash
# Установка автоподключения USB-дисков в Облако. Запускать на pve от root.
set -e
SRC=https://raw.githubusercontent.com/Reonimator/home_smart/main/server/usb
CT=102; OCC="pct exec $CT -- runuser -u www-data -- php /var/www/nextcloud/occ"

# 1. старые ручные подключения d750/d1tb убираем (данные на дисках не трогаются)
for d in d750 d1tb d320; do umount -l /srv/usb/$d 2>/dev/null || true; sed -i "\#/srv/usb/$d #d" /etc/fstab; rmdir /srv/usb/$d 2>/dev/null || true; done
for m in mp1 mp2 mp3; do pct set $CT -delete $m 2>/dev/null || true; done
for id in $($OCC files_external:list --output=json | python3 -c 'import json,sys;[print(m["mount_id"]) for m in json.load(sys.stdin) if m["mount_point"].startswith("/Диск")]'); do $OCC files_external:delete -y $id; done

# 2. скрипты
curl -fsSL $SRC/usb-mount -o /usr/local/sbin/usb-mount
curl -fsSL $SRC/usb-off   -o /usr/local/sbin/usb-off
chmod +x /usr/local/sbin/usb-mount /usr/local/sbin/usb-off

# 3. /srv/usb — общая точка, чтобы новые подключения сами появлялись в контейнере
mkdir -p /srv/usb
cat > /etc/systemd/system/srv-usb-shared.service <<'U'
[Unit]
Description=/srv/usb как shared mount для контейнера облака
Before=pve-guests.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'mountpoint -q /srv/usb || mount --bind /srv/usb /srv/usb; mount --make-rshared /srv/usb'
[Install]
WantedBy=multi-user.target
U
cat > /etc/systemd/system/usb-mount@.service <<'U'
[Unit]
Description=USB-диск %i в Облако
BindsTo=dev-%i.device
After=dev-%i.device srv-usb-shared.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/usb-mount add %i
ExecStop=/usr/local/sbin/usb-mount remove %i
U
cat > /etc/udev/rules.d/99-usb-cloud.rules <<'U'
ACTION=="add", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", ENV{DEVTYPE}=="partition", TAG+="systemd", ENV{SYSTEMD_WANTS}+="usb-mount@%k.service"
U
systemctl daemon-reload; udevadm control --reload
systemctl enable --now srv-usb-shared.service

# 4. контейнер облака видит /srv/usb как /mnt/usb, с подхватом новых подключений
grep -q 'srv/usb mnt/usb' /etc/pve/lxc/$CT.conf || echo 'lxc.mount.entry: /srv/usb mnt/usb none rbind,rslave,create=dir 0 0' >> /etc/pve/lxc/$CT.conf
pct reboot $CT; sleep 20
$OCC files_external:list | grep -q '/USB ' || $OCC files_external:create USB local null::null -c datadir=/mnt/usb
$OCC files_external:list

# 5. подключить то, что уже вставлено
udevadm trigger --action=add --subsystem-match=block
sleep 5; findmnt -rno SOURCE,TARGET | grep /srv/usb/ || echo "USB-дисков сейчас нет"
echo "Готово. Вставили диск — он в Облаке → USB. Перед тем как вынуть: usb-off"
