# The installing OS — the BLOCK's, not the caller's. A minimal, serial-consoled system
# whose one job is to run the install action against the caller's values, then leave the
# machine on what it delivered. The installer roots per wrapper: its own ext4 partition
# (raw/qcow2), the netboot face (kexec/ipxe), or the iso face keyed by the medium's label
# (iso). Its hardware support is the HOST's declaration (the machine record) — it boots
# exactly where the host boots, and carries nothing the host did not claim to need.
{ name, kind, payload, pool, storage, encrypted, slotName, slotFiles
, rootMode, isoLabel, slotFace, disks, report, machine, actionInstallFor, completion, handover
, netbootFace, isoFace, storeLabel, installSlot, onFailure, network, authorizedKeys
, installTouched, runtimeSegment, runtimeDir }:

{ pkgs, lib, modulesPath, ... }:
let
  actionInstall = actionInstallFor pkgs;
  reportFn =
    if report == null
    then "report_line() { :; }"
    else ''report_line() { ${lib.escapeShellArg report} "$@"; }'';
  # What the host said its slot carries, by path — the act checks arrival, never content.
  expectedSlotFiles = pkgs.writeText "${name}-slot-files"
    (lib.concatMapStrings (f: "${f}\n") slotFiles);

  # The slot name the action fills on the target, empty for a host with no slot.
  slotNameArg = if slotName == null then "" else slotName;

  # The action takes the same nine arguments either way; an image delivery has no create,
  # mount or toplevel to name, and says so with empty ones.
  actionArgs =
    if kind == "script"
    then [ payload.script payload.toplevel slotNameArg expectedSlotFiles
           storage pool (if encrypted then "true" else "false") ]
    else [ "" "" slotNameArg expectedSlotFiles storage pool "" ];

  # What the delivery needs beyond the arguments, as environment: the action reads a
  # payload's pieces from here so the argument list stays the same for every shape.
  payloadEnv =
    if kind == "image"
    then "payload_image=${lib.escapeShellArg payload.image} "
    else "";

  # Handing over to what was just installed: its kernel rides in the INSTALLER's store,
  # so nothing has to be read back off the target. `-f` is the whole point of the ending —
  # it leaves no chance for firmware to find the install medium a second time.
  handoverScript = lib.optionalString (completion == "kexec") ''
    kexec --load ${handover}/kernel --initrd=${handover}/initrd \
      --command-line="init=${handover}/init $(cat ${handover}/kernel-params)"
    report_line "HANDOVER ${name}"
    kexec -e
  '';

  finish = {
    kexec = handoverScript;
    reboot = "systemctl reboot";
    poweroff = "systemctl poweroff";
  }.${completion};

  # Only the netboot face carries an initramfs a deploy can append to.
  hasRuntime = rootMode == "memory" && isoLabel == null;

  # The ending of a refused or failed install: the built default, or the runtime segment's
  # `on-failure` for this run; `return` only while the system the deploy staged is still the
  # one on the disks, which ends the moment the action marks its first write.
  endingScript = pkgs.writeShellScript "${name}-installer-ending" ''
    set -euo pipefail
    ${reportFn}
    ending=${onFailure}
    if [ -f ${runtimeDir}/on-failure ]; then
      want="$(cat ${runtimeDir}/on-failure)"
      case "$want" in
        poweroff | reboot | stay | return) ending="$want" ;;
        *) report_line "installer: on-failure '$want' is not an ending; keeping $ending" ;;
      esac
    fi
    if [ "$ending" = return ] && [ -e ${installTouched} ]; then
      report_line "installer: a declared disk was already written; nothing to return to, staying"
      ending=stay
    elif [ "$ending" = return ] && [ ! -f ${runtimeDir}/return/kernel ]; then
      report_line "installer: no system was staged to return to; staying"
      ending=stay
    fi
    echo "$ending"
  '';

  # Back into the staged system, with the refusal on its command line: the parameter has a dot,
  # so the kernel keeps it out of init's arguments and the environment, and the deploy reads
  # it back from /proc/cmdline.
  returnScript = pkgs.writeShellScript "${name}-installer-return" ''
    set -euo pipefail
    r=${runtimeDir}/return
    params="$(cat "$r/cmdline")"
    refused="$(printf '%s' "$1" | head -c 600 | base64 -w0)"
    kexec --load "$r/kernel" --initrd="$r/initrd" \
      --command-line="$params nix-builder.install-refused=$refused"
    kexec -e
  '';
