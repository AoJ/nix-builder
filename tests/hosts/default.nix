# REAL hosts for the composer: each is an evaluated nixosSystem, and the composer's host
# record is produced by the one explicit extraction. The set spans the dimensions — disk vs
# memory, ext4 vs squashfs vs zfs, secrets delivered vs none — because that is what a
# hand-assembled record cannot prove.
{ pkgs, tools, record }:

let
  fixture = import ../../blocks/personalize/fixture.nix { inherit pkgs; };
  extract = import ../../lib/extract.nix;
  inherit (pkgs) lib;
  diskoModule = (import ../../disko-pin.nix) + "/module.nix";
  targetDevice = "/dev/disk/by-id/virtio-target";
  reportBin = "${record}/bin/e2e-record";
  slotName = "secrets";
  # Where the install action lays its slot out while it runs — published by the builder,
  # read by these hosts' own storage scripts. Blocks never learns which file is which.
  installSlot = (import ../../lib/api.nix).paths.installSlot;
  # The encrypted host's own unlock story, which is layout land: the slot partition it
  # gets on the target is mounted here, and its initrd carries a copy of the passphrase
  # from there — so stage 1 reads a file that exists exactly when it runs.
  slotMount = "/var/lib/slot";
  poolKeyInitrd = "/pool.key";
  # ONE binding each for the zfs hosts' pool and ESP partlabel — the layout, the runtime
  # fileSystems (disk-zfs.nix) and the install overrides all read these, so none can drift.
  zfsPool = "rpool";
  espLabel = "ESP";

  evalHost = system: modules:
    import (pkgs.path + "/nixos/lib/eval-config.nix") {
      inherit system modules;
    };

  syntheticInstall = {
    script = pkgs.writeShellScript "prepare" "sgdisk --zap-all /dev/target";
    pool = "rpool";
    encrypted = false;
    disks = [ "/dev/target" ];
    report = null;
  };

  # The zfs layout template, imported alongside disko's module — the ONE declaration the
  # install (diskoScript) and the runtime image (format-VM) both read. Encryption is data:
  # created reading the install-slot passphrase, then repointed at the initrd path. The
  # E2E-POOL-ENCRYPTION witness rides the pool's postCreateHook, where the create now lives.
  zfsLayout = (import ../../lib/api.nix).diskLayoutZfs {
    device = targetDevice;
    inherit slotName espLabel;
    pool = zfsPool;
  };
  zfsEncLayout = (import ../../lib/api.nix).diskLayoutZfs {
    device = targetDevice;
    inherit slotName slotMount espLabel;
    pool = zfsPool;
    encryption = {
      keyInstall = "${installSlot}/pool.pass";
      keyBoot = poolKeyInitrd;
    };
    poolPostCreate =
      ''${reportBin} "E2E-POOL-ENCRYPTION $(zfs get -H -o value encryption ${zfsPool})"'';
  };

  # The same encrypted pool as a MIRROR over two disks: each carries ESP, slot and pool.
  targetDevice2 = "/dev/disk/by-id/virtio-target2";
  zfsMirrorLayout = (import ../../lib/api.nix).diskLayoutZfs {
    devices = [ targetDevice targetDevice2 ];
    mode = "mirror";
    inherit slotName slotMount espLabel;
    pool = zfsPool;
    encryption = {
      keyInstall = "${installSlot}/pool.pass";
      keyBoot = poolKeyInitrd;
    };
    poolPostCreate =
      ''${reportBin} "E2E-POOL-LAYOUT $(zpool list -H -v -o name ${zfsPool} | awk 'NR==2 { print $1 }')"'';
  };

  noSecrets = {
    delivery = [ ];
    files = [ ];
  };

  # The host's own secrets, as the host sees them: a file name it chose, and bytes it
  # brought. The fixture key is a plain file here because a test has one — a deploy with
  # the material in a variable would say `content.env` instead.
  withSecrets = {
    delivery = [ "embedded" "sidecar" ];
    files = [{
      target = "/sops.age";
      content.file = "${fixture}/host.key";
    }];
  };

  mk = { name, modules, storage, secrets, slotName ? null, install ? syntheticInstall,
         system ? "x86_64-linux", diskoInstall ? false, installOverrides ? { } }:
    let
      runtime = evalHost system ([
        ./modules/base.nix
        (import ./modules/e2e-result.nix { inherit record; })
        (import ./modules/marker.nix { inherit record; sidecarIsoLabel = tools.ids.secretsIsoLabel name; })
        { networking.hostName = name; }
      ] ++ modules);
      # A disko host's install script IS disko's own create script, so the same layout that
      # boots the host also formats it, and the layout's own device list is what the wipe
      # clears. No hand-rolled partitioning. installOverrides carries what the layout cannot
      # say (the pool the action exports, whether the target is encrypted).
      installFinal =
        if diskoInstall then {
          script = runtime.config.system.build.diskoScript;
          pool = "";
          encrypted = false;
          disks = map (d: d.device) (lib.attrValues runtime.config.disko.devices.disk);
          report = reportBin;
        } // installOverrides else install;
      # The real extendModules step: each live variant is the host plus a face module,
      # evaluated by the composer's side of the world — never inside a block. There is one
      # variant per live format; no generic "live" fallback, so a missing one is an eval
      # error, not a silently wrong boot.
      liveNetboot = runtime.extendModules {
        modules = [ (import ../../modules/live-netboot.nix { face = tools.netbootFace; }) ];
      };
      # The format-VM's inputs, extracted like everything else: the disko layout as DATA
      # (only hosts that import the disko module have one), and the hostId the pool is born
      # with. Null for a host with neither.
      layout =
        if (runtime.config.disko.devices.disk or { }) != { }
        then { disko.devices = runtime.config.disko.devices; }
        else null;
      hostId = runtime.config.networking.hostId or null;
    in
    {
      inherit name secrets system slotName layout hostId;
      variants = {
        runtime = extract runtime // { inherit storage; };
        liveNetboot = extract liveNetboot;
        # The iso's runtime face needs the medium's LABEL, which only the composer knows —
        # so this variant is a function the composer applies.
        liveIso = label: extract (runtime.extendModules {
          modules = [ (import ../../modules/live-iso.nix { inherit label; face = tools.isoFace; }) ];
        });
      };
      install = installFinal;
    };
