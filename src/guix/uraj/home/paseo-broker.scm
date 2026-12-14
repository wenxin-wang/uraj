(define-module (uraj home paseo-broker)
  #:use-module (gnu home services)
  #:use-module (gnu home services shepherd)
  #:use-module (gnu packages commencement)
  #:use-module (gnu packages linux)
  #:use-module (gnu packages python)
  #:use-module (gnu packages version-control)
  #:use-module (gnu services)
  #:use-module (gnu services shepherd)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module (guix build-system trivial)
  #:use-module ((guix licenses) #:prefix license:)
  #:use-module (uraj utils file path)
  #:use-module (uraj packages ssh)
  #:use-module (uraj packages llm)
  #:export (paseo-broker-home-services paseo-broker-bundle
            broker-program %home-launcher paseo-broker-clients supervisor
            paseo-askpass-environment))

(define supervisor
  (computed-file
   "paseo-agent-supervisor"
   (with-imported-modules '((guix build utils))
     #~(begin
         (use-modules (guix build utils))
         (setenv "PATH" #$(file-append gcc-toolchain "/bin"))
         (invoke #$(file-append gcc-toolchain "/bin/gcc")
                 "-isystem" #$(file-append linux-libre-headers "/include")
                 "-Wall" "-Wextra" "-Werror" "-O2"
                 #$(local-file (project-path "src/c/uraj/paseo/agent-supervisor.c"))
                 "-o" #$output)))))

(define broker-source
  (local-file (project-path "src/python/uraj/paseo/broker.py")))

(define branch-gc-program
  (program-file
   "paseo-branch-gc"
   #~(begin
       (setenv "PATH" (string-append #$(file-append git "/bin") ":"
                                    #$(file-append gh-git-credential "/bin") ":"
                                    (or (getenv "PATH") "")))
       (apply execl #$(file-append python "/bin/python3") "python3"
              #$(local-file (project-path "src/python/uraj/paseo/branch_gc.py"))
              (cdr (command-line))))))

(define %home-launcher
  ;; Home's link, not a store item: it is resolved for each execution, so a
  ;; Home reconfigure reaches new sessions without restarting the broker.
  #~(string-append (getenv "HOME") "/.local/bin/contained-agent"))

(define (broker-program launcher)
  "Return the broker, running LAUNCHER, a file-like object or a gexp evaluating
to a file name."
  (program-file
   "paseo-broker"
   #~(let ((args (cdr (command-line))))
       (if (and (pair? args) (member (car args) '("status" "configure" "ssh-refresh")))
           (apply execl #$(file-append python "/bin/python3") "python3"
                  #$broker-source args)
           (apply execl #$(file-append python "/bin/python3") "python3"
                  #$broker-source "serve" "--shared-ssh"
                  "--supervisor" #$supervisor "--launcher" #$launcher
                  "--host-codex" #$(file-append codex "/bin/codex")
                  "--host-claude" #$(file-append claude-code "/bin/claude")
                  "--host-pi" #$(file-append pi-coding-agent "/bin/pi")
                  "--host-opencode" #$(file-append opencode-bin "/bin/opencode")
                  "--host-antigravity" #$(file-append antigravity-cli "/bin/agy")
                  "--branch-gc" #$branch-gc-program
                  (if (and (pair? args) (string=? (car args) "serve"))
                      (cdr args) args))))))

(define* (provider-client provider #:optional (tier "daily"))
  (program-file
   (string-append "paseo-" provider "-" tier)
   #~(apply execl #$(file-append python "/bin/python3") "python3"
            #$broker-source "client" "--tier" #$tier #$provider (cdr (command-line)))))

(define paseo-broker-clients
  (package
    (name "paseo-broker-clients")
    (version "1")
    (source #f)
    (build-system trivial-build-system)
    (arguments
     (list #:builder
           #~(begin
               (mkdir #$output)
               (mkdir (string-append #$output "/bin"))
               #$@(map
                   (lambda (entry)
                     #~(symlink #$(provider-client (car entry) (cadr entry))
                                (string-append #$output "/bin/" #$(caddr entry))))
                   '(("codex" "daily" "paseo-codex")
                     ("claude" "daily" "paseo-claude")
                     ("codex" "daily" "paseo-codex-daily")
                     ("codex" "system" "paseo-codex-system")
                     ("codex" "host" "paseo-codex-host")
                     ("claude" "daily" "paseo-claude-daily")
                     ("claude" "system" "paseo-claude-system")
                     ("claude" "host" "paseo-claude-host")
                     ("pi" "daily" "paseo-pi-daily")
                     ("pi" "system" "paseo-pi-system")
                     ("pi" "host" "paseo-pi-host")
                     ("antigravity" "host" "paseo-antigravity-host")
                     ;; Paseo's shared OpenCode server fits no project
                     ;; container.
                     ("opencode" "host" "paseo-opencode-host"))))))
    (home-page "https://paseo.sh")
    (synopsis "Paseo host broker clients")
    (description "Connect Paseo providers to the same-user execution broker.")
    (license license:gpl3+)))

;; Only host-side preparation receives the desktop's Secret Service access.
;; Explicit values take precedence over stale inherited askpass settings.
(define paseo-askpass-environment
  #~(cons* (string-append "SSH_ASKPASS="
                         #$(file-append ksshaskpass-with-qtkeychain
                                        "/bin/ksshaskpass"))
           "SSH_ASKPASS_REQUIRE=force"
           (filter (lambda (entry)
                     (not (or (string-prefix? "SSH_ASKPASS=" entry)
                              (string-prefix? "SSH_ASKPASS_REQUIRE=" entry))))
                   (environ))))

(define* (broker-shepherd-service program #:key (requirements '())
                                  (askpass? #f))
  (shepherd-service
   (provision '(paseo-broker))
   (requirement requirements)
   (documentation "Launch Paseo agents through owned PID namespaces.")
   (modules '((shepherd support) (srfi srfi-1) (srfi srfi-13)))
   (start #~(make-forkexec-constructor
             (list #$program)
             #:environment-variables #$(if askpass? paseo-askpass-environment
                                          #~(environ))
             #:log-file (in-vicinity %user-log-dir "paseo-broker.log")))
   (stop #~(make-kill-destructor))))

(define (paseo-broker-bundle launcher)
  "Build a trial bundle loadable by the user's existing Shepherd."
  (let* ((program (broker-program launcher))
         (definition (shepherd-service-file (broker-shepherd-service program))))
    (file-union
     "paseo-broker-bundle"
     `(("bin/paseo-broker" ,program)
       ("bin/paseo-branch-gc" ,branch-gc-program)
       ("libexec/paseo-broker/codex" ,(provider-client "codex"))
       ("libexec/paseo-broker/claude" ,(provider-client "claude"))
       ("share/paseo-broker/shepherd.scm"
        ,(scheme-file
          "paseo-broker-trial.scm"
          #~(begin
              (use-modules (shepherd service))
              (register-services (list (primitive-load #$definition))))))))))

(define* (paseo-broker-home-services launcher #:key (autostart? #t)
                                     (requirements '()) (askpass? #f))
  "Install broker clients in the Home profile and optionally a user service.
Boot deployments start the broker through the root Shepherd instead."
  (let ((program (broker-program launcher)))
    (append (list
     (simple-service 'paseo-broker-profile home-profile-service-type
       (list paseo-broker-clients))
     (simple-service 'paseo-broker-files home-files-service-type
       `((".local/bin/paseo-broker" ,program)
         (".local/bin/paseo-branch-gc" ,branch-gc-program)
         (".local/libexec/paseo-broker/codex" ,(provider-client "codex"))
         (".local/libexec/paseo-broker/claude" ,(provider-client "claude"))
         (".local/bin/paseo-broker-configure"
          ,(program-file
            "paseo-broker-configure"
            #~(apply execl #$(file-append python "/bin/python3") "python3"
                     #$broker-source "configure" (cdr (command-line))))))))
     (if autostart?
         (list (simple-service 'paseo-broker home-shepherd-service-type
                 (list (broker-shepherd-service
                        program #:requirements requirements #:askpass? askpass?))))
         '()))))
