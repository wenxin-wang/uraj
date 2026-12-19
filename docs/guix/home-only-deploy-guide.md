# Home-only deployment on lappie and hypie

## One machine configuration, two outputs

`env/guix/os/lappie.scm`, `hypie.scm` and `storie.scm` accept
`OS_DEPLOY_TARGET`:

| Value | Output |
|---|---|
| unset or `system` | Complete operating system (unchanged) |
| `home` | The actual embedded Home environment |

The Home target extracts the already-configured Home from the final OS service
graph. It does not recreate the desktop configuration or copy its arguments.
It refuses zero or multiple embedded Homes rather than choosing an account
implicitly. `TO_ISO` cannot be combined with the Home target.

## Build and activate

On lappie, [initialize the pylon submodule](deploy-guide.md#lappie) in the
selected checkout first. Evaluating the embedded Home also loads the System
service definitions.

On the target host, run as the account owning the embedded Home (`wenxin`)
without sudo. From the root of the selected checkout, preview the changes
first. To activate them, use the same configuration path without `--dry-run`.
On hypie, replace `lappie.scm` with `hypie.scm` in both commands.

```sh
uraj-home-reconfigure env/guix/os/lappie.scm --dry-run
uraj-home-reconfigure env/guix/os/lappie.scm
```

With no arguments, `uraj-home-reconfigure` always uses `~/src/uraj`, even
when run from another worktree. It selects `env/guix/os/$(hostname).scm`
there if present and falls back to `env/guix/os/home.scm` otherwise.
The Maak task sets `OS_DEPLOY_TARGET=home` for the Guix subprocess only.

The equivalent direct command is in the
[command quick reference](deploy-guide.md#命令速查). Keep the environment
assignment local to the command instead of exporting it in your shell: a later
System deployment must evaluate the default `system` target.

## What changes, and what does not

This is a normal, complete Guix Home reconfiguration, not a temporary overlay
and not a Paseo-only update. It updates the Home profile, managed files and
activation actions; it does not replace arbitrary files in `~/` or deploy the
kernel, bootloader or System services. Existing system-provisioned secrets,
permissions and dependencies must already be compatible with the new Home.
Changes to those prerequisites still need System reconfiguration.

The active Home can temporarily differ from the Home embedded in the current
System generation. That is not inherently an invalid state, but a later System
activation (including boot-time Home activation) can restore that generation's
Home. Once validated, deploy the System from the same source revision and
channel lock to synchronize the formal machine configuration. Avoid concurrent
Home/System deployment.

Existing shells and running services may retain their previous environment or
loaded definitions. Do not assume activation restarts everything, or that a
simple restart necessarily reloads a changed Shepherd definition. In particular:

- On lappie, the desktop Paseo instance may need a reload or restart after
  Home activation. The v2 host daemon and SSH listener use System Shepherd
  and require a System deployment to change their definitions.
- hypie's Paseo stack is system-managed. Home-only deployment updates its Home
  configuration but **does not replace the system daemon/broker definitions**.
  Use a System deployment for those.
- Restarting Paseo/broker can interrupt agent executions. Do it from a host
  terminal after active work has finished, not from the affected agent session.

## Recovery

Before deploying, record the current Home generations with
`guix home list-generations` and preserve any important mutable configuration.
`guix home roll-back` can reactivate the previous Home generation if one exists,
but is not a transaction that undoes every activation-script side effect or
restores running process state. Embedded System activation and standalone Home
deployment need not have identical generation histories: do not assume the
previous standalone Home generation is the currently deployed System's Home.

For a known configuration, rerun Home reconfigure from the known-good source
revision and lock, or normally deploy the known-good System. Provider settings
merged into writable files may require a separate backup/restore.
