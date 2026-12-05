#!/bin/bash
set -euo pipefail
version=$2
digest=$3
[[ "$version" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ && "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]
repo=ghcr.io/blidedok/campus-room-api
[[ "$1" == "$repo:$version" ]]
image="$repo@$digest"
switch=/usr/local/sbin/campus-room-switch
exec 8</var/lib/campus-room-cd/release.lock
flock -w 120 8

# Status mencocokkan konfigurasi di disk dan identitas aplikasi yang dilayani Nginx.
active=$("$switch" status)
case "$active" in
  8081) old=blue; next=green; port=8082 ;;
  8082) old=green; next=blue; port=8081 ;;
  *) echo 'Jalankan persiapan Blue pada Mac terlebih dahulu.' >&2; exit 1 ;;
esac
old_name=campus-room-$old
name=campus-room-$next
slot_label() { docker inspect --format '{{index .Config.Labels "id.campus-room.slot"}}' "$1"; }
[[ "$(slot_label "$old_name")" == "$old" ]] || { echo "Pemilik slot $old_name berbeda."; exit 1; }

echo "docker pull $image"
docker pull "$image"
image_id=$(docker image inspect --format '{{.Id}}' "$image")
source=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.source"}}' "$image")
[[ "$(printf '%s' "$source" | tr '[:upper:]' '[:lower:]')" == https://github.com/blidedok/campus-room-api ]] || { echo 'Label sumber image tidak cocok.' >&2; exit 1; }

old_version=$(curl --noproxy '*' -fsS --max-time 5 "http://127.0.0.1:$active/healthz" |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')
if [[ "$image_id" == "$(docker inspect --format '{{.Image}}' "$old_name")" && "$old_version" == "$version" ]]; then
  echo "Rilis $version sudah aktif pada $active."
else
  if docker container inspect "$name" >/dev/null 2>&1; then
    [[ "$(slot_label "$name")" == "$next" ]] || { echo "Periksa kontainer $name yang sudah ada." >&2; exit 1; }
    processes=$(ps -eo args=)
    if grep -q '^nginx: worker process is shutting down' <<< "$processes"; then
      echo "Nginx masih menyelesaikan permintaan sebelumnya. Slot $next belum bebas." >&2
      exit 1
    fi
    docker rm -f "$name"
  fi
  docker run -d --name "$name" --label "id.campus-room.slot=$next" --restart unless-stopped \
    -p "127.0.0.1:$port:8080" -e "APP_VERSION=$version" "$image"
  new_id=$(docker inspect --format '{{.Config.Hostname}}' "$name")
  if ! "$switch" probe "$port" "$version" "$new_id"; then
    echo "[AUTO-ROLLBACK TRIGGERED] Kandidat $next gagal; slot $old masih aktif."
    docker logs --tail 15 "$name" || true
    docker rm -f "$name"
    exit 1
  fi

  # Worker lama dapat menyelesaikan request yang sudah diterima sesudah reload.
  master=$(cat /run/nginx.pid)
  old_workers=$(ps -eo pid=,ppid=,args= | awk -v p="$master" '$2 == p && $3 == "nginx:" && $4 == "worker" {print $1}')
  [[ -n "$old_workers" ]] || { echo 'Worker Nginx belum terdeteksi.' >&2; exit 1; }
  sudo -n "$switch" "$port"
  [[ "$("$switch" status)" == "$port" ]]
  for attempt in {1..30}; do
    busy=0
    for pid in $old_workers; do
      if [[ -d "/proc/$pid" ]]; then busy=1; break; fi
    done
    if (( busy == 0 )); then break; fi
    sleep 1
  done
  if (( busy == 0 )); then
    docker stop "$old_name"
  else
    echo "Slot $next sudah aktif. Slot $old masih melayani koneksi lama."
  fi
fi

echo "docker image prune -af --filter until=24h (image campus-room-api)"
docker image prune -af --filter 'until=24h' --filter "label=org.opencontainers.image.source=$source"
echo 'docker images'
docker images --format 'table {{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.Size}}'
