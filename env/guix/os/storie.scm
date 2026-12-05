;;; storie.scm -- headless NAS; NVMe Btrfs system + existing ZFS data pools.
;;;
;;; Observed 2026-09-28, BEFORE migration:
;;;   nvme0n1p1: BIOS boot; p2: ESP UUID 4AD3-983B; p3: rpool
;;;   rpool/ROOT/pve-1 is Proxmox /; rpool/data contains containers 100/101.
;;;   sda + sdb: core-data mirror, mounted at /core-data (~941 GiB used)
;;;     archive -> /core-data/archive; backups -> /core-data/backups
;;;   sdc: media-data single disk, mounted at /media-data (~340 GiB used)
;;; Data member identities (do NOT repartition, format, or create pools here):
;;;   core-data: ata-WDC_WD20EFPX-68C4TN0_WD-WX72D636L2YT-part1
;;;              ata-WDC_WD20EFRX-68EUZN0_WD-WCC4M7TX4Y1K-part1
;;;   media-data: ata-WDC_WD20EFRX-68EUZN0_WD-WCC4M7TX4JRX-part1
;;;
;;; Build the headless live installer from the repository environment:
;;;   maak -f env/guix/os/maak.scm build-iso env/guix/os/storie.scm
;;; Equivalent (with src/guix and src/guile on GUILE_LOAD_PATH):
;;;   TO_ISO=1 guix time-machine -C env/guix/channels-lock.scm -- \
;;;     system image -t iso9660 env/guix/os/storie.scm
;;; ISO uses the same ZFS import service as the installed system, but does
;;; NOT mount datasets automatically: the old rpool root must not cover /.
;;; Import failures remain visible without blocking login, DHCP or SSH.
;;; No NFS or storage timers run in the installer.  Inspect import status:
;;;   herd status zfs-import
;;;   zpool status -P
;;;   zpool import                         # list pools still available
;;; If needed, diagnose the failed import; do not blindly add -f.  After
;;; resolving the cause, retry with: herd start zfs-import
;;; To access data after successful import, mount only the needed datasets:
;;;   zfs mount core-data
;;;   zfs mount core-data/archive
;;;   zfs mount core-data/backups
;;;   zfs mount media-data
;;; Do not mount rpool/ROOT/pve-1 over the live root.
;;;
;;; DESTRUCTIVE NVMe replacement, not an in-place conversion:
;;; First back up and verify recovery of containers 100/101, Proxmox config,
;;; and all other required files from rpool, onto storage outside this NVMe.
;;; Stop the containers/NFS users and cleanly export core-data and media-data
;;; from Proxmox before shutting it down.  Preserve numeric UIDs/GIDs in the
;;; data pools: changing the login account does not migrate file ownership.
;;;
;;; Boot the ISO.  Become root after setting wenxin's password with passwd.
;;; Inspect lsblk and zpool status -P; confirm this exact physical SSD:
;;;   system_disk=/dev/disk/by-id/nvme-X15_SSD_512GB_2A148000000000000163
;;;   lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,MOUNTPOINTS "$system_disk"
;;;   zpool status -P
;;; If the ISO imported rpool (check zpool status),
;;; export it before repartitioning (do not force export a busy pool):
;;;   zpool export rpool
;;; Continue ONLY after backup verification and checking the disk identity.
;;; The following destroys the old rpool, including BOTH containers:
;;;   sgdisk --zap-all "$system_disk"
;;;   sgdisk -n 1:0:+1G  -t 1:ef00 -c 1:EFI    "$system_disk"
;;;   sgdisk -n 2:0:+16G -t 2:8200 -c 2:swap   "$system_disk"
;;;   sgdisk -n 3:0:0    -t 3:8300 -c 3:storie "$system_disk"
;;;   partprobe "$system_disk"
;;;   udevadm settle
;;; Clear stale filesystem/ZFS signatures ONLY on the new NVMe partitions:
;;;   wipefs -a "${system_disk}-part1"
;;;   wipefs -a "${system_disk}-part2"
;;;   wipefs -a "${system_disk}-part3"
;;;   mkfs.fat -F32 -n EFI "${system_disk}-part1"
;;;   mkswap -L swap "${system_disk}-part2"
;;;   mkfs.btrfs -L storie "${system_disk}-part3"
;;;   mount "${system_disk}-part3" /mnt
;;;   for s in root home var gnu data snapshots; do
;;;     btrfs subvolume create /mnt/@$s
;;;   done
;;;   umount /mnt
;;;
;;; Same subvolumes/options as lappie; 32 GiB dedicated NVMe swap.
;;; Mount ALL subvolumes before init so /gnu/store lands in @gnu:
;;;   mount -o subvol=@root,compress=zstd "${system_disk}-part3" /mnt
;;;   mkdir -p /mnt/boot/efi /mnt/home /mnt/var /mnt/gnu/store \
;;;            /mnt/data /mnt/snapshots
;;;   mount -o subvol=@home,compress=zstd "${system_disk}-part3" /mnt/home
;;;   mount -o subvol=@var,compress=zstd "${system_disk}-part3" /mnt/var
;;;   mount -o subvol=@gnu,compress=zstd "${system_disk}-part3" /mnt/gnu/store
;;;   mount -o subvol=@data,compress=zstd "${system_disk}-part3" /mnt/data
;;;   mount -o subvol=@snapshots "${system_disk}-part3" /mnt/snapshots
;;;   mount "${system_disk}-part1" /mnt/boot/efi
;;;   swapon "${system_disk}-part2"
;;;   install -d -m 1777 /mnt/tmp
;;;   herd start cow-store /mnt
;;; From the repository, with its module paths available (TO_ISO unset):
;;;   guix time-machine -C env/guix/channels-lock.scm -- \
;;;     system init env/guix/os/storie.scm /mnt
;;; Before reboot, export data pools imported in the live session:
;;;   zpool export core-data
;;;   zpool export media-data
;;;
;;; Installed ZFS data service adapts Rosenthal's import/mount support,
;;; without making login, DHCP or SSH depend on data pools.  No pool/dataset
;;; recreation or property changes are needed.  If a pool was not cleanly exported, investigate its
;;; ownership instead of adding automatic force-import.  NFS and maintenance
;;; timers wait for zfs-data-ready, which verifies all four dataset mounts.
;;; After repairing a pool failure, retry with:
;;;   herd start zfs-data-ready
;;;   herd start nfs
;;;   herd start zfs-scrub-core-data
;;;   herd start zfs-scrub-media-data
;;;   herd start zfs-snapshot-hourly
;;;   herd start zfs-snapshot-daily
;;; Login and networking remain available during recovery.  Clients must use
;;; the new host's address
;;; (the previous NFS service ran in container 100 at 172.31.255.6).
;;;
;;; Like Testament, snapshot timers use --default-exclude: they protect ONLY
;;; datasets explicitly marked com.sun:auto-snapshot=true.  No existing data
;;; dataset had this property at inspection time.  To opt in after migration:
;;;   zfs set com.sun:auto-snapshot=true core-data/archive
;;;   zfs set com.sun:auto-snapshot=true core-data/backups
;;; Hourly retention: 72; daily: 31.  These are local snapshots, not backups.
;;;
;;; First login: wenxin, empty password on the text console, then passwd.
;;; SSH: port 23333, same authorized key/policy as lappie; root login disabled.

