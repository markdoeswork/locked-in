-- Finds "the Claude session for this space": its herdr pane, Claude session
-- id, cwd and transcript file -- and talks to it.
--
-- How the pieces join up, with no hooks required:
--   * `herdr agent list` gives each Claude agent's pane_id / workspace_id / cwd.
--   * Claude writes ~/.claude/sessions/<pid>.json ({sessionId, cwd, ...}) for
--     every live process.
--   * That process inherited HERDR_PANE_ID from its pane, readable from
--     /proc/<pid>/environ -- an exact pane -> session join on Linux.
--   * Elsewhere (macOS, or outside herdr) fall back to the newest session
--     whose cwd matches.

local util = require("locked_in.util")
local herdr = require("locked_in.herdr")

local M = {}

local function claude_home()
	return vim.env.CLAUDE_CONFIG_DIR or vim.fn.expand("~/.claude")
end

local function proc_env(pid)
	local raw = util.read_file("/proc/" .. pid .. "/environ")
	if not raw then
		return nil
	end
	local env = {}
	for kv in raw:gmatch("[^%z]+") do
		local k, v = kv:match("^([^=]+)=(.*)$")
		if k then
			env[k] = v
		end
	end
	return env
end

-- Every live Claude process: { pid, session_id, cwd, pane_id?, updated }.
function M.live_sessions()
	local out = {}
	for _, path in ipairs(vim.fn.glob(claude_home() .. "/sessions/*.json", false, true)) do
		local data = util.decode(util.read_file(path) or "")
		if data and data.sessionId and data.pid and vim.uv.kill(data.pid, 0) == 0 then
			local env = proc_env(data.pid) or {}
			table.insert(out, {
				pid = data.pid,
				session_id = data.sessionId,
				cwd = data.cwd,
				name = data.name,
				status = data.status,
				pane_id = env.HERDR_PANE_ID,
				updated = data.updatedAt or data.startedAt or 0,
			})
		end
	end
	table.sort(out, function(a, b)
		return a.updated > b.updated
	end)
	return out
end

function M.transcript_path(session_id, cwd)
	local base = claude_home() .. "/projects/"
	if cwd then
		local p = base .. cwd:gsub("[^%w]", "-") .. "/" .. session_id .. ".jsonl"
		if vim.uv.fs_stat(p) then
			return p
		end
	end
	local hits = vim.fn.glob(base .. "*/" .. session_id .. ".jsonl", false, true)
	return hits[1]
end

-- The Claude agent in this herdr space, preferring the focused one.
-- `agents` is a `herdr agent list` result, fetched when not given.
function M.space_agent(agents)
	if not herdr.available() then
		return nil
	end
	agents = agents or herdr.agents() or {}
	local ws = vim.env.HERDR_WORKSPACE_ID
	local best
	for _, a in ipairs(agents) do
		if a.agent == "claude" and a.workspace_id == ws then
			if not best or (a.focused and not best.focused) then
				best = a
			end
		end
	end
	return best
end

-- { pane_id?, pid?, session_id, cwd, transcript? } or nil, err.
function M.current()
	local agent = M.space_agent()
	local sessions = M.live_sessions()

	if agent then
		for _, s in ipairs(sessions) do
			if s.pane_id == agent.pane_id then
				return {
					pane_id = agent.pane_id,
					pid = s.pid,
					session_id = s.session_id,
					cwd = s.cwd,
					status = agent.agent_status,
					transcript = M.transcript_path(s.session_id, s.cwd),
				}
			end
		end
	end

	local cwd = agent and agent.cwd or vim.fn.getcwd()
	for _, s in ipairs(sessions) do
		if s.cwd == cwd then
			return {
				pane_id = agent and agent.pane_id or s.pane_id,
				pid = s.pid,
				session_id = s.session_id,
				cwd = s.cwd,
				status = s.status,
				transcript = M.transcript_path(s.session_id, s.cwd),
			}
		end
	end

	if agent then
		return { pane_id = agent.pane_id, cwd = agent.cwd, status = agent.agent_status }
	end
	return nil, "no Claude session found for this space"
end

-- The session id a live Claude process is on now (it changes on /clear).
function M.session_of(pid)
	if not pid or vim.uv.kill(pid, 0) ~= 0 then
		return nil
	end
	local data = util.decode(util.read_file(claude_home() .. "/sessions/" .. pid .. ".json") or "")
	return data and data.sessionId
end

-- Send text to the space's Claude. `submit = true` presses Enter; otherwise
-- the text is typed into Claude's prompt and Claude is focused so you can
-- finish it there.
function M.send(text, opts)
	opts = opts or {}
	local s, err = M.current()
	if not s or not s.pane_id then
		return util.notify(err or "Claude isn't running in a herdr pane here", vim.log.levels.WARN)
	end
	local ok, send_err
	if opts.submit then
		ok, send_err = herdr.prompt(s.pane_id, text)
	else
		ok, send_err = herdr.send_text(s.pane_id, text)
		if ok then
			herdr.focus_agent(s.pane_id)
		end
	end
	if not ok then
		util.notify("send failed: " .. tostring(send_err), vim.log.levels.ERROR)
	end
end

-- Show/hide Claude by zooming this nvim pane.
function M.toggle()
	if not herdr.available() then
		return util.notify("not running inside herdr", vim.log.levels.WARN)
	end
	local ok, err = herdr.zoom_toggle(vim.env.HERDR_PANE_ID)
	if not ok then
		util.notify("zoom failed: " .. tostring(err), vim.log.levels.ERROR)
	end
end

-- Put this space's Claude pane directly under this nvim pane, short, so the
-- screen is: the conversation on top, Claude's prompt box below. Focus ends on Claude.
function M.layout(ratio)
	if not herdr.available() then
		return util.notify("not running inside herdr", vim.log.levels.WARN)
	end
	local s, err = M.current()
	if not s or not s.pane_id then
		return util.notify(err or "no Claude pane in this space", vim.log.levels.WARN)
	end
	local me = vim.env.HERDR_PANE_ID
	local panes = herdr.panes(vim.env.HERDR_WORKSPACE_ID) or {}
	local my_tab, claude_tab
	for _, p in ipairs(panes) do
		if p.pane_id == me then
			my_tab = p.tab_id
		elseif p.pane_id == s.pane_id then
			claude_tab = p.tab_id
		end
	end
	if not (my_tab and my_tab == claude_tab) then
		local ok, move_err = herdr.move_below(s.pane_id, my_tab or vim.env.HERDR_TAB_ID, me, ratio)
		if not ok then
			return util.notify("couldn't move Claude here: " .. tostring(move_err), vim.log.levels.ERROR)
		end
	end
	herdr.focus_agent(s.pane_id)
	if require("locked_in").config.dock_auto_grow then
		require("locked_in.dock").start(s.pane_id)
	end
end

function M.focus()
	local s, err = M.current()
	if not s or not s.pane_id then
		return util.notify(err or "no Claude pane", vim.log.levels.WARN)
	end
	herdr.focus_agent(s.pane_id)
end

return M
