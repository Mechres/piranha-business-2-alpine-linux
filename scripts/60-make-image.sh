#!/usr/bin/env bash
# ADIM 6c (Alpine): dagitilabilir SD imaji uret (.img dosyasi, SD istemez).
# 50-sdcard-alpine.sh ile AYNI icerik, hedef fiziksel kart yerine bir dosya.
#
# Yontem notu: loop-partition taramasina (BLKRRPART/partprobe) bel baglanmaz;
# her bolum offset ile ayri loop aygitina baglanir. Boylece sanal makine,
# container ve garip kernel'lerde de calisir.
#
# Kullanim:
#   sudo bash scripts/60-make-image.sh [cikti.img] [boyut_MB]
#   ornek: sudo bash scripts/60-make-image.sh piranha-alpine.img 1024
#
# Varsayilan: <proje>/piranha-alpine.img, 1024 MB.
# Sonrasi:
#   xz -T0 piranha-alpine.img
#   sha256sum piranha-alpine.img.xz > piranha-alpine.img.xz.sha256
#   # Release'e yukle (git'e commitlenmez: *.img gitignore'li)
#   # Karta yazmak icin: sudo dd if=piranha-alpine.img of=/dev/sdX bs=4M status=progress conv=fsync
set -euo pipefail
PRJ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
echo "Proje dizini: $PRJ"

OUT="${1:-$PRJ/piranha-alpine.img}"
SIZE_MB="${2:-1024}"
RFS="$PRJ/rootfs/alpine"

# --- Gerekli dosyalar (50-sdcard-alpine.sh ile ayni) ---
UBOOT="$PRJ/uboot/u-boot/u-boot-sunxi-with-spl.bin"
ZIMG="$PRJ/kernel/linux/arch/arm/boot/zImage"
DTB="$PRJ/kernel/linux/arch/arm/boot/dts/allwinner/sun4i-a10-piranha.dtb"
MKIMAGE="$PRJ/uboot/u-boot/tools/mkimage"
for f in "$UBOOT" "$ZIMG" "$DTB" "$MKIMAGE"; do
  [ -f "$f" ] || { echo "HATA: eksik dosya: $f"; exit 1; }
done
[ -d "$RFS" ] || { echo "HATA: alpine rootfs yok: $RFS (once 45-alpine-stage1/2)"; exit 1; }
[ -x "$MKIMAGE" ] || { echo "HATA: mkimage calistirilabilir degil: $MKIMAGE"; exit 1; }
echo "Tum girdi dosyalari mevcut"

# --- Gerekli araclar ---
for t in losetup sfdisk mkfs.vfat mkfs.ext4 rsync mount umount; do
  command -v "$t" >/dev/null || { echo "HATA: $t gerekli (kurulu degil)"; exit 1; }
done

# --- Boyut kontrolu ---
case "$SIZE_MB" in ''|*[!0-9]*) echo "HATA: boyut_MB sayi olmali: $SIZE_MB"; exit 1;; esac
[ "$SIZE_MB" -ge 512 ] || { echo "HATA: en az 512 MB ver (rootfs + pay)"; exit 1; }