(use-modules (gnu)
             (gnu bootloader)
             (gnu bootloader grub)
             (gnu packages file-systems)
             ((gnu packages linux) #:select (lm-sensors))
             (gnu packages nfs)
             (gnu packages version-control)
             (gnu services)
             (gnu services base)
             (gnu services docker)
             (gnu services linux)
             (gnu services nfs)
             (gnu services networking)
             (gnu services shepherd)
             (guix gexp)
             (guix packages)
             (guix utils)
             (nongnu packages linux)
             (rosenthal services file-systems)
             (sops secrets)
             (sops services sops)
             (uraj packages hwmon)
             (uraj packages llm)
             (uraj packages redroid)
             (uraj home llm)
             (uraj services immich)
             (uraj services new-api)
             (uraj services openclaw)
             (uraj services docker-lan)
             (uraj services maa)
             (uraj services redroid)
             (uraj network-policy)
             (uraj services restricted-network)
             (uraj services paseo-relay)
             (uraj services paseo)
             (uraj services host-macvlan)
             (uraj system base)
             (uraj system deploy-target)
             (uraj system server)
             (uraj system secrets)
             (uraj utils file path)
             (uraj system storage)
             (uraj system iso)
             (uraj system zfs))

;; The administrator, who also owns the embedded Home.  Let it drive
;; dockerd, as root-equivalent as wheel.
(define %main-user
  (main-user-account "wenxin" #:comment "Wenxin Wang"
                     #:supplementary-groups '("docker")))

(define %server-os
  (server-base-os %main-user
                  (local-file (guix-env-path "os/keys/wenxin-ssh.pub"))
                  #:home-services (agent-headless-services)))

;; Match the module build to the inherited operating-system kernel.
(define zfs-linux
  (package
    (inherit zfs)
    (name (string-append "zfs-for-linux-"
                         (version-major+minor (package-version linux))))
    (arguments
     (substitute-keyword-arguments (package-arguments zfs)
       ((#:linux _) (operating-system-kernel %server-os))))))

(define zfs-auto-snapshot-linux
  (package
    (inherit zfs-auto-snapshot)
    ;; The snapshot script embeds absolute zfs/zpool paths, so PATH alone
    ;; cannot select the same ZFS build used by the system service.
    (inputs
     (modify-inputs (package-inputs zfs-auto-snapshot)
       (replace "zfs" zfs-linux)))))

(define %data-pools '("core-data" "media-data"))

;; sensors-detect confirmed IT8613E at ISA 0xa40 on ASL ATX-CS6412.
;; Its "to-be-written" result does not account for this external driver.
(define it87-linux
  (it87-linux-module (operating-system-kernel %server-os)))

;; fancontrol accepts !COMMAND as a temperature input.  This helper only
;; translates CPU and HDD temperatures into a common demand for case airflow;
;; fancontrol itself performs all PWM control.  Resolve disks by serial so
;; neither sdX nor hwmon numbering is assumed.  CPU 45..75 C and hottest HDD
;; 40..45 C both map to 0..100% of the speed range above the PWM 60 floor.
;; Express HDD demand on the CPU scale: 45000 + 6 * (HDD - 40000), then
;; take max(CPU, mapped HDD).  Values are millidegrees, not whole degrees.
;; Missing/invalid data requests full case fan speed (equivalent to 100 C).
(define %storie-case-temperature
  (program-file
   "storie-case-temperature"
   #~(begin
       (use-modules (ice-9 ftw) (ice-9 textual-ports) (srfi srfi-1))
       (define (read-text path)
         (string-trim-both (call-with-input-file path get-string-all)))
       (define (hwmon-temperature root expected-name)
         (let* ((sensors
                 (filter (lambda (entry)
                           (and (string-prefix? "hwmon" entry)
                                (string=? (read-text (string-append root entry "/name"))
                                          expected-name)))
                         (scandir root))))
           (unless (= (length sensors) 1) (error "Missing temperature sensor" root))
           (let ((value (string->number
                         (read-text (string-append root (car sensors) "/temp1_input")))))
             (unless (and (integer? value) (< 0 value 150000))
               (error "Invalid temperature" root))
             value)))
       (define (disk-temperature id)
         (let ((disk (basename (canonicalize-path
                               (string-append "/dev/disk/by-id/" id)))))
           (hwmon-temperature
            (string-append "/sys/class/block/" disk "/device/hwmon/")
            "drivetemp")))
       (display
        (catch #t
          (lambda ()
            (let ((cpu (hwmon-temperature
                        "/sys/devices/platform/coretemp.0/hwmon/" "coretemp"))
                  (hdd (apply max
                              (map disk-temperature
                                   '("ata-WDC_WD20EFPX-68C4TN0_WD-WX72D636L2YT"
                                     "ata-WDC_WD20EFRX-68EUZN0_WD-WCC4M7TX4Y1K"
                                     "ata-WDC_WD20EFRX-68EUZN0_WD-WCC4M7TX4JRX")))))
              (max cpu (+ 45000 (* 6 (- hdd 40000))))))
          (lambda _ 100000)))
       (newline))))

;; Verified with pwmconfig + physical identification on 2026-09-30:
;; pwm2/fan2 = CPU; pwm3/fan3 = HDDs.  pwm5 has no verified fan mapping.
;; CPU stops at <=45 C and reaches maximum PWM at 75 C.  Case/HDD fan runs
;; at least PWM 60, reaching maximum at CPU 75 C OR hottest HDD 45 C.
;; CPU RPM already plateaus around PWM 165, so physical maximum RPM can
;; occur before MAXTEMP.
;; Measured CPU PWM 60 = ~786 RPM (45 unreliable); HDD PWM 60 = ~1451 RPM.
;; MINSTART=255 gives a one-second full-output startup kick; cold-start
;; reliability still needs verification on the physical fans.
;; DEVPATH/DEVNAME make fancontrol reject changed device identities.
(define %storie-fancontrol-config
  (mixed-text-file
   "storie-fancontrol.conf"
   "INTERVAL=5\n"
   "DEVPATH=hwmon7=devices/platform/coretemp.0 hwmon8=devices/platform/it87.2624\n"
   "DEVNAME=hwmon7=coretemp hwmon8=it8613\n"
   "FCTEMPS=hwmon8/pwm2=hwmon7/temp1_input hwmon8/pwm3=!"
   %storie-case-temperature "\n"
   "FCFANS=hwmon8/pwm2=hwmon8/fan2_input hwmon8/pwm3=hwmon8/fan3_input\n"
   "MINTEMP=hwmon8/pwm2=45 hwmon8/pwm3=45\n"
   "MAXTEMP=hwmon8/pwm2=75 hwmon8/pwm3=75\n"
   "MINSTART=hwmon8/pwm2=255 hwmon8/pwm3=255\n"
   "MINSTOP=hwmon8/pwm2=60 hwmon8/pwm3=60\n"
   "MINPWM=hwmon8/pwm2=0 hwmon8/pwm3=60\n"
   "MAXPWM=hwmon8/pwm2=255 hwmon8/pwm3=255\n"))

(define %storie-fan-services
  (list (simple-service 'storie-hwmon kernel-module-loader-service-type
                        '("it87" "coretemp" "drivetemp"))
        (simple-service 'storie-fancontrol-config etc-service-type
          `(("fancontrol" ,%storie-fancontrol-config)))
        (simple-service 'storie-fancontrol shepherd-root-service-type
          (list
           (shepherd-service
             (provision '(fancontrol))
             (requirement '(user-processes kernel-module-loader))
             (documentation "Control CPU and HDD fans with separate temperature curves.")
             (start #~(make-forkexec-constructor
                       (list #$(file-append lm-sensors "/sbin/fancontrol")
                             #$%storie-fancontrol-config)
                       #:log-file "/var/log/fancontrol.log"))
             (stop #~(make-kill-destructor)))))))

;; Trusted LAN clients use numeric Unix UIDs/GIDs (AUTH_SYS).  Keep client
;; root squashed; never rewrite existing ZFS ownership to match a login.
;; crossmnt also exposes child datasets, including archive and backups.
(define %nfs-exports
  (map (lambda (directory)
         (list directory
               "172.31.0.0/24(rw,sync,sec=sys,root_squash,no_subtree_check,crossmnt)"))
       '("/core-data" "/media-data")))

(define (zfs-snapshot-timer name keep label event)
  ;; Shepherd timer running zfs-auto-snapshot over all pools/datasets.
  (shepherd-timer (list name)
    event
    #~(#$(program-file
          (symbol->string name)
          (with-imported-modules '((guix build utils))
            #~(begin
                (use-modules (guix build utils))
                ;; zfs/zpool live in the system profile sbin, which
                ;; zfs-service-type extends with the zfs package.
                (setenv "PATH"
                        "/run/current-system/profile/bin:/run/current-system/profile/sbin")
                (invoke #$(file-append zfs-auto-snapshot-linux "/sbin/zfs-auto-snapshot")
                        "--default-exclude" "--skip-scrub"
                        #$(string-append "--keep=" (number->string keep))
                        #$(string-append "--label=" label)
                        "//")))))
    #:requirement '(user-processes zfs-data-ready)))

(define %storage-timer-services
  (list
   (simple-service 'zfs-scrub shepherd-root-service-type
     (map (lambda (pool)
            (shepherd-timer (list (string->symbol (string-append "zfs-scrub-" pool)))
              #~(calendar-event #:days-of-week '(sunday)
                                #:hours '(0) #:minutes '(0))
              #~(#$(file-append zfs-linux "/sbin/zpool") "scrub" "-w" #$pool)
              #:requirement '(user-processes zfs-data-ready)))
          %data-pools))
   (simple-service 'zfs-snapshot-hourly shepherd-root-service-type
     (list (zfs-snapshot-timer 'zfs-snapshot-hourly 72 "hourly"
                              #~(calendar-event #:minutes '(0)))))
   (simple-service 'zfs-snapshot-daily shepherd-root-service-type
     (list (zfs-snapshot-timer 'zfs-snapshot-daily 31 "daily"
                              #~(calendar-event #:hours '(0) #:minutes '(0)))))))

(define %immich-database-secret
  (sops-secret
   (key '("immich" "db-password"))
   (file (local-file (project-path "secrets/hosts/storie/immich.yaml")))
   (user "root")
   (group "root")
   (permissions #o400)))

(define %openclaw-configuration
  (openclaw-configuration
    ;; v2026.10.3 with durable progress, readable cards and chat previews.
    (image "sha256:ed5bfc3c5b098cd05e6d88942d27a693094079d6f6e0a29810332679ff7d05dc")
    (image-repository "localhost/openclaw-gateway")
    ;; Engine built manually; sandbox builds at service start.
    ;; See docs/openclaw/images-guide.md.
    (engine-image
     "sha256:e4a6f63d8faab21dfe3d04cf55a8856192125dd17b52ab60ca644feeb7f801cc")
    (render-device "/dev/dri/renderD128")
    ;; Role login snapshots and independent task profiles in the sandbox.
    (skills
     `(("agent-browser"
        ,(local-file (project-path "scripts/openclaw/skills/agent-browser")
                     #:recursive? #t))))
    (secrets-file
     (local-file (project-path "secrets/hosts/storie/openclaw.yaml")))
    (identity-file
     (local-file (project-path "secrets/hosts/storie/openclaw-identities.yaml")))
    (model "new-api-gpt/gpt-6-astra")
    (model-thinking '(("new-api-gpt/gpt-6-astra" . "xhigh")))
    (model-aliases
     '(("new-api-gpt/gpt-6-astra" . "astra-6")
       ("new-api-gpt/gpt-6.1-sol" . "sol-6-1")
       ("new-api-gpt/gpt-6-sol" . "sol-6")
       ("new-api-gpt/gpt-6-luna" . "luna-6")
       ("new-api-gpt/gpt-5.6-sol" . "sol-5-6")
       ("new-api-gpt/gpt-5.6-terra" . "terra-5-6")
       ("new-api-gpt/gpt-5.6-luna" . "luna-5-6")
       ("new-api-claude/claude-opus-5-5" . "opus-5-5")
       ("new-api-claude/claude-sonnet-5-5" . "sonnet-5-5")
       ("new-api-claude/claude-haiku-4-5" . "haiku-4-5")))
    (providers
     (list
      (openclaw-provider
        (name "new-api-gpt") (api "openai-responses")
        (prompt-cache-key? #t) (image-input? #t)
        (reasoning-efforts '(("gpt-6-astra" "low" "medium" "high" "xhigh" "max")))
        (reasoning-models '("gpt-6-astra"
                            "gpt-6.1-sol"
                            "gpt-6-sol"
                            "gpt-6-luna"
                            "gpt-reserve"
                            "gpt-5.6-sol"
                            "gpt-5.6-terra"
                            "gpt-5.6-luna"))
        (models '("gpt-6-astra"
                  "gpt-6.1-sol"
                  "gpt-6-sol"
                  "gpt-6-luna"
                  "gpt-reserve"
                  "gpt-5.6-sol"
                  "gpt-5.6-terra"
                  "gpt-5.6-luna")))
      (openclaw-provider
        (name "new-api-claude") (api "anthropic-messages") (image-input? #t)
        (reasoning-models '("claude-opus-5-5"
                            "claude-sonnet-5-5"
                            "claude-haiku-4-5"))
        (models '("claude-opus-5-5"
                  "claude-sonnet-5-5"
                  "claude-haiku-4-5")))))))

(define storie-os
  (operating-system
    (inherit %server-os)
    (host-name "storie")
    ;; yy manages Guix Home independently of the system configuration.
    (users
     (cons (user-account
             (name "yy")
             (group "users")
             (home-directory "/home/yy"))
           (operating-system-users %server-os)))
    (kernel-loadable-modules
     (cons it87-linux (operating-system-kernel-loadable-modules %server-os)))
    (bootloader
     (bootloader-configuration
       (bootloader grub-efi-bootloader)
       (targets '("/boot/efi"))))
    (file-systems (btrfs-root-file-systems "storie"))
    (swap-devices %nvme-swap-devices)
    (packages
     (cons* git nfs-utils lm-sensors
            (operating-system-packages %server-os)))
    (services
     (append
      (list (service zfs-data-service-type
              (zfs-configuration (zfs zfs-linux)))
            (zfs-data-ready-service
             '(("core-data" . "/core-data")
               ("core-data/archive" . "/core-data/archive")
               ("core-data/backups" . "/core-data/backups")
               ("media-data" . "/media-data")))
            (service nfs-on-zfs-service-type
              (nfs-configuration (exports %nfs-exports)))
            ;; Headless Docker, with no default bridge, NAT or firewall rules.
            (service containerd-service-type)
            (service immich-docker-service-type %immich-docker-configuration)
            (service docker-lan-service-type)
            ;; Applications wait for restricted-network and attach exclusively
            ;; to the external Docker network static-agent, with explicit DNS.
            (service restricted-network-service-type
              (restricted-network-configuration
                (networks
                 (list
                  (restricted-network
                    (name "static-agent") (bridge "br-static-agent")
                    (subnet "10.204.0.0/24") (gateway "10.204.0.1")
                    (egress-interfaces #t)
                    (policy
                     (network-policy
                       (dns-servers 'host)
                       (public-egress '((tcp 80 443)))
                       (forward-exceptions
                        (list (network-access
                                (address "172.31.0.9")
                                (ports '(3000))))))))
                  ;; OpenClaw's sandbox engine.  Its own bridge keeps agent
                  ;; commands away from the Gateway and new-api.
                  (restricted-network
                    (name "sandboxed-agents") (bridge "br-sbx-agents")
                    (subnet "10.204.1.0/24") (gateway "10.204.1.1")
                    (egress-interfaces #t)
                    (policy
                     (network-policy
                       (dns-servers 'host)
                       (public-egress '((tcp 80 443))))))))))
            ;; Standby for hypie's MAA (docs/maa/redroid-guide.md), with its
            ;; own login and data.  Start redroid-maa by hand; scheduled runs
            ;; are skipped while it is stopped.
            (service redroid-service-type
              (redroid-configuration
                (network
                 (restricted-network
                   (inherit %redroid-network)
                   (egress-interfaces #t)))
                (data-directory "/var/lib/redroid/data/maa-houdini-13")
                (native-bridge redroid-houdini)
                (native-bridge-library "libhoudini.so")
                (auto-start? #f)))
            ;; Prepare host0 before DHCP; enp1s0 is only the macvlan parent.
            (service host-macvlan-service-type
              (host-macvlan-configuration
               (parent "enp1s0")
               (name "host0")
               (mac "02:31:00:00:00:02")))
            (service paseo-relay-service-type
              (paseo-relay-configuration (address "172.31.0.8")))
            ;; Both processes use wenxin's existing Home and project roots.
            (service paseo-service-type
              (paseo-user-configuration %main-user #:listen "0.0.0.0:6767"))
            ;; yy deploys its Home independently.  This runtime path keeps its
            ;; software closure out of the system build and needs no login.
            (simple-service
             'paseo-yy shepherd-root-service-type
             (list
              (shepherd-service
               (provision '(paseo-yy))
               (documentation "Run yy's independently deployed Paseo.")
               (requirement '(user-processes networking))
               (respawn? #t)
               (start
                #~(make-forkexec-constructor
                   '("/home/yy/.local/state/pylon/start-paseo.sh")
                   #:user "yy"
                   #:group "users"
                   #:directory "/home/yy"
                   #:file-creation-mask #o077
                   #:environment-variables
                   '("HOME=/home/yy"
                     "PATH=/run/current-system/profile/bin")
                   #:log-file "/var/log/paseo-yy.log"))
               (stop #~(make-kill-destructor)))))
            ;; Image built by traj-record's new-api-plugin/build.sh; see
            ;; docs/new-api/deploy-guide.md.  Bump the tag together with a
            ;; new build.
            (service new-api-service-type
              (new-api-configuration
               (image "localhost/new-api-traj:v1.0.0-rc.41-8d3f2a4e6458")
               (address "172.31.0.9")))
            (service immich-service-type
              (immich-configuration
               (data-directory "/data/immich") ; NVMe Btrfs @data
               (media-directory "/core-data/archive/immich")
               (database-password-file
                (sops-secret->secret-file %immich-database-secret))
               (secret-requirements '(sops-secrets))
               (requirements '(docker-lan zfs-data-ready file-system-/data))
               (external-network "docker_lan")
               (parent-interface "enp1s0")
               (subnet "172.31.0.0/24")
               (gateway "172.31.0.1")
               (address "172.31.0.6"))))
      %storage-timer-services
      %storie-fan-services
      %maa-services
      (if (or (getenv "TO_ISO") (not %openclaw-configuration)) '()
          (list (service openclaw-service-type %openclaw-configuration)))
      (if (getenv "TO_ISO") '()
          (host-sops-services
           (cons %immich-database-secret
                 (let ((user (user-account-name %main-user)))
                   (append (github-token-secrets user)
                           (sandbox-policy-secrets user "storie")
                           (agent-configuration-secrets user "storie"))))))
      (modify-services (operating-system-user-services %server-os)
        (dhcpcd-service-type config =>
          (dhcpcd-configuration
           (inherit config)
           (interfaces '("host0"))
           (shepherd-requirement
            (cons 'host-macvlan (dhcpcd-configuration-shepherd-requirement config)))
           (extra-content
            (let ((extra (dhcpcd-configuration-extra-content config)))
              (string-append (if (string? extra) extra "")
                             "\ndenyinterfaces enp1s0\n")))))
        (guix-service-type config =>
          (guix-configuration
            (inherit config)
            (discover? #t)
            (authorized-keys
             (cons (local-file (guix-env-path "os/keys/lappie-signing-key.pub"))
                   (guix-configuration-authorized-keys config))))))))))

(deploy-target
 (if (getenv "TO_ISO")
     (to-iso
      (operating-system
        (inherit storie-os)
        ;; Exercise pool imports without mounting the old system over the ISO.
        (services
         (cons (service zfs-data-service-type
                 (zfs-configuration
                   (zfs zfs-linux)
                   (auto-mount? #f)))
               (operating-system-user-services %server-os)))))
     storie-os))
