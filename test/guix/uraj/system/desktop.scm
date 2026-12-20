;; Run with the pinned channels and -L src/guix -L src/guile.
(use-modules (gnu) (gnu services) (gnu services base) (gnu services shepherd)
             (gnu home) (gnu home services) (gnu home services shepherd)
             (gnu home services admin) (gnu services admin)
             (gnu services desktop) (gnu system pam) (guix gexp)
             (gnu system accounts)
             ((guix utils) #:select (with-environment-variables))
             (srfi srfi-1) (srfi srfi-13) (srfi srfi-64)
             (uraj system desktop)
             (uraj home niri)
             (uraj home paseo)
             (uraj services paseo)
             (uraj services pylon)
             (uraj common context)
             (uraj packages elogind)
             (uraj packages window-managers)
             ((gnu packages window-management) #:select (noctalia-shell)))

(test-begin "desktop-session-lifecycle")
(define target-user
  (user-account (name "target") (group "users")
                (home-directory "/srv/target")))
(with-environment-variables '(("XDG_STATE_HOME" "/tmp/foreign-state"))
  (test-equal "system target ignores the build user's environment"
    "/srv/target/.local/state"
    (home-target-state-directory (guix-system-home-target target-user)))
  (test-assert "system target records nothing about the build machine"
    (let ((target (guix-system-home-target target-user)))
      (and (not (home-target-foreign? target))
           (not (home-target-systemd? target))
           (null? (home-target-os-release target)))))
  (test-equal "foreign target honors XDG"
    "/tmp/foreign-state"
    (home-target-state-directory (foreign-home-target)))
  (with-environment-variables '(("XDG_STATE_HOME" ""))
    (test-equal "empty XDG falls back to the current user's home"
      (string-append (getenv "HOME") "/.local/state")
      (home-target-state-directory (foreign-home-target))))
  (parameterize ((%home-target (guix-system-home-target target-user)))
    (test-equal "the bound target selects the state directory"
      "/srv/target/.local/state" (home-state-directory)))
  (test-error "Home construction requires a bound target" #t
    (home-state-directory)))
(define (fake-foreign-target os-release systemd?)
  (home-target (foreign? #t) (state-directory "/tmp/state")
               (os-release os-release) (systemd? systemd?)))
(test-assert "unknown foreign hosts use plain noctalia"
  (eq? noctalia-shell
       (noctalia-for-host
        (fake-foreign-target '(("ID" . "ubuntu") ("VERSION_ID" . "20.04")) #t))))
(test-assert "Guix System never selects the host PAM closure"
  (eq? noctalia-shell
       (noctalia-for-host
        (home-target (foreign? #f) (state-directory "/tmp/state")
                     (os-release '(("ID" . "ubuntu")
                                   ("VERSION_ID" . "24.04")))))))
(define os (load (string-append (getcwd) "/env/guix/os/lappie.scm")))
(define config
  (service-value
   (fold-services (operating-system-services os)
                  #:target-type pam-root-service-type)))
(define transform
  (apply compose identity
         ((@@ (gnu system pam) pam-configuration-transformers) config)))
(define pams
  (map transform ((@@ (gnu system pam) pam-configuration-services) config)))
(define (module-name entry)
  (let ((module (pam-entry-module entry)))
    (if (file-append? module)
        (string-concatenate (file-append-suffix module))
        module)))

;; Fold the complete graph so elogind's later PAM extension participates.
(for-each
 (lambda (name)
   (let ((pam (find (lambda (p) (string=? name (pam-service-name p))) pams)))
     (test-assert (string-append name " exists") pam)
     (test-assert (string-append name " retains pam_elogind")
       (any (lambda (entry) (string-contains (module-name entry) "pam_elogind.so"))
            (pam-service-session pam)))
     (test-assert (string-append name " has no competing pam_mount")
       (not (any (lambda (entry) (string-contains (module-name entry) "pam_mount.so"))
                 (append (pam-service-auth pam) (pam-service-session pam)))))))
 '("greetd" "login" "su"))

(define (keyring-entry? entry)
  (string-contains (module-name entry) "pam_gnome_keyring.so"))
(define greetd-pam
  (find (lambda (pam) (string=? "greetd" (pam-service-name pam))) pams))
(define passwd-pam
  (find (lambda (pam) (string=? "passwd" (pam-service-name pam))) pams))
(test-equal "greetd captures the login password exactly once"
  1 (count keyring-entry? (pam-service-auth greetd-pam)))
(test-assert "keyring failure cannot reject a valid greetd login"
  (every (lambda (entry) (string=? "optional" (pam-entry-control entry)))
         (filter keyring-entry?
                 (append (pam-service-auth greetd-pam)
                         (pam-service-session greetd-pam)))))
(test-equal "greetd starts the password daemon exactly once"
  '(("auto_start"))
  (map pam-entry-arguments
       (filter keyring-entry? (pam-service-session greetd-pam))))
(test-equal "passwd synchronizes the login keyring password"
  1 (count keyring-entry? (pam-service-password passwd-pam)))
(test-assert "su does not unlock or start the desktop keyring"
  (let ((pam (find (lambda (pam) (string=? "su" (pam-service-name pam))) pams)))
    (not (any keyring-entry?
              (append (pam-service-auth pam) (pam-service-session pam))))))
(test-assert "elogind is retained"
  (find (lambda (s) (eq? (service-kind s) elogind-service-type))
        (operating-system-services os)))
(test-assert "desktop uses the orderly Shepherd kexec helper"
  (eq? elogind-with-shepherd-kexec
       ((@@ (gnu services desktop) elogind-configuration-elogind)
        (service-value
         (fold-services (operating-system-services os)
                        #:target-type elogind-service-type)))))

(define home (desktop-home-environment target-user))
(define home-services
  (home-shepherd-configuration-services
   (service-value
    (fold-services (home-environment-services home)
                   #:target-type home-shepherd-service-type))))
(define rotation-services
  (filter (lambda (s) (memq 'log-rotation (shepherd-service-provision s)))
          home-services))
(test-equal "native Home initializes the PAM keyring once"
  1 (count (lambda (s) (memq 'gnome-keyring-secrets
                             (shepherd-service-provision s)))
           home-services))
(test-equal "Home has one rotation service for native and external logs"
  1 (length rotation-services))
(test-assert "niri remains outside Shepherd process management"
  (not (any (lambda (s) (memq 'niri (shepherd-service-provision s)))
            home-services)))
(define home-log-rotation
  (service-value
   (fold-services (home-environment-services home)
                  #:target-type home-log-rotation-service-type)))
(define home-variables
  (service-value
   (fold-services (home-environment-services home)
                  #:target-type home-environment-variables-service-type)))
(test-equal "native Home rotation uses the target user's log path"
  '("/srv/target/.local/state/shepherd/niri.log")
  (log-rotation-configuration-external-log-files home-log-rotation))
(test-equal "session writer and native rotation share the log path"
  (car (log-rotation-configuration-external-log-files home-log-rotation))
  (assoc-ref home-variables "NIRI_SESSION_LOG_FILE"))

(define (lookup services name)
  (find (lambda (s) (memq name (shepherd-service-provision s))) services))
(test-assert "lappie has no system v1 Paseo instance"
  (not (any (lambda (s) (eq? (service-kind s) paseo-service-type))
            (operating-system-user-services os))))
(define os-shepherd-services
  (shepherd-configuration-services
   (service-value
    (fold-services (operating-system-services os)
                   #:target-type shepherd-root-service-type))))
(test-assert "lappie starts one host SSH listener for wenxin before box autostart"
  (let ((listeners (filter (lambda (s)
                             (memq 'pylon-host-ssh (shepherd-service-provision s)))
                           os-shepherd-services)))
    (and (= 1 (length listeners))
         (shepherd-service-auto-start? (car listeners))
         (let ((start (object->string
                       (gexp->approximate-sexp (shepherd-service-start (car listeners))))))
           (and (string-contains start "(getpwnam \"wenxin\")")
                (string-contains start "(getgrnam \"users\")")
                (string-contains start "/run/pylon-host-ssh-1000")
                (string-contains start "/home/wenxin/.local/state/pylon/profiles/box-host/bin/pylon")
                (string-contains start "\"ssh-session\""))))))
(test-assert "lappie starts one independent Weixin receiver for dev"
  (let ((receivers (filter (lambda (s)
                             (memq 'pylon-agent-connect (shepherd-service-provision s)))
                           os-shepherd-services)))
    (and (= 1 (length receivers))
         (shepherd-service-auto-start? (car receivers))
         (shepherd-service-respawn? (car receivers))
         (equal? '(user-processes networking)
                 (shepherd-service-requirement (car receivers)))
         (let ((start (object->string
                       (gexp->approximate-sexp (shepherd-service-start (car receivers))))))
           (and (string-contains start "(getpwnam \"wenxin\")")
                (string-contains start (object->string '(chmod directory #o700)))
                (string-contains start "PYLON_RUNTIME_DIR=/run/pylon/1000")
                (string-contains start "#:user 1000")
                (string-contains start "\"agent-connect\" \"serve\" \"--config\"")
                (string-contains start
                                 "\"/home/wenxin/.config/pylon/agent-connect/config.toml\" \"--box=dev\")"))))))
(test-assert "lappie runs paseo-host-v2, pylon-boxes-autostart and pylon-auto-update at boot"
  (let* ((host-v2 (lookup os-shepherd-services 'paseo-host-v2))
         (autostart (lookup os-shepherd-services 'pylon-boxes-autostart))
         (updater (lookup os-shepherd-services 'pylon-auto-update))
         (host-start (and host-v2
                          (object->string (gexp->approximate-sexp
                                           (shepherd-service-start host-v2)))))
         (auto-start (and autostart
                          (object->string (gexp->approximate-sexp
                                           (shepherd-service-start autostart)))))
         (update-start (and updater
                            (object->string (gexp->approximate-sexp
                                             (shepherd-service-start updater)))))
         (update-stop (and updater
                           (object->string (gexp->approximate-sexp
                                            (shepherd-service-stop updater))))))
    (and host-v2
         (shepherd-service-auto-start? host-v2)
         (shepherd-service-respawn? host-v2)
         (not (shepherd-service-one-shot? host-v2))
         (equal? '(user-processes networking guix-daemon)
                 (shepherd-service-requirement host-v2))
         (string-contains host-start "\"paseo-host\" \"--listen\" \"127.0.0.1:6768\" \"run\"")
         (string-contains host-start "(\"log-readers\")")
         (string-contains host-start
                          "PATH=/run/privileged/bin:/run/current-system/profile/bin")
         autostart
         (shepherd-service-auto-start? autostart)
         (shepherd-service-one-shot? autostart)
         (equal? '(paseo-host-v2 cgroups2-fs-owner pylon-host-ssh)
                 (shepherd-service-requirement autostart))
         (string-contains auto-start
                          "PATH=/run/privileged/bin:/run/current-system/profile/bin")
         (string-contains auto-start "(\"cgroup\" \"video\" \"log-readers\")")
         updater
         (shepherd-service-auto-start? updater)
         (shepherd-service-respawn? updater)
         (not (shepherd-service-one-shot? updater))
         (equal? '(user-processes networking guix-home-wenxin)
                 (shepherd-service-requirement updater))
         (string-contains auto-start "/run/pylon/boxes-autostart-")
         (string-contains auto-start "(catch #t")
         (not (string-contains auto-start "dynamic-wind"))
         (string-contains update-start "#:user \"wenxin\"")
         (string-contains update-start "#:group \"users\"")
         (string-contains update-start "#:directory \"/home/wenxin\"")
         (string-contains update-start "#:file-creation-mask 63")
         (string-contains update-start
                          "PATH=/home/wenxin/.local/state/pylon/profiles/box-host/bin:/home/wenxin/.guix-home/profile/bin:/run/current-system/profile/bin")
         (string-contains update-start
                          "SSL_CERT_DIR=/home/wenxin/.local/state/pylon/profiles/box-host/etc/ssl/certs")
         (string-contains update-start
                          "SSL_CERT_FILE=/home/wenxin/.local/state/pylon/profiles/box-host/etc/ssl/certs/ca-certificates.crt")
         (string-contains update-start
                          "GIT_SSL_CAINFO=/home/wenxin/.local/state/pylon/profiles/box-host/etc/ssl/certs/ca-certificates.crt")
         (string-contains update-start "(\"log-readers\")")
         (string-contains update-start "/var/log/pylon/auto-update.log")
         (string-contains update-stop "make-kill-destructor")
         (string-contains update-stop "#:grace-period 540"))))
(test-assert "pylon auto-update waits for box autostart before its first cycle"
  (let ((launch
         (object->string
          (gexp->approximate-sexp
           ((@@ (uraj services pylon) auto-update-wait-gexp)
            "/home/wenxin/.local/state/pylon/profiles/box-host/bin/pylon"
            "wenxin")))))
    (and (string-contains launch "/run/pylon/boxes-autostart-")
         (string-contains launch "(remaining 300)")
         (string-contains launch "execl")
         (string-contains launch "\"auto-update\" \"run\""))))
(define iso-user-services
  (with-environment-variables '(("TO_ISO" "1"))
    (operating-system-user-services
     (load (string-append (getcwd) "/env/guix/os/lappie.scm")))))
(test-assert "lappie live ISO omits pylon v2 boot services"
  (not (any (lambda (s)
              (let ((kind (service-kind s)))
                (and (service-type? kind)
                     (memq (service-type-name kind)
                           '(pylon-boxes pylon-logs pylon-agent-connect)))))
            iso-user-services)))
(test-equal "desktop broker waits for keyring initialization"
  '(home-ready gnome-keyring-secrets)
  (shepherd-service-requirement (lookup home-services 'paseo-broker)))
(test-assert "Home readiness is checked on demand, including retries"
  (let ((ready (lookup home-services 'home-ready)))
    (and ready
         (shepherd-service-one-shot? ready)
         (not (shepherd-service-auto-start? ready)))))
(test-equal "desktop daemon waits for broker"
  '(paseo-broker)
  (shepherd-service-requirement (lookup home-services 'paseo)))
(for-each
 (lambda (name)
   (test-assert (format #f "~a forces the configured desktop askpass" name)
     (string-contains
      (object->string (gexp->approximate-sexp
                       (shepherd-service-start (lookup home-services name))))
      "SSH_ASKPASS_REQUIRE=force")))
 '(paseo paseo-broker))
(define boot-os
  (desktop-base-os target-user (plain-file "test.pub" "") #:paseo-at-boot? #t))
(test-equal "boot desktop has one system Paseo service"
  1 (count (lambda (s) (eq? (service-kind s) paseo-service-type))
           (operating-system-user-services boot-os)))
(define boot-home-services
  (home-shepherd-configuration-services
   (service-value
    (fold-services
     (home-environment-services
      (desktop-home-environment target-user #:paseo-at-boot? #t))
     #:target-type home-shepherd-service-type))))
(test-assert "boot desktop Home never starts a second daemon or broker"
  (and (not (lookup boot-home-services 'paseo))
       (not (lookup boot-home-services 'paseo-broker))
       (not (lookup boot-home-services 'home-ready))))
(define foreign-services
  (parameterize ((%home-target (fake-foreign-target '() #t)))
    (home-shepherd-configuration-services
     (service-value
      (fold-services
       (home-environment-services
        (home-environment (services (niri-desktop-home-services))))
       #:target-type home-shepherd-service-type)))))
(test-equal "foreign broker uses the existing session, not Guix keyring"
  '(dbus graphical-session)
  (shepherd-service-requirement (lookup foreign-services 'paseo-broker)))
(test-assert "foreign Home starts Paseo and leaves keyring to the host"
  (and (lookup foreign-services 'paseo)
       (not (lookup foreign-services 'gnome-keyring-secrets))
       (not (lookup foreign-services 'home-ready))))
(define unmanaged-home
  (parameterize ((%home-target (fake-foreign-target '() #t))
                 (%paseo-setup #f))
    (home-environment (services (niri-desktop-home-services)))))
(define unmanaged-services
  (home-shepherd-configuration-services
   (service-value
    (fold-services (home-environment-services unmanaged-home)
                   #:target-type home-shepherd-service-type))))
(test-assert "unmanaged Home runs no Paseo daemon or broker"
  (and (not (lookup unmanaged-services 'paseo))
       (not (lookup unmanaged-services 'paseo-broker))))
(define (home-files home)
  (service-value
   (fold-services (home-environment-services home)
                  #:target-type home-files-service-type)))
(test-assert "unmanaged Home installs no Paseo broker files"
  (not (assoc ".local/bin/paseo-broker" (home-files unmanaged-home))))
;; Paseo's shared OpenCode server serves every workspace, which one project
;; container cannot hold; an app-managed Paseo must find the real binary.
(test-assert "unmanaged Home leaves OpenCode to the host"
  (not (assoc ".local/bin/opencode" (home-files unmanaged-home))))
(test-assert "managed Home installs the contained OpenCode launcher"
  (assoc ".local/bin/opencode"
         (home-files
          (parameterize ((%home-target (fake-foreign-target '() #t)))
            (home-environment (services (niri-desktop-home-services)))))))
;; The provider settings are written by a home-activation service named
;; paseo-settings (see (uraj home paseo)); verify both directions.
(define (paseo-settings-service? s)
  (let ((kind (service-kind s)))
    (and (service-type? kind)
         (eq? (service-type-name kind) 'paseo-settings))))
(parameterize ((%home-target (fake-foreign-target '() #t)))
  (test-assert "managed Home activates the Paseo settings"
    (any paseo-settings-service? (niri-desktop-home-services)))
  (test-assert "unmanaged Home drops the Paseo settings activation"
    (not (any paseo-settings-service?
               (parameterize ((%paseo-setup #f))
                 (niri-desktop-home-services))))))

(define failures (test-runner-fail-count (test-runner-current)))
(test-end "desktop-session-lifecycle")
(exit (if (zero? failures) 0 1))
