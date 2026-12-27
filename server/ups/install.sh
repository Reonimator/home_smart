#!/bin/bash
# ИБП ExeGate LLB-1500 (USB 0665:5161) + автовыключение сервера через NUT.
# Запускать на pve от root:  bash install.sh [минут на батарее, по умолчанию 20]
# Свет пропал: ждём N минут (или сигнала «батарея разряжена») и корректно выключаем Proxmox,
# затем ИБП снимает питание с выходов и подаёт его снова, когда свет вернулся.
set -e
MIN=${1:-20}
[[ $MIN =~ ^[1-9][0-9]*$ ]] || { echo "Минуты — целое число, например: 20"; exit 1; }
[ "$(id -u)" = 0 ] || { echo "Запускать от root"; exit 1; }
command -v upsd >/dev/null && command -v upssched >/dev/null || apt-get install -y nut

N=/etc/nut
[ -d $N/orig ] || { mkdir $N/orig; cp -p $N/*.conf $N/upsd.users $N/orig/; }

# пароль между upsd и upsmon: создаётся один раз, наружу не выводится
PASS=$(sed -n 's/^ *password *= *\([0-9a-f]\{32\}\)$/\1/p' $N/upsd.users | head -1)
[ -n "$PASS" ] || PASS=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')

echo 'MODE=standalone' > $N/nut.conf
cat > $N/ups.conf <<C
maxretry = 3
[exegate]
    driver = nutdrv_qx
    port = auto
    vendorid = 0665
    productid = 5161
    desc = "ExeGate LLB-1500"
    # после команды выключения: снять питание через 60 с, подать через 3 мин после возврата света
    offdelay = 60
    ondelay = 180
C
echo 'LISTEN 127.0.0.1 3493' > $N/upsd.conf
cat > $N/upsd.users <<C
[upsmon]
    password = $PASS
    upsmon primary
C
cat > $N/upsmon.conf <<C
MONITOR exegate@localhost 1 upsmon $PASS primary
MINSUPPLIES 1
SHUTDOWNCMD "/sbin/shutdown -h +0"
NOTIFYCMD /usr/sbin/upssched
POWERDOWNFLAG /etc/killpower
POLLFREQ 5
POLLFREQALERT 5
DEADTIME 25
FINALDELAY 5
NOTIFYFLAG ONLINE SYSLOG+EXEC
NOTIFYFLAG ONBATT SYSLOG+EXEC
NOTIFYFLAG LOWBATT SYSLOG
NOTIFYFLAG COMMBAD SYSLOG
NOTIFYFLAG COMMOK SYSLOG
NOTIFYFLAG REPLBATT SYSLOG
C
cat > $N/upssched.conf <<C
CMDSCRIPT /usr/local/sbin/ups-event
PIPEFN /run/nut/upssched.pipe
LOCKFN /run/nut/upssched.lock
AT ONBATT * START-TIMER poweroff $((MIN*60))
AT ONLINE * CANCEL-TIMER poweroff
C
chown root:nut $N/*.conf $N/upsd.users
chmod 640 $N/*.conf $N/upsd.users

cat > /usr/local/sbin/ups-event <<'C'
#!/bin/sh
# вызывается upssched, когда время на батарее вышло
[ "$1" = poweroff ] || exit 0
logger -t ups-event "время на батарее вышло, выключаю сервер"
exec /usr/sbin/upsmon -c fsd
C
chmod 755 /usr/local/sbin/ups-event

[ -n "$UPS_TEST" ] && exit 0

# ИБП мог быть вставлен до установки NUT: выдать права на USB заново
udevadm control --reload
udevadm trigger --action=add --subsystem-match=usb --attr-match=idVendor=0665
udevadm settle
systemctl daemon-reload
systemctl enable nut-server nut-monitor nut-driver-enumerator.service nut-driver-enumerator.path nut.target >/dev/null 2>&1 || true
systemctl restart nut-driver-enumerator.service
systemctl restart nut-driver@exegate.service || true
systemctl restart nut-server
systemctl restart nut-monitor

for _ in $(seq 20); do upsc exegate ups.status >/dev/null 2>&1 && break; sleep 2; done
echo "--- ИБП"
if ! upsc exegate 2>/dev/null; then
  echo "ИБП не отвечает. Пришлите вывод:"; journalctl -u nut-driver@exegate -n 20 --no-pager; exit 1
fi
pgrep -x upsmon >/dev/null && [ -s /run/nut/upsmon.pid ] || { echo "upsmon не запущен:"; journalctl -u nut-monitor -n 20 --no-pager; exit 1; }
echo "--- Готово: выключение через $MIN мин без света или раньше, если батарея ИБП сядет"
