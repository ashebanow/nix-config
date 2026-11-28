# The archive: storage2 as the observability host's off-machine copy
# (BOX-336; BOX-337 adds the daily log export to the same share).
#
# Two layers, kept apart so the second archive job only adds a job:
#
#   shared       the NFS automount of storage2's export at
#                `obs.archivePath` (/mnt/archive), the stamp directory
#                (`obs.archiveStateDirectory`) and the generic
#                `ArchiveOrBackupStale` rule (archive.rules.yaml)
#
#   metrics      a weekly `vmbackup` of VictoriaMetrics into
#                `<archive>/vmbackup`, and its freshness check (kind=metrics)
#
# BOX-337 (observability-log-archive.nix) plugs in by writing under
# `<archive>/logs` from a unit with
# `RequiresMountsFor` + `WorkingDirectory` on the archive path (as below),
# recording success with `obs.recordArchiveSuccess "logs"`, and declaring
# `obs.archiveFreshnessCheck { kind = "logs"; maxAgeSeconds = 2 * 86400; }`.
# It declares no mount and no rule.
#
# ## The mount
#
# `noauto` + `x-systemd.automount`: the NAS is mounted on first access and
# released after `idleTimeout` (below), so a NAS reboot is never
# a boot failure or a stale handle on an always-open mount. NFSv3 because that
# is all storage2's portmapper registers (rpcinfo, 2026-11-28). `soft` with a
# bounded timeout so a vanished NAS fails the job (and alerts) instead of
# leaving it in uninterruptible sleep.
#
# ## The backup
#
# `vmbackup` snapshots the store over its loopback HTTP listener and copies the
# snapshot to `-dst`. Pointing at the same `-dst` every week is upstream's
# incremental mode: only parts the destination lacks are uploaded, so the share
# holds one current backup, not a weekly series. It writes
# `backup_complete.ignore` when a backup finishes; the success stamp is only
# moved when that marker is present.
#
# Runs as root: it reads the DynamicUser-owned /var/lib/private/victoriametrics.
# Over NFS that means the export must not squash root to an account that cannot
# write the share (on-host check, BOX-333).
#
# Not tested on the real share yet (the export does not exist). If `vmbackup`
# misbehaves on NFS, the ticket's fallback is SMB; record why when switching.
{ ... }:
{
  my.modules.nixos.observability-archive =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      obs = import ../../lib/observability.nix { inherit lib; };
      cfg = config.my;
      vm = config.services.victoriametrics;

      archiveDir = obs.archivePath;
      backupDir = "${archiveDir}/vmbackup";

      # After this long with nothing using it, systemd unmounts the share. A
      # running job cannot be cut off by it: each sits in the mount point.
      idleTimeout = "10min";

      # When the backup runs (host time zone) and how old its newest success
      # may get before ArchiveOrBackupStale fires: a week plus a day, so one
      # missed run is stale a day later. The timer is Persistent, so a run
      # missed while the host was off happens at the next boot.
      schedule = "Sun *-*-* 03:30:00";
      maxAgeSeconds = 8 * 86400;

      # nixpkgs' module always passes -storageDataPath=/var/lib/<stateDir>.
      vmDataPath = "/var/lib/${vm.stateDir}";
      vmUrl = "http://127.0.0.1:${lib.last (lib.splitString ":" vm.listenAddress)}";

      recordSuccess = pkgs.writeShellScript "observability-metrics-backup-record" ''
        set -eu
        if [ ! -f ${lib.escapeShellArg backupDir}/backup_complete.ignore ]; then
          echo "vmbackup exited 0 but ${backupDir}/backup_complete.ignore is missing; not recording success" >&2
          exit 1
        fi
        ${obs.recordArchiveSuccess "metrics"}
      '';
    in
    {
      config = lib.mkIf cfg.observabilityArchive {
        assertions = [
          {
            assertion = cfg.observabilityHost;
            message = "my.observabilityArchive archives the observability host's stores; set it only on the host with my.observabilityHost.";
          }
        ];

        # ── Shared: the share, the stamps, the rule ─────────────────────────
        fileSystems.${archiveDir} = {
          device = "${cfg.storage2Address}:${cfg.observabilityArchiveExport}";
          fsType = "nfs";
          options = [
            "noauto"
            "x-systemd.automount"
            "x-systemd.idle-timeout=${idleTimeout}"
            "x-systemd.mount-timeout=30s"
            "_netdev"
            "nfsvers=3"
            "proto=tcp"
            "soft"
            "timeo=150"
            "retrans=3"
          ];
        };

        systemd.tmpfiles.rules = [ "d ${obs.archiveStateDirectory} 0755 root root -" ];

        my.observability.rules.archive = {
          files = [ ./archive.rules.yaml ];
          type = "metrics";
        };

        # ── Metrics: weekly incremental vmbackup ────────────────────────────
        systemd.services.observability-metrics-backup = {
          description = "Incremental vmbackup of VictoriaMetrics to the storage2 archive";
          requires = [ "victoriametrics.service" ];
          after = [ "victoriametrics.service" ];
          # Requires *and* orders after the mount (not just the automount), and
          # sitting in it as the working directory keeps it busy, so the idle
          # timeout cannot expire it mid-run.
          unitConfig.RequiresMountsFor = [ archiveDir ];
          serviceConfig = {
            Type = "oneshot";
            WorkingDirectory = archiveDir;
            ExecStart = lib.escapeShellArgs [
              "${vm.package}/bin/vmbackup"
              "-storageDataPath=${vmDataPath}"
              "-snapshot.createURL=${vmUrl}/snapshot/create"
              "-dst=fs://${backupDir}"
              # Its own /metrics listener; nothing scrapes it, keep it local.
              "-httpListenAddr=127.0.0.1:8420"
            ];
            ExecStartPost = recordSuccess;
            TimeoutStartSec = "6h";
            Nice = 10;
            IOSchedulingClass = "idle";
            ProtectSystem = "full";
            ProtectHome = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        };

        systemd.timers.observability-metrics-backup = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = schedule;
            Persistent = true;
          };
        };

        my.observability.textfileChecks.archive-metrics = obs.archiveFreshnessCheck {
          kind = "metrics";
          inherit maxAgeSeconds;
        };
      };
    };
}