# --- Cikti guvenligi: blok aygita yazmayi reddet ---
case "$OUT" in /dev/*) echo "HATA: cikti bir dosya olmali, blok aygit degil: $OUT"; exit 1;; esac
if [ -e "$OUT" ]; then
  echo "HATA: $OUT zaten var. Silip tekrar calistir ya da baska isim ver."
  echo "  rm -i \"$OUT\""
  exit 1
fi

# --- Bolum geometrisi (SD scriptiyle birebir ayni; 512B sektor) ---
SECTOR=512
P1_START=2048; P1_COUNT=131072          # 64 MB FAT16 boot, bootable
P2_START=133120                          # kalan: ext4 root
P1_OFFSET=$((P1_START * SECTOR))
P1_SIZE=$((P1_COUNT * SECTOR))
P2_OFFSET=$((P2_START * SECTOR))

LOOP1=""; LOOP2=""; M=""
cleanup() {
  if [ -n "${M:-}" ] && mountpoint -q "$M" 2>/dev/null; then umount "$M" || true; fi
  if [ -n "${LOOP1:-}" ]; then losetup -d "$LOOP1" 2>/dev/null || true; fi
  if [ -n "${LOOP2:-}" ]; then losetup -d "$LOOP2" 2>/dev/null || true; fi
  if [ -n "${M:-}" ] && [ -d "$M" ]; then rmdir "$M" 2>/dev/null || true; fi
}
trap cleanup EXIT

echo ">>> bos imaj aciliyor: $OUT (${SIZE_MB} MB)"
truncate -s "${SIZE_MB}M" "$OUT"

echo ">>> bolumleme (p1=64MB FAT16 boot, p2=kalan ext4) — SD scriptiyle ayni"
sfdisk "$OUT" <<'EOF'
label: dos
unit: sectors
2048,131072,c,*
133120,,83
EOF
echo ">>> bolum tablosu dogrulama"
sfdisk -d "$OUT"

echo ">>> U-Boot (dosya icinde offset 8K — dagitimda NAND'a DOKUNMAZ)"
dd if="$UBOOT" of="$OUT" bs=1k seek=8 conv=notrunc,fsync status=none

echo ">>> boot bolumu (offset $P1_OFFSET, $P1_SIZE bayt)"
LOOP1=$(losetup -f --show --offset "$P1_OFFSET" --sizelimit "$P1_SIZE" "$OUT")
echo "loop1: $LOOP1"
mkfs.vfat -F16 -n PIRBOOT "$LOOP1"

M=$(mktemp -d)
mount "$LOOP1" "$M"
cp "$ZIMG" "$M/"
cp "$DTB" "$M/"
cp "$PRJ/kernel/linux/arch/arm/boot/dts/allwinner/sun4i-a10-topwise-a721.dtb" "$M/" || true

# boot.cmd -> boot.scr (SD scriptiyle birebir ayni icerik)
cat > "$M/boot.cmd" <<'EOF'
setenv bootargs console=tty0 console=ttyS0,115200 root=/dev/mmcblk0p2 rootwait rw panic=10 loglevel=7 ignore_loglevel consoleblank=0 fbcon=map:0
load mmc 0:1 0x43000000 sun4i-a10-piranha.dtb
load mmc 0:1 0x42000000 zImage
bootz 0x42000000 - 0x43000000
EOF
"$MKIMAGE" -C none -A arm -T script -d "$M/boot.cmd" "$M/boot.scr"
sync; umount "$M"
losetup -d "$LOOP1"; LOOP1=""

echo ">>> root bolumu (offset $P2_OFFSET, dosyanin geri kalani)"
LOOP2=$(losetup -f --show --offset "$P2_OFFSET" "$OUT")
echo "loop2: $LOOP2"
mkfs.ext4 -F -L pirroot "$LOOP2"

echo ">>> rootfs kopyalaniyor (uzun surebilir)"
mount "$LOOP2" "$M"
rsync -aHAX --numeric-ids --info=progress2 "$RFS"/ "$M"/

# --- Dagitim temizligi / sabit kimlikler (SD scriptiyle ayni) ---
echo ">>> hostname/hosts/dns duzelt"
echo piranha > "$M/etc/hostname"
cat > "$M/etc/hosts" <<'EOF'
127.0.0.1	localhost
127.0.1.1	piranha
::1		localhost ip6-localhost ip6-loopback
EOF
cat > "$M/etc/resolv.conf" <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

# Imajdan imaja sizmis olabilecek kisisel/kalici kalintilari temizle
# (su anki rootfs'te zaten placeholder var; bunlar emniyet kemeri)
rm -f "$M/etc/ssh/ssh_host_"* 2>/dev/null || true
rm -f "$M/etc/machine-id" "$M/var/lib/dbus/machine-id" 2>/dev/null || true
rm -f "$M/home/piranha/.ash_history" "$M/root/.ash_history" 2>/dev/null || true
rm -f "$M/etc/wpa_supplicant/wpa_supplicant.conf.history" 2>/dev/null || true

echo ">>> OpenRC servisleri dogrula"
ls "$M/etc/runlevels/default/" 2>/dev/null | tr '\n' ' ' || echo "(runlevel yok)"
echo
echo "  sshd:     $(ls "$M/etc/runlevels/default/sshd" 2>/dev/null && echo OK || echo YOK)"
echo "  net.usb0: $(ls "$M/etc/runlevels/default/net.usb0" 2>/dev/null && echo OK || echo YOK)"
echo "  wifi:     $(ls "$M/etc/runlevels/default/wifi" 2>/dev/null && echo OK || echo YOK)"

sync; umount "$M"; rmdir "$M"; M=""
losetup -d "$LOOP2"; LOOP2=""
trap - EXIT

echo
echo "TAMAM. Imaj hazir: $OUT"
ls -lh "$OUT"
echo
echo "Sonraki adimlar:"
echo "  xz -T0 -k \"$OUT\""
echo "  sha256sum \"$OUT.xz\" > \"$OUT.xz.sha256\""
echo "  # GitHub Release'e yukle (piranha-business-2-alpine-linux), git'e commitlenmeZ"
echo "  # Karta yazmak icin: sudo dd if=\"$OUT\" of=/dev/sdX bs=4M status=progress conv=fsync"
echo "  # NOT: ilk boot sonrasi root:piranha / piranha:piranha sifrelerini DEGISTIR."
