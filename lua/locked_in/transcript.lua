-- Reads a Claude Code transcript (.jsonl) into a flat list of items, the way
-- the TUI prints them. Incremental: each update() reads only the bytes
-- appended since the last one, and only message lines are JSON-decoded (the
-- transcript also holds multi-megabyte request blobs nobody needs here).
--
-- Items:
--   { kind = "user",   text, images? }        a prompt you typed (or a /command);
--                                             images = { { key, id?, mime, data (base64) } }
--   { kind = "text",   text }                 Claude's reply text
--   { kind = "tool",   id, name, input, result? = { text, is_error, meta } }
--   { kind = "output", text, is_error? }      what a local /command printed
--   { kind = "notice", text, is_error? }      interrupts, background tasks, compaction

local util = require("locked_in.util")

local M = {}

function M.new(path)
	return { path = path, offset = 0, partial = "", items = {}, tools = {}, title = nil }
end

local WANTED = { user = true, assistant = true, ["ai-title"] = true }

local function wanted(data, pos)
	local t = data:match('^{"type":"([%w%-_]+)"', pos)
	return t == nil or WANTED[t] == true
end

local function strip_ansi(s)
	return (s:gsub("\27%[[%d;?]*[%a]", ""))
end

local function clean(text)
	text = text:gsub("<system%-reminder>.-</system%-reminder>", "")
	text = text:gsub("<command%-message>.-</command%-message>", "")
	text = text:gsub("<command%-name>(.-)</command%-name>", "%1")
	text = text:gsub("<command%-args>(.-)</command%-args>", " %1")
	return vim.trim(text)
end

local function push(r, item)
	table.insert(r.items, item)
	return true
end

-- A user-side string: a prompt, a /command, its output, or a notice.
local function user_string(r, rec, s)
	if rec.isCompactSummary then
		return push(r, { kind = "notice", text = "Conversation compacted" })
	end
	local out = s:match("<local%-command%-stdout>(.-)</local%-command%-stdout>")
	local err = s:match("<local%-command%-stderr>(.-)</local%-command%-stderr>")
	if out or err then
		local text = vim.trim(strip_ansi(out or err))
		return text ~= "" and push(r, { kind = "output", text = text, is_error = err ~= nil }) or false
	end
	if s:match("^%s*<local%-command%-caveat>") then
		return false
	end
	local summary = s:match("^%s*<task%-notification>.-<summary>(.-)</summary>")
	if summary or s:match("^%s*<task%-notification>") then
		return push(r, { kind = "notice", text = summary or "Background task finished" })
	end
	if s:match("^%[Request interrupted") then
		return push(r, { kind = "notice", text = "Interrupted · What should Claude do instead?", is_error = true })
	end
	local cmd = s:match("<command%-name>(.-)</command%-name>")
	if cmd then
		local args = vim.trim(s:match("<command%-args>(.-)</command%-args>") or "")
		return push(r, { kind = "user", text = vim.trim(cmd) .. (args ~= "" and (" " .. args) or "") })
	end
	local text = clean(s)
	return text ~= "" and push(r, { kind = "user", text = text }) or false
end

local function block_text(content)
	if type(content) == "string" then
		return content
	end
	local parts = {}
	for _, b in ipairs(content or {}) do
		if b.type == "text" and b.text then
			table.insert(parts, b.text)
		elseif b.type == "image" then
			table.insert(parts, "[Image]")
		end
	end
	return table.concat(parts, "\n")
end

local function handle(r, rec)
	if rec.isSidechain then
		return false
	end
	if rec.type == "ai-title" then
		if rec.aiTitle and rec.aiTitle ~= r.title then
			r.title = rec.aiTitle
			return true
		end
		return false
	end
	local content = rec.message and rec.message.content
	if rec.type == "user" then
		if rec.isMeta then
			return false
		end
		if type(content) == "string" then
			return user_string(r, rec, content)
		end
		if type(content) ~= "table" then
			return false
		end
		local changed, parts, images = false, {}, 0
		local pasted = {}
		for _, b in ipairs(content) do
			if b.type == "tool_result" then
				local tool = r.tools[b.tool_use_id]
				if tool then
					tool.result = {
						text = strip_ansi(block_text(b.content)),
						is_error = b.is_error == true,
						meta = type(rec.toolUseResult) == "table" and rec.toolUseResult or nil,
					}
					changed = true
				end
			elseif b.type == "text" and b.text then
				table.insert(parts, b.text)
			elseif b.type == "image" then
				images = images + 1
				local src = b.source or {}
				if src.type == "base64" and src.data then
					table.insert(pasted, {
						key = (rec.uuid or tostring(r.offset)) .. ":" .. images,
						id = type(rec.imagePasteIds) == "table" and rec.imagePasteIds[images] or nil,
						mime = src.media_type,
						data = src.data,
					})
				end
			end
		end
		local before = #r.items
		if #parts > 0 then
			local text = table.concat(parts, "\n")
			if images > 0 and not text:find("%[Image") then
				text = text .. ("\n[Image]"):rep(images)
			end
			changed = user_string(r, rec, text) or changed
		elseif images > 0 then
			changed = push(r, { kind = "user", text = ("[Image] "):rep(images) }) or changed
		end
		local last = r.items[#r.items]
		if #pasted > 0 and #r.items > before and last.kind == "user" then
			last.images = pasted
		end
		return changed
	end
	if rec.type == "assistant" and type(content) == "table" then
		local changed = false
		for _, b in ipairs(content) do
			if b.type == "text" and b.text and vim.trim(b.text) ~= "" then
				changed = push(r, { kind = "text", text = vim.trim(b.text) })
			elseif b.type == "tool_use" then
				local item = { kind = "tool", id = b.id, name = b.name or "tool", input = b.input or {} }
				r.tools[b.id or ""] = item
				changed = push(r, item)
			end
		end
		return changed
	end
	return false
end

-- Read what was appended since the last call. Returns true if items changed.
function M.update(r)
	local fd = vim.uv.fs_open(r.path, "r", 438)
	if not fd then
		return false
	end
	local stat = vim.uv.fs_fstat(fd)
	if not stat or stat.size == r.offset then
		vim.uv.fs_close(fd)
		return false
	end
	local changed = false
	if stat.size < r.offset then
		-- Rewritten from scratch: start over.
		r.offset, r.partial, r.items, r.tools, r.title = 0, "", {}, {}, nil
		changed = true
	end
	local data = vim.uv.fs_read(fd, stat.size - r.offset, r.offset) or ""
	vim.uv.fs_close(fd)
	r.offset = r.offset + #data
	data = r.partial .. data
	local cut = data:find("\n[^\n]*$")
	if not cut then
		r.partial = data
		return changed
	end
	r.partial = data:sub(cut + 1)
	local pos = 1
	while pos <= cut do
		local nl = data:find("\n", pos, true) or (cut + 1)
		local ok = nl > pos and wanted(data, pos)
		local line = ok and data:sub(pos, nl - 1)
		pos = nl + 1
		if line then
			local rec = util.decode(line)
			if rec and handle(r, rec) then
				changed = true
			end
		end
	end
	return changed
end

return M
