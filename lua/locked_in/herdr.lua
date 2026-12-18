-- Thin wrapper over the `herdr` CLI. Most herdr commands print
-- {"id":..,"result":{..}} JSON; these return the `result` part.

local util = require("locked_in.util")

local M = {}

function M.available()
	return vim.env.HERDR_PANE_ID ~= nil and vim.fn.executable("herdr") == 1
end

local function call(args)
	local raw, err = util.run(vim.list_extend({ "herdr" }, args))
	if not raw then
		local e = util.decode(err or "")
		return nil, e and e.error and e.error.message or err
	end
	-- Some commands (pane send-text, send-keys) print nothing when they work.
	if vim.trim(raw) == "" then
		return {}
	end
	local out = util.decode(raw)
	if not out then
		return nil, "could not parse JSON from herdr"
	end
	if out.error then
		return nil, out.error.message or vim.inspect(out.error)
	end
	return out.result or out
end

function M.agents()
	local res, err = call({ "agent", "list" })
	if not res then
		return nil, err
	end
	return res.agents or {}
end

-- `herdr agent list` in the background; cb(agents or nil, err) on the main loop.
function M.agents_async(cb)
	vim.system({ "herdr", "agent", "list" }, { text = true }, vim.schedule_wrap(function(res)
		local out = res.code == 0 and util.decode(res.stdout or "")
		if not out or out.error then
			return cb(nil, vim.trim(res.stderr or ""))
		end
		cb((out.result or {}).agents or {})
	end))
end

function M.agent(pane_id)
	local res, err = call({ "agent", "get", pane_id })
	if not res then
		return nil, err
	end
	return res.agent
end

-- The agent's on-screen text, one entry per row.
function M.screen(pane_id)
	local out, err = util.run({ "herdr", "agent", "read", pane_id, "--source", "visible" }, { timeout = 2000 })
	if not out then
		return nil, err
	end
	return vim.split(out, "\n", { plain = true })
end

-- Submit a prompt (bracketed paste + Enter).
function M.prompt(pane_id, text)
	return call({ "agent", "prompt", pane_id, text })
end

-- Type text into the pane without pressing Enter.
function M.send_text(pane_id, text)
	return call({ "pane", "send-text", pane_id, text })
end

-- Paste text into the pane as a bracketed paste, without pressing Enter.
-- Claude attaches an image when its path arrives as a paste of its own.
function M.paste(pane_id, text)
	return call({ "pane", "send-text", pane_id, "\27[200~" .. text .. "\27[201~" })
end

function M.enter(pane_id)
	return call({ "pane", "send-keys", pane_id, "enter" })
end

function M.focus_agent(pane_id)
	return call({ "agent", "focus", pane_id })
end

function M.panes(workspace_id)
	local res, err = call({ "pane", "list", "--workspace", workspace_id })
	if not res then
		return nil, err
	end
	return res.panes or {}
end

-- Move `pane_id` into `tab_id`, split below `target`. `ratio` is the share
-- the target keeps (0.75 -> target 75%, moved pane 25%). Focuses the moved pane.
function M.move_below(pane_id, tab_id, target, ratio)
	return call({
		"pane",
		"move",
		pane_id,
		"--tab",
		tab_id,
		"--split",
		"down",
		"--target-pane",
		target,
		"--ratio",
		tostring(ratio or 0.75),
	})
end

function M.zoom_toggle(pane_id)
	return call({ "pane", "zoom", pane_id, "--toggle" })
end

return M
