# Сайт лицензий lic.reoni.ru на домашнем сервере

Перенос с Timeweb (сервер инвест-бота) в отдельный контейнер Proxmox.
Код сайта — репозиторий `Reoni-cia/cai-cm`, папка `licsrv/` (PR #73: код разбит на модули
в `licsrv/lic/`, адрес `LIC_HOST`, доверенный прокси `LIC_PROXY`, установка за внешним Caddy).

## Как устроено

```
интернет → роутер :443 → 101 caddy (192.168.1.134) → 109 lic :8090 (licsrv.py)
```

Authelia перед сайтом **не ставим**: к нему ходят программы заказчиков (проверка
лицензий, обновления, шлюз ИИ, команды установкам). У сайта свой вход: пароль + код/отпечаток.
Порт 8090 в контейнере 109 открыт только для Caddy (nftables).

## Что где лежит в контейнере 109

| Папка / файл | Что там |
|---|---|
| `/root/cai-cm/` | исходники из GitHub (только папки `licsrv`, `dist`) — отсюда обновляем |
| `/opt/licsrv/licsrv.py` | запуск сайта (копирует установщик) |
| `/opt/licsrv/lic/` | код сайта по темам: `keys` — ключи, `auth` — вход, `pages` — кабинет, `public` — открытая страница, `releases` — обновления, `ai_gateway` — шлюз ИИ, `commands` — команды установкам, `feedback` — обращения, `server` — все адреса сайта; карта — `lic/__init__.py` |
| `/opt/licsrv/install.sh` | установщик программы для заказчиков (отдаётся по lic.reoni.ru/install) |
| `/var/lib/licsrv/` | **данные**: `private.key` (ключ выпуска — самое ценное), `issued.csv` (журнал лицензий), `releases/` (версии программы), `installs.json`, `commands.json`, `feedback.json`, `svc_keys.json` (ключи ИИ), `repo/` (документы «Проекта») |
| `/etc/licsrv.env` | пароль входа, секрет, токен загрузки версий (только root) |
| `/etc/systemd/system/licsrv.service` | служба сайта; `licsrv-docs.timer` — документы раз в 10 мин |
| `/etc/nftables.conf` | порт 8090 только для 192.168.1.134 |
| `/root/ЧТО_ГДЕ.txt` | эта таблица, коротко |

## Перенос

Команды на pve — в оболочке Proxmox (веб 8006 → pve → Shell) или по SSH. Вводить по одной.

### 1. Контейнер 109 lic

```bash
pveam update
pveam available | grep debian-13          # имя шаблона, например debian-13-standard_13.1-2_amd64.tar.zst
pveam download local <имя шаблона>
pct create 109 local:vztmpl/<имя шаблона> --hostname lic --cores 1 --memory 512 --swap 512 \
  --rootfs local-lvm:16 --net0 name=eth0,bridge=vmbr0,ip=dhcp --unprivileged 1 --features nesting=1 \
  --onboot 1 --start 1
pct exec 109 -- ip -br addr               # адрес контейнера — закрепить в роутере, дальше <IP109>
```

16 ГБ — с запасом под 4 версии программы по 900 МБ.

### 2. Данные с Timeweb (сайт там на время копии остановится)

```bash
ssh root@<адрес Timeweb> 'systemctl stop licsrv && tar czf - -C / var/lib/licsrv etc/licsrv.env root/.git-credentials' > /root/lic-move.tgz
ls -lh /root/lic-move.tgz
pct push 109 /root/lic-move.tgz /root/lic-move.tgz
```

`/root/.git-credentials` — ключ GitHub для документов «Проекта» и для скачивания кода.
С этой минуты лицензии выдаются только после шага 5 (до смены DNS заказчики сайт не видят).
Если нужно вернуть как было — `ssh root@<адрес Timeweb> systemctl start licsrv`.

### 3. Установка в контейнере

```bash
pct enter 109
tar xzf /root/lic-move.tgz -C / && chmod 600 /root/.git-credentials /etc/licsrv.env
apt-get update && apt-get install -y git
git -c credential.helper="store --file=/root/.git-credentials" clone --depth 1 --filter=blob:none --sparse https://github.com/Reoni-cia/cai-cm /root/cai-cm
cd /root/cai-cm && git sparse-checkout set licsrv dist
bash licsrv/build.sh
LIC_HOST=<IP109> LIC_PROXY=192.168.1.134 bash licsrv/licsrv_install.sh
```

Пока PR #73 не слит, после `clone` выполнить `git fetch --depth 1 origin licsrv-home-proxy && git checkout FETCH_HEAD`.
Установщик сам проверит, что ключ совпадает с CRM («ключ совпадает с CRM ✓»), пароль не спросит
(он и логин `LIC_USER` уже в `/etc/licsrv.env`), закроет порт для всех, кроме Caddy, и напечатает блок для Caddyfile.

Памятка «что где» прямо на сервере:

```bash
cat > /root/ЧТО_ГДЕ.txt <<'EOF'
Сайт лицензий lic.reoni.ru
  код:        /opt/licsrv/licsrv.py (запуск) и /opt/licsrv/lic/ (модули, карта — lic/__init__.py)
  исходники:  /root/cai-cm/licsrv (README.md — что где)
  данные:     /var/lib/licsrv            (private.key — ключ выпуска, issued.csv — журнал)
  настройки:  /etc/licsrv.env
  служба:     systemctl status licsrv ; journalctl -u licsrv -n 50
  обновить:   cd /root/cai-cm && git pull && bash licsrv/build.sh && LIC_HOST=<IP109> LIC_PROXY=192.168.1.134 bash licsrv/licsrv_install.sh
  инструкция: home_smart/docs/lic.md
EOF
exit
```

### 4. Caddy (контейнер 101)

```bash
pct enter 101
cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak-lic
nano /etc/caddy/Caddyfile          # вставить в конец блок lic.reoni.ru, который напечатал установщик
caddy validate --config /etc/caddy/Caddyfile && systemctl reload caddy
curl -s -o /dev/null -w '%{http_code}\n' http://<IP109>:8090/login     # 200
exit
```

### 5. DNS

В рег.ру A-запись `lic` → домашний IP (тот же, что у `home`, `cloud`, `kino`).
Через 10–30 минут Caddy сам выпустит сертификат. Проверить с телефона по мобильному
интернету: https://lic.reoni.ru открывается, вход работает, в «Лицензиях» прежний журнал.
У одной установки заказчика — «Проверить обновления» и запрос к Стёпе.

### 6. Timeweb

Неделю держать как запасной (служба остановлена, данные на месте).
Откат: A-запись `lic` обратно на Timeweb и `systemctl start licsrv` там.
Потом: `systemctl disable licsrv` и убрать блок `lic.reoni.ru` из Caddyfile Timeweb.

## Резервная копия

`private.key` потерять нельзя: без него новые лицензии не подойдут к уже установленным
программам. После переноса — задание резервного копирования контейнера 109 в Proxmox
(Datacenter → Backup) и копия `/var/lib/licsrv/private.key` на флешку.

## Риски

- Программы заказчиков зависят от lic.reoni.ru: без света или интернета дома у них не будет
  обновлений, шлюза ИИ и команд. Уже выданные лицензии проверяются в программе по ключу и работают.
- Память сервера впритык (8 ГБ), контейнеру хватает 512 МБ.
