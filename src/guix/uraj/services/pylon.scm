;;; Boot-time Shepherd entry points for contained-agent-v2 host Paseo and boxes.
(define-module (uraj services pylon)
  #:use-module (gnu services)
  #:use-module (gnu services shepherd)
  #:use-module (gnu system accounts)
  #:use-module (guix gexp)
  #:autoload (pylon services agent-connect) (pylon-agent-connect-shepherd-service)
  #:autoload (pylon services host-ssh) (pylon-host-ssh-shepherd-service)
  #:use-module (uraj services logs)
  #:export (pylon-box-services
            pylon-agent-connect-service))

(define (ensure-pylon-runtime-gexp user)
  "Return a gexp that creates /run/pylon/<uid> owned by USER with mode 0700."
  #~(let* ((account (getpwnam #$user))
           (uid (passwd:uid account))
           (gid (passwd:gid account))
           (directory (string-append "/run/pylon/" (number->string uid))))
      (unless (file-exists? "/run/pylon")
        (mkdir "/run/pylon" #o755))
      (unless (eq? 'directory (stat:type (lstat "/run/pylon")))
        (error "Refusing non-directory /run/pylon"))
      (chown "/run/pylon" 0 0)
      (chmod "/run/pylon" #o755)
      (unless (file-exists? directory)
        (mkdir directory #o700))
      (unless (eq? 'directory (stat:type (lstat directory)))
        (error "Refusing non-directory runtime path" directory))
      (chown directory uid gid)
      (chmod directory #o700)))

(define (pylon-agent-connect-service account uid boxes)
  "Run the Weixin receiver for BOXES independently of Paseo and box autostart."
  (let* ((user (user-account-name account))
         (receiver (pylon-agent-connect-shepherd-service
                    user uid (user-account-group account)
                    (user-account-home-directory account) boxes)))
    (simple-service
     'pylon-agent-connect shepherd-root-service-type
     (list
      (shepherd-service
       (inherit receiver)
       (start
        #~(lambda args
            ;; The receiver may start before any other pylon service.
            #$(ensure-pylon-runtime-gexp user)
            (apply #$(shepherd-service-start receiver) args))))))))

(define pylon-update-autostart-wait-seconds 300)
;; fast_forward defers SIGTERM across up to eight 60-second Git operations
;; on recovery paths, plus cleanup margin.
(define pylon-update-stop-grace-period 540)

(define (pylon-autostart-marker-gexp user)
  "Return a gexp for USER's per-boot box autostart completion marker.
The marker lives in root-owned /run/pylon so USER cannot replace it."
  #~(let* ((account (getpwnam #$user))
           (uid (passwd:uid account)))
      (string-append "/run/pylon/boxes-autostart-"
                     (number->string uid) ".done")))

(define (auto-update-wait-gexp pylon user)
  "Return a gexp that waits for USER's boot autostart attempt, then execs PYLON."
  #~(begin
      (let* ((marker #$(pylon-autostart-marker-gexp user)))
        (let loop ((remaining #$pylon-update-autostart-wait-seconds))
          (unless (or (file-exists? marker) (zero? remaining))
            (sleep 1)
            (loop (- remaining 1)))))
      (execl #$pylon "pylon" "auto-update" "run")))

(define (auto-update-program pylon user)
  (program-file "pylon-auto-update"
                (auto-update-wait-gexp pylon user)))

(define* (pylon-box-services account
                             #:key (host-ssh-uid #f)
                             (listen #f)
                             (embedded-home? #t)
                             (auto-update? #t)
                             (box-groups '()))
  "Return System Shepherd and log services running ACCOUNT's independently
deployed pylon v2 host Paseo daemon, one-shot box autostart, and optionally
the host SSH listener (when HOST-SSH-UID is given) and periodic host
auto-update (when AUTO-UPDATE? is true).  The SSH listener checks ACCOUNT's
actual UID against HOST-SSH-UID at startup.  Only wait for Home when
EMBEDDED-HOME? is true.  BOX-GROUPS are the extra groups for box autostart."
  (let* ((user (user-account-name account))
         (group (user-account-group account))
         (home (user-account-home-directory account))
         (log-groups (if (member "log-readers"
                                 (user-account-supplementary-groups account))
                         '("log-readers")
                         '()))
         (profile (string-append home "/.local/state/pylon/profiles/box-host"))
         (pylon (string-append profile "/bin/pylon"))
         (certs (string-append profile "/etc/ssl/certs"))
         (host-cmd (append (list pylon "paseo-host")
                           (if listen (list "--listen" listen) '())
                           '("run")))
         (autostart-requirements
          (append '(paseo-host-v2 cgroups2-fs-owner)
                  (if host-ssh-uid '(pylon-host-ssh) '())))
         ;; /run/privileged/bin must precede /run/current-system/profile/bin so
         ;; rootless Podman finds setuid newuidmap/newgidmap rather than shadow's
         ;; unprivileged copies in the system profile.
         (env (list (string-append "HOME=" home)
                    (string-append "USER=" user)
                    (string-append "LOGNAME=" user)
                    "PATH=/run/privileged/bin:/run/current-system/profile/bin"))
         ;; The box-host profile provides Git, gh and CA certificates outside bwrap.
         (auto-env (list (string-append "HOME=" home)
                         (string-append "USER=" user)
                         (string-append "LOGNAME=" user)
                         (string-append "PATH=" profile "/bin:"
                                        home "/.guix-home/profile/bin:"
                                        "/run/current-system/profile/bin")
                         (string-append "SSL_CERT_DIR=" certs)
                         (string-append "SSL_CERT_FILE=" certs "/ca-certificates.crt")
                         (string-append "GIT_SSL_CAINFO=" certs "/ca-certificates.crt"))))
    (list
     (simple-service 'pylon-logs service-log-service-type
                     (list (service-log (name "pylon"))))
     (simple-service
      'pylon-boxes shepherd-root-service-type
      (append
       (if host-ssh-uid
           (list (pylon-host-ssh-shepherd-service user host-ssh-uid group home))
           '())
       (list
        (shepherd-service
         (provision '(paseo-host-v2))
         (documentation "Run pylon's host Paseo daemon in bubblewrap.")
         (requirement '(user-processes networking guix-daemon))
         (respawn? #t)
         (start
          #~(lambda args
              #$(ensure-pylon-runtime-gexp user)
              (apply (make-forkexec-constructor
                      '#$host-cmd
                      #:user #$user
                      #:group #$group
                      #:supplementary-groups '#$log-groups
                      #:directory #$home
                      #:file-creation-mask #o077
                      #:environment-variables '#$env
                      #:log-file "/var/log/pylon/paseo-host-v2.log")
                     args)))
         (stop #~(make-kill-destructor)))
        (shepherd-service
         (provision '(pylon-boxes-autostart))
         (documentation "Start boxes listed in ~/.config/pylon/host.toml at boot.")
         (requirement autostart-requirements)
         (one-shot? #t)
         (modules '((shepherd service) (fibers channels) (ice-9 receive)))
         (start
          #~(lambda _
              #$(ensure-pylon-runtime-gexp user)
              (let ((marker #$(pylon-autostart-marker-gexp user)))
                (define (mark-done)
                  (call-with-output-file marker
                    (lambda (port)
                      (display "completed\n" port)))
                  (chmod marker #o644))
                (when (file-exists? marker)
                  (delete-file marker))
                ;; get-message suspends this fiber until autostart exits.  Do not
                ;; use dynamic-wind: fibers run its exit guard on suspension.
                (catch #t
                  (lambda ()
                    (receive (pid reply)
                        (start-command
                         (list #$pylon "box" "autostart")
                         #:user #$user
                         #:group #$group
                         #:supplementary-groups '#$box-groups
                         #:directory #$home
                         #:file-creation-mask #o022
                         #:environment-variables '#$env
                         #:log-file "/var/log/pylon/boxes-autostart.log")
                      (let ((ok (zero? (get-message reply))))
                        (mark-done)
                        ok)))
                  (lambda _
                    (mark-done)
                    #f)))))
         (stop #~(const #f))))
       (if auto-update?
           (list
            (shepherd-service
             (provision '(pylon-auto-update))
             (documentation "Refresh the managed pylon checkout and agent policy every five minutes.")
             (requirement
              (if embedded-home?
                  (list 'user-processes 'networking
                        (string->symbol (string-append "guix-home-" user)))
                  '(user-processes networking)))
             (respawn? #t)
             (start
              #~(lambda args
                  #$(ensure-pylon-runtime-gexp user)
                  (apply (make-forkexec-constructor
                          (list #$(auto-update-program pylon user))
                          #:user #$user
                          #:group #$group
                          #:supplementary-groups '#$log-groups
                          #:directory #$home
                          #:file-creation-mask #o077
                          #:environment-variables '#$auto-env
                          #:log-file "/var/log/pylon/auto-update.log")
                         args)))
             (stop #~(make-kill-destructor
                      #:grace-period #$pylon-update-stop-grace-period))))
           '()))))))
