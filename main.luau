-- DSH Web — the status line carries a DSH button: click it for a menu that
-- opens, stops, restarts or updates the DeepSeek Harness Web UI.
--
-- The server is launched detached, on purpose. Run in a pane it would look
-- tidier, but that pane becomes a trap: closing it — the ordinary way to tidy
-- the window — takes the server down with it. Detached, the server outlives
-- every pane, the window and the plugin reload.
--
-- Detaching costs the token. `dsh web` prints its access URL, with a token, to
-- stdout and nowhere else, so the launch redirects stdout to a log file and the
-- token is read back out of that.

local PORT = 3080
local ORIGIN = "http://127.0.0.1:" .. PORT
local REGISTRY = "https://registry.npmjs.org/@deepseek-ai/dsh/latest"
local TOKEN_URL = "http://127%.0%.0%.1:" .. PORT .. "/%?token=%S+"

-- The server's own arguments. The package is started through `node <bin.js>`
-- rather than through the `dsh.cmd` shim: a shim chains its commands with `&`,
-- which swallows a stdout redirect, and the launch URL has to survive to be read
-- back.
local SERVER_ARGS = { "web", "--no-open" }

-- Where the detached server's stdout lands. Truncated on every launch so a
-- token from a previous run can never be mistaken for this one's.
local LOG_PATH = tern.plugin.data .. "/dsh-web.log"

-- The package the server runs, and the one a `dsh plugin add …` in a terminal
-- installs into: one global copy, so the plugin the user manages and the host
-- that loads it can never be two different versions.
local PACKAGE = "@deepseek-ai/dsh"

-- launch.mjs locates that global package, then starts it as a detached `node`
-- process with the log file as its own stdout descriptor. It comes back as soon
-- as the server is detached; the server itself outlives every pane, the window
-- and this plugin.
--
-- Its timeout has to cover a first start, since locating the package is a
-- synchronous `npm root -g` before the spawn.
local LAUNCHER = tern.plugin.dir .. "/launch.mjs"

local function launch_argv()
	return { "node", LAUNCHER, table.concat(SERVER_ARGS, " "), LOG_PATH }
end

local PROBE_TIMEOUT_MS = 1_500
local POLL_MS = 700
local READY_MS = 600_000
-- How often to re-check a phase this window did not change itself.
local HEARTBEAT_MS = 15_000
local HOLDER_TIMEOUT_MS = 8_000
local FREE_MAX_ROUNDS = 25
local STOP_POLL_MS = 400
local STOP_MAX_ROUNDS = 25
local FETCH_TIMEOUT_MS = 10_000
local PROCESS_TIMEOUT_MS = 30_000
-- The Web UI opens in a tab of its own. The host may create the block a
-- moment after the open returns, so the pane is looked for again once.
local OPEN_RETRY_MS = 120
-- The update check waits for the window to settle before it runs: the
-- reads and the process spawn it does belong nowhere near the load path.
local CHECK_DELAY_MS = 2_000

local STOPPED, STARTING, RUNNING, BLOCKED, STOPPING = "stopped", "starting", "running", "blocked", "stopping"

local state = {
	phase = STOPPED,
	-- Why the port is unusable, when phase is BLOCKED.
	blocked = nil,
	-- Set while a start or a stop is in flight, so the heartbeat leaves it alone.
	busy = false,
	-- The process holding the port, when it is not DSH.
	holder = nil,
	-- nil = not looked yet, "" = up to date, otherwise the newer version.
	update = nil,
	installed = nil,
	latest = nil,
}

-- Used before its natural home in the update section: pane diagnostics
local function trim(text)
	return (string.gsub(text or "", "^%s*(.-)%s*$", "%1"))
end

local function mark(phase)
	state.phase = phase
	tern.chrome.refresh()
end

local function refresh()
	tern.chrome.refresh()
end

--------------------------------------------------------------------- probing

-- Any HTTP answer means something is listening on the port; the status code
-- itself does not matter (the Web UI answers 401 until the token is supplied),
-- a connection error is the only "not up" signal.
local function probe(up, down, busy)
	tern.fetch(ORIGIN, { method = "GET", timeout_ms = PROBE_TIMEOUT_MS }):next(function(result, _, fetchCx)
		if result == nil or result.status == 0 then
			down(fetchCx)
			return
		end
		-- Something answers on the port, but the Web UI answers 401 until the
		-- token is supplied and any other service answers something else entirely.
		-- Distinguishing the two stops a launch into a port another program owns.
		if result.status == 401 then
			up(fetchCx)
		else
			busy(fetchCx, "port " .. PORT .. " answers HTTP " .. result.status .. " — that is not the DSH Web UI")
		end
	end)
end

------------------------------------------------------------------- the server

-- `dsh web` prints `dsh web: http://127.0.0.1:3080/?token=…`. That token is
-- required — the bare origin answers 401 and the block shows a load failure —
-- so the address that actually works comes from the server's own output.
--
-- Every pane is scanned, not just the one this plugin opened: the server may
-- have been started by an earlier click, by another window, or by hand, and its
-- token line lives wherever it was launched. The reverse order puts the newest
-- pane first, which is the likeliest server.
local function token_url_in(read)
	if type(read) ~= "string" then
		return nil
	end
	return string.match(read, TOKEN_URL)
end

local function server_pane(cx)
	local panes = cx.session:panes()
	for i = #panes, 1, -1 do
		if token_url_in(cx.session:read(panes[i].pane, { as = "text" })) ~= nil then
			return panes[i].pane
		end
	end
	return nil
end

