#!/usr/bin/env bash
# Deploy portfolio ke VM OCI. Dijalankan DI DALAM host OCI sebagai user `arkan`
# (anggota grup `docker`), bukan di runner.
#
#   ssh -i ~/.ssh/id_ed25519_oci ubuntu@213.35.96.242 \
#     'sudo -n /usr/local/sbin/website-porto2-deploy deploy <sha>'
#
# Sejak 15 Des 2026 image dibangun di GitHub Actions dan di-push ke GHCR
# (`ghcr.io/arkanfzi/website-porto2-be|fe:<sha>`). Host TIDAK lagi membangun image:
# dia hanya pull image untuk commit yang diminta, menjalankan migrasi, lalu mengganti
# container. Ini menghilangkan build Next.js/Chromium dari VM 4 vCPU yang juga melayani
# aplikasi lain, dan membuat deploy jauh lebih ringan.
#
# Rollback = panggil script ini dengan commit sebelumnya. Image commit itu masih ada di
# cache Docker host (dan di GHCR), jadi tidak perlu build ulang; hanya pull + ganti
# container. Script tetap melakukan `git checkout --detach <sha>` supaya `git rev-parse
# HEAD` di host adalah jawaban jujur tentang commit yang melayani request.
set -euo pipefail

TARGET_SHA="${1:-}"
REPO="${REPO:-/home/arkan/website-porto2}"
IMAGE_PREFIX="${IMAGE_PREFIX:-ghcr.io/arkanfzi/website-porto2}"
APP_URL="${APP_URL:-http://127.0.0.1:3060}"

say() { printf '%s\n' "$*"; }
die() { printf 'GAGAL: %s\n' "$*" >&2; exit 1; }

[ -n "$TARGET_SHA" ] || die "panggil dengan sha commit: oci-deploy.sh <sha>"
[[ "$TARGET_SHA" =~ ^[0-9a-f]{40}$ ]] || die "sha tidak valid: $TARGET_SHA"
export BE_IMAGE="${BE_IMAGE:-$IMAGE_PREFIX-api:$TARGET_SHA}"
export FE_IMAGE="${FE_IMAGE:-$IMAGE_PREFIX-web:$TARGET_SHA}"
COMPOSE=(docker compose -f docker-compose.prod.yml --env-file .env.prod)

cd "$REPO" || die "repo tidak ada di $REPO"

# Commit yang sedang melayani, dicetak ke stdout supaya pemanggil bisa memakainya
# sebagai titik rollback. Diambil SEBELUM apa pun diubah.
PREV_SHA=$(git rev-parse HEAD)
say "commit berjalan : $PREV_SHA"
say "commit diminta  : $TARGET_SHA"
say "image diminta   : $BE_IMAGE"
say "                  $FE_IMAGE"

# Perubahan pada file yang DILACAK akan hilang oleh checkout paksa di bawah.
# Menolak lebih baik daripada menghapus pekerjaan orang tanpa suara.
# File untracked sengaja diabaikan: `docker-compose.prod.yml` dan `.env.prod` di
# host ini memang hidup di luar git (yang kedua berisi rahasia).
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  git status --short --untracked-files=no >&2
  die "working tree $REPO punya perubahan pada file terlacak — deploy tidak menimpanya"
fi

# Repo ini publik, jadi fetch tidak butuh kredensial di host. `--prune` supaya
# commit yang sudah di-force-push tidak tertinggal sebagai ref hantu.
git fetch --quiet --prune origin main || die "git fetch origin main gagal"
git cat-file -e "${TARGET_SHA}^{commit}" 2>/dev/null \
  || die "commit $TARGET_SHA tidak ada di origin — salah SHA atau belum di-push"

# --detach, bukan reset --hard main: branch `main` di host ini tidak boleh
# berpindah sendiri, karena `git log main` adalah catatan apa yang pernah dipilih
# untuk produksi, bukan cermin origin.
git checkout --quiet --force --detach "$TARGET_SHA"
say "checkout       : $(git rev-parse --short HEAD) $(git log -1 --format=%s | cut -c1-60)"

# Pull image yang sudah dibangun CI. `compose pull` memakai BE_IMAGE/FE_IMAGE di atas.
say "pull image     : mulai"
"${COMPOSE[@]}" pull portfolio-be portfolio-fe </dev/null || die "pull image gagal — cek akses GHCR (package publik?) dan tag $TARGET_SHA"
say "pull image     : selesai"

# Migrasi dijalankan sebagai container sekali pakai dari image BARU, sebelum
# portofolio-be diganti. AutoMigrate hanya aktif dengan flag -migrate (main.go),
# jadi menjalankannya di container lama tidak akan berefek.
say "migrasi skema  : mulai"
# --name wajib: service portfolio-be punya container_name tetap, jadi `compose run`
# tanpa nama baru akan menabrak container yang sedang melayani. Sisa container
# dari run yang terputus dibersihkan dulu supaya nama itu tidak tersandera.
# Argumennya `-migrate` saja, bukan `./main -migrate`: Dockerfile sudah memasang
# ENTRYPOINT ./main, jadi menulis ./main lagi membuat flag itu berhenti di argumen
# non-flag dan container justru melayani request selamanya (pernah terjadi).
docker rm -f portfolio-migrate >/dev/null 2>&1 || true
# -T + </dev/null: tanpa itu `compose run` mengambil alih stdin, dan sisa script
# yang dikirim lewat ssh (bash -s) ikut termakan sebagai input container.
"${COMPOSE[@]}" run -T --rm --no-deps --name portfolio-migrate portfolio-be -migrate </dev/null
say "migrasi skema  : selesai"

say "ganti container: mulai"
"${COMPOSE[@]}" up -d --no-build --remove-orphans portfolio-be portfolio-fe </dev/null

# Health check dari dalam host: membuktikan container hidup dan DB terhubung,
# bukan sekadar "compose up tidak error".
for i in $(seq 1 30); do
  if curl -fsS --max-time 5 "$APP_URL/api/health" 2>/dev/null | grep -q '"db":"ok"'; then
    say "health         : ok (${i}x percobaan)"
    break
  fi
  [ "$i" = "30" ] && die "health tidak pernah ok dalam 60 detik — lihat: docker logs portfolio-be"
  sleep 2
done

# Retensi image: host hanya perlu menyimpan image commit sekarang dan commit
# sebelumnya (titik rollback). Image commit lama dihapus supaya disk tidak penuh;
# semuanya tetap ada di GHCR kalau suatu saat perlu di-pull lagi.
for svc in api web; do
  repo="$IMAGE_PREFIX-$svc"
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    if [ "$tag" = "$TARGET_SHA" ] || [ "$tag" = "$PREV_SHA" ] || [ "$tag" = "<none>" ]; then
      continue
    fi
    docker image rm "$repo:$tag" >/dev/null 2>&1 || true
  done < <(docker image ls "$repo" --format '{{.Tag}}')
done
# Image dangling (sisa build lama bernama `website-porto2-*:latest`) ikut dibersihkan.
docker image prune -f >/dev/null 2>&1 || true

say "selesai        : $TARGET_SHA melayani di $APP_URL"
say "ROLLBACK_SHA=$PREV_SHA"
