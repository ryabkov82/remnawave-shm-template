#!/bin/bash
# Изолированная SHM для проверки шаблона пакетов. Удаляется сама через 4 часа.
# up.sh <shm-admin-order-end-date.patch из vpnbot/docs>: без него SHM не принимает срок пакета.
set -euo pipefail; umask 077
D=/opt/shm-packs; L=vpnbot-shm-packs; mkdir -p $D
PW=$(head -c 256 /dev/urandom | tr -dc a-zA-Z0-9 | head -c 24); echo "$PW" >$D/pw
cat >$D/down.sh <<X
#!/bin/bash
[ -f $D/panel.pid ] && kill \$(cat $D/panel.pid) 2>/dev/null
docker ps -aq --filter label=$L | xargs -r docker rm -fv >/dev/null
docker network ls -q --filter label=$L | xargs -r docker network rm >/dev/null
rm -rf $D
X
cp $D/down.sh /root/shm-packs-down.sh
systemd-run --quiet --unit shm-packs-down --on-active=4h /bin/bash /root/shm-packs-down.sh
docker network create --internal --label $L shm-packs >/dev/null
E=(-e TZ=Europe/Moscow -e LANG=C.UTF-8 -e DB_NAME=shm -e DB_USER=shm -e DB_PASS=$PW -e DB_HOST=pk-mysql -e DB_PORT=3306)
docker run -d --name pk-mysql --label $L --network shm-packs --memory 1g -e TZ=Europe/Moscow -e MYSQL_ROOT_PASSWORD=$PW -e MYSQL_DATABASE=shm -e MYSQL_USER=shm -e MYSQL_PASSWORD=$PW b306273d4d36 >/dev/null
for i in $(seq 60); do docker exec pk-mysql mysql -h127.0.0.1 -ushm -p$PW shm -e 'select 1' >/dev/null 2>&1 && break; sleep 1; done
docker run -d --name pk-core --label $L --network shm-packs --network-alias core --memory 1g "${E[@]}" -e WORKERS_COUNT=1 8fab07f25e8f >/dev/null
for i in $(seq 40); do docker exec pk-mysql mysql -h127.0.0.1 -ushm -p$PW shm -e 'select count(*) from templates' >/dev/null 2>&1 && break; sleep 1; done; sleep 3
mkdir -p $D/p/app/public_html/shm; docker cp -q pk-core:/app/public_html/shm/v1.cgi $D/p/app/public_html/shm/v1.cgi
patch -s -d $D/p -p1 <"$1"; docker cp -q $D/p/app/public_html/shm/v1.cgi pk-core:/app/public_html/shm/v1.cgi; docker restart pk-core >/dev/null
docker run -d --name pk-spool --label $L --network shm-packs --memory 512m "${E[@]}" -e SHM_ROLE=spool 8fab07f25e8f >/dev/null
docker run -d --name pk-api --label $L --network shm-packs --memory 256m -e ENABLE_RATE_LIMIT=false -e TRUSTED_IPS= 591735b25b46 >/dev/null
sleep 3; docker ps --filter label=$L --format '{{.Names}} {{.Status}}'
