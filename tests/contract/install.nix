{ pkgs, tools }:

let
  inherit (pkgs) lib;
  install = import ../../blocks/install/default.nix { inherit pkgs tools; };
  image = import ../../blocks/image/default.nix { inherit pkgs tools; };

  # Assembled BY HAND: the extracted values, not a configuration.
  target = pkgs.writeText "target-toplevel" "the system being installed";
  base = {
    name = "fixture";
    system = "x86_64-linux";
    payload = {
      kind = "script";
      toplevel = target;
      storePaths = [ target pkgs.hello ];
      script = pkgs.writeShellScript "prepare" "sgdisk --zap-all /dev/target";
    };
    pool = "rpool";
    storage = "zfs";
    encrypted = false;
    slotName = "secrets";
    slotFiles = [ "/sops.age" ];
    disks = [ "/dev/target" ];
    report = null;
    # Assembled by hand like everything else here: the machine record is DATA, not a
    # configuration the block could read anything further from.
    machine = {
      kernelPackages = pkgs.linuxPackages;
      initrdAvailableKernelModules = [ "virtio_pci" "virtio_blk" ];
      initrdKernelModules = [ ];
      kernelModules = [ ];
      firmware = [ ];
    };
    slotFace = tools.slotFace { format = "raw"; name = "secrets"; };
  };
  handed = install base;
  handedEncrypted = install (base // {
    encrypted = true;
  });
  # Every knob of how an installer ends and who reaches it, set away from its default at once;
  # `handed` is the same installer with all of them left alone.
  fixtureKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureInstallerKeyNotARealOne0000000000 e2e";
  handedOpen = install (base // {
    rootMode = "memory";
    slotFace = tools.slotFace { format = "kexec"; name = "secrets"; };
    onFailure = "stay";
    authorizedKeys = [ fixtureKey ];
    network = { networking.useDHCP = true; };
    machine = base.machine // { consoles = [ "tty0" "ttyAMA0,115200" ]; };
  });

  # An installer for another architecture than the runner's, assembled on the runner: what
  # runs inside it must be built for it. Only its derivations are looked at, so nothing for
  # that architecture is ever built here.
  pkgsArm = import pkgs.path { system = "aarch64-linux"; };
  handedArm = install (base // {
    system = "aarch64-linux";
    rootMode = "memory";
    slotFace = tools.slotFace { format = "kexec"; name = "secrets"; };
    machine = base.machine // { kernelPackages = pkgsArm.linuxPackages; };
  });

  refused = args: !(builtins.tryEval (install (base // args)).system.toplevel.drvPath).success;

  # The other delivery: a finished disk, written as it is. What it holds is not this
  # block's business, so the fixture is a file — that is the whole contract.
  fixtureImage = pkgs.runCommand "fixture-payload.img.zst"
    { nativeBuildInputs = [ pkgs.zstd ]; }
    "echo 'a disk, as far as this block is concerned' | zstd -3 -o $out";
  imageBase = base // {
    storage = "ext4";
    pool = "";
    payload = { kind = "image"; image = fixtureImage; toplevel = target; };
  };
  handedImage = install imageBase;
  refusedImage = args:
    !(builtins.tryEval (install (imageBase // args)).system.toplevel.drvPath).success;

  # The pipe: image(install(host)) — the format does not know it is packing an installer.
  packed = image ({
    name = "fixture-install";
    format = "raw";
    system = "x86_64-linux";
    storeShape = "ext4";
    storePlacement = "partition";
  } // handed.system);
in

assert lib.assertMsg (builtins.elem target handed.system.storePaths)
  "the installer must CARRY the system it installs — offline is the point";
assert lib.assertMsg
  ((install (base // {
    rootMode = "memory";
    slotFace = tools.slotFace { format = "kexec"; name = "secrets"; };
  })).system.rootMode == "memory")
  "the memory-rooted installer exists and declares itself";
assert lib.assertMsg (refused { disks = [ ]; })
  "an install with no disks to wipe must be refused, not left to format blind";
assert lib.assertMsg (refused { storage = "squashfs"; })
  "storage outside the installable set must be refused at eval";
assert lib.assertMsg (refused { rootMode = "self-hosting"; })
  "an unknown root mode must be refused at eval";
assert lib.assertMsg (refused { storage = "ext4"; encrypted = true; })
  "L3: encryption outside the zfs layout must be refused at eval";
assert lib.assertMsg (refused { slotName = "Bad Name"; })
  "a slot name outside the naming rule must be refused at eval";
assert lib.assertMsg (refused { onFailure = "explode"; })
  "an ending outside poweroff/reboot/stay/return must be refused at eval";

assert lib.assertMsg (builtins.elem fixtureImage handedImage.system.storePaths)
  "an image delivery must CARRY the image it writes";
assert lib.assertMsg (!(builtins.elem pkgs.hello handedImage.system.storePaths))
  "and nothing else: an image is written as it is, so no closure rides along";
assert lib.assertMsg
  (refusedImage { payload = { kind = "image"; }; })
  "an image payload with no image must be refused at eval";
assert lib.assertMsg
  (refusedImage { storage = "zfs"; pool = "rpool"; encrypted = true; })
  "an image cannot be encrypted by this block — nothing here creates the pool (L3)";
assert lib.assertMsg
  (refusedImage { completion = "kexec"; payload = { kind = "image"; image = fixtureImage; }; })
  "kexec needs to know the kernel it hands over to; an image alone does not say";
assert lib.assertMsg
  ((install (imageBase // { completion = "kexec"; })).system.toplevel != null)
  "with the toplevel named, the hand-over is complete";

pkgs.runCommand "test-install"
  { nativeBuildInputs = [ pkgs.gptfdisk pkgs.e2fsprogs pkgs.jq pkgs.coreutils pkgs.gnugrep ]; }
  ''
    set -euo pipefail

    echo "== the installer is a real OS whose service runs the ONE install action =="
    unit=${handed.system.toplevel}/etc/systemd/system/action-install.service
    [ -e "$unit" ]
    starter="$(grep -oP 'ExecStart=\K\S+' "$unit")"
    grep -q 'action-install' "$starter"
    grep -q 'prepare' "$starter"
    grep -q 'rpool' "$starter"
    grep -q secrets "$starter"
    grep -q ${target} "$starter"
    grep -q '/dev/target' "$starter"
    grep -q 'INSTALL-OK fixture' "$starter"

    echo "== the encryption declaration reaches the action =="
    unit_enc=${handedEncrypted.system.toplevel}/etc/systemd/system/action-install.service
    starter_enc="$(grep -oP 'ExecStart=\K\S+' "$unit_enc")"
    grep -qw true "$starter_enc"
    grep -qw false "$starter"

    echo "== the installer's own slot is taken over for the action =="
    [ -e ${handed.system.toplevel}/etc/systemd/system/slot.service ]

    echo "== left alone: it powers off, prints on ttyS0, has no network, no sshd, no root password =="
    ending_of() {
      local unit starter
      unit="$1/etc/systemd/system/action-install.service"
      starter="$(grep -oP 'ExecStart=\K\S+' "$unit")"
      grep -oP '/nix/store/\S+-installer-ending' "$starter" | head -n 1
    }
    plain=${handed.system.toplevel}
    open=${handedOpen.system.toplevel}
    grep -qx 'ending=poweroff' "$(ending_of "$plain")"
    grep -qw 'console=ttyS0' "$plain/kernel-params"
    [ ! -e "$plain/etc/systemd/system/sshd.service" ]
    [ ! -e "$plain/etc/systemd/system/dhcpcd.service" ]
    [ ! -e "$plain/etc/systemd/system/installer-access.service" ]

    echo "== each knob set: its ending, its consoles in order, DHCP, sshd on its keys alone =="
    grep -qx 'ending=stay' "$(ending_of "$open")"
    grep -q 'console=tty0 console=ttyAMA0,115200' "$open/kernel-params"
    ! grep -qw 'console=ttyS0' "$open/kernel-params"
    [ -e "$open/etc/systemd/system/dhcpcd.service" ]
    [ -e "$open/etc/systemd/system/sshd.service" ]
    grep -qxF '${fixtureKey}' "$open/etc/ssh/authorized_keys.d/root"
    sshd_config="$open/etc/ssh/sshd_config"
    grep -qx 'PasswordAuthentication no' "$sshd_config"
    grep -qx 'KbdInteractiveAuthentication no' "$sshd_config"
    grep -qx 'PermitRootLogin prohibit-password' "$sshd_config"
    echo "== the run's root password is set from the runtime segment, before any login =="
    access="$open/etc/systemd/system/installer-access.service"
    grep -q 'ConditionPathExists=${tools.runtimeDir}/root.hash' "$access"
    grep -q 'Before=.*getty-pre.target' "$access"
    grep -q 'Before=.*sshd.service' "$access"

    echo "== an aarch64 installer assembled here runs aarch64 tools, not this runner's =="
    # The installer's derivation closure (its .drv files, not its outputs) is in this sandbox.
    : ${builtins.unsafeDiscardOutputDependency handedArm.system.toplevel.drvPath}
    arch_of() {
      grep -oE '"(x86_64|aarch64)-linux"' "$1" | head -n 1
    }
    for tool in action-install action-wipe unit-script-register-nix-paths-start; do
      mapfile -t drvs < <(find /nix/store -maxdepth 1 -name "*-$tool.drv")
      [ "''${#drvs[@]}" -ge 1 ] || { echo "no $tool in the aarch64 installer" >&2; exit 1; }
      for drv in "''${drvs[@]}"; do
        got="$(arch_of "$drv")"
        [ "$got" = '"aarch64-linux"' ] || { echo "$drv is built for $got" >&2; exit 1; }
      done
    done

    echo "== packed as an ordinary image, the artifact carries the carried closure =="
    root_off="$(jq -r '.[] | select(.label=="nixos") | .startByte' ${packed.layout})"
    root_len="$(jq -r '.[] | select(.label=="nixos") | .sizeByte' ${packed.layout})"
    dd if=${packed.file} of=root.img bs=1M \
       skip=$(( root_off / 1048576 )) count=$(( (root_len + 1048575) / 1048576 )) status=none
    debugfs -R "ls /nix/store" root.img | tr ' ' '\n' | grep "$(basename ${target})" > /dev/null
    debugfs -R "ls /nix/store" root.img | tr ' ' '\n' | grep hello > /dev/null

    touch $out
  ''
