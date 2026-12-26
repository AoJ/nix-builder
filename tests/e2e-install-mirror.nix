# The encrypted pool as a MIRROR over two disks: the install partitions both, creates the
# pool as a mirror and places the slot on each disk. Then the installed system boots
# unattended from the SECOND disk alone — its ESP carries the loader, its slot the files,
# its half of the pool the system.
{ pkgs, compose, hosts }:

let
  inherit (pkgs) lib;
  e = compose hosts.zfs-mirror;
  ovmf = pkgs.OVMF.fd;
in
{
  witnesses = [ "zfs-mirror.image-kexec-install" "zfs-mirror.image-personalize-kexec" ];
  check = pkgs.runCommand "e2e-install-mirror"
  {
    nativeBuildInputs = [ pkgs.qemu pkgs.mtools pkgs.dosfstools pkgs.util-linux pkgs.jq ];
    requiredSystemFeatures = [ "kvm" ];
  }
  ''
    set -euo pipefail
    mkdir tree
    cp ${e.image-kexec-install.file}/* tree/
    chmod -R +w tree
    ${lib.getExe e.image-personalize-kexec.run} "$PWD/tree"

    cmdline="$(sed -n "s/^.*--command-line='\(.*\)'$/\1/p" tree/kexec.sh)"
    [ -n "$cmdline" ] || { echo "no command line in kexec.sh" >&2; exit 1; }
    truncate -s 8G target.img
    truncate -s 8G target2.img
    truncate -s 16M result.img; mkfs.fat -n E2EOUT result.img > /dev/null

    sc=0
    timeout 3000 qemu-system-x86_64 -enable-kvm -cpu host -m 3072 \
      -smp "$(( $(nproc) > 1 ? $(nproc) - 1 : 1 ))" \
      -kernel tree/kernel -initrd tree/initrd -append "$cmdline" \
      -drive if=none,id=target,format=raw,file=target.img \
      -device virtio-blk-pci,drive=target,serial=target \
      -drive if=none,id=target2,format=raw,file=target2.img \
      -device virtio-blk-pci,drive=target2,serial=target2 \
      -drive if=none,id=eout,format=raw,file=result.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout \
      -serial file:install.log -display none -no-reboot || sc=$?
    echo "install qemu exited $sc" >&2
    mcopy -i result.img ::/log result 2>/dev/null || touch result
    echo "=== result:" >&2; cat result >&2

    grep -q "E2E-POOL-LAYOUT mirror-0" result
    grep -q "INSTALL-OK e2e-zfs-mirror" result || {
      echo "=== installer console:" >&2; tail -n 60 install.log >&2; exit 1
    }

    echo "== both disks carry an ESP with the loader and a slot with the files =="
    part_offset() {
      local img=$1 name=$2 start
      start=$(sfdisk -J "$img" | jq -r --arg n "$name" \
        '.partitiontable.partitions[] | select(.name == $n) | .start')
      [ -n "$start" ] || { echo "$img has no partition $name" >&2; return 1; }
      echo $((start * 512))
    }
    for pair in "target.img ESP" "target2.img ESP-1"; do
      set -- $pair
      off=$(part_offset "$1" "$2")
      mdir -i "$1@@$off" ::/EFI/BOOT/BOOTX64.EFI > /dev/null
      mdir -i "$1@@$off" ::/loader/entries > /dev/null
      off=$(part_offset "$1" secrets)
      mdir -i "$1@@$off" ::/pool.pass > /dev/null
    done

    echo "== the second disk alone boots unattended =="
    truncate -s 16M result-boot.img; mkfs.fat -n E2EOUT result-boot.img > /dev/null
    install -m 0644 ${ovmf}/FV/OVMF_VARS.fd vars.fd
    sc=0
    timeout 600 qemu-system-x86_64 -enable-kvm -cpu host -m 1024 \
      -smp "$(( $(nproc) > 1 ? $(nproc) - 1 : 1 ))" \
      -drive if=pflash,format=raw,readonly=on,file=${ovmf}/FV/OVMF_CODE.fd \
      -drive if=pflash,format=raw,file=vars.fd \
      -drive if=none,id=target2,format=raw,file=target2.img \
      -device virtio-blk-pci,drive=target2,serial=target2 \
      -drive if=none,id=eout,format=raw,file=result-boot.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout \
      -serial file:boot.log -display none -no-reboot || sc=$?
    echo "boot qemu exited $sc" >&2
    mcopy -i result-boot.img ::/log result-boot 2>/dev/null || touch result-boot
    echo "=== result-boot:" >&2; cat result-boot >&2
    grep -q "E2E-BOOT-OK e2e-zfs-mirror" result-boot || {
      echo "=== boot console:" >&2; tail -n 80 boot.log >&2; exit 1
    }

    touch "$out"
  ''
  ;
}
