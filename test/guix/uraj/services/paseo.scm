;;; guix repl -L src/guix -L src/guile test/guix/uraj/services/paseo.scm
(use-modules (gnu) (gnu home) (gnu home services)
             (gnu services) (gnu services shepherd)
             (gnu system accounts) (gnu system shadow)
             ((guix utils) #:select (with-environment-variables))
             (guix gexp) (guix packages) (srfi srfi-1) (srfi srfi-64)
             (uraj services logs) (uraj services paseo) (uraj services pylon)
             (uraj system home) (uraj home paseo)
             (uraj home paseo-broker))

(define (lookup all name)
  (find (lambda (s) (memq name (shepherd-service-provision s))) all))
(define (keyword-value expression keyword)
  (cadr (memq keyword expression)))
(define (services os)
  (shepherd-configuration-services
   (service-value (fold-services (operating-system-services os)
                                #:target-type shepherd-root-service-type))))
(unsetenv "TO_ISO")
(define storie (load (string-append (getcwd) "/env/guix/os/storie.scm")))
(define installed (services storie))
(define homes
  (service-value
   (find (lambda (s) (eq? (service-kind s) guix-home-with-environment-service-type))
         (operating-system-user-services storie))))
(define home (cadr (assoc "wenxin" homes)))
(define profile-packages
  (service-value (fold-services (home-environment-services home)
                                #:target-type home-profile-service-type)))

(test-begin "paseo")
(let* ((home-service (lookup installed 'guix-home-wenxin))
       (start (format #f "~s" (gexp->approximate-sexp
                               (shepherd-service-start home-service)))))
  (test-assert "system Home waits for activation exit status"
    (and (string-contains start "spawn-command")
         (string-contains start "zero?")
         (not (string-contains start "make-forkexec-constructor"))))
  (test-assert "system Home preserves the no-user-Shepherd activation flag"
    (string-contains start "GUIX_SYSTEM_IS_RUNNING_HOME_ACTIVATE=t")))
(test-assert "managed broker runs the launcher Home updates"
  (let ((home-files (service-value
                     (fold-services (home-environment-services home)
                                    #:target-type home-files-service-type))))
    (and (assoc ".local/bin/contained-agent" home-files)
         (string-contains
          (format #f "~s" (gexp->approximate-sexp %home-launcher))
          "/.local/bin/contained-agent"))))
(test-equal "daemon depends on host broker" '(paseo-broker)
  (shepherd-service-requirement (lookup installed 'paseo)))
(test-equal "storie broker waits for wenxin Home, not old data storage"
  '(cgroups2-fs-owner user-processes networking guix-daemon guix-home-wenxin)
  (shepherd-service-requirement (lookup installed 'paseo-broker)))
(for-each
 (lambda (name)
   (let* ((s (lookup installed name))
          (start (gexp->approximate-sexp (shepherd-service-start s))))
     (test-equal (format #f "~a runs as wenxin" name) "wenxin"
       (keyword-value start #:user))
     (test-equal (format #f "~a receives only its required groups" name)
       (if (eq? name 'paseo-broker)
           '(quote ("cgroup" "log-readers"))
           '(quote ("log-readers")))
       (keyword-value start #:supplementary-groups))
     (test-equal (format #f "~a uses wenxin Home" name) "/home/wenxin"
       (keyword-value start #:directory))
     (test-assert (format #f "~a starts at boot" name)
       (shepherd-service-auto-start? s))))
 '(paseo paseo-broker))
(test-assert "yy uses pylon v2 host daemon, box autostart and daily Weixin without host-ssh or auto-update"
  (and (not (lookup installed 'paseo-yy))
       (not (lookup installed 'guix-home-yy))
       (not (lookup installed 'pylon-host-ssh))
       (not (lookup installed 'pylon-auto-update))
       (let ((host-v2 (lookup installed 'paseo-host-v2))
             (autostart (lookup installed 'pylon-boxes-autostart))
             (receiver (lookup installed 'pylon-agent-connect)))
         (and host-v2
              (shepherd-service-respawn? host-v2)
              (not (shepherd-service-one-shot? host-v2))
              (equal? '(user-processes networking guix-daemon)
                      (shepherd-service-requirement host-v2))
              autostart
              (shepherd-service-one-shot? autostart)
              (equal? '(paseo-host-v2 cgroups2-fs-owner)
                      (shepherd-service-requirement autostart))
              receiver
              (shepherd-service-respawn? receiver)
              (equal? '(user-processes networking)
                      (shepherd-service-requirement receiver))))))
(for-each
 (lambda (name)
   (let* ((s (lookup installed name))
          (start (object->string (gexp->approximate-sexp (shepherd-service-start s)))))
     (test-assert (format #f "~a uses yy's profile without desktop groups" name)
       (and (shepherd-service-auto-start? s)
            (string-contains start "/home/yy/.local/state/pylon/profiles/box-host")
            (not (string-contains start "log-readers"))
            (not (string-contains start "video"))
            (not (string-contains start "cgroup"))
            (not (string-contains start "/home/wenxin"))))))
 '(paseo-host-v2 pylon-boxes-autostart pylon-agent-connect))
(test-assert "yy v2 loopback listener avoids wenxin's public 6767 listener"
  (let ((start (object->string
                (gexp->approximate-sexp
                 (shepherd-service-start (lookup installed 'paseo-host-v2))))))
    (and (string-contains start "\"paseo-host\" \"--listen\" \"127.0.0.1:6768\" \"run\"")
         (string-contains start "#:user \"yy\"")
         (string-contains start "#:group \"users\"")
         (string-contains start "#:supplementary-groups (quote ())")
         (string-contains start "#:directory \"/home/yy\"")
         (string-contains start "PATH=/run/privileged/bin:/run/current-system/profile/bin")
         (string-contains start "/var/log/pylon/paseo-host-v2.log"))))
(test-assert "yy autostart uses privileged helper PATH and pylon log directory"
  (let ((start (object->string
                (gexp->approximate-sexp
                 (shepherd-service-start (lookup installed 'pylon-boxes-autostart))))))
    (and (string-contains start "#:user \"yy\"")
         (string-contains start "#:group \"users\"")
         (string-contains start "#:supplementary-groups (quote ())")
         (string-contains start "#:directory \"/home/yy\"")
         (string-contains start "PATH=/run/privileged/bin:/run/current-system/profile/bin")
         (string-contains start "/var/log/pylon/boxes-autostart.log"))))
(test-assert "only daily receives Weixin under yy UID 2011"
  (let ((start (object->string
                (gexp->approximate-sexp
                 (shepherd-service-start (lookup installed 'pylon-agent-connect))))))
    (and (string-contains start "(getpwnam \"yy\")")
         (string-contains start "(getgrnam \"users\")")
         (string-contains start "\"/home/yy\"")
         (string-contains start "PYLON_RUNTIME_DIR=/run/pylon/2011")
         (string-contains start "#:user 2011")
         (string-contains start
                          "\"/home/yy/.config/pylon/agent-connect/config.toml\" \"--box=daily\")"))))
(let ((config (service-value
               (fold-services (operating-system-services storie)
                              #:target-type subids-service-type))))
  (for-each
   (lambda (label ranges)
     (let ((wenxin (find (lambda (r) (string=? "wenxin" (subid-range-name r))) ranges))
           (yy (find (lambda (r) (string=? "yy" (subid-range-name r))) ranges)))
       (test-assert (format #f "both users have dynamic rootless Podman ~a ranges" label)
         (and wenxin yy
              (not (subid-range-start wenxin))
              (not (subid-range-start yy))))))
   '("subuid" "subgid")
   (list (subids-configuration-subuids config)
         (subids-configuration-subgids config))))
(test-assert "storie registers /var/log/pylon with service-log-service-type"
  (member "/var/log/pylon"
          (map service-log-directory
               (service-value
                (fold-services (operating-system-services storie)
                               #:target-type service-log-service-type)))))
(test-assert "pylon-box-services omits guix-home requirement when embedded-home? is #f"
  (let* ((acc (user-account (name "yy") (group "users") (home-directory "/home/yy")))
         (svcs (append-map
                service-value
                (filter (lambda (s)
                          (eq? (service-type-name (service-kind s)) 'pylon-boxes))
                        (pylon-box-services acc
                                            #:embedded-home? #f
                                            #:auto-update? #t))))
         (updater (lookup svcs 'pylon-auto-update)))
    (and updater
         (equal? '(user-processes networking)
                 (shepherd-service-requirement updater)))))
(test-assert "storie live ISO omits pylon v2 boot services"
  (let ((iso-services
         (with-environment-variables '(("TO_ISO" "1"))
           (operating-system-user-services
            (load (string-append (getcwd) "/env/guix/os/storie.scm"))))))
    (not (any (lambda (s)
                (let ((kind (service-kind s)))
                  (and (service-type? kind)
                       (memq (service-type-name kind)
                             '(pylon-boxes pylon-logs pylon-agent-connect)))))
              iso-services))))
(test-assert "no old data mount preparation"
  (not (lookup installed 'paseo-preparation)))
(test-assert "no dedicated paseo account"
  (not (find (lambda (user) (string=? (user-account-name user) "paseo"))
             (operating-system-user-accounts storie))))
(for-each
 (lambda (name)
   (test-assert (string-append "wenxin profile contains " name)
     (find (lambda (package) (string=? (package-name package) name)) profile-packages)))
 '("paseo" "paseo-broker-clients" "codex" "claude-code"))
(let* ((account (user-account (name "test-user") (group "users")
                             (home-directory "/srv/test-home")))
       (config (paseo-user-configuration account)))
  (test-equal "project paths derive from target account Home"
    '("/srv/test-home/src" "/srv/test-home/Projects"
      "/srv/test-home/spaces"
      "/srv/test-home/.local/share/paseo/worktrees")
    ((@@ (uraj services paseo) paseo-roots) config))
  (test-equal "Home dependency derives from target account"
    '(user-processes networking guix-daemon guix-home-test-user)
    ((@@ (uraj services paseo) paseo-requirements) config)))
(test-assert "agents cannot request persistent broker state"
  ((@@ (uraj bin contained-agent) denied?)
   (string-append (getenv "HOME") "/.local/state/paseo-broker")))
(let* ((private "/nonexistent/private/paseo.yaml")
       (public (plain-file "public.yaml" "hosts: {}"))
       (setup (paseo-setup (public-config public) (private-config private)))
       (activation
        (parameterize ((%paseo-setup setup))
          (service-value (car (paseo-home-services #:desktop? #f)))))
       (expression (gexp->approximate-sexp activation)))
  (test-assert "public YAML remains a Guix file-like input"
    (eq? public (paseo-setup-public-config setup)))
  (test-equal "private YAML remains a runtime path" private
    (paseo-setup-private-config setup))
  (test-assert "activation receives public and private layers"
    (and (member "--public-config" expression)
         (string-contains (format #f "~s" expression) "--private-config")
         (string-contains (format #f "~s" expression) private))))
(define failures (test-runner-fail-count (test-runner-current)))
(test-end "paseo")
(exit (if (zero? failures) 0 1))
