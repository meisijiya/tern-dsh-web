# tern-dsh-web

A [Tern](https://tern.build) plugin that starts the [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)
Web UI on demand and opens it in a browser block.

![The DSH widget in the widget bar](docs/status-bar.png)

Clicking the `DSH` widget in the bottom widget bar opens a menu:

![The menu while the server is running](docs/menu-running.png)

When the server is stopped, the menu offers only what applies:

![The menu while the server is stopped](docs/menu-stopped.png)

## What it does

- **Open Web UI** — starts the server if it is not running, then opens it in a
  browser block **in a tab of its own**, named `DSH Web`. An already-healthy
  browser block is reused rather than stacked: the click brings its tab
  forward — giving it a tab of its own again when it no longer has one — and
  says `DSH Web is already open`.
- **Restart** — stops the server and starts it again.
- **Stop** — stops the server and releases the port.
- **Update to x.y.z** — stops the server, runs `npm i -g @deepseek-ai/dsh@x.y.z`,
  and starts it again on the new version. A newer version available is marked
  with `↑` on the widget.
- **Up to date** — shows the installed and the latest published version.
- **Free port 3080 and restart** — offered when something other than DSH holds
  the port. It names the process and its PID, asks before killing it, and only
  starts DSH once the port is actually free.

The widget reflects what is actually listening on the port: it turns from
`DSH running` back to `DSH` within seconds of the server going away, whether it
was stopped here or died on its own. A stop in flight says `DSH stopping`
until the processes are gone, and Restart and Stop stay available while it
runs. Hovering the widget shows the phase, the installed and published
versions, and — while the port is held — the program holding it.

## Install

```sh
tern plugin install https://github.com/meisijiya/tern-dsh-web
```

`tern plugin install` copies the package into Tern's plugins directory
(`tern plugin dir`, `%APPDATA%\Tern\plugins` on Windows) and reloads. The
plugin then loads in **every** window, whatever directory that window was
opened in — Tern loads its plugins directory globally, not per project.

Confirm it took:

```sh
tern plugin list      # must end with "ready"
```

The plugin offers a **DSH Web** widget. Tern shows a plugin's widget only once
the user places it: open the widget bar's editor (palette › **Edit widgets…**,
or the same button in Settings › Appearance) and add **DSH Web**. Until it is
placed the plugin is still reachable as the `DSH Web…` palette command. On a
Tern that predates `tern.chrome.widget`, the same state appears as a `DSH`
segment in the **Plugin segments** widget instead.

To remove it:

```sh
tern plugin remove dsh-web
```

## Working on it

The repository is the source; Tern's plugins directory holds an **installed
copy**. They are two separate trees, and the copy is what actually runs. So a
change needs two steps:

```sh
# 1. edit the repository, then commit
git add -A && git commit -m "fix: ..."

# 2. push the change into Tern's plugins directory
tern plugin install "D:/path/to/tern-dsh-web" --force
```

`--force` replaces an installed copy. Without it the command refuses to touch
one that is already there.

The repository keeps only sources. Nothing is written into it at runtime: the
server's log, its working directory and any plugin state live under Tern's own
plugin-data directory.

**Do not develop this with `tern plugin link`.** Linking runs the directory in
place instead of copying it, which makes it ambiguous which tree a running
window is using, and it records an absolute path that breaks the moment the
directory moves or the machine changes. Edit the repository, install the copy.

## Requirements

- Node.js on `PATH` — the plugin starts the server with `node`.
- npm — it is asked where the global install lives, and only when the
  remembered answer no longer holds the package.
- **A global install of DSH**, which is what the server runs:

```sh
npm i -g @deepseek-ai/dsh
```

There is no bundled or cached copy. The same install is what the `dsh` command
in your terminal runs, so a plugin you add with `dsh plugin add …` and the host
that loads it are always the same version of DSH. If the package is missing,
the plugin says so in a toast and leaves the server stopped rather than
downloading a second copy behind your back.

## Managing plugins

The server keeps its plugins in a profile, and the CLI addresses them by name:

```sh
dsh plugin --profile web add dshmarket     # a plugin, e.g. the marketplace
dsh plugin --profile web list              # what is installed
dsh plugin --profile web remove dshmarket
```

`--profile web` matches the server this plugin starts. Run these from a
terminal rather than from inside DSH itself, so a half-installed plugin cannot
take the agent down with it. A new plugin is picked up after a restart —
**Restart** in the menu.

## Where things live

| Path | What |
|---|---|
| `<tern plugin data>/dsh-web/dsh-web.log` | The server's stdout. Its first line is the access URL, with the token. |
| `$(npm root -g)/@deepseek-ai/dsh/` | The server. The same directory the `dsh` command resolves to. |

The log is truncated on every launch and removed on stop, so the token of a
stopped server can never be read back by mistake. The token changes on every
run and is not stored anywhere else.

## How the server is started

The server runs detached: it outlives the pane, the window and the plugin
reload, and no console window is opened for it. The plugin is a client of a
service that keeps running, not an owner of it — the only way to stop it is
the menu's **Stop**.

That is also why the token is read out of a log file rather than taken from
the process's output. `dsh web` prints its access URL — with a token — to
stdout only, and prints it once the server is listening, which is later than
the launcher has returned. The child process inherits the log file's own
descriptor, so the output keeps being written after the launcher is gone.

The global package is started as `node <npm root -g>/@deepseek-ai/dsh/lib/bin.js`
rather than through the `dsh.cmd` shim. A `.cmd` shim chains its commands with
`&`, which swallows a stdout redirect, and that redirect is the only way the
token gets recorded.

## Troubleshooting

**The widget says `DSH blocked`.** Something other than DSH holds port 3080 —
often a leftover helper whose parent process died, which keeps the socket and
answers with a status that is not DSH's. The menu names the holder and offers
**Free port 3080 and restart**; declining leaves it alone. If the holder is a
program you are actually using, close it normally instead of killing it.

**The widget said `DSH blocked` and then said `DSH running`.** That was a
false alarm: DSH's own server answers `404` for a moment after it binds the
port and before its Web UI is mounted. The plugin now asks the OS who holds the
port before it calls the port blocked, so a server that is still coming up
reads as `DSH starting`.

**The window said "Plugin error" when it opened.** The plugin used to start a
process while the window was still loading, and a call that takes longer than
the host allows is reported that way. Nothing was wrong with the install: the
plugin pauses for a few seconds and carries on. The load path now starts no
process at all, and the update check waits for the window to settle first.

**A start fails with "gave up waiting".** The log says why. `@deepseek-ai/dsh`
not installed globally is the usual case, and the message says so. `dsh web`
also writes its own logs under `~/.dsh/`.

**A start fails with a spawn error.** The launcher never ran, so the server was
never asked to start: `node` is not on `PATH`. Put Node.js on `PATH` and start
again.

**An update fails.** The server is left stopped rather than restarted on a
half-written install — run `npm i -g @deepseek-ai/dsh@<version>` yourself, see
what npm says, then start again.

**The version check says "checking…" forever.** The registry request failed.
The reason is shown in the toast.

**Installing the plugin fails with "the file is in use" (os error 32).** A
server started by an older version worked in the plugin's own folder, and a
process holds the folder it works in, so the folder could not be replaced.
Stop the server (**Stop** in the menu, or restart it — a server started now
works in the plugin-data directory and never holds the plugin's folder) and
install again.

## License

MIT. See [LICENSE](LICENSE).