-- The detached server writes its token to LOG_PATH. A server someone started by
-- hand still prints into a pane instead, so the panes stay a valid place to look
-- even though this plugin no longer opens one of its own.
local function token_url(cx)
	if tern.fs.exists(LOG_PATH) then
		local found = token_url_in(tern.fs.read(LOG_PATH, 262144))
		if found ~= nil then
			return found
		end
	end
	local pane = server_pane(cx)
	if pane == nil then
		return nil
	end
	return token_url_in(cx.session:read(pane, { as = "text" }))
end

------------------------------------------------------------------- opening

-- The pane ids the window had a moment ago. The block a browser open adds
-- is told apart from the user's own panes by the difference.
local function pane_ids(cx)
	local ids = {}
	for _, pane in ipairs(cx.session:panes()) do
		ids[pane.pane] = true
	end
	return ids
end

local function fresh_pane(cx, before)
	for _, pane in ipairs(cx.session:panes()) do
		if not before[pane.pane] then
			return pane.pane
		end
	end
	return nil
end

-- The block moves into a tab of its own, and the tab is named after the
-- thing it shows: a tab holding a web page otherwise carries the page's own
-- title, which says nothing about what it is for.
local function give_own_tab(cx, pane)
	local tab = cx.layout:move_to_new_tab(pane)
	if type(tab) == "number" then
		cx.layout:name_tab(tab, "DSH Web")
	end
end

-- How many blocks a tab holds. A block that is alone in one already has the
-- tab it wants; one that shares a tab with other blocks does not.
local function tab_pane_count(cx, tab)
	for _, info in ipairs(cx.session:tabs()) do
		if info.id == tab then
			return info.panes
		end
	end
	return nil
end

