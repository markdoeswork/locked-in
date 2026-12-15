-- Keeps the docked Claude pane just tall enough for its prompt box.
--
-- Claude Code can't be told to grow its input upward past its own pane, so
-- this does it from outside: every few hundred ms it reads Claude's screen
-- (`herdr pane read`), measures the prompt box -- the lines between the last
-- two horizontal rules -- and resizes the pane so the box has one spare line
-- to grow into. After you submit, the box is one line again and the pane
-- shrinks back to its resting height.

local util = require("locked_in.util")

local M = {}

local state

local function is_rule(line)
	local _, n = line:gsub("─", "")
	return n >= 20
end

-- Lines in Claude's prompt box, or nil if the screen doesn't look like one.
function M.measure(text)
	local lines = vim.split(text, "\n", { plain = true })
	local rules = {}
	for i = #lines, 1, -1 do
		if is_rule(lines[i]) then
			table.insert(rules, i)
			if #rules == 2 then
				break
			end
		end
	end
	if #rules < 2 then
		return nil
	end
	return rules[1] - rules[2] - 1
end

local function async(args, cb)
	vim.system(args, { text = true }, function(res)
		vim.schedule(function()
			cb(res.code == 0 and res.stdout or nil)
		end)
	end)
end

local function rows(cb)
	async({ "herdr", "pane", "list", "--workspace", vim.env.HERDR_WORKSPACE_ID }, function(out)
		local data = out and util.decode(out)
		local panes = data and data.result and data.result.panes
		if not panes then
			return cb(nil)
		end
		local mine, claude
		for _, p in ipairs(panes) do
			if p.pane_id == vim.env.HERDR_PANE_ID then
				mine = p
			elseif p.pane_id == state.pane then
				claude = p
			end
		end
		cb(mine, claude)
	end)
end

local function tick()
	if not state or state.busy then
		return
	end
	if state.cooldown > 0 then
		state.cooldown = state.cooldown - 1
		return
	end
	state.busy = true
	async({ "herdr", "pane", "read", state.pane, "--source", "visible", "--format", "text" }, function(text)
		local box = text and M.measure(text)
		if not box then
			state.busy = false
			return
		end
		rows(function(mine, claude)
			state.busy = false
			if not mine or not claude or mine.tab_id ~= claude.tab_id then
				-- Claude was moved away; nothing left to manage.
				return M.stop()
			end
			local cur = claude.scroll and claude.scroll.viewport_rows
			local top = mine.scroll and mine.scroll.viewport_rows
			if not cur or not top then
				return
			end
			-- The resting height is whatever the pane is when the box is one line.
			if not state.rest then
				state.rest = cur - math.max(box - 1, 0)
			end
			local total = cur + top
			-- One spare line beyond the box, so Claude has room to draw the next one.
			local want = box > 1 and (state.rest + box) or state.rest
			want = math.min(want, math.floor(total * state.max_share))
			local delta = want - cur
			if delta == 0 then
				return
			end
			local dir = delta > 0 and "up" or "down"
			local amount = math.abs(delta) / total
			async({ "herdr", "pane", "resize", "--pane", state.pane, "--direction", dir, "--amount", tostring(amount) }, function() end)
			-- herdr reports new sizes a beat late; let it settle before measuring.
			state.cooldown = 2
		end)
	end)
end

-- Start managing `pane_id` (the Claude pane docked under this nvim pane).
function M.start(pane_id, opts)
	opts = opts or {}
	M.stop()
	state = {
		pane = pane_id,
		rest = opts.rest_rows,
		max_share = opts.max_share or 0.6,
		cooldown = 2,
		timer = vim.uv.new_timer(),
	}
	state.timer:start(300, opts.interval or 300, vim.schedule_wrap(tick))
end

function M.stop()
	if state and state.timer and not state.timer:is_closing() then
		state.timer:close()
	end
	state = nil
end

function M.active()
	return state ~= nil
end

return M
