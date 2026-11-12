# An install onto a disk another system left behind, the way a cloud machine hands it over
# (gaia: Oracle Linux on OCI aarch64). Two claims, each with its own phase:
#   - a disk that appears only after the install action has started (a driver udev loads as a
#     module) is waited for, not refused as absent;
#   - a disk carrying an lvm volume group, which the installer's udev activates at boot, is
#     still cleared and installed: the wipe releases the active logical volumes first.
# The installed host then boots off that disk.
{ pkgs, compose, hosts }:

let
  inherit (pkgs) lib;
  a = compose hosts.zfs;

  # Oracle Linux's shape: an ESP, /boot, and the rest one lvm physical volume holding the
  # `ocivolume` group. Its logical volumes are left inactive here; the installer's udev
  # activates them, as it did on gaia.
  ocivolumeDisk = pkgs.vmTools.runInLinuxVM (pkgs.runCommand "ocivolume-disk"
    {
      nativeBuildInputs = [ pkgs.gptfdisk pkgs.lvm2 pkgs.dosfstools pkgs.e2fsprogs pkgs.util-linux ];
      preVM = ''
        mkdir -p "$out"
        diskImage="$out/disk.img"
        ${pkgs.qemu}/bin/qemu-img create -f raw "$diskImage" 8G
      '';
    }
    ''
      set -euo pipefail
      sgdisk -n 1:0:+100M -t 1:ef00 -n 2:0:+512M -t 2:8300 -n 3:0:0 -t 3:8e00 /dev/vda
      blockdev --rereadpt /dev/vda
      mkfs.vfat /dev/vda1
      mkfs.ext4 -q /dev/vda2
      lvm_cfg='activation { udev_sync = 0 udev_rules = 0 } global { use_lvmetad = 0 }'
      pvcreate --config "$lvm_cfg" /dev/vda3
      vgcreate --config "$lvm_cfg" ocivolume /dev/vda3
      lvcreate --config "$lvm_cfg" --activate n --zero n -L 1G -n root ocivolume
      lvcreate --config "$lvm_cfg" --activate n --zero n -l 100%FREE -n oled ocivolume
    '');
in
{
  witnesses = [ ];
  check = pkgs.runCommand "e2e-foreign-disk"
  {
    nativeBuildInputs = [ pkgs.qemu pkgs.mtools pkgs.dosfstools pkgs.socat pkgs.gnugrep ];
    requiredSystemFeatures = [ "kvm" ];
  }
  ''
    set -euo pipefail
    rm -rf tree
    mkdir tree
    cp ${a.image-kexec-install.file}/* tree/
    chmod -R +w tree
    ${lib.getExe a.image-personalize-kexec.run} "$PWD/tree"
    cmdline="$(sed -n "s/^.*--command-line='\(.*\)'$/\1/p" tree/kexec.sh)"
    [ -n "$cmdline" ]

    cpus="$(( $(nproc) > 1 ? $(nproc) - 1 : 1 ))"
    result() {
      truncate -s 16M "result-$1.img"
      mkfs.fat -n E2EOUT "result-$1.img" > /dev/null
    }
    read_result() {
      mcopy -i "result-$1.img" ::/log "result-$1" 2>/dev/null || touch "result-$1"
      echo "=== $1:" >&2
      cat "result-$1" >&2
    }
    # 1200 x 0.5s = 10 min for the installer to reach its install action.
    wait_console() {
      local text="$1" log="$2" tries=1200
      until grep -qF "$text" "$log" 2>/dev/null; do
        tries=$((tries - 1))
        [ "$tries" -gt 0 ] || { echo "'$text' never reached $log" >&2; return 1; }
        sleep 0.5
      done
    }

    echo "== phase A: the target disk arrives after the install action started =="
    truncate -s 8G target.img
    result late
    timeout 3000 qemu-system-x86_64 -enable-kvm -cpu host -m 3072 -smp "$cpus" \
      -kernel tree/kernel -initrd tree/initrd -append "$cmdline" \
      -drive if=none,id=eout,format=raw,file=result-late.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout \
      -monitor unix:monitor.sock,server,nowait \
      -serial file:install-late.log -display none -no-reboot &
    qemu_pid=$!
    wait_console "action-install starting" install-late.log
    printf '%s\n' \
      'drive_add 0 if=none,id=target,format=raw,file=target.img' \
      'device_add virtio-blk-pci,drive=target,serial=target' |
      socat - UNIX-CONNECT:monitor.sock > /dev/null
    sc=0
    wait "$qemu_pid" || sc=$?
    echo "qemu (install-late.log) exited $sc" >&2
    read_result late
    grep -q "INSTALL-OK e2e-zfs" result-late

    echo "== phase B: the target disk carries an active lvm volume group =="
    cp --sparse=always ${ocivolumeDisk}/disk.img target.img
    chmod u+w target.img
    result lvm
    sc=0
    timeout 3000 qemu-system-x86_64 -enable-kvm -cpu host -m 3072 -smp "$cpus" \
      -kernel tree/kernel -initrd tree/initrd -append "$cmdline" \
      -drive if=none,id=target,format=raw,file=target.img \
      -device virtio-blk-pci,drive=target,serial=target \
      -drive if=none,id=eout,format=raw,file=result-lvm.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout \
      -serial file:install-lvm.log -display none -no-reboot || sc=$?
    echo "qemu (install-lvm.log) exited $sc" >&2
    read_result lvm
    grep -q "autoactivation event ocivolume" install-lvm.log
    grep -q "INSTALL-OK e2e-zfs" result-lvm

    echo "== the installed host boots off the disk =="
    install -m 0644 ${pkgs.OVMF.fd}/FV/OVMF_VARS.fd vars.fd
    result boot
    sc=0
    timeout 600 qemu-system-x86_64 -enable-kvm -cpu host -m 1024 -smp "$cpus" \
      -drive if=pflash,format=raw,readonly=on,file=${pkgs.OVMF.fd}/FV/OVMF_CODE.fd \
      -drive if=pflash,format=raw,file=vars.fd \
      -drive if=none,id=target,format=raw,file=target.img \
      -device virtio-blk-pci,drive=target,serial=target \
      -drive if=none,id=eout,format=raw,file=result-boot.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout \
      -serial file:boot.log -display none -no-reboot || sc=$?
    echo "qemu (boot.log) exited $sc" >&2
    read_result boot
    grep -q "E2E-BOOT-OK e2e-zfs" result-boot

    touch "$out"
  ''
  ;
}