local function open_web_ui(cx)
	-- Clicking again should reveal the Web UI, not stack up copies of it. An
	-- existing block is reused only when its page is actually alive: one left
	-- behind by a stopped server carries the same address but failed to load,
	-- and focusing that would show a dead page instead of a working one.
	--
	-- The stored address has the token stripped once the page has loaded, so the
	-- origin is what both kinds of block agree on.
	for _, pane in ipairs(cx.session:panes()) do
		if pane.kind == "browser" and pane.url ~= nil and string.sub(pane.url, 1, #ORIGIN) == ORIGIN then
			local read = cx.session:read(pane.pane)
			if type(read) == "table" and read.kind == "browser" and read.error == nil then
				-- The block is only useful to the user when it can be seen. A
				-- block in the deck (a closed tab parks it) or one sharing a
				-- tab with other blocks is given a tab of its own first;
				-- focusing it alone would leave the user looking at nothing.
				local alone = pane.tab ~= nil and tab_pane_count(cx, pane.tab) == 1
				if alone then
					cx.layout:focus(pane.pane)
					cx:toast("info", "DSH Web is already open", "Its tab was brought forward")
				else
					give_own_tab(cx, pane.pane)
					cx:toast("info", "DSH Web is already open", "It was given a tab of its own")
				end
				return
			end
		end
	end

	-- The Web UI gets a tab of its own rather than a split beside the cursor.
	-- A URL open cannot ask for a tab: `cx:open(url, "tab")` still lands in
	-- the current tab as a split. So the block is opened where it lands and
	-- then moved into a tab of its own.
	local url = token_url(cx) or ORIGIN
	local before = pane_ids(cx)
	cx:open(url)

	-- The host creates the block before the open returns, on every host
	-- measured; when it does not, the pane is looked for once more.
	local fresh = fresh_pane(cx, before)
	if fresh ~= nil then
		give_own_tab(cx, fresh)
		return
	end
	tern.timer(OPEN_RETRY_MS, function(retryCx)
		local late = fresh_pane(retryCx, before)
		if late ~= nil then
			give_own_tab(retryCx, late)
		end
	end)
end

-- A launch that fails says why in its log. Reading it turns "it did not come
-- up" into something the user can act on — most often a port another process
-- already holds.
local function log_text()
	if not tern.fs.exists(LOG_PATH) then
		return nil
	end
	return tern.fs.read(LOG_PATH, 262144)
end

local function diagnose_failure()
	local body = log_text()
	if body == nil then
		return "the launcher produced no output — see " .. LOG_PATH
	end
	-- The launcher writes its own failures with this prefix, so a launch that
	-- never reached the server says why instead of "gave up waiting".
	for line in string.gmatch(body .. "\n", "([^\n]*)\n") do
		if string.find(line, "dsh-web-launcher:", 1, true) == 1 then
			return trim(string.sub(line, #"dsh-web-launcher: "))
		end
	end
	if string.find(body, "EADDRINUSE", 1, true) ~= nil then
		return "port " .. PORT .. " is already taken by another process"
	end
	for line in string.gmatch(body .. "\n", "([^\n]*)\n") do
		if string.find(line, "startup failed", 1, true) ~= nil then
			return trim(line)
		end
	end
	return "see " .. LOG_PATH
end

local function wait_until_ready(deadline, onReady, onGiveUp, aborted)
	-- The launch can fail before the server is up: the launcher itself exits
	-- with an error, and the poll below would then keep going until the
	-- deadline and report the same failure a second time, ten minutes later.
	-- The flag says the launch is already over.
	if aborted ~= nil and aborted() then
		return
	end
	local function keep_waiting()
		if tern.now() >= deadline then
			mark(STOPPED)
			-- This callback runs on the await hook, which has a 50 ms budget:
			-- reading the launcher's log and matching it against a few
			-- patterns would blow it. The reason is therefore worked out from
			-- a timer, which has no such budget.
			tern.timer(0, function(timerCx)
				onGiveUp(timerCx, "gave up waiting — " .. diagnose_failure())
			end)
			return
		end
		tern.timer(POLL_MS, function(timerCx)
			local body = log_text()
			if body ~= nil and string.find(body, "startup failed", 1, true) ~= nil then
				mark(STOPPED)
				onGiveUp(timerCx, diagnose_failure())
				return
			end
			wait_until_ready(deadline, onReady, onGiveUp, aborted)
		end)
	end

	probe(function(fetchCx)
		mark(RUNNING)
		onReady(fetchCx)
	end, keep_waiting, function(busyCx, why)
		-- The port answers, but not with the Web UI's 401. DSH's own server
		-- answers 404 for a moment after it binds the port and before the
		-- Web UI is mounted, so this is not proof that another program owns
		-- the port: waiting is the right answer, and the launcher's log says
		-- when the start really failed.
		keep_waiting()
	end)
end

------------------------------------------------------------------- launching

-- Starting the server takes no pane and therefore no focused pane to sit
-- beside: a detached launch has nothing to attach to, and refusing to start
-- without one would be an arbitrary restriction.
local function launch(cx)
	mark(STARTING)

	-- A stale log would let the token from the previous run be read as this one's.
	if tern.fs.exists(LOG_PATH) then
		tern.fs.remove(LOG_PATH)
	end

	state.busy = true

	-- Whether the launch has already failed. The readiness poll below stops
	-- when it is set, so a launcher that failed does not also produce a
	-- timeout ten minutes later.
	local failed = false

	-- The launcher runs through the awaitable form, and the handle it returns
	-- is not dropped: a spawn failure reaches the caller either as a raise or
	-- through the awaitable itself, and only the raise can be caught here.
	-- The awaitable is not a blocking call — it returns a handle to wait on,
	-- which is why the same file uses it with :next() elsewhere — so waiting
	-- for the launcher on it does not hold the window.
	--
	-- `busy` is the heartbeat's gate: it is set above and cleared by
	-- whichever way the launch ends. A failure that went unnoticed would
	-- leave it set, the heartbeat would keep early-returning, and the segment
	-- would stay on "starting" until the plugin was reloaded.
	local ok, err = pcall(function()
		tern.process.run(launch_argv(), { timeout_ms = READY_MS, cwd = tern.plugin.data }):next(function(result, runErr, _)
			-- Three outcomes, and only the first two are failures:
			--
			-- The process could not be started at all: the awaitable carries
			-- the error, or no result.
			--
			-- The launcher ran and failed: it exits non-zero when it cannot
			-- find the global DSH install, and it writes that reason into its
			-- log, which diagnose_failure reads back.
			--
			-- The launcher succeeded (status 0) and left a detached server
			-- behind: nothing to report here. The readiness poll below is
			-- what decides whether that server came up.
			--
			-- A status of -1 is the timeout killing the launcher, which means
			-- it hung rather than failed; the log is the only thing that can
			-- say why, and diagnose_failure falls back to pointing at it.
			if runErr == nil and result ~= nil and result.status == 0 then
				return
			end
			failed = true
			state.busy = false
			mark(STOPPED)
			-- This callback runs on the await hook, which has a 50 ms budget:
			-- reading the launcher's log here would blow it and disable the
			-- hook until the plugin was reloaded. The report is therefore
			-- made from a timer, where the budget is generous.
			tern.timer(0, function(reportCx)
				local why = diagnose_failure()
				reportCx:toast("error", "DSH Web did not start", why)
			end)
		end)
	end)
	if not ok then
		failed = true
		state.busy = false
		mark(STOPPED)
		cx:toast("error", "DSH Web did not start", tostring(err))
		return
	end

	-- The toast goes through the context that asked for the start: it is
	-- alive for the length of this call, and the launcher does not finish
	-- for a while.
	cx:toast("info", "Starting DSH Web", "waiting for it to answer on " .. ORIGIN)

	wait_until_ready(tern.now() + READY_MS, function(readyCx)
		state.busy = false
		readyCx:toast("success", "DSH Web is up", ORIGIN)
		open_web_ui(readyCx)
	end, function(giveUpCx, why)
		state.busy = false
		giveUpCx:toast("error", "DSH Web did not start", why or diagnose_failure())
	end, function()
		return failed
	end)
end

------------------------------------------------------------------- stopping

-- The server is started as `node <global>/node_modules/@deepseek-ai/dsh/lib/bin.js`,
-- so the entry point is what identifies it. Both slash spellings are accepted
-- because the same path reaches Windows differently depending on which tool
-- spelled it — npm's shims and error messages use forward slashes, a resolved
-- `node_modules` path uses backslashes — and matching only one of the two leaves
-- the real server holding the port.
local function names_the_package(arg)
	if string.find(arg, "@deepseek-ai", 1, true) == nil then
		return false
	end
	return string.find(arg, "/dsh", 1, true) ~= nil
		or string.find(arg, "\\dsh", 1, true) ~= nil
end

local function dsh_pids(list)
	local pids = {}
	if list == nil or not list["local"] then
		return pids
	end
	for _, proc in ipairs(list.processes) do
		for _, arg in ipairs(proc.command or {}) do
			if names_the_package(arg) then
				pids[#pids + 1] = proc.pid
				break
			end
		end
	end
	return pids
end

------------------------------------------------- whoever else owns the port

-- A blocked port is one of two situations. Either a DSH survived Stop, which the
-- process match already covers. Or something that is not DSH holds the socket: a
-- leftover helper whose parent died, another tool, a second server. The port's
-- answer does not say which -- DSH answers 401 and a stranger answers 200, but
-- that is one data point, not an identity -- so the holder is looked up in the
-- OS and shown to the user by name.
--
-- Tern cannot answer this itself: ProcessInfo carries no ports and ProcessQuery
-- has no port filter, and its inventory is the plugin's process view, which need
-- not include something started outside Tern. holder.ps1 does the lookup.
local HOLDER_SCRIPT = tern.plugin.dir .. "/holder.ps1"

local function parse_holder(stdout)
	local holder = nil
	for line in string.gmatch(stdout or "", "[^\r\n]+") do
		local key, value = string.match(line, "^([A-Z]+)=(.*)$")
		if key ~= nil then
			if holder == nil then
				holder = {}
			end
			holder[key] = trim(value)
		end
	end
	return holder
end

-- "recovery.js -- .../dshmarket/lib/recovery.js" is more use than the whole
-- command line: a hundred characters of a temporary recovery path tells the user
-- nothing at a glance that its name does not.
local function holder_label(holder)
	local name = holder.NAME or "?"
	local cmd = holder.CMD or ""
	local base = name:match("[^\\/]+$") or name

	local script = cmd:match("([^\\/]+%.js)%s") or cmd:match("([^\\/]+%.exe)%s")
	if script ~= nil and script ~= base then
		return base .. "  --  " .. script
	end
	return base
end

-- `onFree` covers both "nothing is listening" and "the holder exited between the
-- two lookups inside the script": for the caller they are the same outcome, and
-- the common case is that race rather than a genuinely free port.
local function query_holder(cx, onFound, onFree)
	if tern.runtime.os ~= "windows" then
		onFree(cx)
		return
	end

	local argv = {
		"powershell",
		"-NoProfile",
		"-ExecutionPolicy",
		"Bypass",
		"-File",
		HOLDER_SCRIPT,
		tostring(PORT),
	}

	-- A spawn failure raises (no powershell, for one), and a holder lookup is
	-- not worth an exception: the callers read "nobody found" as "nothing is
	-- holding the port", which is the outcome they already read from a holder
	-- that exited between the two lookups. An exception would also leave `busy`
	-- set in the caller that asked for the lookup, and the heartbeat would
	-- never look at the port again.
	local ok = pcall(function()
		tern.process.run(argv, { timeout_ms = HOLDER_TIMEOUT_MS }):next(function(result, _, runCx)
			if result == nil or result.status ~= 0 then
				onFree(runCx)
				return
			end
			local holder = parse_holder(result.stdout)
			if holder == nil or tonumber(holder.PID) == nil then
				onFree(runCx)
				return
			end
			onFound(runCx, holder)
		end)
	end)
	if not ok then
		onFree(cx)
	end
end

-- Every route into the blocked state goes through here, so the holder is named
-- in the menu instead of leaving the user to find out through the task
-- manager. The holder comes from the lookup that decided the port was taken.
local function enter_blocked(cx, why, toastTitle, holder)
	mark(BLOCKED)
	state.blocked = why
	state.holder = holder
	refresh()
	if toastTitle ~= nil then
		cx:toast("error", toastTitle, why)
	end
end

-- The port answers, but not with the Web UI's 401. Two programs can do that:
-- DSH itself, which answers 404 for a moment after it binds the port and
-- before its Web UI is mounted, and a program that has nothing to do with
-- DSH. The holder tells them apart, and only the second one is a port this
-- plugin cannot use.
--
-- The lookup starts a process, and a process started from the load path is
-- what pushed this plugin past its hook budget: the lookup is made from a
-- timer instead, which is not on that path. `guard` is asked before anything
-- is written down, so a result that arrives after the user has moved on
-- changes nothing.
local function busy_port(why, blockedTitle, startingTitle, guard)
	tern.timer(0, function(timerCx)
		-- The guard is asked before the lookup as well as after it: a
		-- lookup that starts a process is worth nothing when the answer is
		-- going to be thrown away.
		if guard ~= nil and not guard() then
			return
		end
		query_holder(timerCx, function(heldCx, holder)
			if guard ~= nil and not guard() then
				return
			end
			if holder ~= nil and names_the_package(holder.CMD or "") then
				-- DSH holds the port and is not serving the Web UI yet.
				-- A phase that already said "running" is left alone: a
				-- momentary 404 from a server that is up is not a new state.
				if state.phase ~= RUNNING then
					mark(STARTING)
				end
				if startingTitle ~= nil then
					heldCx:toast("info", startingTitle, "the server is up but its Web UI is not answering yet")
				end
				return
			end
			enter_blocked(heldCx, why, blockedTitle, holder)
		end, function(freeCx)
			if guard ~= nil and not guard() then
				return
			end
			-- The holder went away between the answer and the lookup, which is
			-- the common case rather than an error.
			enter_blocked(freeCx, why, blockedTitle, nil)
		end)
	end)
end

-- Killing whatever holds the port is destructive to something this plugin did
-- not start, so it is never done unasked: the name and the PID are shown first,
-- and declining leaves everything alone.
local function free_port_and_restart(cx)
	state.busy = true

	query_holder(cx, function(foundCx, holder)
		local pid = tonumber(holder.PID)
		if pid == nil then
			state.busy = false
			foundCx:toast("error", "Could not read the port holder", holder.PID)
			return
		end

		state.holder = holder

		foundCx:pick({
			placeholder = "Kill pid " .. pid .. "?",
			icon = "help",
			items = {
				{
					label = "Kill it and start DSH Web",
					icon = "gear",
					act = "yes",
					detail = holder_label(holder),
				},
				{ label = "Leave it alone", icon = "back", act = "no" },
			},
		}):next(function(choice, _, pickCx)
			if choice == nil or choice.act ~= "yes" then
				state.busy = false
				return
			end

			-- Escalate the way Stop does: ask politely, then insist. The loop ends
			-- by giving up rather than by starting anyway, because starting into a
			-- held port is the failure this exists to prevent.
			local attempts = 0
			local function signal_and_wait(sigCx)
				if attempts > FREE_MAX_ROUNDS then
					state.busy = false
					state.holder = nil
					mark(STOPPED)
					sigCx:toast(
						"error",
						"Port " .. PORT .. " is still held",
						"pid " .. pid .. " survived -- stopped instead of starting into it"
					)
					return
				end

				-- It can exit on its own between the lookup and the signal, which is
				-- the outcome that was wanted.
				pcall(function()
					sigCx.procs:signal(pid, attempts == 0 and "terminate" or "kill")
				end)
				attempts += 1

				tern.timer(STOP_POLL_MS, function(pollCx)
					query_holder(pollCx, function()
						-- Still there: go round again with a harder signal.
						signal_and_wait(pollCx)
					end, function(freeCx)
						state.busy = false
						state.holder = nil
						if tern.fs.exists(LOG_PATH) then
							tern.fs.remove(LOG_PATH)
						end
						mark(STOPPED)
						launch(freeCx)
					end)
				end)
			end

			signal_and_wait(pickCx)
		end)
	end, function(freeCx)
		-- Nothing there after all: the holder exited between the probe that said
		-- blocked and this lookup, which is the common case rather than an error.
		state.busy = false
		state.holder = nil
		mark(STOPPED)
		freeCx:toast("info", "Port " .. PORT .. " is free now", "starting DSH Web")
		launch(freeCx)
	end)
end

-- Stopping has to wait for the processes to actually be gone. `terminate` only
-- asks a process to begin shutting down, and a plugin host takes long enough
-- over it that a fixed delay is a race: starting the replacement early hands it
-- an EADDRINUSE while the old one still holds the socket. The signal escalates
-- to `kill` after the first round for a process that ignores the polite one.
--
-- `after` runs only once nothing is left. Restarting over a survivor would
-- produce exactly the failure this is here to prevent, so a stuck process is
-- reported instead.
-- A stop asked for while a stop is running replaces it rather than running
-- beside it: two escalations would each start a server when they finished,
-- and the second launch would fail on a port the first one already took.
local stop_token = 0

local function stop_round(cx, after, attempts, token)
	-- A newer stop took over: this one has nothing left to do, and it must
	-- not touch the busy flag the newer one owns. The flag is set below, and
	-- a stale round that set it would leave the heartbeat muted forever once
	-- the newer round had already finished.
	if token ~= stop_token then
		return
	end

	-- Held for the whole escalation, including every retry round, and released
	-- on each exit below. The heartbeat must not read an unreachable port as a
	-- stopped server while the old one is still being asked to shut down.
	state.busy = true

	cx.procs:list({ limit = 500 }):next(function(list, _, listCx)
		-- This callback runs on the await hook, which has a 50 ms budget:
		-- sorting five hundred processes and signalling each of them would
		-- blow it, and the hook is disabled until the plugin is reloaded
		-- when that happens. The work is therefore done from a timer, which
		-- has no such budget.
		tern.timer(0, function(workCx)
			-- A newer stop took over: this one has nothing left to do.
			if token ~= stop_token then
				return
			end

			local doomed = dsh_pids(list)

			if #doomed > 0 and attempts < STOP_MAX_ROUNDS then
				-- The stop is visible while it happens: the segment says
				-- "stopping" instead of still claiming to be running.
				if attempts == 0 then
					mark(STOPPING)
				end

				for _, pid in ipairs(doomed) do
					-- A process can exit between the sample and the signal; one that does
					-- is already stopped, which is the outcome we wanted anyway.
					pcall(function()
						workCx.procs:signal(pid, attempts == 0 and "terminate" or "kill")
					end)
				end

				if attempts == 0 then
					workCx:toast("info", "Stopping DSH Web", "waiting for it to release the port")
				end

				tern.timer(STOP_POLL_MS, function(pollCx)
					stop_round(pollCx, after, attempts + 1, token)
				end)
				return
			end

			if #doomed > 0 then
				state.busy = false
				mark(STOPPED)
				workCx:toast(
					"error",
					"DSH Web would not stop",
					#doomed .. " process(es) survived — stopped here instead of restarting"
				)
				return
			end

			-- The log holds the token of a server that no longer exists; leaving it
			-- would let a later launch open a dead address.
			if tern.fs.exists(LOG_PATH) then
				tern.fs.remove(LOG_PATH)
			end

			state.busy = false
			mark(STOPPED)
			if attempts == 0 then
				workCx:toast("success", "DSH Web stopped")
			end

			if after ~= nil then
				after(workCx)
			end
		end)
	end)
end

local function stop(cx, after)
	stop_token += 1
	stop_round(cx, after, 0, stop_token)
end

------------------------------------------------------------------- updating

local function fetch_latest(onDone)
	tern.fetch(REGISTRY, { timeout_ms = FETCH_TIMEOUT_MS }):next(function(result, _, fetchCx)
		if result == nil then
			onDone(nil, "no result", fetchCx)
			return
		end
		if result.error ~= nil then
			onDone(nil, result.error, fetchCx)
			return
		end
		if result.status ~= 200 then
			onDone(nil, "HTTP " .. result.status, fetchCx)
			return
		end

		local ok, payload = pcall(tern.json.decode, result.body)
		if not ok or type(payload) ~= "table" or type(payload.version) ~= "string" then
			onDone(nil, "unreadable registry reply", fetchCx)
			return
		end
		onDone(payload.version, nil, fetchCx)
	end)
end

-- The installed version is read out of the global install's package.json rather
-- than by running the CLI: `npm i -g` for a version that is not installed yet
-- re-downloads and rewrites the very copy the running server was started from,
-- so a version check would be an update in disguise.
--
-- On Windows `npm` is an `npm.cmd` shim, so it is spawned through `cmd /c`; a
-- bare name fails with "program not found".
local global_root_resolved = false
local global_root = nil
local global_root_waiters = {}

-- Where the package lives inside the global root.
local function package_manifest(root)
	return root .. "/@deepseek-ai/dsh/package.json"
end

local function npm_global_root(onDone)
	if global_root_resolved then
		onDone(global_root)
		return
	end

	-- A second caller waits for the first one's answer rather than being told
	-- the root is unknown.
	table.insert(global_root_waiters, onDone)
	if #global_root_waiters > 1 then
		return
	end

	local cached = tern.kv.get("npm_global_root")

	local function finish(dir)
		global_root = dir
		global_root_resolved = true
		local waiters = global_root_waiters
		global_root_waiters = {}
		for _, waiter in ipairs(waiters) do
			waiter(dir)
		end
	end

	-- The remembered root is used while the package is still in it, and npm is
	-- asked only when the cache is missing or stale. Asking costs a process
	-- spawn, and a spawn on the window's load path is what pushed this
	-- plugin past its hook budget and made it report an error at startup.
	if cached ~= nil and cached ~= "" and tern.fs.exists(package_manifest(cached)) then
		finish(cached)
		return
	end

	local argv = tern.runtime.os == "windows"
		and { "cmd", "/c", "npm", "root", "-g" }
		or { "npm", "root", "-g" }

	tern.process.run(argv, { timeout_ms = PROCESS_TIMEOUT_MS }, function(result, _, procCx)
		local dir = cached
		if result ~= nil and result.status == 0 then
			local out = trim(result.stdout)
			if out ~= "" then
				dir = out
			end
		end
		-- This callback runs on the process hook, which has the smallest
		-- budget of the lot: the cache write and everything the caller does
		-- with the answer happen in a timer instead.
		tern.timer(0, function()
			if dir ~= nil and dir ~= cached then
				tern.kv.set("npm_global_root", dir)
			end
			finish(dir)
		end)
	end)
end

-- Newest of two semver-ish strings; `1.2.0-rc.3` sorts below `1.2.0-rc.10` the
-- way npm orders prereleases, so the numeric parts compare as numbers.
local function parse_version(text)
	if type(text) ~= "string" then
		return nil
	end
	local major, minor, patch, rest = string.match(text, "^(%d+)%.(%d+)%.(%d+)(.*)$")
	if major == nil then
		return nil
	end
	local tag, num = "", nil
	local pre = string.match(rest, "^%-(.+)$")
	if pre ~= nil and pre ~= "" then
		local letters, digits = string.match(pre, "^(%a+)(%d*)$")
		tag = letters or pre
		num = tonumber(digits)
	end
	return {
		major = tonumber(major),
		minor = tonumber(minor),
		patch = tonumber(patch),
		tag = tag,
		num = num,
	}
end

-- `b` is the incumbent and may be nil while the first candidate is being seeded.
local function newer(a, b)
	if b == nil then
		return a
	end
	local va, vb = parse_version(a), parse_version(b)
	if va == nil or vb == nil then
		return nil
	end
	for _, part in ipairs({ "major", "minor", "patch" }) do
		if va[part] ~= vb[part] then
			return va[part] > vb[part] and a or nil
		end
	end
	-- A release outranks its own prereleases.
	if va.tag ~= vb.tag then
		if va.tag == "" then
			return a
		end
		if vb.tag == "" then
			return nil
		end
		return va.tag > vb.tag and a or nil
	end
	if (va.num or 0) ~= (vb.num or 0) then
		return (va.num or 0) > (vb.num or 0) and a or nil
	end
	return nil
end

-- The version of the one copy the server runs, or nil when there is none yet.
local function installed_version(onDone)
	npm_global_root(function(root)
		if root == nil then
			onDone(nil)
			return
		end
		local manifest = package_manifest(root)
		if not tern.fs.exists(manifest) then
			onDone(nil)
			return
		end
		local read = tern.fs.read(manifest, 65536)
		local decoded, payload = pcall(tern.json.decode, read or "")
		if decoded and type(payload) == "table" and type(payload.version) == "string" then
			onDone(payload.version)
		else
			onDone(nil)
		end
	end)
end

local function settle_update(latest, installed)
	state.latest = latest
	state.installed = installed

	if latest == nil then
		state.update = nil
	elseif newer(latest, installed) == nil then
		-- Equal, or the installed copy is ahead of the published tag — a
		-- prerelease the registry already points at. Nothing to install.
		state.update = ""
	else
		state.update = latest
	end
	refresh()
end

local function check_update(announce, onVerdict)
	fetch_latest(function(latest, why, latestCx)
		if latest == nil then
			if onVerdict ~= nil then
				onVerdict(false)
			end
			if announce then
				latestCx:toast("error", "Could not reach the npm registry", (why or "unknown") .. " — " .. REGISTRY)
			end
			return
		end
		-- The reads and the chrome refresh belong on a timer: the fetch
		-- callback runs on the await hook, whose budget is small, and a
		-- window that is still loading is the worst moment to spend it.
		tern.timer(0, function(timerCx)
			installed_version(function(installed)
				settle_update(latest, installed)
				if onVerdict ~= nil then
					onVerdict(true)
				end
				if not announce then
					return
				end
				if state.update == "" then
					timerCx:toast("success", "DSH is up to date", state.installed)
				else
					timerCx:toast("info", "DSH update available", (state.installed or "not installed") .. " → " .. state.update)
				end
			end)
		end)
	end)
end

local checked_this_window = false

-- Once per window load. `tern.now()` is a per-VM monotonic clock, so a timestamp
-- written by another window cannot be compared against it: the difference goes
-- negative and every later window would read it as "checked a moment ago".
local function cached_check()
	if checked_this_window then
		return
	end
	checked_this_window = true
	check_update(false, nil)
end

-- Updating is install-then-restart, and the order is the point: the global
-- copy is the one the running server was started from, so it has to be replaced
-- with the server stopped rather than underneath it.
local function update(cx)
	local target = state.update

	stop(cx, function(stopCx)
		state.busy = true

		local tail = { PACKAGE .. "@" .. target, "--no-audit", "--no-fund" }
		local argv = tern.runtime.os == "windows"
			and { "cmd", "/c", "npm", "i", "-g", tail[1], tail[2], tail[3] }
			or { "npm", "i", "-g", tail[1], tail[2], tail[3] }

		stopCx:toast("info", "Installing DSH " .. target, "a global install replaces the copy the server runs")

		-- A spawn failure raises (npm missing from PATH, for one). It is caught
		-- here because `busy` is the heartbeat's gate: an exception would leave
		-- it set, and the heartbeat would never look at the port again.
		local ok, err = pcall(function()
			tern.process.run(argv, { timeout_ms = READY_MS }, function(result, _, procCx)
				state.busy = false

				if result == nil or result.status ~= 0 then
					mark(STOPPED)
					local why = result == nil and "npm did not run" or trim(result.stderr or "")
					procCx:toast(
						"error",
						"Could not install DSH " .. target,
						(why ~= "" and why or "npm exited with " .. tostring(result.status))
							.. " — DSH Web is stopped"
					)
					return
				end

				state.installed = target
				state.update = ""
				refresh()
				launch(procCx)
			end)
		end)
		if not ok then
			state.busy = false
			mark(STOPPED)
			stopCx:toast("error", "Could not install DSH " .. target, tostring(err) .. " — DSH Web is stopped")
		end
	end)
end

---------------------------------------------------------------------- menu

local function menu(cx)
	-- A stop in flight still leaves the server up until the processes are
	-- gone, so Restart and Stop stay offered while it runs: the user may want
	-- to restart again or to insist. What is not current then is the Web UI,
	-- which is on its way out.
	local running = state.phase == RUNNING or state.phase == STARTING or state.phase == STOPPING
	local current = state.phase == RUNNING or state.phase == STARTING
	local blocked = state.phase == BLOCKED

	local items = {}

	if blocked then
		-- Launching into a port another program owns only produces a second
		-- failure, so the blocked state offers the way out instead of a start.
		table.insert(items, {
			label = "Port " .. PORT .. " is taken by another program",
			icon = "help",
			act = "noop",
			detail = state.blocked,
		})
		table.insert(items, {
			label = "Free port " .. PORT .. " and restart",
			icon = "md-broom",
			act = "force_restart",
			detail = state.holder
				and (holder_label(state.holder) .. "  --  pid " .. (state.holder.PID or "?"))
				or "look up what is holding it",
		})
		table.insert(items, { label = "Check again", icon = "refresh", act = "check_port" })
	else
		table.insert(items, { label = "Open Web UI", icon = "link", act = "open", current = current })
		if running then
			table.insert(items, { label = "Restart", icon = "refresh", act = "restart" })
			table.insert(items, { label = "Stop", icon = "gear", act = "stop" })
		end
	end

	-- Both versions are spelled out. "Up to date 0.2.0-rc.2" reads like a
	-- promise; the user has to see which version is installed and which one the
	-- registry offers before they can tell whether an update is worth taking.
	if state.update == nil then
		table.insert(items, { label = "Check for updates…", icon = "file", act = "check" })
	elseif state.update == "" then
		table.insert(items, {
			label = "Up to date",
			icon = "check",
			act = "noop",
			detail = "installed " .. (state.installed or "unknown") .. " · latest " .. state.latest,
		})
	else
		table.insert(items, {
			label = "Update to " .. state.update,
			icon = "file",
			act = "update",
			detail = "installed " .. (state.installed or "none") .. " → latest " .. state.update,
		})
	end

	cx:pick({ items = items, placeholder = "DSH Web", icon = "link" }):next(function(choice, _, pickCx)
		if choice == nil then
			return
		end
		local act = choice.act
		if act == "open" then
			if state.phase == STOPPED then
				launch(pickCx)
			else
				open_web_ui(pickCx)
			end
		elseif act == "force_restart" then
			free_port_and_restart(pickCx)
		elseif act == "check_port" then
			probe(function(upCx)
				mark(RUNNING)
				open_web_ui(upCx)
			end, function(downCx)
				mark(STOPPED)
				downCx:toast("info", "Port " .. PORT .. " is free", "DSH Web is not running")
			end, function(busyCx, why)
				busy_port(why, "Port " .. PORT .. " still belongs to another program", "DSH Web is starting")
			end)
		elseif act == "stop" then
			stop(pickCx)
		elseif act == "restart" then
			stop(pickCx, launch)
		elseif act == "update" then
			update(pickCx)
		elseif act == "check" then
			check_update(true)
		end
	end)
end

---------------------------------------------------------------- registration

-- The label and tone both the widget and the fallback segment show. Tones are
-- the ones Tern styles: `ok`, `warn`, `accent` and `muted`; a word of our own
-- would only become a data attribute.
local function phase_label()
	local label = state.phase == STOPPED and "DSH" or ("DSH " .. state.phase)
	if state.update ~= nil and state.update ~= "" then
		label = label .. " ↑"
	end
	return label
end

local function state_tone()
	if state.phase == RUNNING then
		return "ok"
	elseif state.phase == STARTING or state.phase == STOPPING or state.phase == BLOCKED then
		return "warn"
	end
	return "muted"
end

local function phase_tone()
	local tone = state_tone()
	if state.update ~= nil and state.update ~= "" and state.phase ~= BLOCKED then
		tone = "accent"
	end
	return tone
end

local function version_text()
	local installed = state.installed or "not installed"
	if state.latest == nil then
		return installed .. " · latest unknown"
	end
	return installed .. " · latest " .. state.latest
end

-- The one-line widget cannot hold the reason a port is blocked or which
-- version is installed; its hover card can, without costing the bar any width.
local function widget_card()
	local rows = {
		{ label = "State", text = state.phase, tone = state_tone() },
	}

	if state.phase == BLOCKED then
		local held = "another program holds port " .. PORT
		if state.holder ~= nil then
			held = holder_label(state.holder) .. " · pid " .. (state.holder.PID or "?")
		end
		table.insert(rows, { label = "Port " .. PORT, text = held, tone = "error" })
	end

	table.insert(rows, {
		label = "Version",
		text = version_text(),
		tone = (state.update ~= nil and state.update ~= "") and "accent" or "muted",
	})

	if state.update ~= nil and state.update ~= "" then
		table.insert(rows, {
			label = "Update",
			text = (state.installed or "not installed") .. " → " .. state.update,
			tone = "accent",
		})
	end

	return rows
end

local function widget_view()
	return {
		text = phase_label(),
		tone = phase_tone(),
		command = "plugin.dsh-web.menu",
		card = widget_card(),
	}
end

-- Registered at entry load, not under tern.on("window_start"): a reload re-runs
-- the entry but does not fire window_start again, so registrations made there
-- would vanish until the window itself restarted.
--
-- The widget is the widget bar's first-class component: the user places it
-- like Tern's own (palette › Edit widgets…), and it carries its own name, icon
-- and hover card. A Tern that predates `tern.chrome.widget` still gets the
-- lighter status segment, which shows in the bar's Plugin segments widget.
if tern.chrome.widget ~= nil then
	tern.chrome.widget("dsh", {
		name = "DSH Web",
		description = "DeepSeek Harness Web UI: open, restart, stop and update the server",
		icon = "link",
		styles = { "text" },
		render = function()
			return widget_view()
		end,
	})
else
	tern.chrome.status(function()
		return { {
			text = phase_label(),
			icon = "link",
			tone = phase_tone(),
			command = "plugin.dsh-web.menu",
		} }
	end)
end

tern.command({
	id = "menu",
	title = "DSH Web…",
	icon = "link",
	run = menu,
})

-- Set the segment's initial state rather than assuming "stopped": a DSH started
-- outside Tern is already listening by the time the entry loads.
local function sync_phase()
	probe(function(fetchCx)
		mark(RUNNING)
	end, function(fetchCx)
		mark(STOPPED)
	end, function(busyCx, why)
		busy_port(why, "Port " .. PORT .. " belongs to another program", nil)
	end)
end

sync_phase()

-- The server is detached, so it can stop for reasons this window never sees:
-- the user closing its console, a crash, a reboot. Probing once at load would
-- leave the segment claiming "running" long after the port is gone, and every
-- menu action would then fail against a server that is not there.
--
-- The phase under test is captured now, not read back from `state`, so the
-- poll cannot mistake a transition it did not observe for a dead server.
local function watch()
	-- While a start, a stop or an update is in flight the port is expected to be
	-- unreachable, and that is not evidence of anything: the busier of these can
	-- hold it closed for minutes. Reading the phase back here would rewrite
	-- "starting" as "stopped" and then let a second start race the first.
	if state.busy then
		return
	end

	local observed = state.phase
	probe(function()
		if state.phase ~= observed then
			-- The user started or stopped it in the meantime; their transition wins.
			return
		end
		mark(RUNNING)
	end, function()
		if state.phase ~= observed then
			return
		end
		mark(STOPPED)
	end, function(heartCx, why)
		-- No toast: the heartbeat repeats, and a blocked port nobody is looking
		-- at is not worth interrupting for every few seconds.
		--
		-- The reason is the one the probe found: `state.blocked` is nil on the
		-- first block and the reason of an earlier block after that, and the
		-- menu shows this one as the detail of the blocked row.
		busy_port(why, nil, nil, function()
			return state.phase == observed
		end)
	end)
end

-- tern.timer fires once and there is no repeating form, so the next check is
-- scheduled by the check itself. (tern.set_interval does not exist; passing it
-- takes the whole entry down at load.)
local function reschedule()
	tern.timer(HEARTBEAT_MS, function()
		watch()
		reschedule()
	end)
end

-- One heartbeat chain per window. A reload re-runs the entry, and a second
-- chain would probe the port and refresh the chrome twice every 15 seconds.
-- Worse, each chain writes into the state table of the run that made it, so an
-- older chain would keep working on a table the current segment no longer
-- reads. The guard is the one the sibling plugin uses for its poll chain
-- (tern-minimax-quota/main.luau), so the pattern is not new here.
local heartbeat_started = false

local function start_heartbeat()
	if heartbeat_started then
		return
	end
	heartbeat_started = true
	watch()
	reschedule()
end

start_heartbeat()

-- The update check is not on the load path. It reads the registry, may have
-- to ask npm where the package lives, and refreshes the chrome, and none of
-- that belongs in the middle of a window that is still coming up. The wait
-- also gives the server time to answer, so the first probe of the heartbeat
-- is not the one that decides the phase.
tern.timer(CHECK_DELAY_MS, cached_check)
