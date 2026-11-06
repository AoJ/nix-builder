# kexec and ipxe are ONE payload with two loader descriptors: the tree carries both, and the
# format only decides which one a consumer starts from. The store rides the initrd as a
# squashfs (DECIDED: compressed, lazily read) wrapped in an appended cpio segment at the
# nixpkgs name /nix-store.squashfs — the netboot face mounts it from there. A declared slot
# is RESERVED as a marker segment, so personalize can refuse a tree whose image never
# declared one.
{ pkgs, lib, ids, storeFileName, runtimeSegment }:

{ name, kernel, initrd, kernelParams, storeImg, slotName ? null }:

let
  params = lib.concatStringsSep " " kernelParams;

  segment = label: stage: pkgs.runCommand label
    { nativeBuildInputs = [ pkgs.cpio pkgs.coreutils pkgs.findutils ]; }
    ''
      set -euo pipefail
      staged="$(mktemp -d)"
      ${stage}
      find "$staged" -exec touch -h -d @1 {} +
      (
        set -euo pipefail
        cd "$staged"
        find . -mindepth 1 | sort | cpio -o -H newc -R +0:+0 --reproducible --quiet
      ) > "$out"
    '';

  storeSeg = segment "store-segment.cpio" ''
    cp ${storeImg} "$staged/${storeFileName}"
  '';

  slotSeg = segment "slot-segment.cpio" ''
    touch "$staged/.slot-${slotName}"
  '';
in
pkgs.runCommand "${name}-netboot" { nativeBuildInputs = [ pkgs.coreutils ]; }
  ''
    set -euo pipefail
    mkdir "$out"
    cp ${kernel} "$out/kernel"

    # Every appended cpio segment must start 4-byte ALIGNED or the kernel's initramfs
    # parser reads a misaligned magic and stops — measured: a base initrd of length ≡1
    # (mod 4) silently dropped the segment after the store. Zero padding between archives
    # is what the format is specified to skip.
    append_aligned() {
      sz="$(stat -c%s "$out/initrd")"
      pad=$(( (4 - sz % 4) % 4 ))
      if [ "$pad" != 0 ]; then
        head -c "$pad" /dev/zero >> "$out/initrd"
      fi
      cat "$1" >> "$out/initrd"
    }
    cat ${initrd} > "$out/initrd"
    append_aligned ${storeSeg}
    ${lib.optionalString (slotName != null) "append_aligned ${slotSeg}"}

    # kexec.sh [--return SYSTEM]: a `runtime/` directory beside it rides along as one more
    # initrd segment (runtime-segment.sh), and --return first stages SYSTEM into it as the
    # system an installer goes back to when it refuses.
    cp ${./runtime-segment.sh} "$out/runtime-segment.sh"
    cat > "$out/kexec.sh" <<SH
    #!/bin/sh
    set -eu
    here="\$(dirname "\$0")"
    if [ "\''${1:-}" = --return ]; then
      [ "\$#" -eq 2 ] || { echo "kexec.sh: --return needs the system to return to" >&2; exit 64; }
      sh "\$here/runtime-segment.sh" stage-return "\$here/${runtimeSegment}" "\$2"
    elif [ "\$#" -ne 0 ]; then
      echo "usage: kexec.sh [--return SYSTEM]" >&2
      exit 64
    fi
    if [ -d "\$here/${runtimeSegment}" ]; then
      sh "\$here/runtime-segment.sh" append "\$here/${runtimeSegment}" "\$here/initrd"
    fi
    kexec -l "\$here/kernel" --initrd="\$here/initrd" --command-line=${lib.escapeShellArg params}
    kexec -e
    SH
    chmod +x "$out/kexec.sh" "$out/runtime-segment.sh"

    cat > "$out/boot.ipxe" <<IPXE
    #!ipxe
    kernel kernel ${params}
    initrd initrd
    boot
    IPXE
  ''
