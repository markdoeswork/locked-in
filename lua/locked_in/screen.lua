-- Reads Claude Code's TUI from a text snapshot of its pane (`herdr agent read`):
-- is its input box showing, what is typed in it, and what it printed above it.
--
--   ❯ /model sonnet                        <- echo of what was sent
--     ⎿  Set model to Sonnet 5 ...         <- Claude's reply
--   ─────────────────────────────
--   ❯                                      <- the input box
--   ─────────────────────────────
--
-- A picker or panel (/model, /help, /config) replaces the input box while
-- herdr still reports the agent as idle, so the box is the only reliable tell.

local M = {}

local function is_rule(line)
	local s = vim.trim(line)
	return #s >= 30 and s:gsub("─", "") == ""
end

-- { input = true, draft = "text in the box", above = { lines above the box } }
-- or { input = false }.
function M.parse(lines)
	local bottom, top
	for i = #lines, 1, -1 do
		if is_rule(lines[i]) then
			if bottom then
				top = i
				break
			end
			bottom = i
		end
	end
	if not top or not vim.trim(lines[top + 1] or ""):find("^❯") then
		return { input = false }
	end
	local draft = vim.tbl_map(vim.trim, vim.list_slice(lines, top + 1, bottom - 1))
	return {
		input = true,
		draft = vim.trim((table.concat(draft, "\n"):gsub("^❯", ""))),
		above = vim.list_slice(lines, 1, top - 1),
	}
end

-- The lines that carry text: no blanks, no right-aligned status such as the
-- effort level or "Update available!".
function M.content(lines)
	local out = {}
	for _, l in ipairs(lines or {}) do
		l = l:gsub("%s+$", "")
		if l ~= "" and not l:find("^" .. string.rep(" ", 20)) then
			table.insert(out, l)
		end
	end
	return out
end

-- What Claude printed after `sent`: the lines under its echo, or for commands
-- it doesn't echo (an unknown command) the last "●" message. nil if neither.
function M.reply(above, sent)
	local lines = M.content(above)
	local echo = "❯ " .. vim.trim(vim.split(sent, "\n", { plain = true })[1])
	local from
	for i = #lines, 1, -1 do
		if vim.trim(lines[i]) == echo then
			from = i + 1
			break
		end
	end
	if not from then
		for i = #lines, 1, -1 do
			if vim.trim(lines[i]):find("^●") then
				from = i
				break
			end
		end
	end
	if not from or from > #lines then
		return nil
	end
	local out = {}
	for i = from, math.min(#lines, from + 5) do
		local l = vim.trim(lines[i]):gsub("^⎿%s*", ""):gsub("^●%s*", "")
		table.insert(out, l)
	end
	return table.concat(out, "\n")
end

return M