in
{
  ext4 = mk {
    name = "e2e-ext4";
    modules = [ (import ./modules/disk-ext4.nix { storeLabel = tools.diskLabels.store; espLabel = tools.diskLabels.esp; }) ];
    storage = "ext4";
    secrets = withSecrets;
    inherit slotName;
  };

  memory = mk {
    name = "e2e-memory";
    modules = [ (import ../../modules/read-only-store.nix {
      roStore = tools.roStore;
      # No device: the appliance's runtime store IS the image's store partition, found by
      # the label the image stamps — read from the one source, never restated here.
      storeLabel = tools.diskLabels.store;
    }) ];
    storage = "squashfs";
    secrets = noSecrets;
    # No secrets -> no slot, so this appliance names none (slotName defaults to null).
  };

  zfs = mk {
    name = "e2e-zfs";
    # disk-zfs.nix keeps the runtime truth (fileSystems, hostId, zfs boot options); the
    # layout template (enableConfig off) adds the disko data the install and the format-VM
    # read. ONE declaration, three consumers.
    modules = [
      (import ./modules/disk-zfs.nix { pool = zfsPool; inherit espLabel; })
      diskoModule zfsLayout
    ];
    storage = "zfs";
    secrets = withSecrets;
    inherit slotName;
    diskoInstall = true;
    installOverrides = { pool = zfsPool; };
  };

  zfs-enc = mk {
    name = "e2e-zfs-enc";
    # Its own machine identity: the reinstall e2e replaces the zfs host with this one and
    # a shared hostId would understate what a real replacement changes.
    modules = [ (import ./modules/disk-zfs.nix { pool = zfsPool; inherit espLabel; }) diskoModule zfsEncLayout {
      networking.hostId = lib.mkForce "1badb002";
      # THE HOST's unlock story, none of which blocks knows: its slot partition mounts
      # here, and the initrd carries the passphrase from it — the file this host put in
      # its own slot, under a name of its own choosing.
      fileSystems.${slotMount} = {
        device = "/dev/disk/by-partlabel/${slotName}";
        fsType = "vfat";
        options = [ "ro" "umask=0077" ];
      };
      boot.initrd.secrets.${poolKeyInitrd} = "${slotMount}/pool.pass";
    } ];
    storage = "zfs";
    secrets = withSecrets // {
      files = withSecrets.files ++ [{
        target = "/pool.pass";
        content.file = "${fixture}/pool.pass";
      }];
    };
    inherit slotName;
    diskoInstall = true;
    installOverrides = { pool = zfsPool; encrypted = true; };
  };

  # The encrypted host on a mirror. The host keeps its second ESP a copy of the first: the
  # template partitions both, keeping them equal is the host's (as fileSystems are).
  zfs-mirror = mk {
    name = "e2e-zfs-mirror";
    modules = [ (import ./modules/disk-zfs.nix { pool = zfsPool; inherit espLabel; }) diskoModule zfsMirrorLayout ({ pkgs, ... }: {
      networking.hostId = lib.mkForce "5eedf00d";
      fileSystems."/boot".options = [ "nofail" ];
      fileSystems."/boot-1" = {
        device = "/dev/disk/by-partlabel/${espLabel}-1";
        fsType = "vfat";
        options = [ "nofail" ];
      };
      boot.loader.systemd-boot.extraInstallCommands = ''
        set -euo pipefail
        if ${pkgs.util-linux}/bin/mountpoint -q /boot-1; then
          ${pkgs.rsync}/bin/rsync -rt --delete /boot/ /boot-1/
        fi
      '';
      fileSystems.${slotMount} = {
        device = "/dev/disk/by-partlabel/${slotName}";
        fsType = "vfat";
        options = [ "ro" "umask=0077" ];
      };
      boot.initrd.secrets.${poolKeyInitrd} = "${slotMount}/pool.pass";
    }) ];
    storage = "zfs";
    secrets = withSecrets // {
      files = withSecrets.files ++ [{
        target = "/pool.pass";
        content.file = "${fixture}/pool.pass";
      }];
    };
    inherit slotName;
    diskoInstall = true;
    installOverrides = { pool = zfsPool; encrypted = true; };
  };

  # A disk host with NO secrets: it names no slot (slotName defaults to null), the layout
  # template builds no slot partition, and its installer builds no slot service — the
  # slotless install path, booted in e2e-slotless-install. A real disko installer, unlike
  # the withSecrets ext4-install, so the two prove the with-slot and slotless paths apart.
  plain = mk {
    name = "e2e-plain";
    modules = [
      diskoModule
      ((import ../../lib/api.nix).diskLayout { device = targetDevice; })
    ];
    storage = "ext4";
    secrets = noSecrets;
    diskoInstall = true;
  };

  # The arch-split tripwire: a REAL aarch64 configuration, evaluated on this x86 box (pure
  # eval — nothing aarch64 is ever built here). The extraction must find the aa64 bootloader
  # in the TARGET's systemd and every endpoint must force to a .drv; building and booting
  # belongs to a builder with arm capacity.
  arm = mk {
    name = "e2e-arm";
    system = "aarch64-linux";
    modules = [ (import ./modules/disk-ext4.nix { storeLabel = tools.diskLabels.store; espLabel = tools.diskLabels.esp; }) ];
    storage = "ext4";
    secrets = withSecrets;
    inherit slotName;
  };

  # The ext4 INSTALL host: the published layout TEMPLATE owns the disk AND the slot
  # partition, so the install action formats ext4 through disko's own scripts (no zpool
  # anywhere). ONE declaration names the slot: the layout's partition and the host record
  # read the same binding. The e2e boots what the template produced, so the template a
  # consumer imports is the one the suite proves.
  ext4-install =
    let slotName = "secrets";
    in mk {
      name = "e2e-ext4-install";
      modules = [
        diskoModule
        ((import ../../lib/api.nix).diskLayout { device = targetDevice; inherit slotName; })
      ];
      storage = "ext4";
      secrets = withSecrets;
      diskoInstall = true;
      inherit slotName;
    };


  # The IMAGE delivery: the same ext4 host, but declaring no install script at all — so
  # what reaches the target is its own disk image, written as it is. Its disk layout is the
  # image's own (ESP, store, slot), which is why nothing here describes one.
  image-install = mk {
    name = "e2e-image-install";
    modules = [ (import ./modules/disk-ext4.nix { storeLabel = tools.diskLabels.store; espLabel = tools.diskLabels.esp; }) ];
    storage = "ext4";
    secrets = withSecrets;
    inherit slotName;
    install = {
      disks = [ targetDevice ];
      report = reportBin;
      # Hand straight to what was written: a boot medium left in the machine would
      # otherwise be found again by firmware, and the install would start over.
      completion = "kexec";
    };
  };
}
