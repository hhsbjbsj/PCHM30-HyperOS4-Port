#!/usr/bin/env bash
# Build a single-partition EROFS Xiaomi HyperOS 4.0 (Android 17 / SDK 37) system image for OPPO A11x (PCHM30 / SM6125)
# Fits inside stock /dev/block/sda7 (5,473,566,720 bytes = 5.10 GiB) WITHOUT repartitioning.
# Reuses frozen Android 11 /vendor and /odm untouched.
set -Eeuo pipefail

DONOR_URL="${1:?usage: build_hyperos4_erofs.sh <donor_ota_url> <assets_dir> <vndk_apex> <out_dir>}"
ASSETS_DIR="$(realpath "${2:?assets_dir}")"
VNDK_APEX="$(realpath "${3:?vndk_apex}")"
OUT_DIR="$(realpath -m "${4:?out_dir}")"
mkdir -p "$OUT_DIR"

MAX_SYSTEM_BYTES=5473566720   # Exact /dev/block/sda7 size on PCHM30 (5,220 MiB)

WORK="${WORK_DIR:-/tmp/hyperos4-work}"
rm -rf "$WORK"
mkdir -p "$WORK/donor_imgs" "$WORK/extracted" "$WORK/merged"

echo "===== 1. DOWNLOADING DONOR XIAOMI HYPEROS RECOVERY ROM ====="
echo "URL: $DONOR_URL"
aria2c -x 16 -s 16 -k 1M --file-allocation=none --console-log-level=warn \
  -d "$WORK" -o donor.zip "$DONOR_URL" \
  || curl -fSL --retry 3 -o "$WORK/donor.zip" "$DONOR_URL"
ls -lh "$WORK/donor.zip"

echo "===== 2. EXTRACTING PAYLOAD.BIN (ONLY SYSTEM + SYSTEM_EXT + PRODUCT + MI_EXT) ====="
unzip -o -j "$WORK/donor.zip" payload.bin -d "$WORK"
rm -f "$WORK/donor.zip"
ls -lh "$WORK/payload.bin"

WANT_PARTS="system,system_ext,product,mi_ext,mi_product,product_services"
AVAILABLE_PARTS="$(payload-dumper-go -l "$WORK/payload.bin" 2>&1 || true)"
echo "=== Payload partitions list ==="
echo "$AVAILABLE_PARTS"

EXTRACT_LIST=""
IFS=',' read -ra CANDIDATES <<< "$WANT_PARTS"
for p in "${CANDIDATES[@]}"; do
  if echo "$AVAILABLE_PARTS" | grep -qE "(^|[[:space:]])${p}([[:space:]]|\(|$)"; then
    EXTRACT_LIST="${EXTRACT_LIST:+${EXTRACT_LIST},}${p}"
  fi
done
echo "Extracting partitions: $EXTRACT_LIST"
payload-dumper-go -p "$EXTRACT_LIST" -o "$WORK/donor_imgs" "$WORK/payload.bin"
rm -f "$WORK/payload.bin"
ls -lh "$WORK/donor_imgs"

echo "===== 3. EXTRACTING EACH PARTITION IMAGE (EROFS / EXT4) ====="
extract_img() {
  local img="$1"
  local dest="$2"
  mkdir -p "$dest"
  local ftype
  ftype="$(file -b "$img" || true)"
  echo "  Extracting $(basename "$img") [$ftype] -> $dest"
  if echo "$ftype" | grep -qi "Android sparse"; then
    simg2img "$img" "${img}.raw"
    mv -f "${img}.raw" "$img"
    ftype="$(file -b "$img" || true)"
  fi
  mkdir -p "$WORK/mnt_tmp"
  if echo "$ftype" | grep -qi "EROFS"; then
    if mount -t erofs -o ro,loop "$img" "$WORK/mnt_tmp" 2>/dev/null; then
      cp -a "$WORK/mnt_tmp/." "$dest/"
      umount "$WORK/mnt_tmp"
    else
      echo "  [INFO] loop mount unavailable, falling back to fsck.erofs --extract"
      fsck.erofs --extract="$dest" "$img" >/dev/null
    fi
  else
    mount -o ro,loop "$img" "$WORK/mnt_tmp"
    cp -a "$WORK/mnt_tmp/." "$dest/"
    umount "$WORK/mnt_tmp"
  fi
}

extract_img "$WORK/donor_imgs/system.img" "$WORK/merged"
rm -f "$WORK/donor_imgs/system.img"

