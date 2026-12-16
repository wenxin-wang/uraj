(define-module (uraj home llm)
  #:use-module (gnu home)
  #:use-module (gnu home services)
  #:use-module (gnu home services shepherd)
  #:use-module (gnu packages version-control)
  #:use-module (gnu packages ssh)
  #:use-module (gnu packages base)
  #:use-module (gnu packages bash)
  #:use-module (gnu packages guile)
  #:use-module (gnu packages containers)
  #:use-module (gnu packages python)
  #:use-module (gnu services)
  #:use-module (guix gexp)
  #:use-module (guix profiles)
  #:use-module (ice-9 match)
  #:use-module (srfi srfi-1)
  #:use-module (uraj common basic-services)
  #:use-module (uraj common context)
  #:use-module (uraj common agent-secrets)
  #:use-module (uraj utils gexp)
  #:use-module (uraj home paseo-broker)
  #:use-module (uraj home paseo)
  #:use-module (uraj packages llm)
  #:use-module (uraj utils file path)
  #:export (home-agent-skills-service-type
            agent-common-services
            agent-desktop-services agent-headless-services contained-agent
            contained-podman-service))

;;; Agent skills: a list of (NAME DIRECTORY) entries, DIRECTORY being a
;;; file-like skill directory containing SKILL.md (use file-append to pick a
;;; sub-directory of a package or origin).  Each skill is linked as NAME into
;;; every directory below, straight to the store rather than through
;;; ~/.agents/skills, so no link depends on another.  Only individual skills
;;; are linked: the directories themselves stay writable for skills installed
;;; by hand, e.g. with `npx skills add' while trying one out.
(define %agent-skill-directories
  ;; Codex and other agents following the shared convention, then Claude Code.
  '(".agents/skills" ".claude/skills"))

(define (agent-skills-home-files skills)
  (append-map
   (match-lambda
     ((name directory)
      (map (lambda (parent)
             (list (string-append parent "/" name) directory))
           %agent-skill-directories)))
   skills))

(define home-agent-skills-service-type
  (service-type
   (name 'home-agent-skills)
   (extensions
    (list (service-extension home-files-service-type
                             agent-skills-home-files)))
   (compose concatenate)
   (extend append)
   (default-value '())
   (description "Link skill directories for coding agents into their skill
search paths.")))

;;; Tools used by agents belong in both Home and contained-agent.  Keep package
;;; objects here so the container uses the same build as Home and its skills,
;;; without resolving package names through the runtime Guix channels.
(define %agent-tool-packages
  (list agent-browser))

(define %agent-tools-profile
  ;; gh-git-credential replaces github-cli in the container only: it would
  ;; take the host's own gh login out of use.  So does the browser-profile
  ;; that forks the host's published logins.
  (profile (content (packages->manifest
                     (cons* gh-git-credential contained-browser-profile
                            %agent-tool-packages)))))

(define %agent-tools-manifest
  (scheme-file "agent-tools-manifest.scm"
    #~(begin
        (use-modules (guix profiles))
        (profile-manifest #$%agent-tools-profile))))

(define llm-agent-packages
  (append %agent-tool-packages
          (list browser-profile claude-code codex opencode-bin
                pi-coding-agent qoder-cli)))

(define %agent-skills
  ;; For contained agents: browser tasks fork the host's logins.
  `(("agent-browser"
     ,(local-file (project-path "scripts/contained-agent/skills/agent-browser")
                  #:recursive? #t))))

(define (agent-common-services)
  "Return the coding agents, their skills and dotfiles, shared by desktop
Homes and the headless Homes."
  (cons*
   (simple-service 'llm-agent-packages
                   home-profile-service-type
                   llm-agent-packages)
   (service home-agent-skills-service-type %agent-skills)
   (my-dotfiles-services (list (project-path "env/dotfiles/llm")))))

;;; contained-agent: each agent runs in a per-project `guix shell
;;; --container' (see (uraj bin contained-agent)).  Specs are data; ~ is the
;;; home directory.
(define %contained-agent-specs
  #~(list
     (cons "opencode"
           `((program . #$(file-append opencode-bin "/bin/opencode"))
             (overlay "~/.config/opencode" "~/.local/share/opencode"
                      "~/.local/state/opencode")
             (persist "~/.local/share/opencode/"
                      "~/.local/state/opencode/")
             (preserve "OPENAI_.*" "ANTHROPIC_.*" "GEMINI_API_KEY"
                       "OPENROUTER_API_KEY")))
     (cons "pi"
           (pi-spec #$(file-append pi-coding-agent "/bin/pi")))
     (cons "codex"
           (codex-spec #$(file-append codex "/bin/codex")))
     ;; Everything under ~/.claude is the session's own but for the
     ;; transcripts, memory and history it persists.  ~/.claude.json
     ;; (project trust, MCP servers...) starts from the host's and is
     ;; dropped too.
     (cons "claude"
           `((program . #$(file-append claude-code "/bin/claude"))
             (overlay "~/.claude")
             (persist "~/.claude/projects/" "~/.claude/sessions/"
                      "~/.claude/session-env/" "~/.claude/file-history/"
                      "~/.claude/paste-cache/" "~/.claude/todos/"
                      "~/.claude/plans/" "~/.claude/tasks/"
                      "~/.claude/history.jsonl")
             (seed "~/.claude.json")
             (preserve "CLAUDE_.*" "ANTHROPIC_.*")))))

(define %contained-agent-common
  ;; Long-term memory is read-only: one prompt injection written there would
  ;; reach every later session.
  '((share "~/.llm-memory")
    ;; Paseo sends Codex localImage paths below its private TMPDIR. Keep the
    ;; same path in both namespaces, including files uploaded after launch.
    ;; File attachments live in uploads; expose only that subtree of the
    ;; otherwise private Paseo state.
    ;; Of the host's Git configuration, only the identity in
    ;; ~/.gitconfig.local: the rest is preferences, and applications write
    ;; ~/.gitconfig.  The container writes a ~/.gitconfig of its own.
    ;; Shared agent files (skills in ~/.agents) and ~/.local/share/agent-policies
    ;; are read-only for the same reason as long-term memory.
    (expose "~/.cache/paseo-tmp" "~/.paseo/uploads"
            "~/src" "~/.llm-wiki" "~/.gitconfig.local"
            "~/.agents" "~/.local/share/agent-policies")
    (preserve "TERM" "COLORTERM" "LANG" "LC_.*" "NO_COLOR" "PASEO_.*"
              "RUST_LOG")))

(define %contained-agent-packages
  ;; bubblewrap provides bwrap for Codex's own command sandbox and overlays.
  ;; Keep common scripting, download and archive tools available to every agent.
  ;; python-wrapper supplies both python and python3.  gh comes with the
  ;; agent tools.  Pi needs fd on PATH to avoid downloading it each session.
  '("bash" "bc" "bubblewrap" "bzip2" "coreutils" "curl" "diffutils" "direnv"
    "fd" "file" "findutils" "gawk" "git" "git-lfs" "grep" "gzip" "jq" "less"
    "nss-certs" "patch" "perl" "procps" "python-wrapper" "ripgrep" "sed" "tar"
    "unzip" "wget" "which" "xz" "zip"))

(define %contained-podman-launcher
  ;; Shared by sessions, podman-stop and the host service.
  #~(list #$(file-append python "/bin/python3")
          #$(local-file (project-path "src/python/uraj/contained_podman.py"))
          "--podman" #$(file-append podman "/bin/podman")))

(define contained-podman-service
  ;; The shared outer engine for persistent project Podman runtimes, which
  ;; also stops idle ones.  It must run outside the Paseo broker's
  ;; supervisor namespace, which lacks the subordinate-ID helpers.
  (program-file
   "contained-podman-service"
   #~(let ((launcher #$%contained-podman-launcher))
       (apply execl (car launcher) (append launcher '("--host-service"))))))

(define* (contained-podman-home-services #:key (requirements '()))
  "Run the host Podman service in user Shepherd, beside a Home-started
broker.  Boot deployments start it through the root Shepherd instead."
  (list
   (simple-service 'contained-podman home-shepherd-service-type
     (list (shepherd-service
            (provision '(contained-podman))
            (requirement requirements)
            (documentation "Serve persistent project Podman runtimes.")
            (modules '((shepherd support)))
            (start #~(make-forkexec-constructor
                      (list #$contained-podman-service)
                      #:log-file (in-vicinity %user-log-dir
                                              "contained-podman.log")))
            (stop #~(make-kill-destructor)))))))

(define contained-agent
  (program-file
   "contained-agent"
   (with-extensions (list guile-json-4)
     (with-uraj-modules '((uraj bin contained-agent))
       #~(begin
           (use-modules (uraj bin contained-agent))
           (contained-agent-main (command-line)
                                 #:agents #$%contained-agent-specs
                                 #:common '#$%contained-agent-common
                                 #:packages
                                 (cons (string-append "--manifest="
                                                      #$%agent-tools-manifest)
                                       '#$%contained-agent-packages)
                                 #:ssh-tools
                                 (list (cons 'ssh-agent #$(file-append openssh "/bin/ssh-agent"))
                                       (cons 'ssh-add #$(file-append openssh "/bin/ssh-add"))
                                       (cons 'sha256sum #$(file-append coreutils "/bin/sha256sum"))
                                       (cons 'bash #$(file-append bash-minimal "/bin/bash")))
                                 #:podman-launcher #$%contained-podman-launcher
                                 #:browser-snapshots
                                 "~/.local/state/agent-browser/published"
                                 #:render-nodes "/dev/dri"
                                 #:git #$(file-append git "/bin/git")
                                 #:github-secrets #$(github-token-directory)
                                 #:projects-secret
                                 #$(sandbox-policy-secret 'contained-agent)))))))

(define (contained-agent-link name)
  ;; A store item that is itself a link, so every name resolves to the one
  ;; program.
  (computed-file name #~(symlink #$contained-agent #$output)))

(define* (contained-agent-home-files #:key (contained-opencode? #t))
  "Return the agent launchers installed in ~/.local/bin.  Paseo runs one
OpenCode server for every workspace, and an app-managed Paseo resolves its
built-in provider through PATH; with no broker, leave the profile's real
binary in place instead of this single-project wrapper."
  `((".local/bin/contained-agent" ,contained-agent)
    ,@(if contained-opencode?
          `((".local/bin/opencode" ,(contained-agent-link "opencode")))
          '())
    (".local/bin/pi" ,(contained-agent-link "pi"))
    (".local/bin/codex" ,(contained-agent-link "codex"))
    (".local/bin/claude" ,(contained-agent-link "claude"))))

(define llm-desktop-packages
  (list paseo))

(define (agent-headless-services)
  "Install agents and Paseo in the existing user's Home, without desktop apps
or a second user Shepherd broker. Agent settings remain user-managed."
  (append
   (agent-common-services)
   (paseo-broker-home-services %home-launcher #:autostart? #f)
   (paseo-home-services #:desktop? #f)
   (list
    (simple-service 'paseo-cli home-profile-service-type (list paseo))
    (simple-service 'contained-agent home-files-service-type
      (contained-agent-home-files)))))

(define (agent-desktop-services)
  "Return the desktop agent services.  The managed Paseo stack (broker,
daemon service and settings activation) follows %PASEO-SETUP: when it is
#f the Paseo app runs its own daemon on the host and owns its provider
settings."
  (let ((setup (%paseo-setup)))
    (append
     (agent-common-services)
     (if setup
         (append
          (paseo-broker-home-services
           %home-launcher
           #:autostart? (paseo-setup-autostart? setup)
           #:requirements (if (home-target-foreign? (current-home-target))
                              '(dbus graphical-session)
                              '(home-ready gnome-keyring-secrets))
           #:askpass? #t)
          (paseo-home-services
           #:autostart? (paseo-setup-autostart? setup))
          (if (paseo-setup-autostart? setup)
              (contained-podman-home-services
               #:requirements (if (home-target-foreign? (current-home-target))
                                  '()
                                  '(home-ready)))
              '()))
         '())
     (list
      (simple-service 'llm-desktop-packages
                      home-profile-service-type
                      llm-desktop-packages)
      (simple-service 'contained-agent
                      home-files-service-type
                      (contained-agent-home-files
                       #:contained-opencode? (if setup #t #f)))))))
