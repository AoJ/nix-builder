# The netboot tree's runtime half, on its own: kexec.sh and runtime-segment.sh as a deploy runs
# them on the machine it kexecs from. `kexec` is a stand-in that records its arguments, so
# nothing is loaded; what is checked is what would be: the initrd it is handed (the tree's own,
# with the runtime segment appended, aligned, unpacking to exactly the staged files and modes)
# and the system `--return` staged (its kernel, its initrd with its secrets appended, its
# command line). Usage errors refuse with 64 and touch nothing.
{ pkgs, tools }:

let
  inherit (pkgs) lib;
  netboot = import ../../blocks/image/parts/netboot.nix {
    inherit pkgs lib;
    inherit (tools) ids storeFileName runtimeSegment;
  };
  tree = netboot {
    name = "fixture";
    kernel = pkgs.writeText "fixture-kernel" "a kernel";
    initrd = pkgs.writeText "fixture-initrd" "an initrd of odd length";
    kernelParams = [ "console=ttyS0" "init=/fixture/init" ];
    storeImg = pkgs.writeText "fixture-store" "a store";
  };
  # A system as kexec.sh --return reads one: kernel, initrd, init, kernel-params, and the
  # appender NixOS installs when the system has initrd secrets.
  system = withSecrets: pkgs.runCommand "fixture-system" { } (''
    mkdir "$out"
    echo "the old kernel" > "$out/kernel"
    echo "the old initrd" > "$out/initrd"
    echo "#!/bin/sh" > "$out/init"
    printf 'console=ttyAMA0 loglevel=4' > "$out/kernel-params"
  '' + lib.optionalString withSecrets ''
    cat > "$out/append-initrd-secrets" <<'SH'
    #!/bin/sh
    echo "the old system's initrd secrets" >> "$1"
    SH
    chmod +x "$out/append-initrd-secrets"
  '');
  withSecrets = system true;
  withoutSecrets = system false;
  kexecStub = pkgs.writeShellScriptBin "kexec" ''
    printf '%s\n' "$*" >> "$KEXEC_LOG"
    if [ "$1" = -l ]; then
      cp "''${3#--initrd=}" "$KEXEC_LOG.initrd"
    fi
  '';
in
pkgs.runCommand "test-runtime-segment"
  { nativeBuildInputs = [ pkgs.cpio pkgs.coreutils pkgs.gnugrep pkgs.findutils kexecStub ]; }
  ''
    set -euo pipefail
    fresh() {
      rm -rf t
      cp -r ${tree} t
      chmod -R u+w t
      export KEXEC_LOG="$PWD/kexec.log"
      rm -f "$KEXEC_LOG" "$KEXEC_LOG.initrd"
    }
    unpack_segment() {
      local base
      base=$(stat -c%s ${tree}/initrd)
      base=$(( base + (4 - base % 4) % 4 ))
      rm -rf seg
      mkdir seg
      tail -c +$(( base + 1 )) "$1" > seg.cpio
      (cd seg && cpio -id --quiet < ../seg.cpio)
    }

    echo "== no runtime directory: the tree's own initrd, untouched =="
    fresh
    sh t/kexec.sh
    cmp t/initrd ${tree}/initrd
    grep -qx -- "-l t/kernel --initrd=t/initrd --command-line=console=ttyS0 init=/fixture/init" kexec.log
    grep -qx -- "-e" kexec.log

    echo "== a runtime directory rides along as one aligned segment at /runtime =="
    fresh
    mkdir -m 0700 t/runtime
    echo stay > t/runtime/on-failure
    echo '$6$salt$hash' > t/runtime/root.hash
    sh t/kexec.sh
    unpack_segment "$KEXEC_LOG.initrd"
    [ "$(cat seg/runtime/on-failure)" = stay ]
    [ "$(cat seg/runtime/root.hash)" = '$6$salt$hash' ]
    [ "$(stat -c %a seg/runtime)" = 700 ]
    [ "$(stat -c %a seg/runtime/on-failure)" = 600 ]
    [ "$(find seg -mindepth 1 | sort | tr '\n' ' ')" = "seg/runtime seg/runtime/on-failure seg/runtime/root.hash " ]
    head -c "$(stat -c%s ${tree}/initrd)" "$KEXEC_LOG.initrd" | cmp - ${tree}/initrd

    echo "== --return stages the system, its initrd secrets appended =="
    fresh
    mkdir -m 0700 t/runtime
    echo return > t/runtime/on-failure
    sh t/kexec.sh --return ${withSecrets}
    unpack_segment "$KEXEC_LOG.initrd"
    cmp seg/runtime/return/kernel ${withSecrets}/kernel
    [ "$(head -n 1 seg/runtime/return/initrd)" = "the old initrd" ]
    [ "$(tail -n 1 seg/runtime/return/initrd)" = "the old system's initrd secrets" ]
    [ "$(cat seg/runtime/return/cmdline)" = "init=${withSecrets}/init console=ttyAMA0 loglevel=4" ]
    [ "$(stat -c %a seg/runtime/return)" = 700 ]
    [ "$(stat -c %a seg/runtime/return/initrd)" = 600 ]

    echo "== --return without an appender: the initrd as the system has it =="
    fresh
    sh t/kexec.sh --return ${withoutSecrets}
    unpack_segment "$KEXEC_LOG.initrd"
    cmp seg/runtime/return/initrd ${withoutSecrets}/initrd

    echo "== refusals: nothing loaded, the tree untouched =="
    fresh
    sc=0; sh t/kexec.sh --return 2>err || sc=$?
    [ "$sc" = 64 ]; grep -q "needs the system" err
    sc=0; sh t/kexec.sh --bogus 2>err || sc=$?
    [ "$sc" = 64 ]; grep -q "usage" err
    sc=0; sh t/kexec.sh --return /nonexistent 2>err || sc=$?
    [ "$sc" != 0 ]; grep -q "not a NixOS system to return to" err
    [ ! -e kexec.log ]
    cmp t/initrd ${tree}/initrd

    touch "$out"
  ''
