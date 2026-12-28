#!/bin/bash
# Word/Excel в Облаке: Collabora Online (CODE) в контейнере 111 «office»,
# доступ через Caddy 101 по путям cloud.reoni.ru/{browser,hosting,cool}, Nextcloud Office (richdocuments) в 102.
# Запускать на pve от root. Повторный запуск безопасен.
set -e
CT=111; NC=102; CADDY=101; DOMAIN=cloud.reoni.ru; CADDY_IP=192.168.1.134
OCC="pct exec $NC -- runuser -u www-data -- php /var/www/nextcloud/occ"

# 1. контейнер
if ! pct status $CT >/dev/null 2>&1; then
  pveam update >/dev/null
  T=$(pveam available --section system | awk '/debian-13-standard/{print $2}' | sort | tail -1)
  [ -f /var/lib/vz/template/cache/$T ] || pveam download local $T
  pct create $CT local:vztmpl/$T --hostname office --cores 2 --memory 2048 --swap 512 \
    --rootfs local-lvm:8 --net0 name=eth0,bridge=vmbr0,ip=dhcp --unprivileged 1 --features nesting=1 --onboot 1
  pct start $CT; sleep 10
fi
IP=$(pct exec $CT -- hostname -I | awk '{print $1}'); echo "office IP: $IP (закрепить в роутере)"

# 2. Collabora
pct exec $CT -- bash -e <<IN
grep -q $DOMAIN /etc/hosts || echo "$CADDY_IP $DOMAIN" >> /etc/hosts
if ! command -v coolwsd >/dev/null; then
  apt-get update -q && apt-get install -yq wget ca-certificates
  wget -qO /usr/share/keyrings/collaboraonline-release-keyring.gpg https://collaboraoffice.com/downloads/gpg/collaboraonline-release-keyring.gpg
  printf 'Types: deb\nURIs: https://www.collaboraoffice.com/repos/CollaboraOnline/CODE-deb\nSuites: ./\nSigned-By: /usr/share/keyrings/collaboraonline-release-keyring.gpg\n' > /etc/apt/sources.list.d/collaboraonline.sources
  apt-get update -q && apt-get install -yq coolwsd code-brand
fi
coolconfig set ssl.enable false
coolconfig set ssl.termination true
coolconfig set storage.wopi.host $DOMAIN
coolconfig set net.proto IPv4
systemctl enable coolwsd; systemctl restart coolwsd
IN

# 3. Caddy: пути Collabora на cloud.reoni.ru
F=/etc/caddy/Caddyfile
if ! pct exec $CADDY -- grep -q '@collabora' $F; then
  pct exec $CADDY -- cp $F $F.bak-office
  pct exec $CADDY -- sed -i "/^$DOMAIN {/a\\    @collabora path /browser/* /hosting/discovery /hosting/capabilities /cool/*\\n    handle @collabora {\\n        reverse_proxy http://$IP:9980\\n    }" $F
fi
pct exec $CADDY -- caddy validate --config $F --adapter caddyfile >/dev/null && pct exec $CADDY -- systemctl reload caddy
pct exec $CADDY -- grep -i frame /etc/caddy/sec-headers.conf || true

# 4. Nextcloud Office
pct exec $NC -- sh -c "grep -q ' $DOMAIN' /etc/hosts || echo '$CADDY_IP $DOMAIN' >> /etc/hosts"
pct set $NC -memory 4096
$OCC app:enable richdocuments
$OCC config:app:set richdocuments wopi_url --value=https://$DOMAIN
$OCC config:app:set richdocuments public_wopi_url --value=https://$DOMAIN
$OCC richdocuments:activate-config
echo "Готово: откройте .docx или .xlsx в Облаке."
