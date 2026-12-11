#!/usr/bin/env bash
# Deploy portfolio ke VM OCI. Dijalankan DI DALAM host OCI sebagai user `arkan`
# (anggota grup `docker`), bukan di runner.
#
#   ssh ubuntu@<host> 'sudo -n -u arkan bash -s -- <sha>' < tools/deploy/oci-deploy.sh
#
# Kenapa script terpisah, bukan semua langkah di YAML: jalur deploy yang sama bisa
# dijalankan tangan dari laptop tanpa GitHub, dan yang diuji manual adalah yang
# dijalankan CI. Satu definisi, dua pemanggil.
#
# Kenapa bukan `docker pull`: tidak ada registry. Image dibangun di host ini dari
# commit yang di-checkout, jadi `git checkout --detach <sha>` adalah "what you see
# is what runs", dan build cache yang membuat deploy berikutnya cepat.
#
# Rollback TIDAK instan seperti Cloud Run (revisi lama masih tersimpan). Di sini
# rollback = checkout commit sebelumnya lalu bangun ulang; dengan cache, layer
# yang tidak berubah tidak dibangun ulang. Itu sebabnya pemanggil harus mencatat
# commit yang sedang melayani sebelum deploy.
set -euo pipefail

TARGET_SHA="${1:-}"
REPO="${REPO:-/home/arkan/website-porto2}"
COMPOSE=(docker compose -f docker-compose.prod.yml --env-file .env.prod)
APP_URL="${APP_URL:-http://127.0.0.1:3060}"
IMAGES=(website-porto2-portfolio-be website-porto2-portfolio-fe)

say() { printf '%s\n' "$*"; }
die() { printf 'GAGAL: %s\n' "$*" >&2; exit 1; }

[ -n "$TARGET_SHA" ] || die "panggil dengan sha commit: oci-deploy.sh <sha>"
cd "$REPO" || die "repo tidak ada di $REPO"

# Commit yang sedang melayani, dicetak ke stdout supaya pemanggil bisa memakainya
# sebagai titik rollback. Diambil SEBELUM apa pun diubah.
PREV_SHA=$(git rev-parse HEAD)
say "commit berjalan : $PREV_SHA"
say "commit diminta  : $TARGET_SHA"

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

# Build. APP_COMMIT menimpa nilai di .env.prod (environment menang atas
# --env-file) supaya /api/telemetry melaporkan SHA yang benar-benar dibangun.
say "build image    : mulai"
APP_COMMIT="$TARGET_SHA" "${COMPOSE[@]}" build portfolio-be portfolio-fe </dev/null
say "build image    : selesai"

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
"${COMPOSE[@]}" up -d --remove-orphans portfolio-be portfolio-fe </dev/null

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

say "selesai        : $TARGET_SHA melayani di $APP_URL"
say "ROLLBACK_SHA=$PREV_SHA"
