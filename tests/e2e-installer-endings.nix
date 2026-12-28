# How an installer ends and who reaches it, where e2e-capability-gate cannot look: a machine
# that STAYS, a console that must take a password, an sshd, and a real running system that
# kexecs into an installer and must be returned to. Driven by the NixOS test driver for its
# interactive console. Every installer is the ext4-install host's netboot installer, with its
# report lines written onto the serial console:
#   - stay: a refused install (the slot was never personalized) keeps the installer up. Root
#     logs in on the console with the runtime segment's password; sshd, on the network the
#     caller's module gave it, takes the key in authorizedKeys, refuses another key, and
#     refuses the password;
#   - return with nothing staged stays, and says why;
#   - return after the first write stays, and says why: a create that fails after the wipe
#     leaves no system to go back to, and the staged one is not kexec'd;
#   - kexec.sh --return from a running NixOS: the installer refuses, the machine comes back
#     on the same system on a new boot, with the refusal on its command line and its initrd
#     secrets in its initrd — which the first boot, by the test driver's kernel, did not have.
{ pkgs, compose, hosts }:

let
  inherit (pkgs) lib;
  qemuCommon = import "${pkgs.path}/nixos/lib/qemu-common.nix" { inherit (pkgs) lib stdenv; };
  qemu = qemuCommon.qemuBinary pkgs.qemu_test;

  serialReport = pkgs.writeShellScript "e2e-serial-report" ''
    printf 'e2e-report: %s\n' "$*" > /dev/ttyS0
  '';
  base = hosts.ext4-install;
  withInstall = extra: compose (base // {
    install = base.install // { report = "${serialReport}"; } // extra;
  });
  open = withInstall {
    authorizedKeys = [ (builtins.readFile ./fixtures/installer-ssh-key.pub) ];
    network = { networking.useDHCP = true; };
  };
  failing = withInstall {
    script = pkgs.writeShellScript "e2e-create-fails" ''
      echo "e2e: the create fails on purpose" >&2
      exit 1
    '';
  };

  password = "e2e-installer-password";
  passwordHash = pkgs.runCommand "e2e-installer-password-hash"
    { nativeBuildInputs = [ pkgs.mkpasswd ]; }
    "mkpasswd -m sha-512 -S e2einstallersalt ${lib.escapeShellArg password} > $out";

  # A netboot installer tree as a deploy hands it over: personalized or not, and with the
  # runtime directory `runtime` lays out appended to its initrd. `cmdline` is kexec.sh's.
  treeOf = name: endpoints: { personalize ? false, runtime }:
    pkgs.runCommand "e2e-tree-${name}" { } ''
      set -euo pipefail
      mkdir "$out"
      cp ${endpoints.image-kexec-install.file}/* "$out"/
      chmod -R u+w "$out"
      ${lib.optionalString personalize "${lib.getExe endpoints.image-personalize-kexec.run} \"$out\""}
      mkdir -m 0700 rt
      ${runtime}
      sh "$out/runtime-segment.sh" append rt "$out/initrd"
      sed -n "s/^.*--command-line='\(.*\)'$/\1/p" "$out/kexec.sh" > "$out/cmdline"
      [ -s "$out/cmdline" ]
    '';
  stayTree = treeOf "stay" open {
    runtime = ''
      echo stay > rt/on-failure
      cp ${passwordHash} rt/root.hash
    '';
  };
  unstagedTree = treeOf "unstaged" open {
    runtime = "echo return > rt/on-failure";
  };
  touchedTree = treeOf "touched" failing {
    personalize = true;
    runtime = ''
      echo return > rt/on-failure
      mkdir rt/return
      cp ${failing.image-kexec-install.file}/kernel rt/return/kernel
      echo "not an initramfs" > rt/return/initrd
      echo "console=ttyS0 panic=-1" > rt/return/cmdline
    '';
  };
in
{
  witnesses = [ ];
  check = pkgs.testers.runNixOSTest {
    name = "e2e-installer-endings";

    nodes.machine = { pkgs, lib, ... }: {
      virtualisation.memorySize = 4096;
      # As on a machine whose boot loader appends initrd secrets: qemu-vm otherwise bakes them
      # into the initrd it boots, and the first boot would have the secret already.
      boot.loader.supportsInitrdSecrets = lib.mkOverride 5 true;
      # A plain file, as a host's own secret is: NixOS' appender copies with cp -a, and an
      # /etc entry is a symlink into the store.
      boot.initrd.secrets."/e2e-initrd-secret" = "/var/lib/e2e-initrd-secret";
      systemd.tmpfiles.rules = [ "f /var/lib/e2e-initrd-secret 0600 root root - in the initrd" ];
      # An appended secret arrives under /.initrd-secrets (NixOS' appender), whatever later
      # copies it into place: reading it there does not race initrd-nixos-copy-secrets.
      boot.initrd.systemd.services.e2e-initrd-secret = {
        wantedBy = [ "initrd.target" ];
        before = [ "initrd-switch-root.service" ];
        after = [ "sysroot-run.mount" ];
        unitConfig = {
          DefaultDependencies = false;
          RequiresMountsFor = [ "/sysroot/run" ];
          ConditionPathExists = "/.initrd-secrets/e2e-initrd-secret";
        };
        serviceConfig.Type = "oneshot";
        script = "cp /.initrd-secrets/e2e-initrd-secret /sysroot/run/e2e-initrd-secret";
      };
      environment.systemPackages = [ pkgs.kexec-tools ];
    };

    testScript = ''
      import os
      import shutil
      import subprocess
      import time

      def installer(tree, *extra):
          cmdline = open(f"{tree}/cmdline").read().strip()
          return create_machine(
              f"${qemu} -m 3072 -kernel {tree}/kernel -initrd {tree}/initrd"
              + f" -append '{cmdline}' " + " ".join(extra),
              name=os.path.basename(tree).split("-", 1)[1],
          )

      # The prompt does not end a line and the driver matches whole lines only: the next newline
      # sent is what completes it.
      def wait_for_login_prompt(m):
          for _ in range(60):
              m.send_console("\n")
              try:
                  m.wait_for_console_text("e2e-ext4-install-installer login:", timeout=10)
                  return
              except Exception:
                  pass
          raise Exception("no login prompt")

      with subtest("stay: the installer stays up, open to this run's password and its own key"):
          key = os.path.join(os.getcwd(), "installer-key")
          shutil.copyfile("${./fixtures/installer-ssh-key}", key)
          os.chmod(key, 0o600)
          stranger = os.path.join(os.getcwd(), "stranger-key")
          subprocess.run(["${pkgs.openssh}/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", stranger], check=True)
          ssh_base = [
              "${pkgs.openssh}/bin/ssh", "-F", "/dev/null",
              "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
              "-o", "ConnectTimeout=10", "-p", "2299",
          ]

          def ssh(*args):
              return subprocess.run(ssh_base + list(args), capture_output=True, text=True, timeout=60)

          m = installer("${stayTree}",
                        "-netdev user,id=n0,hostfwd=tcp:127.0.0.1:2299-:22",
                        "-device virtio-net-pci,netdev=n0")
          m.start()
          m.wait_for_console_text(r"e2e-report: INSTALL-FAILED e2e-ext4-install: .*never personalized.*\(ending: stay\)", timeout=600)
          deadline = time.time() + 120
          while True:
              r = ssh("-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-i", key,
                      "root@127.0.0.1", "cat /proc/sys/kernel/hostname")
              if r.returncode == 0:
                  break
              assert time.time() < deadline, f"sshd never took the installer key: {r.stderr}"
              time.sleep(3)
          assert r.stdout.strip() == "e2e-ext4-install-installer", r.stdout
          r = ssh("-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-i", stranger, "root@127.0.0.1", "true")
          assert r.returncode != 0, "sshd took a key nobody authorized"
          r = subprocess.run(
              ["${pkgs.sshpass}/bin/sshpass", "-p", "${password}"] + ssh_base
              + ["-o", "PreferredAuthentications=password,keyboard-interactive",
                 "-o", "PubkeyAuthentication=no", "root@127.0.0.1", "true"],
              capture_output=True, text=True, timeout=60,
          )
          assert r.returncode != 0, "sshd took the console password"
          wait_for_login_prompt(m)

          # Neither "Password:" nor the shell's prompt ends a line, so the driver cannot wait
          # for them, and login drops what was typed ahead. Only a shell that ran the command
          # prints 42; the echoed keystrokes say $((6 * 7)).
          def console_login():
              for _ in range(4):
                  m.send_console("\n")
                  time.sleep(3)
                  m.send_console("root\n")
                  time.sleep(10)
                  m.send_console("${password}\n")
                  time.sleep(10)
                  for _ in range(3):
                      m.send_console("echo logged-in-$((6 * 7))\n")
                      try:
                          m.wait_for_console_text("logged-in-42", timeout=15)
                          return
                      except Exception:
                          pass
              raise Exception("root never logged in on the console with the run's password")

          console_login()
          m.crash()

      with subtest("return with nothing staged stays, and says why"):
          m = installer("${unstagedTree}")
          m.start()
          m.wait_for_console_text(r"e2e-report: installer: no system was staged to return to; staying", timeout=600)
          m.wait_for_console_text(r"e2e-report: INSTALL-FAILED e2e-ext4-install: .*\(ending: stay\)", timeout=600)
          wait_for_login_prompt(m)
          m.crash()

      with subtest("return after the first write stays, and the staged system is not kexec'd"):
          target = os.path.join(os.getcwd(), "target.img")
          with open(target, "wb") as f:
              f.truncate(8 * 1024**3)
          m = installer("${touchedTree}",
                        f"-drive if=none,id=target,format=raw,file={target}",
                        "-device virtio-blk-pci,drive=target,serial=target")
          m.start()
          m.wait_for_console_text(r"e2e: the create fails on purpose", timeout=600)
          m.wait_for_console_text(r"e2e-report: installer: a declared disk was already written; nothing to return to, staying", timeout=600)
          m.wait_for_console_text(r"e2e-report: INSTALL-FAILED e2e-ext4-install: .*\(ending: stay\)", timeout=600)
          wait_for_login_prompt(m)
          assert "nix-builder.install-refused=" not in m.get_console_log()
          m.crash()

      with subtest("kexec.sh --return from a running system brings it back, refusal and initrd secrets"):
          machine.wait_for_unit("multi-user.target")
          machine.fail("test -e /run/e2e-initrd-secret")
          system = machine.succeed("readlink -f /run/current-system").strip()
          boot_before = machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()
          machine.succeed(
              "mkdir /run/t && mount -t tmpfs -o size=3G tmpfs /run/t"
              " && cp -r ${open.image-kexec-install.file}/. /run/t/ && chmod -R u+w /run/t"
              " && mkdir -m 0700 /run/t/runtime && echo return > /run/t/runtime/on-failure"
          )
          machine.succeed(
              "systemd-run --unit=e2e-kexec --setenv=PATH=/run/current-system/sw/bin"
              " /run/t/kexec.sh --return /run/current-system"
          )
          machine.connected = False
          machine.wait_for_unit("multi-user.target")
          assert machine.succeed("cat /proc/sys/kernel/random/boot_id").strip() != boot_before
          assert machine.succeed("readlink -f /run/current-system").strip() == system
          refused = machine.succeed(
              "tr ' ' '\\n' < /proc/cmdline | sed -n 's/^nix-builder.install-refused=//p' | base64 -d"
          )
          assert "never personalized" in refused, refused
          assert machine.succeed("cat /run/e2e-initrd-secret").strip() == "in the initrd"
    '';
  };
}