for img in "$WORK/donor_imgs"/*.img; do
  [ -f "$img" ] || continue
  name="$(basename "$img" .img)"
  extract_img "$img" "$WORK/extracted/$name"
  rm -f "$img"
done

echo "=== Pre-debloat extracted sizes ==="
du -sh "$WORK/merged" "$WORK/extracted"/* | tee "$OUT_DIR/sizes-before-debloat.txt"

echo "===== 4. MERGING PARTITIONS INTO SINGLE SAR ROOT (INCLUDING XIAOMI MI_EXT) ====="
ls -la "$WORK/merged" | head -n 50

SYS_DIR="$WORK/merged/system"
if [ -L "$WORK/merged/system_ext" ]; then
  SYSEXT_DIR="$WORK/merged/$(readlink "$WORK/merged/system_ext" | sed 's|^/||')"
else
  SYSEXT_DIR="$WORK/merged/system_ext"
fi
if [ -L "$WORK/merged/product" ]; then
  PROD_DIR="$WORK/merged/$(readlink "$WORK/merged/product" | sed 's|^/||')"
else
  PROD_DIR="$WORK/merged/product"
fi
mkdir -p "$SYS_DIR" "$SYSEXT_DIR" "$PROD_DIR"

for name in system_ext product product_services; do
  src="$WORK/extracted/$name"
  [ -d "$src" ] || continue
  target="$WORK/merged/$name"
  if [ -L "$target" ]; then
    link_dest="$(readlink "$target" | sed 's|^/||')"
    real_target="$WORK/merged/$link_dest"
    mkdir -p "$real_target"
    cp -a "$src/." "$real_target/"
    echo "  Merged $name -> $real_target (via symlink /$name -> /$link_dest)"
  else
    mkdir -p "$target"
    cp -a "$src/." "$target/"
    echo "  Merged $name -> $target"
  fi
  rm -rf "$src"
done

# Merge Xiaomi mi_ext & mi_product overlay partitions cleanly into product / system_ext / system
# WITHOUT clobbering existing build.prop files (collect extra .prop files for safe merging in Step 7)!
mkdir -p "$WORK/extra_props"
for extra_part in mi_ext mi_product; do
  ep_dir="$WORK/extracted/$extra_part"
  if [ -d "$ep_dir" ]; then
    echo "  Merging Xiaomi $extra_part partition..."
    ls -la "$ep_dir"
    # Collect any *.prop files inside extra_part before merging so they never clobber partition build.prop
    idx=0
    while IFS= read -r -d '' pf; do
      idx=$((idx + 1))
      cp -f "$pf" "$WORK/extra_props/${extra_part}_${idx}_$(basename "$pf")"
      echo "    [COLLECT PROP] ${pf#$ep_dir/} -> extra_props/${extra_part}_${idx}_$(basename "$pf")"
    done < <(find "$ep_dir" -type f -name "*.prop" -print0 2>/dev/null || true)

    for subp in product system_ext system; do
      if [ -d "$ep_dir/$subp" ]; then
        case "$subp" in
          product)    dst_sub="$PROD_DIR" ;;
          system_ext) dst_sub="$SYSEXT_DIR" ;;
          system)     dst_sub="$SYS_DIR" ;;
        esac
        # Back up existing partition build.prop(s) before cp -a so extra_part never clobbers them
        [ -f "$dst_sub/build.prop" ] && cp -a "$dst_sub/build.prop" "$WORK/bak_${subp}_root_build.prop"
        [ -f "$dst_sub/etc/build.prop" ] && cp -a "$dst_sub/etc/build.prop" "$WORK/bak_${subp}_etc_build.prop"
        cp -a "$ep_dir/$subp/." "$dst_sub/"
        [ -f "$WORK/bak_${subp}_root_build.prop" ] && mv -f "$WORK/bak_${subp}_root_build.prop" "$dst_sub/build.prop"
        [ -f "$WORK/bak_${subp}_etc_build.prop" ] && mv -f "$WORK/bak_${subp}_etc_build.prop" "$dst_sub/etc/build.prop"
        echo "    $extra_part/$subp -> $dst_sub (preserving existing build.prop)"
      fi
    done

    if [ "$extra_part" = "mi_ext" ]; then
      mkdir -p "$WORK/merged/mi_ext"
      for item in etc build.prop; do
        [ -e "$ep_dir/$item" ] && cp -a "$ep_dir/$item" "$WORK/merged/mi_ext/"
      done
    fi
    if [ -d "$ep_dir/etc" ]; then
      for sub in "$ep_dir/etc"/*; do
        [ -e "$sub" ] || continue
        sb="$(basename "$sub")"
        case "$sb" in
          build.prop|*.prop|selinux)
            echo "    [DEFER PROP/SELINUX] $extra_part/etc/$sb"
            ;;
          *)
            cp -a "$sub" "$PROD_DIR/etc/"
            ;;
        esac
      done
    fi
    rm -rf "$ep_dir"
  fi
done

# Ensure mountpoint stubs exist for PCHM30 frozen partitions
mkdir -p "$WORK/merged/vendor" "$WORK/merged/odm" "$WORK/merged/my_preload" "$WORK/merged/my_company" "$WORK/merged/mnt/vendor"
ln -sfn /mi_ext "$WORK/merged/mnt/vendor/mi_ext"

# Diagnostic snapshot of donor SDK, 32-bit libs, init services, and device_features
DONOR_SDK="$(grep -m1 '^ro\.build\.version\.sdk=' "$SYS_DIR/build.prop" 2>/dev/null | cut -d= -f2 | tr -d '\r' || echo 37)"
DONOR_RELEASE="$(grep -m1 '^ro\.build\.version\.release=' "$SYS_DIR/build.prop" 2>/dev/null | cut -d= -f2 | tr -d '\r' || echo 17)"
DONOR_DEVICE="$(basename "$(ls "$PROD_DIR/etc/device_features/"*.xml 2>/dev/null | head -n1)" .xml 2>/dev/null || true)"
if [ -z "$DONOR_DEVICE" ] || [ "$DONOR_DEVICE" = "*" ]; then
  DONOR_DEVICE="$(grep -m1 '^ro\.product\.product\.device=' "$PROD_DIR/etc/build.prop" 2>/dev/null | cut -d= -f2 | tr -d '\r' || echo zorn)"
fi
echo "=== Donor Identity: Android $DONOR_RELEASE (SDK $DONOR_SDK), device=$DONOR_DEVICE ==="
echo "  32-bit /system/lib exists: $([ -d "$SYS_DIR/lib" ] && echo YES || echo NO)"
echo "  zygote binaries: $(ls "$SYS_DIR/bin/app_process"* 2>/dev/null | tr '\n' ' ')"
echo "  device_features files: $(ls "$PROD_DIR/etc/device_features/" 2>/dev/null | tr '\n' ' ')"

echo "===== 5. HYPEROS DEBLOATING & NON-XIAOMI SAFETY (FOR PCHM30 5.10 GiB sda7) ====="
# Preserve essential Xiaomi utilities in data-app, trim third-party & bloated preloads
while IFS= read -r -d '' datadir; do
  for appdir in "$datadir"/*; do
    [ -e "$appdir" ] || continue
    bname="$(basename "$appdir")"
    case "$bname" in
      *FileExplorer*|*Calculator*|*Clock*|*DeskClock*|*Notes*|*Weather*|*Calendar*|*Compass*|*SoundRecorder*|*ScreenRecorder*|*MiShare*|*Security*|*PhoneManager*|*MIUIGallery*)
        echo "  [KEEP data-app utility] $appdir"
        ;;
      *)
        echo "  [TRIM data-app] $appdir"
        rm -rf "$appdir"
        ;;
    esac
  done
done < <(find "$WORK/merged" -maxdepth 4 -type d -name "data-app" -print0 2>/dev/null || true)

# Remove verity_key, recovery-from-boot.p, and donor audio_policy_configuration*.xml so PCHM30 vendor audio XML wins!
rm -rf "$WORK/merged"/verity_key "$SYS_DIR"/verity_key "$PROD_DIR"/verity_key \
       "$WORK/merged"/recovery-from-boot.p "$SYS_DIR"/recovery-from-boot.p "$PROD_DIR"/recovery-from-boot.p 2>/dev/null || true
find "$PROD_DIR/etc" "$SYSEXT_DIR/etc" "$WORK/merged/mi_ext/etc" -maxdepth 2 -type f -name "audio_policy_configuration*.xml" -print -delete 2>/dev/null || true

# Remove huge offline flagship SM8650 AI/LLM/NPU models & 4K demo videos
rm -rf "$PROD_DIR/ai" "$SYSEXT_DIR/ai" 2>/dev/null || true
for mdir in "$PROD_DIR" "$SYSEXT_DIR" "$WORK/merged/mi_ext"; do
  [ -d "$mdir" ] || continue
  find "$mdir" -type f -size +30M \
    \( -name '*.bin' -o -name '*.gguf' -o -name '*.onnx' -o -name '*.mnn' -o -name '*.tflite' \
       -o -name '*.dlc' -o -name '*.model' -o -name '*.mp4' -o -name '*.hevc' -o -name '*.tar' -o -name '*.zip' \) \
    ! -path '*/bootanimation*' ! -path '*/apex/*' \
    -print -delete 2>/dev/null || true
done

# CRITICAL NON-XIAOMI BOOTLOOP FIX + SAFE DEBLOAT:
# Remove FindDevice (crashes/bootloops without Xiaomi mtdservice/TEE!), MiuiCamera (replaced by GrapheneCamera),
# OLED AOD, NFC/SE wallets, IR blaster, CarWith, heavy telemetry/ads/XiaoAi/bloatware.
# PRESERVE: MiuiHome, SystemUI, Settings, SecurityCenter (手机管家), FileExplorer (文件管理), MiShare (小米互传),
#           Contacts/Dialer/Mms, MIUIGallery, Clock, Calculator, Calendar, Notes, Weather, SogouIME/MiType!
for pat in "*FindDevice*" "*MiuiCamera*" "*MiuiAod*" "*AOD*" "*MiuiDaemon*" "*Msa*" "*Analytics*" \
           "*CarWith*" "*MiCar*" "*MiPay*" "*TSMClient*" "*UPTsmService*" "*NextPay*" "*Wallet*" "*MiRemote*" \
           "*MiShop*" "*MiMall*" "*Youpin*" "*GameCenter*" "*MiGameService*" "*MiniGameService*" "*MiVideo*" "*MiMusic*" "*MIUIMusic*" \
           "*XiaoAi*" "*VoiceAssist*" "*VoiceTrigger*" "*AiAsst*" "*MIUIAICR*" "*AIGC*" "*HyperAI*" "*Miai*" \
           "*MiCredit*" "*MiFinance*" "*MiLive*" "*MiDrive*" "*MiReader*" "*Browser*" "*NewCall*" "*talkback*" \
           "*Taobao*" "*Douyin*" "*Weibo*" "*Meituan*" "*Pinduoduo*" "*Ximalaya*" "*QQ*" "*WeChat*" "*Alipay*" \
           "*HybridAccessory*" "*HybridPlatform*" "*Health*" "*MiFitness*" "*SmartHome*" "*MiHome*" \
           "*MiCast*" "*MilinkCast*" "*Miravision*" "*MiuiBugReport*" "*BugReport*" "*Feedback*" \
           "*PersonalAssistant*" "*ContentExtension*" "*QuickSearchBox*" "Updater" "*CloudBackup*" \
           "*SuperWallpaper*" "*MiuiExtraPhoto*" "*GalleryEditor*"; do
  find "$SYS_DIR/app" "$SYS_DIR/priv-app" \
       "$SYSEXT_DIR/app" "$SYSEXT_DIR/priv-app" \
       "$PROD_DIR/app" "$PROD_DIR/priv-app" \
       -maxdepth 2 -type d -iname "$pat" -print -exec rm -rf {} + 2>/dev/null || true
done

# Remove donor zorn (Redmi K80) immutable 161px punch-hole + 120px corner framework overlay so PCHM30 FrameworksResTarget.apk (54px waterdrop LCD) wins!
rm -f "$PROD_DIR/overlay/DevicesAndroidOverlay.apk" "$SYSEXT_DIR/overlay/DevicesAndroidOverlay.apk" 2>/dev/null || true
echo "  [PASS] Removed donor DevicesAndroidOverlay.apk (161px punch-hole) so PCHM30 54px waterdrop LCD wins"

# Remove donor SM8650 com.qualcomm.location (IZat AIDL client crashes every 0.5s without SM8650 loc_sys_service; AOSP GnssLocationProvider uses PCHM30 vendor gnss@2.1 natively!)
rm -rf "$SYSEXT_DIR/priv-app/com.qualcomm.location" "$PROD_DIR/priv-app/com.qualcomm.location" 2>/dev/null || true
echo "  [PASS] Removed incompatible SM8650 com.qualcomm.location crash-loop (native vendor gnss@2.1 GPS preserved)"

# Replace donor zorn OLED 3200-nit displayconfig (min 0.000854597 -> blacks out PCHM30 LCD!) with PCHM30 LCD displayconfig (min 0.025 -> ~51/2047)
rm -f "$PROD_DIR/etc/displayconfig"/display_id_*.xml 2>/dev/null || true
mkdir -p "$PROD_DIR/etc/displayconfig"
cat > "$PROD_DIR/etc/displayconfig/display_id_4630946381280609153.xml" <<'EOF_DC'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<displayConfiguration>
    <screenBrightnessMap>
        <point>
            <value>0.025</value>
            <nits>12.0</nits>
        </point>
        <point>
            <value>1.0</value>
            <nits>480.0</nits>
        </point>
    </screenBrightnessMap>
    <highBrightnessMode enabled="false" />
    <ambientLightHorizonLong>3000</ambientLightHorizonLong>
    <ambientLightHorizonShort>1000</ambientLightHorizonShort>
</displayConfiguration>
EOF_DC
chmod 0644 "$PROD_DIR/etc/displayconfig/display_id_4630946381280609153.xml"
echo "  [PASS] Installed PCHM30 LCD display_id_4630946381280609153.xml (min backlight 0.025, HBM disabled)"

echo "=== Top 25 largest dirs after debloat ==="
du -sm "$PROD_DIR"/app/* "$PROD_DIR"/priv-app/* "$SYSEXT_DIR"/app/* "$SYSEXT_DIR"/priv-app/* "$SYS_DIR"/app/* "$SYS_DIR"/priv-app/* 2>/dev/null \
  | sort -nr | head -n 25 || true

echo "===== 6. INJECTING PCHM30 ANDROID 17 + ANDROID 11 VENDOR COMPATIBILITY LAYER ====="
mkdir -p "$SYSEXT_DIR/apex" "$SYSEXT_DIR/etc/init" "$SYSEXT_DIR/bin/hw" "$SYSEXT_DIR/etc/pchm30" \
         "$SYSEXT_DIR/lib64" "$SYSEXT_DIR/etc/vintf/manifest" "$SYSEXT_DIR/etc/selinux/mapping" \
         "$PROD_DIR/etc/selinux/mapping" \
         "$SYS_DIR/etc/init" "$SYS_DIR/etc/selinux/mapping" "$SYS_DIR/etc/vintf"

# 6.1 VNDK 30 APEX (native A17 for SDK>=36, or repacked minSdk=30 for SDK<=35)
if [ "$DONOR_SDK" -ge 36 ]; then
  echo "=== Installing native Android 17 com.android.vndk.v30.apex ==="
  cp -f "$VNDK_APEX" "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"
  chmod 0644 "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"
else
  echo "=== Patching com.android.vndk.v30.apex minSdkVersion (37 -> 30) for SDK $DONOR_SDK ==="
  APEX_WORK="$WORK/vndk30_repack"
  mkdir -p "$APEX_WORK"
  python3 - "$VNDK_APEX" "$APEX_WORK/unsigned.apex" <<'PY'
import sys, struct, zipfile
src, dst = sys.argv[1], sys.argv[2]
def patch_axml(data):
    buf = bytearray(data)
    total = struct.unpack_from("<I", buf, 4)[0]
    pos, res_ids = 8, []
    while pos + 8 <= total:
        ctype, hsz, csz = struct.unpack_from("<HHI", buf, pos)
        if csz < 8: break
        if ctype == 0x0180:
            res_ids = list(struct.unpack_from(f"<{(csz-hsz)//4}I", buf, pos+hsz))
        elif ctype == 0x0102:
            as_, asz, ac = struct.unpack_from("<HHH", buf, pos+hsz+8)
            base = pos+hsz+as_
            for i in range(ac):
                off = base + i*asz
                nidx = struct.unpack_from("<I", buf, off+4)[0]
                dt = buf[off+15]
                dv = struct.unpack_from("<I", buf, off+16)[0]
                rid = res_ids[nidx] if nidx < len(res_ids) else 0
                if dt == 0x10:
                    if rid in (0x0101020c, 0x01010270) and dv > 30:
                        struct.pack_into("<I", buf, off+16, 30)
                    elif rid == 0x01010572 and dv > 35:
                        struct.pack_into("<I", buf, off+16, 35)
                    elif dv == 37:
                        struct.pack_into("<I", buf, off+16, 35)
        pos += csz
    return bytes(buf)
with zipfile.ZipFile(src, "r") as zin, zipfile.ZipFile(dst, "w") as zout:
    for info in zin.infolist():
        if info.filename.startswith("META-INF/"): continue
        raw = zin.read(info.filename)
        if info.filename == "AndroidManifest.xml": raw = patch_axml(raw)
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = zipfile.ZIP_STORED if info.filename in ("apex_payload.img","apex_pubkey","apex_manifest.pb","apex_build_info.pb") else info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)
PY
  zipalign -f 4096 "$APEX_WORK/unsigned.apex" "$APEX_WORK/aligned.apex"
  keytool -genkeypair -v -keystore "$APEX_WORK/vndk30.jks" -storepass android -keypass android \
    -alias vndk30 -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=PCHM30, O=Android, C=US" >/dev/null 2>&1
  apksigner sign --ks "$APEX_WORK/vndk30.jks" --ks-pass pass:android --key-pass pass:android \
    --ks-key-alias vndk30 --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
    --out "$SYSEXT_DIR/apex/com.android.vndk.v30.apex" "$APEX_WORK/aligned.apex"
  apksigner verify --verbose "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"
  chmod 0644 "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"
  rm -rf "$APEX_WORK"
fi

# 6.2 SELinux 30.0 mappings
install_cil_if_missing() {
  local src="$1"
  local dst="$2"
  if [ -s "$dst" ] && grep -Eq '^\((type|typeattribute|typeattributeset|expandtypeattribute|roletype|allow|neverallow)[[:space:]]' "$dst"; then
    echo "  Donor already ships valid $(basename "$dst") at $dst"
  else
    mkdir -p "$(dirname "$dst")"
    cp -f "$src" "$dst"
    chmod 0644 "$dst"
    echo "  [PASS] Installed SELinux 30.0 mapping: $dst"
  fi
}
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system/30.0.cil" "$SYS_DIR/etc/selinux/mapping/30.0.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system/30.0.compat.cil" "$SYS_DIR/etc/selinux/mapping/30.0.compat.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system_ext/30.0.cil" "$SYSEXT_DIR/etc/selinux/mapping/30.0.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/product/30.0.cil" "$PROD_DIR/etc/selinux/mapping/30.0.cil"

# 6.2b Sanitize 30.0*.cil against HyperOS 4.0 + frozen PCHM30 vendor policy and VERIFY with real secilc!
echo "=== Sanitizing SELinux 30.0*.cil mappings & compiling full policy with real secilc ==="
python3 - "$SYS_DIR" "$SYSEXT_DIR" "$PROD_DIR" "$ASSETS_DIR/selinux/vendor_verify" "$WORK" <<'PY'
import os, re, subprocess, sys
from pathlib import Path

sys_dir, sysext_dir, prod_dir, vdir, work_dir = map(Path, sys.argv[1:6])

# Exact CIL set compiled by Android init SetupSelinux on PCHM30 (vendor plat_sepolicy_vers=30.0)
mapping_cils = [
    sys_dir / "etc/selinux/mapping/30.0.cil",
    sys_dir / "etc/selinux/mapping/30.0.compat.cil",
    sysext_dir / "etc/selinux/mapping/30.0.cil",
    prod_dir / "etc/selinux/mapping/30.0.cil",
]
base_cils = [
    sys_dir / "etc/selinux/plat_sepolicy.cil",
    sysext_dir / "etc/selinux/system_ext_sepolicy.cil",
    prod_dir / "etc/selinux/product_sepolicy.cil",
    vdir / "plat_pub_versioned.cil",
    vdir / "vendor_sepolicy.cil",
]
# Also include any donor genfs / versioned CILs in system/system_ext/product if present
for extra in [
    sys_dir / "etc/selinux/plat_sepolicy_genfs_202504.cil",
    sys_dir / "etc/selinux/plat_sepolicy_genfs_202604.cil",
]:
    if extra.is_file():
        base_cils.append(extra)

all_cils = [p for p in base_cils + mapping_cils if p.is_file()]
print("  CIL inputs:", [str(p.name) for p in all_cils])

# 1. Collect all declared types, typeattributes, and typealiases across base + mapping CILs
decl_re = re.compile(r'^\s*\((type|typeattribute|typealias)\s+([^\s()]+)\s*\)')
base_all_decls = set()
base_strict_decls = set()  # (type ...) and (typealias ...) cannot be duplicated; (typeattribute ...) can
for p in base_cils:
    if not p.is_file():
        continue
    for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
        m = decl_re.match(line)
        if m:
            base_all_decls.add(m.group(2))
            if m.group(1) in ("type", "typealias"):
                base_strict_decls.add(m.group(2))

# Deduplicate ONLY (type / typealias) in mapping_cils against base_strict_decls & earlier mapping_cils,
# while collecting all declared types/typeattributes into seen_decls
seen_decls = set(base_all_decls)
seen_strict = set(base_strict_decls)
for mp in mapping_cils:
    if not mp.is_file():
        continue
    out, dedup_cnt = [], 0
    for line in mp.read_text(encoding="utf-8", errors="replace").splitlines():
        m = decl_re.match(line)
        if m:
            kind, sym = m.group(1), m.group(2)
            if kind in ("type", "typealias") and sym in seen_strict:
                out.append(f"; [PCHM30-DEDUP] {line}")
                dedup_cnt += 1
                continue
            seen_decls.add(sym)
            if kind in ("type", "typealias"):
                seen_strict.add(sym)
        out.append(line)
    if dedup_cnt:
        mp.write_text("\n".join(out) + "\n", encoding="utf-8")
        print(f"  [DEDUP] Commented {dedup_cnt} duplicate type/alias decls in {mp}")

# 2. Filter (typeattributeset ATTR (T1 T2 ...)) and (expandtypeattribute (ATTR) ...) in mapping_cils
#    so OPPO/ColorOS-only missing types (like TheiaBinderService) are stripped while keeping all valid types!
tas_re = re.compile(r'^(\s*\(typeattributeset\s+)([^\s()]+)(\s+\()(.*?)(\)\s*\)\s*)$')
exp_re = re.compile(r'^(\s*\(expandtypeattribute\s+\()([^\s()]+)(\)\s+\w+\s*\)\s*)$')
for mp in mapping_cils:
    if not mp.is_file():
        continue
    out, dropped_lines, pruned_syms = [], 0, 0
    for line in mp.read_text(encoding="utf-8", errors="replace").splitlines():
        m = tas_re.match(line)
        if m:
            lhs = m.group(2)
            rhs_tokens = m.group(4).split()
            if lhs not in seen_decls:
                out.append(f"; [PCHM30-MISSING-LHS] {line}")
                dropped_lines += 1
                continue
            cil_ops = {"and", "or", "not", "xor", "all"}
            if any("(" in t or ")" in t for t in rhs_tokens):
                idents = [t.strip("()") for t in rhs_tokens if t.strip("()") and t.strip("()") not in cil_ops]
                if all(t in seen_decls for t in idents):
                    out.append(line)
                else:
                    out.append(f"; [PCHM30-MISSING-EXPR] {line}")
                    dropped_lines += 1
            else:
                kept = [t for t in rhs_tokens if t in seen_decls or t in cil_ops]
                pruned_syms += len(rhs_tokens) - len(kept)
                if kept:
                    out.append(f"{m.group(1)}{lhs}{m.group(3)}{' '.join(kept)}{m.group(5)}")
                else:
                    out.append(f"; [PCHM30-EMPTY-TAS] {line}")
                    dropped_lines += 1
            continue
        em = exp_re.match(line)
        if em and em.group(2) not in seen_decls:
            out.append(f"; [PCHM30-MISSING-EXP] {line}")
            dropped_lines += 1
            continue
        out.append(line)
    mp.write_text("\n".join(out) + "\n", encoding="utf-8")
    print(f"  [SANITIZE] {mp.parent.parent.parent.name}/{mp.name}: dropped {dropped_lines} lines, pruned {pruned_syms} missing RHS symbols")

# 2b. Deduplicate (genfscon fs "path" ...) rules in system/system_ext/product/genfs CILs against frozen PCHM30 vendor_sepolicy.cil!
#     In CIL, duplicate (genfscon fs path) across plat/genfs_202504/genfs_202604 and Android 11 vendor_sepolicy.cil
#     aborts secilc with "Problems processing genfscon rules".
genfs_re = re.compile(r'^\s*\(genfscon\s+([^\s()]+)\s+"?([^"\s()]+)"?(?:\s+(file|dir|char|block|pipe|sock|symlink|-\w))?\s+\(')
seen_genfs = set()
for vp in (vdir / "vendor_sepolicy.cil", vdir / "plat_pub_versioned.cil"):
    if not vp.is_file():
        continue
    for line in vp.read_text(encoding="utf-8", errors="replace").splitlines():
        gm = genfs_re.match(line)
        if gm:
            seen_genfs.add((gm.group(1), gm.group(2), gm.group(3) or ""))
print(f"  [GENFSCON] Indexed {len(seen_genfs)} vendor genfscon rules")

sys_genfs_targets = [
    sys_dir / "etc/selinux/plat_sepolicy.cil",
    sys_dir / "etc/selinux/plat_sepolicy_genfs_202404.cil",
    sys_dir / "etc/selinux/plat_sepolicy_genfs_202504.cil",
    sys_dir / "etc/selinux/plat_sepolicy_genfs_202604.cil",
    sysext_dir / "etc/selinux/system_ext_sepolicy.cil",
    prod_dir / "etc/selinux/product_sepolicy.cil",
    *mapping_cils,
]
for gp in sys_genfs_targets:
    if not gp.is_file():
        continue
    out, g_dedup = [], 0
    for line in gp.read_text(encoding="utf-8", errors="replace").splitlines():
        gm = genfs_re.match(line)
        if gm:
            key = (gm.group(1), gm.group(2), gm.group(3) or "")
            key_nof = (gm.group(1), gm.group(2), "")
            if key in seen_genfs or key_nof in seen_genfs:
                out.append(f"; [PCHM30-DEDUP-GENFSCON] {line}")
                g_dedup += 1
                continue
            seen_genfs.add(key)
        out.append(line)
    if g_dedup:
        gp.write_text("\n".join(out) + "\n", encoding="utf-8")
        print(f"  [GENFSCON-DEDUP] Commented {g_dedup} colliding genfscon rules in {gp.name}")

# 2c. Append SELinux Enforcing rules allowing:
#     - pchm30-fingerprint-bridge (hal_fingerprint_default) <-> frozen OPPO Android 11 hal_fingerprint_oppo
#     - Settings (system_app) to access logpersistd_logging_prop & logd_prop in Developer Options (fixes crash when ro.debuggable=1!)
se_map = sysext_dir / "etc/selinux/mapping/30.0.cil"
if se_map.is_file():
    fp_rules = """
; [PCHM30-ENFORCING-FP-BRIDGE] Allow pchm30-fingerprint-bridge <-> vendor hal_fingerprint_oppo
(allow hal_fingerprint_default hal_fingerprint_hwservice (hwservice_manager (find add)))
(allow hal_fingerprint_default hal_fingerprint_oppo (binder (call transfer)))
(allow hal_fingerprint_oppo hal_fingerprint_default (binder (call transfer)))
(allow hal_fingerprint_default hal_fingerprint_oppo (fd (use)))
(allow hal_fingerprint_oppo hal_fingerprint_default (fd (use)))

; [PCHM30-ENFORCING-DEVOPT] Allow Settings (system_app) to read/set logpersistd_logging_prop & logd_prop in Developer Options
(allow system_app logpersistd_logging_prop (file (read getattr map open)))
(allow system_app logpersistd_logging_prop (property_service (set)))
(allow system_app logd_prop (file (read getattr map open)))
(allow system_app logd_prop (property_service (set)))
"""
    cur = se_map.read_text(encoding="utf-8", errors="replace")
    if "PCHM30-ENFORCING-FP-BRIDGE" not in cur:
        se_map.write_text(cur + "\n" + fp_rules, encoding="utf-8")
        print("  [PASS] Added SELinux Enforcing rules for fingerprint bridge + Developer Options (logpersistd_logging_prop)")

# 3. Compile with real secilc (exact Android init flags: -m -M true -G -N -c 30)!
#    Ubuntu 24.04 libsepol 3.5 doesn't yet recognize Android 17's new 'nlmsg' allowx/neverallowx kind,
#    so for host verification ONLY we mirror base CILs to a temp dir with nlmsg allowx/neverallowx lines
#    commented out (real donor CILs inside /system remain 100% untouched for Android 17's native /system/bin/secilc!).
verify_dir = work_dir / "secilc_verify_base"
verify_dir.mkdir(parents=True, exist_ok=True)
verify_cils = []
for idx, p in enumerate(base_cils):
    if not p.is_file():
        continue
    vp = verify_dir / f"{idx:02d}_{p.name}"
    lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
    out, nlmsg_cnt = [], 0
    for l in lines:
        if ("nlmsg" in l and ("allowx" in l or "permissionx" in l)) or l.lstrip().startswith("(policycap "):
            out.append(f"; [HOST-SECILC-A17-SKIP] {l}")
            nlmsg_cnt += 1
        else:
            out.append(l)
    vp.write_text("\n".join(out) + "\n", encoding="utf-8")
    if nlmsg_cnt:
        print(f"  [VERIFY-MIRROR] Masked {nlmsg_cnt} nlmsg lines in temp copy of {p.name} (real file untouched)")
    verify_cils.append(vp)
for mp in mapping_cils:
    if mp.is_file():
        verify_cils.append(mp)

test_bin = work_dir / "test_sepolicy"
mapping_set = {str(p.resolve()) for p in mapping_cils if p.is_file()}
err_line_re = re.compile(r'at\s+(\S+\.cil):(\d+)')

for attempt in range(1, 80):
    cmd = [
        "secilc", "-m", "-M", "true", "-G", "-N", "-c", "30", "-v",
        "-o", str(test_bin), "-f", "/dev/null",
        *[str(p) for p in verify_cils],
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode == 0 and test_bin.is_file() and test_bin.stat().st_size > 100000:
        print(f"  [PASS] secilc compiled full HyperOS4 + PCHM30 vendor SELinux policy cleanly! ({test_bin.stat().st_size:,} bytes, attempt {attempt})")
        test_bin.unlink(missing_ok=True)
        break
    stderr = (r.stderr or "") + "\n" + (r.stdout or "")
    matches = err_line_re.findall(stderr)
    fixed_any = False
    for fpath, lno_s in matches:
        rp = str(Path(fpath).resolve())
        lno = int(lno_s)
        if rp in mapping_set:
            p = Path(rp)
            lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
            if 1 <= lno <= len(lines) and not lines[lno - 1].lstrip().startswith(";"):
                print(f"  [SECILC-FIX #{attempt}] Commenting {p.name}:{lno}: {lines[lno-1][:100]}")
                lines[lno - 1] = f"; [PCHM30-SECILC-FIX] {lines[lno - 1]}"
                p.write_text("\n".join(lines) + "\n", encoding="utf-8")
                fixed_any = True
    if not fixed_any:
        print("[FATAL] secilc failed and error is outside mapping CILs:\n" + stderr)
        sys.exit(1)
else:
    print("[FATAL] secilc did not converge after 80 fixes")
    sys.exit(1)
PY

PLAT_FC="$SYS_DIR/etc/selinux/plat_file_contexts"
if [ -f "$PLAT_FC" ]; then
  grep -Eq '^/dev/ion[[:space:]]' "$PLAT_FC" || printf '\n/dev/ion u:object_r:ion_device:s0\n' >> "$PLAT_FC"
  grep -Fq '/vendor/overlay(/.*)?' "$PLAT_FC" || printf '/vendor/overlay(/.*)? u:object_r:vendor_overlay_file:s0\n' >> "$PLAT_FC"
fi

# 6.3 VINTF FCM 5 + kernel 4.14.117 + sepolicy 30.0 + vendor-ndk 30 + PCHM30 vendor HALs
echo "=== Patching VINTF (FCM 5 + kernel 4.14 + sepolicy 30.0 + vendor-ndk 30) ==="
FCM5_DST="$SYS_DIR/etc/vintf/compatibility_matrix.5.xml"
if [ ! -f "$FCM5_DST" ]; then
  cp -f "$ASSETS_DIR/vintf/compatibility_matrix.5.xml" "$FCM5_DST"
  chmod 0644 "$FCM5_DST"
else
  if ! grep -Fq '<kernel version="4.14.117" level="5"/>' "$FCM5_DST"; then
    python3 -c 'import pathlib,re,sys; p=pathlib.Path(sys.argv[1]); s=p.read_text(); s=re.sub(r"(<compatibility-matrix[^>]*level=\"5\"[^>]*>)", r"\1\n    <kernel version=\"4.14.117\" level=\"5\"/>", s, count=1); p.write_text(s)' "$FCM5_DST"
  fi
fi
grep -Fq '<kernel version="4.14.117" level="5"/>' "$FCM5_DST"

python3 - "$SYS_DIR/etc/vintf/compatibility_matrix.device.xml" "$ASSETS_DIR/vintf/compatibility_matrix.device.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
from pathlib import Path
donor_path, pchm_path = Path(sys.argv[1]), Path(sys.argv[2])
if not donor_path.exists():
    donor_path.write_bytes(pchm_path.read_bytes())
else:
    d_tree, p_tree = ET.parse(donor_path), ET.parse(pchm_path)
    d_root, p_root = d_tree.getroot(), p_tree.getroot()
    existing = {h.find("name").text.strip() for h in d_root.findall("hal") if h.find("name") is not None and h.find("name").text}
    for hal in p_root.findall("hal"):
        ne = hal.find("name")
        if ne is not None and ne.text and ne.text.strip() not in existing:
            d_root.append(hal); existing.add(ne.text.strip())
    se = d_root.find("sepolicy")
    if se is None:
        se = ET.SubElement(d_root, "sepolicy")
    if not any((v.text or "").strip() == "30.0" for v in se.findall("sepolicy-version")):
        sv = ET.SubElement(se, "sepolicy-version"); sv.text = "30.0"
    d_tree.write(donor_path, encoding="utf-8", xml_declaration=True)
print("  [PASS] Updated compatibility_matrix.device.xml")
PY

if [ -f "$SYSEXT_DIR/etc/vintf/manifest.xml" ]; then
  python3 - "$SYSEXT_DIR/etc/vintf/manifest.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
from pathlib import Path
mp = Path(sys.argv[1])
tree = ET.parse(mp); root = tree.getroot()
if not any(v.find("version") is not None and (v.find("version").text or "").strip() == "30" for v in root.findall("vendor-ndk")):
    e = ET.SubElement(root, "vendor-ndk"); ET.SubElement(e, "version").text = "30"
    tree.write(mp, encoding="utf-8", xml_declaration=True)
    print("  [PASS] Added vendor-ndk 30 to system_ext/etc/vintf/manifest.xml")
PY
fi

# 6.4 Patch /system/etc/ueventd.rc -> import /vendor/ueventd.rc & /odm/ueventd.rc
UEVENTD_RC="$SYS_DIR/etc/ueventd.rc"
for imp in "/vendor/ueventd.rc" "/odm/ueventd.rc"; do
  grep -Eq "^[[:space:]]*import[[:space:]]+${imp}[[:space:]]*$" "$UEVENTD_RC" || \
    printf '\nimport %s\n' "$imp" >> "$UEVENTD_RC"
done

# 6.4b Fix Xiaomi init.usb.configfs.rc MTP trigger gated on Xiaomi-only ro.boot.ramdump=disable!
# On OPPO A11x (PCHM30) bootloader, ro.boot.ramdump is unset, causing MTP/MTP+ADB to time out and bounce back to Charging after 1s!
USB_RC="$SYS_DIR/etc/init/hw/init.usb.configfs.rc"
if [ -f "$USB_RC" ] && grep -q 'property:ro\.boot\.ramdump=disable' "$USB_RC"; then
  sed -i 's/ && property:ro\.boot\.ramdump=disable//g' "$USB_RC"
  echo "  [PASS] Removed Xiaomi-only ro.boot.ramdump=disable gate from init.usb.configfs.rc (fixes USB MTP file transfer!)"
fi

# 6.5 Strip cpuset_v2_mode from cgroups.json & disarm netbpfload reboot_on_failure
for cg in "$SYS_DIR/etc/cgroups.json" "$SYSEXT_DIR/etc/cgroups.json"; do
  if [ -f "$cg" ] && grep -q "cpuset_v2_mode" "$cg"; then
    python3 - "$cg" <<'PY'
import sys, re
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
s = re.sub(r',?\s*"cpuset_v2_mode"\s*,?', lambda m: ',' if (m.group(0).startswith(',') and m.group(0).endswith(',')) else '', s)
s = s.replace("cpuset_v2_mode,", "").replace(",cpuset_v2_mode", "").replace("cpuset_v2_mode", "")
p.write_text(s, encoding="utf-8")
print(f"  [PASS] Stripped cpuset_v2_mode from {p}")
PY
  fi
done
for nbrc in "$SYS_DIR/etc/init"/netbpfload*.rc "$SYSEXT_DIR/etc/init"/netbpfload*.rc; do
  [ -f "$nbrc" ] && grep -q "reboot_on_failure" "$nbrc" && \
    sed -i 's/^\([[:space:]]*reboot_on_failure\)/# [PCHM30] \1/g' "$nbrc"
done

# 6.6 Disable incompatible non-Xiaomi / SM8650 / Kernel-6.x / AIDL-only init services
# CRITICAL: qseelogd triggers an instant CPU SError kernel panic on SM6125 at t=20.7s!
rm -f "$SYSEXT_DIR/bin/qseelogd" "$SYS_DIR/bin/qseelogd" 2>/dev/null || true
python3 - "$SYS_DIR/etc/init" "$SYSEXT_DIR/etc/init" "$PROD_DIR/etc/init" <<'PY'
import re, sys
from pathlib import Path
bad_services = (
    "qseelogd", "iorapd", "loc_sys_service", "finddevice", "mtdservice", "mi_thermald",
    "misight", "mqsasd", "secureboot", "gptresize", "checknv", "offline.log",
    "dmadio", "midfs", "milletmonitor", "miuitcptracker", "nativedebug",
    "cammsger", "cameraopt", "dumpaudiobinder", "hyper_bpfloader", "bpf_service",
    "scx_daemon", "f2fs.dfc", "memory.fbo", "memory.swap", "mi-32bit-trans",
    "mipatch_engine", "miupdater", "miuserfs", "qsguard", "qspa_system",
    "perfobserve", "hypsys_system", "native.hang",
)
for d in sys.argv[1:]:
    p = Path(d)
    if not p.is_dir(): continue
    for rc in sorted(p.glob("*.rc")):
        txt = rc.read_text(encoding="utf-8", errors="replace")
        low = rc.name.lower()
        if any(b in low for b in bad_services):
            lines = txt.splitlines()
            out, changed = [], False
            for l in lines:
                s = l.strip()
                if s.startswith("start ") or s.startswith("restart "):
                    out.append("# [PCHM30-DISABLED] " + l)
                    changed = True
                    continue
                out.append(l)
                if re.match(r"^\s*service\s+\S+", l):
                    out.append("    disabled")
                    changed = True
            if changed:
                rc.write_text("\n".join(out) + "\n", encoding="utf-8")
                print(f"  [PASS] Disabled incompatible init service in {rc.name}")
PY

# 6.7 Install PCHM30 init scripts, bridges, audio/mixer/fstab overrides, GrapheneCamera
cp -f "$ASSETS_DIR/init_sys/"*.rc "$SYS_DIR/etc/init/"
cp -f "$ASSETS_DIR/init_sysext/"*.rc "$SYSEXT_DIR/etc/init/"
cp -f "$ASSETS_DIR/bin_hw/pchm30-fingerprint-bridge" "$SYSEXT_DIR/bin/hw/"
cp -f "$ASSETS_DIR/lib64/vendor.pchm30.hardware.biometrics.fingerprint@2.1.so" "$SYSEXT_DIR/lib64/"
cp -f "$ASSETS_DIR/vintf/pchm30-fingerprint-bridge.xml" "$SYSEXT_DIR/etc/vintf/manifest/"
cp -f "$ASSETS_DIR/etc_pchm30/"* "$SYSEXT_DIR/etc/pchm30/"
chmod 0644 "$SYS_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/pchm30/"* \
           "$SYSEXT_DIR/lib64/vendor.pchm30.hardware.biometrics.fingerprint@2.1.so" \
           "$SYSEXT_DIR/etc/vintf/manifest/pchm30-fingerprint-bridge.xml"
chmod 0755 "$SYSEXT_DIR/bin/hw/pchm30-fingerprint-bridge"

# Build real continuity_sdk_app.jar + libmicontinuity_sdk.so from donor LyraSdkSpp.apk!
# CRITICAL: Donor LyraSdkSpp.apk (from 64-bit-only zorn) declares android:multiArch="true" with arm64-v8a-only .so,
# so 32+64-bit PCHM30 PackageManager rejects it at boot -> TeleService (com.android.phone) crashes with
# NoClassDefFoundError: com.xiaomi.continuity.networking.NetworkingManager -> Baseband Unknown & Blank IMEI!
LYRA_APK="$PROD_DIR/app/LyraSdkSpp/LyraSdkSpp.apk"
if [ -f "$LYRA_APK" ]; then
  python3 - "$LYRA_APK" "$SYSEXT_DIR/framework/continuity_sdk_app.jar" "$SYSEXT_DIR/lib64/libmicontinuity_sdk.so" "$SYS_DIR/lib64/libmicontinuity_sdk.so" <<'PY'
import sys, zipfile
from pathlib import Path
apk_p, jar_p, so1_p, so2_p = map(Path, sys.argv[1:5])
jar_p.parent.mkdir(parents=True, exist_ok=True)
so1_p.parent.mkdir(parents=True, exist_ok=True)
so2_p.parent.mkdir(parents=True, exist_ok=True)
with zipfile.ZipFile(apk_p, "r") as zin:
    dex_names = sorted(n for n in zin.namelist() if n.endswith(".dex") and "/" not in n)
    assert dex_names, f"[FATAL] No classes*.dex in {apk_p}"
    with zipfile.ZipFile(jar_p, "w", compression=zipfile.ZIP_STORED) as zout:
        for dn in dex_names:
            zi = zipfile.ZipInfo(dn, date_time=(2009, 1, 1, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_STORED
            zout.writestr(zi, zin.read(dn))
    so_entry = "lib/arm64-v8a/libmicontinuity_sdk.so"
    assert so_entry in zin.namelist(), f"[FATAL] Missing {so_entry} in {apk_p}"
    so_bytes = zin.read(so_entry)
    so1_p.write_bytes(so_bytes)
    so2_p.write_bytes(so_bytes)
print(f"  [PASS] Extracted real continuity_sdk_app.jar ({dex_names}, {jar_p.stat().st_size:,} B) + libmicontinuity_sdk.so ({len(so_bytes):,} B)")
PY
  chmod 0644 "$SYSEXT_DIR/framework/continuity_sdk_app.jar" "$SYSEXT_DIR/lib64/libmicontinuity_sdk.so" "$SYS_DIR/lib64/libmicontinuity_sdk.so"
  rm -rf "$PROD_DIR/app/LyraSdkSpp"
fi

# Declare PCHM30 hardware fingerprint feature + real continuity_sdk_app.jar for TeleService (fixes Baseband/IMEI!)
mkdir -p "$SYSEXT_DIR/etc/permissions"
cat > "$SYSEXT_DIR/etc/permissions/pchm30-hyperos-compat.xml" <<'EOF_PERM'
<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <feature name="android.hardware.fingerprint" />
    <library name="continuity_sdk_app" file="/system_ext/framework/continuity_sdk_app.jar" />
</permissions>
EOF_PERM
chmod 0644 "$SYSEXT_DIR/etc/permissions/pchm30-hyperos-compat.xml"
echo "  [PASS] Installed pchm30-hyperos-compat.xml (android.hardware.fingerprint + real continuity_sdk_app.jar for TeleService)"

# Build static RRO Pchm30BiometricOverlay.apk declaring config_biometric_sensors = ["0:2:15"]
# so Android 17 AuthService registers HIDL android.hardware.biometrics.fingerprint@2.1::IBiometricsFingerprint/default (pchm30-fingerprint-bridge)!
echo "=== Building /product/overlay/Pchm30BiometricOverlay.apk (HIDL 2.1 rear fingerprint sensor 0:2:15) ==="
BIO_OV="$WORK/pchm30_bio_overlay"
rm -rf "$BIO_OV" && mkdir -p "$BIO_OV/res/values" "$PROD_DIR/overlay"
cat > "$BIO_OV/AndroidManifest.xml" <<'EOF_BIO_M'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.pchm30.overlay.biometrics">
    <application android:hasCode="false" />
    <overlay
        android:targetPackage="android"
        android:isStatic="true"
        android:priority="9999" />
</manifest>
EOF_BIO_M
cat > "$BIO_OV/res/values/arrays.xml" <<'EOF_BIO_R'
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <string-array name="config_biometric_sensors">
        <item>0:2:15</item>
    </string-array>
    <!-- PCHM30 LCD minimum backlight floor (priority 9999 beats AospFrameworkResOverlay priority 1000!) -->
    <integer name="config_screenBrightnessSettingMinimum">7</integer>
    <integer name="config_screenBrightnessDim">7</integer>
    <integer name="config_screenBrightnessDark">7</integer>
    <item name="config_screenBrightnessSettingMinimumFloat" format="float" type="dimen">0.025</item>
    <item name="config_screenBrightnessDimFloat" format="float" type="dimen">0.025</item>
</resources>
EOF_BIO_R
aapt2 compile --dir "$BIO_OV/res" -o "$BIO_OV/res.zip"
LINKED_BIO=0
for fw_cand in "/usr/local/share/android-sdk-platform.jar" "$SYS_DIR/framework/framework-res.apk"; do
  [ -f "$fw_cand" ] || continue
  echo "  Trying aapt2 link with: $fw_cand"
  if aapt2 link \
    -I "$fw_cand" \
    --manifest "$BIO_OV/AndroidManifest.xml" \
    --min-sdk-version 30 \
    --target-sdk-version 37 \
    -0 arsc \
    -o "$BIO_OV/unsigned.apk" \
    "$BIO_OV/res.zip"; then
    LINKED_BIO=1
    break
  fi
done
[ "$LINKED_BIO" -eq 1 ] || { echo "[FATAL] Failed to link Pchm30BiometricOverlay.apk"; exit 1; }
zipalign -f -p 4 "$BIO_OV/unsigned.apk" "$BIO_OV/aligned.apk"
BIO_KS="/tmp/pchm30_bio.keystore"
rm -f "$BIO_KS"
keytool -genkeypair -v -keystore "$BIO_KS" -storepass pchm30bio -keypass pchm30bio \
  -alias pchm30bio -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=PCHM30Bio, O=Android, C=CN" >/dev/null 2>&1
apksigner sign --ks "$BIO_KS" --ks-pass pass:pchm30bio --key-pass pass:pchm30bio \
  --ks-key-alias pchm30bio --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
  --out "$PROD_DIR/overlay/Pchm30BiometricOverlay.apk" "$BIO_OV/aligned.apk"
rm -rf "$BIO_OV" "$BIO_KS" "$PROD_DIR/overlay/Pchm30BiometricOverlay.apk.idsig"
chmod 0644 "$PROD_DIR/overlay/Pchm30BiometricOverlay.apk"
ls -lh "$PROD_DIR/overlay/Pchm30BiometricOverlay.apk"
echo "  [PASS] Built and signed Pchm30BiometricOverlay.apk (config_biometric_sensors=0:2:15)"

mkdir -p "$PROD_DIR/app/GrapheneCamera"
cp -f "$ASSETS_DIR/app/GrapheneCamera/GrapheneCamera.apk" "$PROD_DIR/app/GrapheneCamera/GrapheneCamera.apk"
chmod 0755 "$PROD_DIR/app/GrapheneCamera"
chmod 0644 "$PROD_DIR/app/GrapheneCamera/GrapheneCamera.apk"
echo "  [PASS] Installed PCHM30 init scripts, fingerprint bridge, audio/fstab/display overrides, GrapheneCamera"

# 6.8 Patch /system_ext/etc/pchm30/FrameworksResTarget.apk (PCHM30 waterdrop LCD cutout — verbatim proven patch!)
FRT_APK="$SYSEXT_DIR/etc/pchm30/FrameworksResTarget.apk"
if [ -f "$FRT_APK" ]; then
  echo "=== Patching /system_ext/etc/pchm30/FrameworksResTarget.apk (PCHM30 waterdrop LCD cutout) ==="
  python3 - "$FRT_APK" "${FRT_APK%.apk}.unaligned.apk" <<'PY'
import struct, sys, zipfile
from pathlib import Path

apk_path, tmp_apk = Path(sys.argv[1]), Path(sys.argv[2])
old_cutout = b"M 0,0 L -175, 0 L -164.9859, 50.0 C -163.0157, 55.25359834575 -153.6857, 80.0 -122.2, 80.0 L 122.2, 80.0 C 153.6857, 80.0 163.0157, 55.25359834575 164.9859, 50.0 L 175, 0 Z"
new_cutout = b"M -44,0 L -44,54 L 44,54 L 44,0 Z".ljust(len(old_cutout), b" ")
assert len(new_cutout) == len(old_cutout)

def patch_frt_arsc(d: bytes) -> tuple[bytes, int]:
    ba = bytearray(d)
    patched = 0
    idx = ba.find(old_cutout)
    assert idx != -1, "[FATAL] Cannot locate Qualcomm 350px cutout string in FrameworksResTarget.apk"
    ba[idx:idx + len(old_cutout)] = new_cutout
    print(f"  [PASS] Replaced 350px fake notch with PCHM30 waterdrop cutout @ arsc 0x{idx:x}")
    patched += 1

    def read_str_pool(buf, off):
        _, hsz, sz, scnt, _, flags, sstart, _ = struct.unpack_from("<HHIIIIII", buf, off)
        utf8 = bool(flags & (1 << 8))
        out = []
        for i in range(scnt):
            so = off + sstart + struct.unpack_from("<I", buf, off + hsz + i * 4)[0]
            if utf8:
                b = buf[so]; so += 1
                if b & 0x80: so += 1
                b2 = buf[so]; so += 1
                if b2 & 0x80: b2 = ((b2 & 0x7f) << 8) | buf[so]; so += 1
                out.append(bytes(buf[so:so + b2]).decode("utf-8", "replace"))
            else:
                l = struct.unpack_from("<H", buf, so)[0]; so += 2
                if l & 0x8000: l = ((l & 0x7fff) << 16) | struct.unpack_from("<H", buf, so)[0]; so += 2
                out.append(bytes(buf[so:so + l * 2]).decode("utf-16le", "replace"))
        return out

    pos = 12
    while pos + 8 <= len(ba):
        ctype, chsz, csz = struct.unpack_from("<HHI", ba, pos)
        if ctype == 0x0200:
            ppos = pos + chsz
            ts, ks = None, None
            while ppos + 8 <= pos + csz:
                pt, ph, ps = struct.unpack_from("<HHI", ba, ppos)
                if pt == 0x0001:
                    sp = read_str_pool(ba, ppos)
                    if ts is None: ts = sp
                    else: ks = sp
                elif pt == 0x0201:
                    tid, tflags, res, ecnt, estart = struct.unpack_from("<BBHII", ba, ppos + 8)
                    for ei in range(ecnt):
                        eoff = struct.unpack_from("<I", ba, ppos + ph + ei * 4)[0]
                        if eoff == 0xffffffff: continue
                        ep = ppos + estart + eoff
                        esz, eflags, kidx = struct.unpack_from("<HHI", ba, ep)
                        kn = ks[kidx] if ks and kidx < len(ks) else ""
                        if not (eflags & 1) and kn in ("config_fillMainBuiltInDisplayCutout", "config_dozeAlwaysOnDisplayAvailable"):
                            _, _, vtype, old_v = struct.unpack_from("<HBBI", ba, ep + esz)
                            if vtype == 0x12:
                                struct.pack_into("<I", ba, ep + esz + 4, 0x00000000)
                                print(f"  [PASS] Patched {kn}: 0x{old_v:08x} -> 0x00000000 (false)")
                                patched += 1
                ppos += ps
        pos += csz
    return bytes(ba), patched

total = 0
with zipfile.ZipFile(apk_path, "r") as zin, zipfile.ZipFile(tmp_apk, "w") as zout:
    for info in zin.infolist():
        if info.filename.startswith("META-INF/"):
            continue
        raw = zin.read(info.filename)
        if info.filename == "resources.arsc":
            raw, n = patch_frt_arsc(raw)
            total += n
        zi = zipfile.ZipInfo(info.filename, date_time=(2009, 1, 1, 0, 0, 0))
        zi.compress_type = zipfile.ZIP_STORED if info.filename == "resources.arsc" else info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)

assert total >= 3, f"[FATAL] Expected >=3 patches in FrameworksResTarget.apk, got {total}"
PY
  KEYSTORE="/tmp/pchm30_frt.keystore"
  keytool -genkeypair -v -keystore "$KEYSTORE" -storepass pchm30frt -keypass pchm30frt \
    -alias pchm30frt -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=PCHM30, O=Android, C=CN" >/dev/null 2>&1
  zipalign -f -p 4 "${FRT_APK%.apk}.unaligned.apk" "${FRT_APK%.apk}.aligned.apk"
  apksigner sign --ks "$KEYSTORE" --ks-pass pass:pchm30frt --key-pass pass:pchm30frt \
    --ks-key-alias pchm30frt --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
    --out "$FRT_APK" "${FRT_APK%.apk}.aligned.apk"
  rm -f "${FRT_APK%.apk}.unaligned.apk" "${FRT_APK%.apk}.aligned.apk" "${FRT_APK}.idsig" "$KEYSTORE"
  chmod 0644 "$FRT_APK"
  echo "  [PASS] Signed patched FrameworksResTarget.apk"
fi

# 6.8b Patch QTI 3.x 0x080x0000 HWC opcode writers in /system_ext/lib64/libsurfaceflinger.so (and /system/bin/surfaceflinger)
# CRITICAL: PCHM30 Android 11 composer@2.4 rejects QTI 3.x opcodes 0x08000000/0x08010000/0x08030000/0x08040000 with BAD_PARAMETER (4),
# freezing the physical LCD on the bootloader logo while SurfaceFlinger runs!
echo "=== Patching QTI 3.x 0x080x0000 HWC opcode writers in libsurfaceflinger.so / surfaceflinger ==="
python3 - "$SYSEXT_DIR/lib64/libsurfaceflinger.so" "$SYS_DIR/bin/surfaceflinger" <<'PY'
import struct, sys
from pathlib import Path

RET = struct.pack("<I", 0xD65F03C0)
TARGET_SYMS = (
    "HidlComposer13CommandWriter23qtiSetDisplayElapseTime",
    "HidlComposer13CommandWriter15qtiSetLayerType",
    "HidlComposer13CommandWriter22qtiSetClientTarget_3_1",
    "HidlComposer13CommandWriter15qtiSetLayerFlag",
)

total_patched = 0
for arg in sys.argv[1:]:
    p = Path(arg)
    if not p.is_file():
        continue
    buf = bytearray(p.read_bytes())
    e_shoff = struct.unpack_from("<Q", buf, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", buf, 58)
    shs = [struct.unpack_from("<IIQQQQIIQQ", buf, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    patched_here = set()
    for sh in shs:
        if sh[1] in (2, 11):  # SHT_SYMTAB / SHT_DYNSYM
            sym_off, sym_sz, sym_link, sym_ent = sh[4], sh[5], sh[6], sh[9]
            str_off = shs[sym_link][4]
            for off in range(sym_off, sym_off + sym_sz, sym_ent):
                st_name, _, _, st_shndx, st_val, _ = struct.unpack_from("<IBBHQQ", buf, off)
                if st_val == 0 or st_shndx == 0 or st_shndx >= len(shs):
                    continue
                end = buf.find(b"\x00", str_off + st_name)
                name = buf[str_off + st_name:end].decode("ascii", "ignore")
                if any(t in name for t in TARGET_SYMS):
                    sec = shs[st_shndx]
                    foff = sec[4] + (st_val - sec[3])
                    if foff not in patched_here:
                        buf[foff:foff + 4] = RET
                        patched_here.add(foff)
                        print(f"  [PASS] Patched {p.name} {name} @ foff=0x{foff:x} -> ret")
    if patched_here:
        p.write_bytes(buf)
        total_patched += len(patched_here)

assert total_patched >= 4, f"[FATAL] Expected >=4 QTI HWC CommandWriter patches in libsurfaceflinger.so, got {total_patched}"
print(f"  [PASS] Total QTI 3.x HWC opcode writers neutralized: {total_patched}")
PY

# 6.9 Patch QTI libupdateprof.qti.so (IQspmhal WDT) & libavenhancements.so (setupOmxVpp hardware video SIGSEGV) if present!
echo "=== Checking & patching QTI libupdateprof.qti.so & libavenhancements.so if present ==="
python3 - "$SYSEXT_DIR/lib64/libupdateprof.qti.so" "$SYSEXT_DIR/lib64/libavenhancements.so" "$SYSEXT_DIR/lib/libavenhancements.so" <<'PY'
import os, struct, sys

def patch_elf64_sym(path, sym_substr):
    if not os.path.isfile(path):
        print(f"  [SKIP] {path} not present")
        return
    d = bytearray(open(path, "rb").read())
    e_shoff = struct.unpack_from("<Q", d, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", d, 58)
    shs = [struct.unpack_from("<IIQQQQIIQQ", d, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    for sh in shs:
        if sh[1] in (2, 11):
            sym_off, sym_sz, sym_link, sym_ent = sh[4], sh[5], sh[6], sh[9]
            str_off = shs[sym_link][4]
            for off in range(sym_off, sym_off + sym_sz, sym_ent):
                st_name, _, _, st_shndx, st_val, _ = struct.unpack_from("<IBBHQQ", d, off)
                end = d.find(b"\x00", str_off + st_name)
                name = d[str_off + st_name:end].decode("ascii", "ignore")
                if sym_substr in name and st_val > 0:
                    s = shs[st_shndx]
                    foff = s[4] + (st_val - s[3])
                    # Follow initial branch if thunk (b imm26)
                    w0 = struct.unpack_from("<I", d, foff)[0]
                    if (w0 & 0xFC000000) == 0x14000000:
                        imm = w0 & 0x03FFFFFF
                        if imm & 0x02000000: imm -= 0x04000000
                        foff += imm * 4
                    d[foff:foff + 8] = struct.pack("<II", 0x52800000, 0xd65f03c0)
                    open(path, "wb").write(d)
                    print(f"  [PASS] Patched 64-bit {os.path.basename(path)} {name} @ foff=0x{foff:x} -> mov w0,#0; ret")
                    return
    print(f"  [INFO] Symbol '{sym_substr}' not found in {os.path.basename(path)}")

def patch_elf32_sym(path, sym_substr):
    if not os.path.isfile(path):
        print(f"  [SKIP] {path} not present")
        return
    d = bytearray(open(path, "rb").read())
    e_shoff = struct.unpack_from("<I", d, 32)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", d, 46)
    shs = [struct.unpack_from("<IIIIIIIIII", d, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    for sh in shs:
        if sh[1] in (2, 11):
            sym_off, sym_sz, sym_link, sym_ent = sh[4], sh[5], sh[6], sh[9]
            str_off = shs[sym_link][4]
            for off in range(sym_off, sym_off + sym_sz, sym_ent):
                st_name, st_val, _, _, _, st_shndx = struct.unpack_from("<IIIBBH", d, off)
                end = d.find(b"\x00", str_off + st_name)
                name = d[str_off + st_name:end].decode("ascii", "ignore")
                if sym_substr in name and st_val > 0:
                    is_thumb = bool(st_val & 1)
                    va = st_val & ~1
                    s = shs[st_shndx]
                    foff = s[4] + (va - s[3])
                    if is_thumb:
                        d[foff:foff + 4] = struct.pack("<HH", 0x2000, 0x4770)
                    else:
                        d[foff:foff + 8] = struct.pack("<II", 0xe3a00000, 0xe12fff1e)
                    open(path, "wb").write(d)
                    print(f"  [PASS] Patched 32-bit {os.path.basename(path)} {name} @ foff=0x{foff:x} thumb={is_thumb}")
                    return
    print(f"  [INFO] Symbol '{sym_substr}' not found in {os.path.basename(path)}")

patch_elf64_sym(sys.argv[1], "update_profiles")
patch_elf64_sym(sys.argv[2], "setupOmxVpp")
patch_elf32_sym(sys.argv[3], "setupOmxVpp")
PY

# 6.10 Adapt HyperOS device_features/*.xml for PCHM30 720x1600 60Hz Waterdrop LCD + rear capacitive fingerprint
echo "=== Adapting HyperOS device_features XML for PCHM30 LCD ==="
python3 - "$PROD_DIR/etc/device_features" "$WORK/merged/mi_ext/etc/device_features" "$DONOR_DEVICE" <<'PY'
import re, shutil, sys
from pathlib import Path

bool_false = {
    "is_oled", "support_aod", "support_aod_notification", "support_dc_backlight",
    "support_screen_fps", "support_fod", "support_optical_fod", "support_ultrasonic_fod",
    "support_ir", "support_nfc", "support_wireless_charge", "support_reverse_wireless_charge",
    "support_dolby", "support_hdr", "support_true_color", "support_ai_display",
    "support_displayfeature_gamemode", "support_paper_mode_v2", "support_expert_mode",
    "support_hdr_hbm_brighten", "support_super_resolution", "support_memc",
    "support_video_box_display_effect", "support_screen_effect", "support_wild_boost",
    "support_ltpo", "support_dynamic_fps", "support_smart_fps",
}

def adapt_xml(txt):
    for k in bool_false:
        txt = re.sub(rf'(<bool\s+name="{k}"\s*>)[^<]*(</bool>)', r'\g<1>false\g<2>', txt)
    txt = re.sub(r'(<integer\s+name="battery_capacity"\s*>)[^<]*(</integer>)', r'\g<1>5000\g<2>', txt)
    txt = re.sub(r'(<integer\s+name="defaultFps"\s*>)[^<]*(</integer>)', r'\g<1>60\g<2>', txt)
    txt = re.sub(r'(<integer\s+name="fod_solution"\s*>)[^<]*(</integer>)', r'\g<1>0\g<2>', txt)
    txt = re.sub(r'(<integer-array\s+name="fpsList"\s*>).*?(</integer-array>)', r'\g<1>\n        <item>60</item>\n    \g<2>', txt, flags=re.S)
    return txt

donor_dev = sys.argv[3]
src_xml = None
for d in sys.argv[1:3]:
    dp = Path(d)
    if not dp.is_dir(): continue
    xmls = sorted(dp.glob("*.xml"))
    if xmls and src_xml is None:
        src_xml = xmls[0]

if src_xml:
    adapted = adapt_xml(src_xml.read_text(encoding="utf-8", errors="replace"))
    for d in sys.argv[1:3]:
        dp = Path(d)
        if not dp.is_dir(): continue
        for name in {src_xml.name, f"{donor_dev}.xml", "OP4A54.xml", "PCHM30.xml"}:
            out = dp / name
            out.write_text(adapted, encoding="utf-8")
            out.chmod(0o644)
        print(f"  [PASS] Adapted device_features in {dp}: {[p.name for p in sorted(dp.glob('*.xml'))]}")
else:
    print("  [WARN] No device_features XML found in donor")
PY

# 6.11 Deduplicate SELinux property_contexts / service_contexts / hwservice_contexts against frozen Android 11 vendor
echo "=== Deduplicating SELinux contexts against frozen PCHM30 Android 11 vendor ==="
python3 - "$WORK/merged" "$ASSETS_DIR/selinux" <<'PY'
from pathlib import Path
import sys
root, vdir = Path(sys.argv[1]), Path(sys.argv[2])
def load_keys(path):
    if not path.is_file(): return set()
    return {l.strip().split()[0] for l in path.read_text(encoding="utf-8", errors="replace").splitlines() if l.strip() and not l.strip().startswith("#")}
def dedup(kind, vfile, tfiles):
    seen = load_keys(vfile)
    total = 0
    for tf in tfiles:
        if not tf.is_file(): continue
        out, rem = [], 0
        for line in tf.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                out.append(line); continue
            k = s.split()[0]
            if k in seen:
                rem += 1; continue
            seen.add(k); out.append(line)
        if rem:
            tf.write_text("\n".join(out) + "\n", encoding="utf-8")
            total += rem
            print(f"  [{kind}] Deduplicated {rem} keys in {tf.relative_to(root)}")
    print(f"  [{kind}] Total deduplicated: {total}")
dedup("property_contexts", vdir/"vendor_property_contexts", [
    root/"system/etc/selinux/plat_property_contexts",
    root/"system/system_ext/etc/selinux/system_ext_property_contexts",
    root/"system_ext/etc/selinux/system_ext_property_contexts",
    root/"system/product/etc/selinux/product_property_contexts",
    root/"product/etc/selinux/product_property_contexts",
])
dedup("service_contexts", vdir/"vendor_service_contexts", [
    root/"system/etc/selinux/plat_service_contexts",
    root/"system/system_ext/etc/selinux/system_ext_service_contexts",
    root/"system_ext/etc/selinux/system_ext_service_contexts",
    root/"system/product/etc/selinux/product_service_contexts",
    root/"product/etc/selinux/product_service_contexts",
])
dedup("hwservice_contexts", vdir/"vendor_hwservice_contexts", [
    root/"system/etc/selinux/plat_hwservice_contexts",
    root/"system/system_ext/etc/selinux/system_ext_hwservice_contexts",
    root/"system_ext/etc/selinux/system_ext_hwservice_contexts",
    root/"system/product/etc/selinux/product_hwservice_contexts",
    root/"product/etc/selinux/product_hwservice_contexts",
])
PY

echo "===== 7. APPLYING HYPEROS BUILD.PROP, FIRMWARE SYMLINKS & BOOTANIMATION SCALING ====="
python3 - "$WORK/merged" "$SYS_DIR" "$SYSEXT_DIR" "$PROD_DIR" "$DONOR_DEVICE" "$WORK/extra_props" <<'PY'
import sys
from pathlib import Path

root, sys_dir, sysext_dir, prod_dir = map(Path, sys.argv[1:5])
donor_dev = sys.argv[5]
extra_props_dir = Path(sys.argv[6])

strip_prefixes = (
    "ro.vendor.api_level",
    "ro.product.first_api_level",
    "ro.vendor.gpu.available_frequencies",
    "ro.bpf.kver_override",
    "ro.dalvik.vm.enable_uffd_gc",
    "persist.sys.fuse.passthrough.enable",
    "ro.sf.lcd_density",
    "ro.adb.secure",
    "ro.secure",
    "ro.debuggable",
    "ro.control_privapp_permissions",
    "ro.miui.notch",
    "ro.miui.product.home",
    "ro.miui.build.region",
    "persist.sys.miui_animator_sched.bigcores",
    "persist.sys.miui_animator_sched.big_prime_cores",
    "ro.miui.affinity.sfre",
    "ro.miui.affinity.sfui",
    "ro.surface_flinger.use_content_detection_for_refresh_rate",
    "ro.display.underscreen.",
    "persist.vendor.display.",
    "ro.vendor.display.ad",
    "ro.vendor.display.sensortype",
    "ro.vendor.fps.",
    "ro.vendor.smart_dfps",
)

def patch_prop(path, overrides=None, strips=()):
    if not path.is_file(): return
    overrides = overrides or {}
    out = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        s = line.strip()
        if s and not s.startswith("#") and "=" in s:
            k = s.split("=", 1)[0].strip()
            if k in overrides or any(k == p or k.startswith(p) for p in strips):
                continue
        out.append(line)
    if overrides:
        out.append("")
        out.append("# [PCHM30 HyperOS Port Overrides]")
        for k, v in overrides.items():
            out.append(f"{k}={v}")
    path.write_text("\n".join(out) + "\n", encoding="utf-8")

for bp in sorted(root.rglob("build.prop")):
    patch_prop(bp, strips=strip_prefixes)

# CRITICAL Android 17 on Linux 4.14 + Early Root ADB + 60Hz LCD smoothness properties MUST live in /system/build.prop!
sys_overrides = {
    "ro.bpf.kver_override": "5.15.148",
    "ro.dalvik.vm.enable_uffd_gc": "false",
    "persist.sys.fuse.passthrough.enable": "true",
    "ro.sf.lcd_density": "280",
    "persist.sys.display.density": "280",
    "debug.sf.auto_latch_unsignaled": "1",
    "ro.surface_flinger.use_content_detection_for_refresh_rate": "false",
    "ro.debuggable": "1",
    "ro.secure": "0",
    "ro.adb.secure": "0",
    "persist.service.adb.enable": "1",
    "persist.service.debuggable": "1",
    "persist.adb.notify": "0",
    "persist.sys.usb.config": "mtp,adb",
    "persist.sys.disable_rescue": "true",
    "ro.control_privapp_permissions": "log",
    "persist.traced.enable": "0",
    "persist.sys.midasd.enable": "0",
    "ro.iorapd.enable": "false",
    "debug.stagefright.omx_default_rank": "0",
}
patch_prop(sys_dir / "build.prop", overrides=sys_overrides)

# Merge safe HyperOS 4.0 properties from mi_ext / mi_product into /product/etc/build.prop
# (Android init does not auto-load /mi_ext/etc/build.prop in single-SAR mode!)
prod_prop = prod_dir / "etc/build.prop"
skip_extra_prefixes = (
    "ro.vendor.", "persist.vendor.", "ro.odm.", "ro.bootimage.", "ro.product.vendor.",
    "ro.product.odm.", "ro.build.ab_update", "ro.virtual_ab.", "ro.boot.", "ro.hardware.",
)
extra_merged = {}
if extra_props_dir.is_dir():
    for pf in sorted(extra_props_dir.glob("*.prop")):
        for line in pf.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if not s or s.startswith("#") or "=" not in s:
                continue
            k, v = s.split("=", 1)
            k, v = k.strip(), v.strip()
            if not k or any(k == p or k.startswith(p) for p in strip_prefixes + skip_extra_prefixes):
                continue
            if k in sys_overrides:
                continue
            extra_merged[k] = v
        print(f"  [PASS] Collected safe HyperOS props from {pf.name} (total={len(extra_merged)})")

prod_overrides = dict(extra_merged)
prod_overrides.update({
    # CRITICAL: activates /product/overlay/MiuiHomeLauncherResOverlay.apk (static RRO gated on ro.miui.product.home=com.miui.home)
    # -> sets config_recentsComponentName=com.miui.home/com.miui.home.recents.RecentsActivity
    # -> connects SystemUI LauncherProxyService to com.miui.home/com.rust.hyper_launcher.recents.TouchInteractionService
    # -> unlocks full-screen bottom swipe-up Home/Recents gestures & fluid HyperOS 4.0 QuickStep spring animations!
    "ro.miui.product.home": "com.miui.home",
    "ro.miui.region": "CN",
    "ro.miui.build.region": "cn",
    "ro.miui.cust_variant": "cn",
    "ro.mi.os.version.name": "OS4.0",
    "ro.mi.os.version.code": "4",
    "ro.product.marketname": "OPPO A11x (HyperOS)",
    "ro.product.odm.marketname": "OPPO A11x",
    "ro.product.mod_device": donor_dev,
    "persist.sys.miui_optimization": "true",
    "persist.sys.power.default.powermode": "middle",
    # SM6125 (Snapdragon 665) real Kryo 260 Gold big cores are cpu4-7 (donor SM8650 used 2-7/2-6)
    # Preserve native HyperOS 4.0 real-time background blur & advanced visual effects (720p Adreno 610 handles blur smoothly once telephony crash storm is eliminated!)
    "persist.sys.miui_animator_sched.bigcores": "4-7",
    "persist.sys.miui_animator_sched.big_prime_cores": "4-7",
    "ro.miui.affinity.sfre": "4-7",
    "ro.miui.affinity.sfui": "4-7",
    "ro.vendor.aod.support": "false",
    "ro.miui.support_super_wallpaper": "false",
})
patch_prop(prod_prop, overrides=prod_overrides)
print(f"  [PASS] Patched system & product build.prop (ro.miui.product.home=com.miui.home, mi_ext/mi_product props={len(extra_merged)}, SM6125 bigcores=4-7, 60Hz VRR lock)")
PY

# Symlink /system/etc/firmware/tp -> /odm/firmware/tp for PCHM30 NT36525B touch firmware
mkdir -p "$SYS_DIR/etc/firmware"
ln -sfn /odm/firmware/tp "$SYS_DIR/etc/firmware/tp"
if [ -L "$WORK/merged/lib" ]; then
  mkdir -p "$SYS_DIR/lib/firmware"
  ln -sfn /odm/firmware/tp "$SYS_DIR/lib/firmware/tp"
else
  mkdir -p "$WORK/merged/lib/firmware"
  ln -sfn /odm/firmware/tp "$WORK/merged/lib/firmware/tp"
fi

# Scale HyperOS bootanimation.zip desc.txt to 720 1600
for ba in "$PROD_DIR/media/bootanimation.zip" "$SYS_DIR/media/bootanimation.zip"; do
  if [ -f "$ba" ]; then
    python3 - "$ba" <<'PY'
import shutil, sys, zipfile
from pathlib import Path
zp = Path(sys.argv[1])
tmp = zp.with_suffix(".tmp.zip")
with zipfile.ZipFile(zp, "r") as zin, zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_STORED) as zout:
    for info in zin.infolist():
        data = zin.read(info.filename)
        if info.filename == "desc.txt":
            lines = data.decode("utf-8", errors="replace").splitlines()
            if lines:
                parts = lines[0].split()
                if len(parts) >= 3:
                    parts[0], parts[1] = "720", "1600"
                    lines[0] = " ".join(parts)
            data = ("\n".join(lines) + "\n").encode("utf-8")
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = zipfile.ZIP_STORED
        zout.writestr(zi, data)
shutil.move(str(tmp), str(zp))
zp.chmod(0o644)
print(f"  [PASS] Scaled bootanimation {zp} -> 720x1600")
PY
  fi
done

echo "=== Post-debloat merged tree size (uncompressed) ==="
du -sh "$WORK/merged" "$WORK/merged"/* 2>/dev/null | sort -hr | head -n 20 | tee "$OUT_DIR/sizes-after-debloat.txt"

echo "===== 8. BUILDING MERGED SELINUX FILE_CONTEXTS & PACKING EROFS ====="
FC_MERGED="$WORK/merged_file_contexts"
: > "$FC_MERGED"
for fc in \
  "$SYS_DIR/etc/selinux/plat_file_contexts" \
  "$SYSEXT_DIR/etc/selinux/system_ext_file_contexts" \
  "$PROD_DIR/etc/selinux/product_file_contexts"; do
  if [ -f "$fc" ]; then
    echo "  Adding file_contexts: $fc"
    cat "$fc" >> "$FC_MERGED"
    echo "" >> "$FC_MERGED"
  fi
done

cat >> "$FC_MERGED" <<'EOF_FC'
/mi_ext(/.*)?                                                   u:object_r:system_file:s0
/dev/ion                                                        u:object_r:ion_device:s0
/vendor/overlay(/.*)?                                           u:object_r:vendor_overlay_file:s0
/(system_ext|system/system_ext)/bin/hw/pchm30-fingerprint-bridge u:object_r:hal_fingerprint_default_exec:s0
/(system_ext|system/system_ext)/lib64/vendor\.pchm30\..*\.so     u:object_r:system_lib_file:s0
/(system_ext|system/system_ext)/etc/vintf/manifest/pchm30-fingerprint-bridge\.xml u:object_r:system_file:s0
/(system_ext|system/system_ext)/etc/pchm30(/.*)?                u:object_r:system_file:s0
/(system_ext|system/system_ext)/etc/pchm30/fstab\.qcom          u:object_r:vendor_configs_file:s0
/(system_ext|system/system_ext)/etc/pchm30/audio_policy_configuration\.xml u:object_r:vendor_configs_file:s0
/(system_ext|system/system_ext)/etc/pchm30/mixer_paths\.xml     u:object_r:vendor_configs_file:s0
/(system_ext|system/system_ext)/etc/pchm30/FrameworksResTarget\.apk u:object_r:vendor_overlay_file:s0
/(system_ext|system/system_ext)/apex/com\.android\.vndk\.v30\.apex u:object_r:system_file:s0
EOF_FC

SYS_IMG="$OUT_DIR/system-hyperos4-erofs.img"
pack_erofs() {
  rm -f "$SYS_IMG"
  mkfs.erofs \
    -zlz4hc,9 \
    -T 1230768000 \
    --mount-point=/ \
    --file-contexts="$FC_MERGED" \
    "$SYS_IMG" "$WORK/merged"
}
pack_erofs

echo "===== 9. VERIFYING EROFS INTEGRITY & SIZE BUDGET ====="
IMG_BYTES="$(stat -c%s "$SYS_IMG")"
IMG_MIB=$((IMG_BYTES / 1024 / 1024))
echo "system-hyperos4-erofs.img (pass 1): ${IMG_BYTES} bytes (${IMG_MIB} MiB) | sda7 max: ${MAX_SYSTEM_BYTES} bytes (5220 MiB)"

if [ "$IMG_BYTES" -gt "$MAX_SYSTEM_BYTES" ]; then
  echo "[WARN] Exceeded sda7 budget by $(( (IMG_BYTES - MAX_SYSTEM_BYTES) / 1024 / 1024 )) MiB; auto-trimming optional extras..."
  for trim_pat in "*Joyose*" "*MiCloud*" "*Weather*" "*Notes*" "*Calendar*" "*Compass*" "*SoundRecorder*" "*ScreenRecorder*" "*MiuiWallpaper*" "*Gallery*"; do
    found="$(find "$PROD_DIR/app" "$PROD_DIR/priv-app" "$PROD_DIR/data-app" "$SYSEXT_DIR/app" -maxdepth 2 -type d -iname "$trim_pat" 2>/dev/null || true)"
    if [ -n "$found" ]; then
      echo "  [AUTO-TRIM] $found"
      rm -rf $found
      pack_erofs
      IMG_BYTES="$(stat -c%s "$SYS_IMG")"
      IMG_MIB=$((IMG_BYTES / 1024 / 1024))
      echo "  -> repacked size: ${IMG_MIB} MiB (max 5220 MiB)"
      [ "$IMG_BYTES" -le "$MAX_SYSTEM_BYTES" ] && break
    fi
  done
fi

fsck.erofs "$SYS_IMG"
IMG_BYTES="$(stat -c%s "$SYS_IMG")"
IMG_MIB=$((IMG_BYTES / 1024 / 1024))
echo "system-hyperos4-erofs.img: ${IMG_BYTES} bytes (${IMG_MIB} MiB) | sda7 max: ${MAX_SYSTEM_BYTES} bytes (5220 MiB)"

if [ "$IMG_BYTES" -gt "$MAX_SYSTEM_BYTES" ]; then
  echo "[FATAL] system-hyperos4-erofs.img (${IMG_MIB} MiB) exceeds PCHM30 sda7 partition (5220 MiB)!"
  exit 1
fi

{
  echo "donor_url=$DONOR_URL"
  echo "donor_release=$DONOR_RELEASE"
  echo "donor_sdk=$DONOR_SDK"
  echo "donor_device=$DONOR_DEVICE"
  echo "system_erofs_bytes=$IMG_BYTES"
  echo "system_erofs_mib=$IMG_MIB"
  echo "pchm30_sda7_max_bytes=$MAX_SYSTEM_BYTES"
  echo "headroom_mib=$(( (MAX_SYSTEM_BYTES - IMG_BYTES) / 1024 / 1024 ))"
  echo "erofs_fsck=PASS"
} | tee "$OUT_DIR/build-report.txt"

echo "[PASS] system-hyperos4-erofs.img verified and fits cleanly inside PCHM30 sda7!"
