# The capability gate's refusals, each proven by pulling the ground away: the
# ext4-install host's netboot installer, personalized so the slot check passes, is started
# once with NO target disk at all (the declared disk is absent — the gate must refuse, not
# let disko fail mid-format), and once with a target far too small for the carried closure
# (the gate must refuse on capacity, not let nixos-install hit ENOSPC after the format). Then the encrypted host's installer
# is started UNPERSONALIZED — no pool passphrase ever delivered — and must refuse before
# any wipe: without this gate the create fails only after the disk is already cleared.
# Every run must end in INSTALL-FAILED, and the present disks must come out byte-identical —
# refused means untouched. Each run also proves one ending: the built default powers off; a
# runtime segment's on-failure=reboot reboots; on-failure=return kexecs into the system the
# segment staged, with the refusal on its command line (a kernel that panics straight away
# stands in for that system); an on-failure that names no ending keeps the built default and
# says so. The remaining refusal, a declared disk carrying the running
# system, has its own e2e (install-gate).
{ pkgs, compose, hosts }:

let
  inherit (pkgs) lib;
  e = compose hosts.ext4-install;
  z = compose hosts.zfs-enc;
in
{
  witnesses = [ ];
  check = pkgs.runCommand "e2e-capability-gate"
  {
    nativeBuildInputs = [ pkgs.qemu pkgs.mtools pkgs.dosfstools ];
    requiredSystemFeatures = [ "kvm" ];
  }
  ''
    set -euo pipefail
    prep_tree() {
      mkdir "$1"
      cp "$2"/* "$1"/
      chmod -R +w "$1"
      cmdline="$(sed -n "s/^.*--command-line='\(.*\)'$/\1/p" "$1"/kexec.sh)"
      [ -n "$cmdline" ] || { echo "no command line in $1/kexec.sh" >&2; exit 1; }
    }
    prep_tree tree ${e.image-kexec-install.file}
    cmdline_e="$cmdline"
    prep_tree tree-b ${e.image-kexec-install.file}
    prep_tree tree-d ${e.image-kexec-install.file}
    prep_tree tree-z ${z.image-kexec-install.file}
    cmdline_z="$cmdline"
    ${lib.getExe e.image-personalize-kexec.run} "$PWD/tree"
    ${lib.getExe e.image-personalize-kexec.run} "$PWD/tree-b"

    # The runtime segment a deploy appends: one ending, and for `return` a system to return to.
    mkdir rt-reboot rt-return rt-bogus
    echo reboot > rt-reboot/on-failure
    echo explode > rt-bogus/on-failure
    echo return > rt-return/on-failure
    mkdir rt-return/return
    cp tree-z/kernel rt-return/return/kernel
    echo "not an initramfs" > rt-return/return/initrd
    echo "console=ttyS0 panic=-1" > rt-return/return/cmdline
    sh tree-b/runtime-segment.sh append rt-reboot tree-b/initrd
    sh tree-d/runtime-segment.sh append rt-bogus tree-d/initrd
    sh tree-z/runtime-segment.sh append rt-return tree-z/initrd

    run_installer() {
      local tree="$1" append="$2" log="$3"
      shift 3
      sc=0
      timeout 600 qemu-system-x86_64 -enable-kvm -cpu host -m 3072 -smp "$(( $(nproc) > 1 ? $(nproc) - 1 : 1 ))" \
        -kernel "$tree/kernel" -initrd "$tree/initrd" -append "$append" \
        "$@" \
        -serial file:"$log" -display none -no-reboot || sc=$?
      echo "installer qemu ($log) exited $sc" >&2
    }

    echo "== the declared disk is ABSENT: the gate must refuse =="
    truncate -s 16M result-a.img
    mkfs.fat -n E2EOUT result-a.img > /dev/null
    run_installer tree "$cmdline_e" gate-a.log \
      -drive if=none,id=eout,format=raw,file=result-a.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout
    mcopy -i result-a.img ::/log result-a 2>/dev/null || touch result-a
    echo "=== result:" >&2; cat result-a >&2
    grep -q "INSTALL-FAILED e2e-ext4-install" result-a
    ! grep -q "INSTALL-OK" result-a
    grep -q "declared disk /dev/disk/by-id/virtio-target is absent" result-a
    grep -q "(ending: poweroff)" result-a
    grep -q "reboot: Power down" gate-a.log

    echo "== the declared disk is TOO SMALL for the closure: refuse, touch nothing, reboot =="
    truncate -s 256M tiny.img
    cp tiny.img tiny.orig
    truncate -s 16M result-b.img
    mkfs.fat -n E2EOUT result-b.img > /dev/null
    run_installer tree-b "$cmdline_e" gate-b.log \
      -drive if=none,id=target,format=raw,file=tiny.img \
      -device virtio-blk-pci,drive=target,serial=target \
      -drive if=none,id=eout,format=raw,file=result-b.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout
    mcopy -i result-b.img ::/log result-b 2>/dev/null || touch result-b
    echo "=== result:" >&2; cat result-b >&2
    grep -q "INSTALL-FAILED e2e-ext4-install" result-b
    ! grep -q "INSTALL-OK" result-b
    grep -q "the carried closure needs" result-b
    grep -q "(ending: reboot)" result-b
    grep -q "reboot: Restarting system" gate-b.log
    cmp tiny.img tiny.orig

    echo "== the encrypted host's passphrase was NOT delivered: refuse before any wipe, return =="
    truncate -s 8G target.img
    cp --sparse=always target.img target.orig
    truncate -s 16M result-c.img
    mkfs.fat -n E2EOUT result-c.img > /dev/null
    run_installer tree-z "$cmdline_z" gate-c.log \
      -drive if=none,id=target,format=raw,file=target.img \
      -device virtio-blk-pci,drive=target,serial=target \
      -drive if=none,id=eout,format=raw,file=result-c.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout
    mcopy -i result-c.img ::/log result-c 2>/dev/null || touch result-c
    echo "=== result:" >&2; cat result-c >&2
    grep -q "INSTALL-FAILED e2e-zfs-enc" result-c
    ! grep -q "INSTALL-OK" result-c
    grep -q "(ending: return)" result-c
    refused="$(grep -ao 'nix-builder.install-refused=[A-Za-z0-9+/=]*' gate-c.log | head -n 1)"
    [ -n "$refused" ] || { echo "the returned-to kernel carries no refusal" >&2; exit 1; }
    echo "=== refusal handed back: ''${refused#*=}" >&2
    printf '%s' "''${refused#*=}" | base64 -d | grep -q "never personalized"
    cmp target.img target.orig

    echo "== an on-failure that names no ending: the built default, and a line saying so =="
    truncate -s 16M result-d.img
    mkfs.fat -n E2EOUT result-d.img > /dev/null
    run_installer tree-d "$cmdline_e" gate-d.log \
      -drive if=none,id=eout,format=raw,file=result-d.img \
      -device virtio-blk-pci,drive=eout,serial=e2eout
    mcopy -i result-d.img ::/log result-d 2>/dev/null || touch result-d
    echo "=== result:" >&2; cat result-d >&2
    grep -q "installer: on-failure 'explode' is not an ending; keeping poweroff" result-d
    grep -q "(ending: poweroff)" result-d
    grep -q "reboot: Power down" gate-d.log

    touch "$out"
  ''
  ;
}