in
{
  imports = [
    (modulesPath + "/profiles/minimal.nix")
  ] ++ lib.optional (rootMode == "memory")
    (if isoLabel != null then isoFace { label = isoLabel; } else netbootFace)
    ++ lib.optional (network != null) network;

  system.stateVersion = "26.05";
  boot.loader.grub.enable = false;
  boot.kernelParams = map (c: "console=${c}") machine.consoles;
  boot.kernelPackages = machine.kernelPackages;
  boot.initrd.availableKernelModules = machine.initrdAvailableKernelModules;
  boot.initrd.kernelModules = machine.initrdKernelModules;
  boot.kernelModules = machine.kernelModules ++ [ "vfat" ];
  hardware.firmware = machine.firmware;
  # machine.firmware is the host's aggregated package: symlinks into the packages it joined,
  # compressed already if the host compresses. Compressing it again relinks to files that do not
  # exist and fails the broken-symlink check.
  hardware.firmwareCompression = "none";
  networking.useDHCP = lib.mkIf (network == null) false;
  networking.hostName = "${name}-installer";
  nix.enable = false;
  users.allowNoPasswordLogin = true;

  services.openssh = lib.mkIf (authorizedKeys != [ ]) {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };
  users.users.root.openssh.authorizedKeys.keys = authorizedKeys;

  # The runtime segment, out of the initramfs that switch-root discards. Directories only:
  # the slot hand-over takes the top-level files.
  boot.initrd.systemd.services.installer-runtime = lib.mkIf hasRuntime {
    description = "hand the deploy's runtime segment over to the real root";
    wantedBy = [ "initrd.target" ];
    before = [ "initrd-switch-root.service" ];
    after = [ "sysroot.mount" "sysroot-run.mount" ];
    unitConfig = {
      DefaultDependencies = false;
      RequiresMountsFor = [ "/sysroot/run" ];
      ConditionPathIsDirectory = "/${runtimeSegment}";
    };
    serviceConfig.Type = "oneshot";
    script = ''
      set -eu
      mkdir -m 0700 /sysroot${runtimeDir}
      cp -a /${runtimeSegment}/. /sysroot${runtimeDir}/
    '';
  };

  # A root password for this run only: the segment carries its hash, nothing else has one.
  systemd.services.installer-access = lib.mkIf hasRuntime {
    wantedBy = [ "multi-user.target" ];
    before = [ "getty-pre.target" "sshd.service" ];
    wants = [ "getty-pre.target" ];
    unitConfig.ConditionPathExists = "${runtimeDir}/root.hash";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.shadow pkgs.coreutils ];
    script = ''
      set -euo pipefail
      hash="$(cat ${runtimeDir}/root.hash)"
      printf 'root:%s\n' "$hash" | chpasswd -e
    '';
  };

  # If the install wedges, the machine resets rather than hanging forever on a console-less
  # box — and the timer stays armed ACROSS the final reboot, so the installed system must
  # take the watchdog over within the window or the box resets instead of hanging in a bad
  # boot. The driver arrives with machine.kernelModules (the host's own watchdog
  # declaration); without a device systemd logs and carries on.
  systemd.settings.Manager = {
    RuntimeWatchdogSec = "90s";
    RebootWatchdogSec = "300s";
  };

  # The disk-rooted installer's OWN root is the store partition the image assembled for it,
  # found by the label the image stamps — read from the one source, not restated as a
  # literal that a rename could silently break.
  fileSystems."/" = lib.mkIf (rootMode == "disk") {
    device = "/dev/disk/by-partlabel/${storeLabel}";
    fsType = "ext4";
  };

  # Only a zfs target puts zfs into the installer: the kernel module here, the userland via
  # the action's own inputs. The installer needs a hostId of its own (the installed system
  # sets its own) but declares no pool — nothing auto-imports.
  boot.supportedFilesystems = lib.mkIf (storage == "zfs") [ "zfs" ];
  boot.zfs.forceImportRoot = lib.mkIf (storage == "zfs") false;
  networking.hostId = lib.mkIf (storage == "zfs") "deadbeef";

  # The installer's OWN slot, whichever face delivered it: a partition beside its root
  # (disk wrapper), the iso's slot file, or the initrd-slot hand-over (memory wrapper).
  # Its contents are laid out at ONE published path and nothing here looks at what they
  # are: the host's own storage scripts read what they need from there, and the act
  # carries the same files to the target's slot.
  # No slot service for a host that carries no secrets: nothing is delivered, so nothing
  # lays a slot out and the action fills none on the target.
  systemd.services.slot = lib.mkIf (slotFace != null) {
    wantedBy = [ "multi-user.target" ];
    before = [ "action-install.service" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.util-linux pkgs.coreutils ];
    script = ''
      ${reportFn}
      deliver() {
        cp -a "$1"/. ${installSlot}/
        report_line "installer: slot taken over ($(find ${installSlot} -type f | wc -l) files)"
      }
      mkdir -p ${installSlot} /run/slot-src
      chmod 0700 ${installSlot}
      ${
        if slotFace ? partlabel then ''
          dev=/dev/disk/by-partlabel/${slotFace.partlabel}
          if mount -o ro "$dev" /run/slot-src 2>/dev/null; then
            deliver /run/slot-src
            umount /run/slot-src
          fi
        '' else if slotFace ? path then ''
          file=${slotFace.mount}${slotFace.path}
          if mount -o ro,loop "$file" /run/slot-src 2>/dev/null; then
            deliver /run/slot-src
            umount /run/slot-src
          fi
        '' else ''
          [ -d ${slotFace.dir} ] && deliver ${slotFace.dir}
        ''
      }
    '';
  };

  systemd.services.action-install = {
    wantedBy = [ "multi-user.target" ];
    after = lib.optional (slotFace != null) "slot.service";
    wants = lib.optional (slotFace != null) "slot.service";
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
    };
    path = [ actionInstall pkgs.systemd pkgs.kexec-tools ];
    # A refused or failed install ends visibly: a report line naming the ending, then the
    # ending (onFailure, endingScript), so a reboot or a return cannot masquerade as success. Booting this artifact IS the intent — nothing asks a second time, because an
    # install replaces what is on the declared disks by definition, and anything else would
    # leave a machine that is half of two systems.
    script = ''
      set -euo pipefail
      ${reportFn}
      # Carry the ACTUAL reason onto the witness disk, not only "INSTALL-FAILED": the action's
      # fatal is on the console (journal+console), but an e2e reads the witness, and a flake that
      # only shows on CI has to name the failing step there or it cannot be fixed without a repro.
      fail() {
        ending="$(${endingScript})"
        report_line "INSTALL-FAILED ${name}: ''${reason:-see console} (ending: $ending)"
        case "$ending" in
          poweroff | reboot) systemctl "$ending" ;;
          return)
            ${returnScript} "''${reason:-see console}" \
              || report_line "installer: the return kexec failed; staying"
            ;;
          stay) ;;
        esac
        exit 1
      }
      reason=""
      if ! ${payloadEnv}action-install ${
        lib.escapeShellArgs (actionArgs ++ disks)} 2> >(tee /run/install.err >&2); then
        reason="$(tail -n 2 /run/install.err 2> /dev/null | tr '\n' ' ' || true)"
        fail
      fi
      report_line "INSTALL-OK ${name}"
      ${finish}
    '';
  };
}
