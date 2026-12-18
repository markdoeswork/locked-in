-- The Claude conversation as one Neovim buffer, printed the way Claude Code
-- prints it (oldest at the top, newest at the bottom) with the prompt as the
-- last lines of the same buffer. It is plain text, so every vim motion works.
--
--   > your prompt
--
--   ● Claude's reply
--
--   ● Bash(git status)
--     ⎿  On branch main
--
--   ───────────────────────────
--   ❯ the prompt you're writing          <- ordinary buffer lines
--   ───────────────────────────
--
-- Keys (buffer-local):
--   i a o I A O   anywhere above the prompt: jump to the prompt and type
--   <C-s>         send the prompt (normal or insert);  <CR> in the prompt sends too
--   <C-p> <C-n>   in the prompt: step through prompts you've sent
--   ]] [[         next / previous prompt you sent
--   gf gF <C-w>f  open the file (file:line works) or URL under the cursor
--   q             close the window
--
-- The transcript text is redrawn from the file, so edits there are undone at
-- once; only the prompt lines are yours to edit.

local util = require("locked_in.util")
local session = require("locked_in.session")
local herdr = require("locked_in.herdr")
local screen = require("locked_in.screen")
local transcript = require("locked_in.transcript")
local image = require("locked_in.image")

local M = {}

local NAME = "locked-in://claude"
local ns = vim.api.nvim_create_namespace("locked_in_view")
local ns_prompt = vim.api.nvim_create_namespace("locked_in_prompt")

-- One conversation per Neovim (one herdr space): a single state table.
local st = {
	buf = nil,
	reader = nil, -- transcript.new()
	session_id = nil,
	pid = nil,
	cwd = nil,
	lines = {}, -- rendered transcript lines
	keys = {}, -- per-line keys, to redraw only what changed
	n = 0, -- transcript line count; the prompt starts at row n (0-based)
	user_rows = {}, -- 1-based rows where each prompt you sent starts
	head = nil, -- extmark id at the prompt's first line
	agent = nil, -- herdr agent (status, title)
	rendering = false,
	repair_pending = false,
	-- Images pasted into the prompt, by the N of their [Image #N]:
	-- { path, rows? (thumbnail), err? }. Kept for the whole session, so `u`
	-- and the history bring a pasted image back too.
	images = {},
	image_next = 1,
}

local IMAGE_TOKEN = "%[Image #(%d+)%]"

local send_with_images
local hist_idx, hist_draft -- where <Up>/<C-p> is in the history, and the draft it replaced

-- ---------------------------------------------------------------------------
-- Colours: Claude Code's, overridable (they're all `default`).
-- ---------------------------------------------------------------------------

local function mix(a, b, t)
	local function ch(x, s)
		return math.floor(x / s) % 256
	end
	local out = 0
	for _, s in ipairs({ 65536, 256, 1 }) do
		out = out + math.floor(ch(a, s) * (1 - t) + ch(b, s) * t + 0.5) * s
	end
	return out
end

local function set_hl()
	image.reset_hl()
	local dark = vim.o.background == "dark"
	local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
	local bg = normal.bg or (dark and 0x1e1e1e or 0xffffff)
	local fg = normal.fg or (dark and 0xe0e0e0 or 0x202020)
	local hl = function(name, val)
		val.default = true
		vim.api.nvim_set_hl(0, name, val)
	end
	hl("LockedInUser", { bg = mix(bg, fg, 0.09) })
	hl("LockedInUserMark", { fg = dark and "#999999" or "#666666", bg = mix(bg, fg, 0.09) })
	hl("LockedInDim", { fg = dark and "#999999" or "#666666" })
	hl("LockedInClaude", { fg = "#D77757" })
	hl("LockedInSuccess", { fg = dark and "#4EBA65" or "#2C7A39" })
	hl("LockedInError", { fg = dark and "#FF6B80" or "#AB2B3F" })
	hl("LockedInTool", { bold = true })
	hl("LockedInBullet", { fg = fg })
	hl("LockedInRule", { fg = dark and "#888888" or "#999999" })
	hl("LockedInAdd", { bg = dark and "#1f3a26" or "#dcf5e0" })
	hl("LockedInDel", { bg = dark and "#45232a" or "#fbe1e4" })
	hl("LockedInAddNr", { fg = dark and "#7fd88f" or "#2C7A39", bg = dark and "#1f3a26" or "#dcf5e0" })
	hl("LockedInDelNr", { fg = dark and "#ff8a9a" or "#AB2B3F", bg = dark and "#45232a" or "#fbe1e4" })
	hl("LockedInPrompt", { fg = dark and "#bbbbbb" or "#444444" })
end

-- ---------------------------------------------------------------------------
-- Rendering items into lines
-- ---------------------------------------------------------------------------

local function rel(p)
	p = tostring(p or "")
	if st.cwd and p:sub(1, #st.cwd + 1) == st.cwd .. "/" then
		return p:sub(#st.cwd + 2)
	end
	return p
end

local function first_line(s)
	s = tostring(s or "")
	local l = s:match("^[^\n]*") or ""
	return #l < #s and (l .. " …") or l
end

local function split(s)
	return vim.split(s, "\n", { plain = true })
end

local function plural(n, word)
	return n .. " " .. word .. (n == 1 and "" or "s")
end

local function tool_title(t)
	local i, name = t.input, t.name
	if name == "Bash" then
		return name, "(" .. first_line(i.command) .. ")"
	elseif name == "Read" or name == "Write" then
		return name, "(" .. rel(i.file_path) .. ")"
	elseif name == "Edit" or name == "MultiEdit" then
		return "Update", "(" .. rel(i.file_path) .. ")"
	elseif name == "NotebookEdit" then
		return "Update", "(" .. rel(i.notebook_path) .. ")"
	elseif name == "Grep" then
		local path = i.path and (', path: "' .. rel(i.path) .. '"') or ""
		return "Search", '(pattern: "' .. tostring(i.pattern or "") .. '"' .. path .. ")"
	elseif name == "Glob" then
		return "Search", '(pattern: "' .. tostring(i.pattern or "") .. '")'
	elseif name == "WebFetch" then
		return "Fetch", "(" .. tostring(i.url or "") .. ")"
	elseif name == "WebSearch" then
		return "Web Search", '("' .. tostring(i.query or "") .. '")'
	elseif name == "Task" or name == "Agent" then
		return i.subagent_type or name, "(" .. first_line(i.description) .. ")"
	elseif name == "TodoWrite" then
		return "Update Todos", ""
	elseif name == "Skill" then
		return "Skill", "(" .. tostring(i.skill or "") .. ")"
	end
	local server, tool = name:match("^mcp__(.-)__(.+)$")
	if server then
		return server .. " - " .. tool, " (MCP)"
	end
	local detail = i.description or i.command or i.file_path or i.pattern or i.url or i.query or i.prompt
	return name, detail and ("(" .. first_line(detail) .. ")") or ""
end

local function head_lines(text, max)
	local lines = split((text:gsub("%s+$", "")))
	while #lines > 0 and vim.trim(lines[1]) == "" do
		table.remove(lines, 1)
	end
	if #lines == 0 then
		return { "(No content)" }
	end
	local out = vim.list_slice(lines, 1, max)
	if #lines > max then
		table.insert(out, "… +" .. plural(#lines - max, "line"))
	end
	return out
end

-- The ⎿ lines under a tool: { lines, hl }.
local tool_diff -- defined below

local function tool_result(t)
	local r = t.result
	if not r then
		return nil
	end
	local i, meta, name = t.input, r.meta or {}, t.name
	if r.is_error then
		local text = r.text:gsub("</?tool_use_error>", "")
		return head_lines(text, 3), "LockedInError"
	end
	if name == "Read" then
		local n = type(meta.file) == "table" and meta.file.numLines or #split(r.text)
		return { "Read " .. plural(n, "line") }
	elseif (name == "Edit" or name == "MultiEdit" or name == "NotebookEdit" or name == "Write") and tool_diff(t) then
		return nil
	elseif name == "Edit" or name == "MultiEdit" or name == "NotebookEdit" then
		local add, del = 0, 0
		if type(meta.structuredPatch) == "table" then
			for _, h in ipairs(meta.structuredPatch) do
				for _, l in ipairs(h.lines or {}) do
					local c = l:sub(1, 1)
					add = add + (c == "+" and 1 or 0)
					del = del + (c == "-" and 1 or 0)
				end
			end
		else
			add, del = #split(tostring(i.new_string or "")), #split(tostring(i.old_string or ""))
		end
		return {
			("Updated %s with %s and %s"):format(
				rel(i.file_path or i.notebook_path),
				plural(add, "addition"),
				plural(del, "removal")
			),
		}
	elseif name == "Write" then
		return { ("Wrote %s to %s"):format(plural(#split(tostring(i.content or "")), "line"), rel(i.file_path)) }
	elseif name == "TodoWrite" and type(i.todos) == "table" then
		local out = {}
		for _, td in ipairs(i.todos) do
			local box = td.status == "completed" and "☒ " or td.status == "in_progress" and "◼ " or "☐ "
			table.insert(out, box .. tostring(td.content or ""))
		end
		return #out > 0 and out or { "(No todos)" }
	elseif name == "Grep" or name == "Glob" then
		return head_lines(r.text, 1)
	end
	return head_lines(r.text, 3)
end

-- Syntax highlighting runs after the text is on screen, a few ms at a time,
-- so opening a long conversation isn't held up by it. `later(fn)` queues the
-- work; when the queue empties, the highlights are placed (text untouched).
local pending, working_queue = {}, false
local rehighlight -- defined below
local thumb_lines -- defined below

local function run_pending()
	local t0 = vim.uv.hrtime()
	while #pending > 0 and (vim.uv.hrtime() - t0) < 8e6 do
		pcall(table.remove(pending, 1))
	end
	if #pending > 0 then
		vim.defer_fn(run_pending, 0)
	else
		working_queue = false
		rehighlight()
	end
end

local function later(fn)
	table.insert(pending, fn)
	if not working_queue then
		working_queue = true
		vim.defer_fn(run_pending, 0)
	end
end

-- Tree-sitter highlighting for a string, parsed on its own so it can't bleed
-- into the lines around it: { [row] = { {col, end_col, hl, conceal?}, ... } }.
local function ts_spans(text, lang)
	local spans = {}
	local ok, parser = pcall(vim.treesitter.get_string_parser, text, lang)
	if not ok or not parser then
		return spans
	end
	pcall(function()
		parser:parse(true)
		local text_lines = split(text)
		parser:for_each_tree(function(tree, ltree)
			local query = vim.treesitter.query.get(ltree:lang(), "highlights")
			if not query then
				return
			end
			local suffix = "." .. ltree:lang()
			for id, node, metadata in query:iter_captures(tree:root(), text, 0, -1) do
				local name = query.captures[id]
				if not name:match("^_") and name ~= "spell" and name ~= "nospell" then
					local conceal = metadata.conceal or (metadata[id] and metadata[id].conceal)
					local sr, sc, er, ec = node:range()
					for row = sr, er do
						local from = row == sr and sc or 0
						local to = row == er and ec or #(text_lines[row + 1] or "")
						if to > from then
							spans[row] = spans[row] or {}
							table.insert(spans[row], { from, to, "@" .. name .. suffix, conceal })
						end
					end
				end
			end
		end)
	end)
	return spans
end

-- Markdown for one reply, computed in the background. Cached on the item;
-- replies never change.
local function markdown(it)
	if not it.md and not it.md_queued then
		it.md_queued = true
		later(function()
			it.md = ts_spans(it.text, "markdown")
		end)
	end
	return it.md or {}
end

-- ---------------------------------------------------------------------------
-- Diffs, the way Claude prints them under an edit:
--   ⎿  Updated lua/foo.lua with 1 addition and 1 removal
--      12   context
--      13 - old line
--      13 + new line
-- ---------------------------------------------------------------------------

local MAX_DIFF_LINES = 80

local function lang_for(path)
	local ft = vim.filetype.match({ filename = path })
	return ft and vim.treesitter.language.get_lang(ft) or nil
end

-- Lines ({ text, spec }) for one file's hunks. Each code line knows where it
-- is in the file (spec.loc), for gf.
local function file_diff(path, hunks, verb)
	local entries, add, del, maxn = {}, 0, 0, 1
	for hi, h in ipairs(hunks) do
		if hi > 1 then
			table.insert(entries, { gap = true })
		end
		local old, new = tonumber(h.oldStart) or 1, tonumber(h.newStart) or 1
		for _, l in ipairs(h.lines or {}) do
			local sign, code = l:sub(1, 1), l:sub(2)
			local num, at
			if sign == "+" then
				num, at, new, add = new, new, new + 1, add + 1
			elseif sign == "-" then
				num, at, old, del = old, new, old + 1, del + 1
			else
				sign = " "
				num, at, old, new = new, new, old + 1, new + 1
			end
			maxn = math.max(maxn, num)
			table.insert(entries, { sign = sign, code = code, num = num, at = at })
		end
	end
	local shown = rel(path)
	local header = ("%s %s with %s and %s"):format(verb, shown, plural(add, "addition"), plural(del, "removal"))
	if del == 0 then
		header = ("%s %s with %s"):format(verb, shown, plural(add, "addition"))
	elseif add == 0 then
		header = ("%s %s with %s"):format(verb, shown, plural(del, "removal"))
	end
	local out = {
		{ header, { pre = { "  ⎿  ", "LockedInDim" }, hl = "LockedInTool", hl_from = #verb + 1, hl_end = #verb + 1 + #shown } },
	}

	local code_specs = {}

	local width = #tostring(maxn)
	local shown_n = 0
	for _, e in ipairs(entries) do
		if shown_n >= MAX_DIFF_LINES then
			local rest = #entries - shown_n
			table.insert(out, { "… +" .. plural(rest, "line"), { pre = { "     ", "LockedInDim" }, hl = "LockedInDim" } })
			break
		end
		shown_n = shown_n + 1
		if e.gap then
			table.insert(out, { "...", { pre = { "     ", "LockedInDim" }, hl = "LockedInDim" } })
		else
			local num = string.rep(" ", width - #tostring(e.num)) .. e.num
			local mark = e.sign == " " and "  " or (e.sign .. " ")
			table.insert(out, {
				e.code,
				{
					pre = { "     " .. num .. " " .. mark, e.sign == "+" and "LockedInAddNr" or e.sign == "-" and "LockedInDelNr" or "LockedInDim" },
					line_hl = e.sign == "+" and "LockedInAdd" or e.sign == "-" and "LockedInDel" or nil,
					loc = { path = path, lnum = e.at },
				},
			})
			table.insert(code_specs, { e.code, out[#out][2] })
		end
	end
	-- Syntax-highlight the shown code lines together, as one chunk of the file.
	local lang = lang_for(path)
	if lang and #code_specs > 0 then
		later(function()
			local code = {}
			for k, c in ipairs(code_specs) do
				code[k] = c[1]
			end
			local spans = ts_spans(table.concat(code, "\n"), lang)
			for k, c in ipairs(code_specs) do
				c[2].md = spans[k - 1]
			end
		end)
	end
	return out
end

-- The diff lines under a tool, or nil. Cached: a tool's result never changes.
function tool_diff(t)
	local r = t.result
	if not r or r.is_error then
		return nil
	end
	if t.diff ~= nil then
		return t.diff or nil
	end
	local meta, i, out = r.meta or {}, t.input, nil
	if type(meta.structuredPatch) == "table" and #meta.structuredPatch > 0 then
		out = file_diff(meta.filePath or i.file_path or i.notebook_path or "", meta.structuredPatch, "Updated")
	elseif t.name == "Write" and type(i.content) == "string" then
		-- A new file: its first lines, numbered.
		local lines = split(i.content)
		local hunk = { oldStart = 1, newStart = 1, lines = {} }
		for k = 1, math.min(#lines, 10) do
			table.insert(hunk.lines, " " .. lines[k])
		end
		out = file_diff(i.file_path or "", { hunk }, "Wrote")
		out[1][1] = ("Wrote %s to %s"):format(plural(#lines, "line"), rel(i.file_path))
		out[1][2].hl_from, out[1][2].hl_end = #out[1][1] - #rel(i.file_path), #out[1][1]
		if #lines > 10 then
			table.insert(out, { "… +" .. plural(#lines - 10, "line"), { pre = { "     ", "LockedInDim" }, hl = "LockedInDim" } })
		end
	elseif type(meta.bashEditDiff) == "table" and type(meta.bashEditDiff.files) == "table" then
		-- Files a shell command changed.
		out = {}
		for _, f in ipairs(meta.bashEditDiff.files) do
			vim.list_extend(out, file_diff(f.filePath or "", f.hunks or {}, "Updated"))
		end
		local more = tonumber(meta.bashEditDiff.moreFiles) or 0
		if more > 0 then
			table.insert(out, { "… and " .. plural(more, "more file"), { pre = { "     ", "LockedInDim" }, hl = "LockedInDim" } })
		end
		if #out == 0 then
			out = nil
		end
	end
	t.diff = out or false
	return out
end

-- Render every item. Each line gets a spec: { pre = {text, hl}, line_hl, hl }.
local function render()
	local r = st.reader
	local lines, specs, user_rows = {}, {}, {}
	local function add(text, spec)
		table.insert(lines, text)
		table.insert(specs, spec or false)
	end
	local function block(text_lines, bullet, cont, extra)
		for k, l in ipairs(text_lines) do
			local spec = vim.tbl_extend("force", {}, extra or {})
			if l ~= "" or spec.line_hl then
				spec.pre = k == 1 and bullet or cont
			end
			add(l, spec)
		end
	end

	add("✻ " .. ((r and r.title) or "Claude Code"), { hl = "LockedInClaude" })
	add(st.cwd and vim.fn.fnamemodify(st.cwd, ":~") or "no Claude session in this space yet", { hl = "LockedInDim" })

	for _, it in ipairs(r and r.items or {}) do
		-- A /command's output sits right under it; everything else gets a gap.
		if it.kind ~= "output" then
			add("")
		end
		if it.kind == "user" then
			table.insert(user_rows, #lines + 1)
			block(split(it.text), { "> ", "LockedInUserMark" }, { "  ", "LockedInUserMark" }, { line_hl = "LockedInUser" })
			-- Its images go under it, on an empty line of their own (snacks
			-- marks an image on a line with text with an icon).
			if it.images and require("locked_in").config.image_preview then
				add("", { images = it.images })
			end
		elseif it.kind == "text" then
			local md = markdown(it)
			local first = #lines + 1
			block(split(it.text), { "● ", "LockedInBullet" }, { "  " })
			for row, sp in pairs(md) do
				if specs[first + row] then
					specs[first + row].md = sp
				end
			end
		elseif it.kind == "tool" then
			local name, args = tool_title(it)
			local res, res_hl = tool_result(it)
			local dot = not it.result and "LockedInDim" or it.result.is_error and "LockedInError" or "LockedInSuccess"
			add(name .. args, { pre = { "● ", dot }, hl = "LockedInTool", hl_end = #name })
			for k, l in ipairs(res or {}) do
				add(l, { pre = { k == 1 and "  ⎿  " or "     ", "LockedInDim" }, hl = res_hl or "LockedInDim" })
			end
			for _, d in ipairs(tool_diff(it) or {}) do
				add(d[1], d[2])
			end
		elseif it.kind == "output" or it.kind == "notice" then
			local hl = it.is_error and "LockedInError" or "LockedInDim"
			for k, l in ipairs(split(it.text)) do
				add(l, { pre = { k == 1 and "  ⎿  " or "     ", "LockedInDim" }, hl = hl })
			end
		end
	end
	add("")
	return lines, specs, user_rows
end

-- ---------------------------------------------------------------------------
-- Writing to the buffer
-- ---------------------------------------------------------------------------

local function key(text, spec)
	if not spec then
		return text
	end
	return table.concat({
		text,
		spec.pre and (spec.pre[1] .. (spec.pre[2] or "")) or "",
		spec.line_hl or "",
		spec.hl or "",
		tostring(spec.hl_end or ""),
		tostring(spec.hl_from or ""),
		spec.images and #spec.images or "",
	}, "\0")
end

-- Thumbnails of images in the conversation, by transcript key:
-- { rows?, err? }; absent until asked for, {} while being made.
local thumbs = {}
local thumbs_redraw = false
-- snacks.nvim image placements for the conversation, by transcript key.
local placements = {}

local function close_placements()
	for key, p in pairs(placements) do
		pcall(p.close, p)
		placements[key] = nil
	end
end

-- The real image (snacks) under `row`; true if it's placed.
local function place_real(row, img)
	local p = placements[img.key]
	if p and not p.closed then
		if p.opts.pos[1] ~= row + 1 then
			p.opts.pos = { row + 1, 0 }
		end
		p:update()
		return true
	end
	local path = img.path or image.save_data(img.key, img.data, img.mime)
	if not path then
		return false
	end
	img.path, img.data = path, nil
	local cfg = require("locked_in").config.image_preview
	local ok, placed = pcall(Snacks.image.placement.new, st.buf, path, {
		pos = { row + 1, 0 },
		inline = true,
		max_width = cfg.cols or 48,
		max_height = cfg.rows or 14,
	})
	placements[img.key] = ok and placed or nil
	return ok
end

local function conversation_thumbs(images)
	local cfg = require("locked_in").config.image_preview
	local entries = {}
	for k, img in ipairs(images) do
		local t = thumbs[img.key]
		if not t and cfg and vim.o.termguicolors then
			t = {}
			thumbs[img.key] = t
			image.thumbnail(img.path or { data = img.data }, cfg.cols or 48, cfg.rows or 14, function(rows, err)
				t.rows, t.err = rows, err
				img.data = nil -- the thumbnail is all that's needed now
				-- One re-place for a burst of finished thumbnails.
				if not thumbs_redraw then
					thumbs_redraw = true
					vim.schedule(function()
						thumbs_redraw = false
						rehighlight()
					end)
				end
			end)
		end
		if t and t.rows then
			img.data = nil
		end
		table.insert(entries, {
			label = "Image" .. (img.id and (" #" .. img.id) or (#images > 1 and (" " .. k) or "")),
			rows = t and t.rows,
			msg = t and t.err or (not t and "[image]") or (not t.rows and "…") or nil,
			err = t and t.err,
		})
	end
	return entries
end

local function place(row, text, spec)
	if not spec then
		return
	end
	local buf = st.buf
	if spec.images then
		local rest = {}
		for _, img in ipairs(spec.images) do
			if not (image.real() and place_real(row, img)) then
				table.insert(rest, img)
			end
		end
		if #rest > 0 then
			local lines = thumb_lines(conversation_thumbs(rest))
			table.remove(lines, 1) -- the empty line is the gap
			vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { virt_lines = lines })
		end
	end
	if spec.pre then
		vim.api.nvim_buf_set_extmark(buf, ns, row, 0, {
			virt_text = { { spec.pre[1], spec.pre[2] or "LockedInDim" } },
			virt_text_pos = "inline",
			right_gravity = false,
			line_hl_group = spec.line_hl,
		})
	elseif spec.line_hl then
		vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { line_hl_group = spec.line_hl })
	end
	for _, m in ipairs(spec.md or {}) do
		pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, m[1], {
			end_col = math.min(m[2], #text),
			hl_group = m[3],
			conceal = m[4],
			priority = 100,
		})
	end
	if spec.hl and #text > 0 then
		vim.api.nvim_buf_set_extmark(buf, ns, row, math.min(spec.hl_from or 0, #text), {
			end_col = math.min(spec.hl_end or #text, #text),
			hl_group = spec.hl,
			priority = 200,
		})
	end
end

-- Change the buffer without leaving an undo step behind: an undo here would
-- only bring back stale transcript text.
local function write(start, stop, lines)
	local buf = st.buf
	local ul = vim.bo[buf].undolevels
	st.rendering = true
	vim.bo[buf].undolevels = -1
	local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, start, stop, false, lines)
	vim.bo[buf].undolevels = ul
	st.rendering = false
	if not ok then
		error(err)
	end
end

local RULE = string.rep("─", 400)
local STATUS = {
	idle = { "ready", "LockedInSuccess" },
	done = { "done", "LockedInSuccess" },
	working = { "working", "LockedInClaude" },
	blocked = { "waiting on you", "LockedInError" },
}

local function prompt_start()
	if not st.head then
		return st.n
	end
	local pos = vim.api.nvim_buf_get_extmark_by_id(st.buf, ns_prompt, st.head, {})
	return pos[1] or st.n
end

-- Scroll windows sitting in the prompt so the bottom of the buffer (the
-- prompt and the rule and status under it) fills the bottom of the window.
local function follow(wins)
	local last = vim.api.nvim_buf_line_count(st.buf) - 1
	for _, win in ipairs(wins) do
		if vim.api.nvim_win_is_valid(win) then
			local height = vim.api.nvim_win_get_height(win)
			local function h(row)
				return vim.api.nvim_win_text_height(win, { start_row = row, end_row = row }).all
			end
			-- The rule and status under the last line aren't counted by Neovim.
			local top, used = last, h(last) + 2
			while top > 0 and used + h(top - 1) <= height do
				top = top - 1
				used = used + h(top)
			end
			vim.api.nvim_win_call(win, function()
				vim.fn.winrestview({ topline = top + 1 })
			end)
		end
	end
end

local function in_prompt(win)
	win = win or 0
	return vim.api.nvim_win_get_cursor(win)[1] > st.n
end

-- The rules around the prompt, the ❯ in front of it and the status under it.
--
-- Called on every keystroke in the prompt, so it changes nothing that's
-- already right: each mark is moved or rewritten in place (by id) only when
-- its row or content differs. Deleting and re-adding them makes the screen
-- flicker.
local pm = { head = nil, tail = nil, conts = {}, head_sig = nil, tail_sig = nil, count = nil }

local function status_chunks()
	local a = st.agent
	local status
	if a then
		local s = STATUS[a.agent_status] or { a.agent_status or "?", "LockedInDim" }
		status = {
			{ "  Claude ", "LockedInDim" },
			{ '"' .. (a.terminal_title_stripped or "Claude") .. '"', "LockedInDim" },
			{ " · ", "LockedInDim" },
			{ s[1], s[2] },
		}
	else
		local why = herdr.available() and "no Claude in this herdr workspace" or "not inside herdr: can't send"
		status = { { "  " .. why, "LockedInError" } }
	end
	table.insert(status, { "   <C-s> send · <C-p>/<C-n> history · <C-v> image", "LockedInDim" })
	return status
end

local function mark_row(id)
	if not id then
		return nil
	end
	local pos = vim.api.nvim_buf_get_extmark_by_id(st.buf, ns_prompt, id, {})
	return pos[1]
end

-- Thumbnail blocks side by side, two spaces apart, wrapping to the
-- window's width. `entries`: { { label, rows? (thumbnail), msg?, err? } }.
-- Returns virt_lines (starting with a blank one) and the width used.
function thumb_lines(entries)
	local blocks = {}
	for _, e in ipairs(entries) do
		local block = { width = #e.label, rows = { { { e.label, "LockedInDim" } } } }
		if e.rows then
			for _, r in ipairs(e.rows) do
				for _, c in ipairs(r.chunks) do
					image.ensure(c[2])
				end
				block.width = math.max(block.width, r.width)
				table.insert(block.rows, r.chunks)
			end
		elseif e.msg then
			block.width = math.max(block.width, vim.fn.strdisplaywidth(e.msg))
			table.insert(block.rows, { { e.msg, e.err and "LockedInError" or "LockedInDim" } })
		end
		table.insert(blocks, block)
	end

	local win = st.buf and vim.fn.bufwinid(st.buf) or -1
	local max = (win ~= -1 and vim.api.nvim_win_get_width(win) or 80) - 4
	local out = { { { "" } } }
	local i = 1
	while i <= #blocks do
		local band, width = {}, 0
		repeat
			table.insert(band, blocks[i])
			width = width + blocks[i].width + 2
			i = i + 1
		until i > #blocks or width + blocks[i].width > max
		local height = 0
		for _, b in ipairs(band) do
			height = math.max(height, #b.rows)
		end
		for r = 1, height do
			local line = { { "  " } }
			for k, b in ipairs(band) do
				local used = 0
				for _, c in ipairs(b.rows[r] or {}) do
					table.insert(line, c)
					used = used + vim.fn.strdisplaywidth(c[1])
				end
				if k < #band then
					table.insert(line, { string.rep(" ", b.width - used + 2) })
				end
			end
			table.insert(out, line)
		end
	end
	return out, max
end

-- Thumbnails of the images in the prompt: virt_lines to put above the
-- bottom rule, and a key that changes when they do.
local function image_tray(lines)
	local seen, entries, sig = {}, {}, {}
	for _, line in ipairs(lines) do
		for n in line:gmatch(IMAGE_TOKEN) do
			local id = tonumber(n)
			local img = st.images[id]
			if img and not seen[id] then
				seen[id] = true
				table.insert(entries, {
					label = "Image #" .. id,
					rows = img.rows,
					msg = img.err or vim.fn.fnamemodify(img.path, ":t"),
					err = img.err,
				})
				table.insert(sig, id .. (img.rows and "r" or img.err and "e" or "p"))
			end
		end
	end
	if #entries == 0 then
		return {}, ""
	end
	local out, max = thumb_lines(entries)
	return out, table.concat(sig, ",") .. "@" .. max
end

local function draw_prompt()
	local buf = st.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) or st.repair_pending then
		return
	end
	local count = vim.api.nvim_buf_line_count(buf)
	-- Every prompt line got deleted (`dd` on the last one, `dG`): put an
	-- empty one back, as part of the same undo step, and keep the cursor in it.
	if count <= st.n then
		pcall(vim.cmd.undojoin)
		vim.api.nvim_buf_set_lines(buf, count, count, false, { "" })
		count = vim.api.nvim_buf_line_count(buf)
		for _, win in ipairs(vim.fn.win_findbuf(buf)) do
			if vim.api.nvim_win_get_cursor(win)[1] >= st.n then
				vim.api.nvim_win_set_cursor(win, { count, 0 })
			end
		end
		pm.count = nil -- scroll the status back into view below
	end
	local working = st.agent and st.agent.agent_status == "working"

	-- Above the first prompt line: (✻ Working…) and the top rule; ❯ in front.
	local head_sig = st.n .. (working and "w" or "")
	if head_sig ~= pm.head_sig or mark_row(pm.head) ~= st.n then
		local above = {}
		if working then
			table.insert(above, { { "✻ Working…", "LockedInClaude" } })
			table.insert(above, { { "" } })
		end
		table.insert(above, { { RULE, "LockedInRule" } })
		pm.head = vim.api.nvim_buf_set_extmark(buf, ns_prompt, st.n, 0, {
			id = pm.head,
			virt_lines = above,
			virt_lines_above = true,
			virt_text = { { "❯ ", "LockedInPrompt" } },
			virt_text_pos = "inline",
			right_gravity = false,
		})
		pm.head_sig = head_sig
	end
	st.head = pm.head

	-- Two spaces in front of every further prompt line, so they line up
	-- under the first. Only rows missing one (a new line) get a new mark.
	local have = {}
	for id, _ in pairs(pm.conts) do
		local row = mark_row(id)
		if not row or row <= st.n or row >= count or have[row] then
			vim.api.nvim_buf_del_extmark(buf, ns_prompt, id)
			pm.conts[id] = nil
		else
			have[row] = true
		end
	end
	for row = st.n + 1, count - 1 do
		if not have[row] then
			local id = vim.api.nvim_buf_set_extmark(buf, ns_prompt, row, 0, {
				virt_text = { { "  " } },
				virt_text_pos = "inline",
				right_gravity = false,
			})
			pm.conts[id] = true
		end
	end

	-- Under the last line: the bottom rule and the status.
	local status = status_chunks()
	local tray, tray_sig = {}, ""
	if next(st.images) then
		tray, tray_sig = image_tray(vim.api.nvim_buf_get_lines(buf, st.n, count, false))
	end
	local tail_sig = vim.inspect(status) .. tray_sig
	if tail_sig ~= pm.tail_sig or mark_row(pm.tail) ~= count - 1 then
		table.insert(tray, { { RULE, "LockedInRule" } })
		table.insert(tray, status)
		pm.tail = vim.api.nvim_buf_set_extmark(buf, ns_prompt, count - 1, 0, {
			id = pm.tail,
			virt_lines = tray,
		})
		pm.tail_sig = tail_sig
	end

	-- The prompt grew or shrank a line: keep its bottom in view.
	if count ~= pm.count then
		pm.count = count
		local wins = {}
		for _, win in ipairs(vim.fn.win_findbuf(buf)) do
			if in_prompt(win) then
				table.insert(wins, win)
			end
		end
		follow(wins)
	end
end

-- Redraw the transcript part, touching only lines from the first change on.
local function redraw()
	local buf = st.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local lines, specs, user_rows = render()
	local keys = {}
	for k, l in ipairs(lines) do
		keys[k] = key(l, specs[k])
	end
	st.user_rows = user_rows
	local old = st.keys
	local first = 1
	while first <= #old and first <= #keys and old[first] == keys[first] do
		first = first + 1
	end
	if first > #old and first > #keys then
		return
	end
	local followers = {}
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		if in_prompt(win) then
			table.insert(followers, win)
		end
	end
	write(first - 1, st.n, vim.list_slice(lines, first))
	-- To the end: marks on replaced lines slide down to the first line after
	-- them (the prompt's), and only transcript marks live in `ns`.
	vim.api.nvim_buf_clear_namespace(buf, ns, first - 1, -1)
	for k = first, #lines do
		place(k - 1, lines[k], specs[k])
	end
	st.lines, st.keys, st.n, st.specs = lines, keys, #lines, specs
	if vim.api.nvim_buf_line_count(buf) == st.n then
		write(st.n, st.n, { "" })
	end
	draw_prompt()
	follow(followers)
end

-- Highlights finished in the background: place every mark again from fresh
-- specs. The text is the same, so the buffer isn't touched.
function rehighlight()
	local buf = st.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) or st.repair_pending then
		return
	end
	local lines, specs = render()
	if #lines ~= st.n then
		return redraw()
	end
	st.specs = specs
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for k = 1, st.n do
		place(k - 1, st.lines[k], specs[k])
	end
end

-- Something edited the transcript part: redraw all of it above wherever the
-- prompt has moved to, which keeps the prompt text.
local function repair()
	if not (st.buf and vim.api.nvim_buf_is_valid(st.buf)) then
		st.repair_pending = false
		return
	end
	st.n = prompt_start()
	st.keys = {}
	st.repair_pending = false
	redraw()
end

-- ---------------------------------------------------------------------------
-- Following the transcript and the session
-- ---------------------------------------------------------------------------

local watcher, debounce, ticker
local tick_n = 0

local function stop_watch()
	for _, h in ipairs({ watcher, debounce }) do
		if h and not h:is_closing() then
			h:close()
		end
	end
	watcher, debounce = nil, nil
end

local function pull()
	if st.reader and transcript.update(st.reader) then
		redraw()
	end
end

local function watch(path)
	stop_watch()
	watcher, debounce = vim.uv.new_fs_event(), vim.uv.new_timer()
	if not (watcher and debounce) then
		return
	end
	watcher:start(path, {}, function()
		debounce:stop()
		debounce:start(30, 0, vim.schedule_wrap(pull))
	end)
end

-- Point the view at this space's Claude session (or at `s` if given).
local function attach(s)
	s = s or session.current()
	if not (s and s.session_id and s.transcript) then
		st.pid = s and s.pid or nil
		return false
	end
	if s.session_id == st.session_id then
		return true
	end
	st.session_id, st.pid, st.cwd = s.session_id, s.pid, s.cwd
	close_placements()
	st.reader = transcript.new(s.transcript)
	transcript.update(st.reader)
	watch(s.transcript)
	return true
end

local function visible()
	return st.buf and vim.api.nvim_buf_is_valid(st.buf) and #vim.fn.win_findbuf(st.buf) > 0
end

local function pick(agents)
	for _, a in ipairs(agents) do
		if a.agent == "claude" and st.agent and a.pane_id == st.agent.pane_id then
			return a
		end
	end
	return session.space_agent(agents)
end

local function stop_ticker()
	if ticker and not ticker:is_closing() then
		ticker:close()
	end
	ticker = nil
end

-- Once a second while the view is on screen: Claude's state for the status
-- line, a /clear or restart (new session), and a poll in case the file
-- watcher missed a write.
local function tick()
	if not visible() then
		return stop_ticker()
	end
	tick_n = tick_n + 1
	if herdr.available() then
		herdr.agents_async(function(agents)
			if not agents then
				return
			end
			local a = pick(agents)
			local before = st.agent and (st.agent.agent_status .. (st.agent.terminal_title_stripped or ""))
			local after = a and (a.agent_status .. (a.terminal_title_stripped or ""))
			st.agent = a
			if before ~= after then
				draw_prompt()
			end
		end)
	end
	-- A new session id from the same process (/clear), or no live process:
	-- look again (the latter every 5s; it asks herdr synchronously).
	local sid = session.session_of(st.pid)
	if (sid and sid ~= st.session_id) or (not sid and tick_n % 5 == 0) then
		local was = st.session_id
		if attach() and st.session_id ~= was then
			st.keys = {}
			redraw()
		end
	end
	pull()
end

local function start_ticker()
	if ticker then
		return
	end
	ticker = vim.uv.new_timer()
	ticker:start(1000, 1000, vim.schedule_wrap(tick))
end

-- ---------------------------------------------------------------------------
-- The prompt: reading, sending, history
-- ---------------------------------------------------------------------------

local function prompt_text()
	return vim.trim(table.concat(vim.api.nvim_buf_get_lines(st.buf, st.n, -1, false), "\n"))
end

local function set_prompt(text)
	local lines = split(text or "")
	vim.api.nvim_buf_set_lines(st.buf, st.n, -1, false, lines)
	draw_prompt()
end

-- Put the cursor at the end of the prompt.
local function goto_prompt(insert)
	local buf = st.buf
	local win = vim.fn.bufwinid(buf)
	if win == -1 then
		return
	end
	vim.api.nvim_set_current_win(win)
	local last = vim.api.nvim_buf_line_count(buf)
	local len = #(vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or "")
	vim.api.nvim_win_set_cursor(win, { last, len })
	follow({ win })
	if insert then
		vim.cmd("startinsert!")
	end
end

local forced_until

-- After a /command: if Claude opened a menu, bring its pane forward; if it
-- printed a reply, show it. Gives up after ~3s.
local function follow_command(pane, text, before)
	local name = vim.split(text, "%s")[1]
	local before_key = before and before.input and table.concat(screen.content(before.above), "\n")
	local last_key
	local tries = 0
	local function step()
		tries = tries + 1
		local lines = herdr.screen(pane)
		local view = lines and screen.parse(lines)
		if view and not view.input then
			herdr.focus_agent(pane)
			return util.notify(name .. " is open in the Claude pane -- finish it there")
		end
		local k = view and view.draft == "" and table.concat(screen.content(view.above), "\n") or nil
		if k and k ~= before_key and k == last_key then
			return
		end
		last_key = k
		if tries < 20 then
			vim.defer_fn(step, 150)
		end
	end
	vim.defer_fn(step, 150)
end

-- Claude attaches an image only when its path is a paste of its own, so
-- send the text between images, and each image's path, as separate pastes,
-- then Enter. [Image #N] that isn't one of ours goes as text.
function send_with_images(pane, text)
	local parts, pos = {}, 1
	while true do
		local s, e, id = text:find(IMAGE_TOKEN, pos)
		local img = s and st.images[tonumber(id)]
		if not s then
			table.insert(parts, { text = text:sub(pos) })
			break
		end
		if img then
			table.insert(parts, { text = text:sub(pos, s - 1) })
			table.insert(parts, { path = img.path })
		else
			table.insert(parts, { text = text:sub(pos, e) })
		end
		pos = e + 1
	end
	-- How many [Image #N] Claude's input box shows. Claude reads a pasted
	-- image file in the background: anything pasted, or Enter, before the
	-- [Image #N] appears can lose the image. So wait for it after each one.
	local function images_in_box()
		local view = screen.parse(herdr.screen(pane) or {})
		local n = 0
		-- A long draft wraps, which can split the token across lines.
		for _ in (view.draft or ""):gsub("%s+", " "):gmatch("%[Image #%d+%]") do
			n = n + 1
		end
		return n
	end
	local have = images_in_box()
	for _, p in ipairs(parts) do
		if p.path or p.text ~= "" then
			local ok, err = herdr.paste(pane, p.path or p.text)
			if not ok then
				return nil, err
			end
			if p.path then
				have = have + 1
				if not vim.wait(3000, function()
					return images_in_box() >= have
				end, 50) then
					herdr.focus_agent(pane)
					return nil,
						vim.fn.fnamemodify(p.path, ":t")
							.. " didn't attach in Claude, so nothing was submitted. What got through is in the Claude pane"
				end
			end
		end
	end
	return herdr.enter(pane)
end

-- Put the clipboard's image into the prompt as [Image #N] at the cursor,
-- and make its thumbnail.
function M.paste_image()
	if not (st.buf and vim.api.nvim_buf_is_valid(st.buf)) then
		return
	end
	local path, err = image.from_clipboard()
	if not path then
		return util.notify(err or "no image on the clipboard", vim.log.levels.WARN)
	end
	local id = st.image_next
	st.image_next = id + 1
	local img = { path = path }
	st.images[id] = img
	if not in_prompt() then
		goto_prompt(vim.fn.mode() == "i")
	end
	vim.api.nvim_put({ "[Image #" .. id .. "]" }, "c", vim.fn.mode() ~= "i", true)
	local cfg = require("locked_in").config.image_preview
	if cfg and vim.o.termguicolors then
		image.thumbnail(path, cfg.cols or 32, cfg.rows or 10, function(rows, terr)
			img.rows, img.err = rows, terr
			draw_prompt()
		end)
	end
	draw_prompt()
end

function M.submit()
	if not (st.buf and vim.api.nvim_buf_is_valid(st.buf)) then
		return
	end
	local text = prompt_text()
	if text == "" then
		return
	end
	local agent = herdr.available() and pick(herdr.agents() or {}) or nil
	st.agent = agent
	if not agent then
		draw_prompt()
		return util.notify(
			herdr.available() and "no Claude in this herdr workspace" or "not inside herdr: nowhere to send",
			vim.log.levels.WARN
		)
	end
	local pane = agent.pane_id
	local lines = herdr.screen(pane)
	local view = lines and screen.parse(lines)
	if view and not view.input and not (forced_until and vim.uv.now() < forced_until) then
		forced_until = vim.uv.now() + 10000
		return util.notify(
			"not sent: Claude has a menu open and this would type into it. Finish or Esc it in the Claude pane"
				.. " (:LockedFocus), or press <C-s> again to send anyway.",
			vim.log.levels.WARN
		)
	end
	forced_until = nil
	local ok, err
	if text:find(IMAGE_TOKEN) and agent.agent_status == "blocked" then
		ok, err = nil, "blocked"
	elseif text:find(IMAGE_TOKEN) then
		ok, err = send_with_images(pane, text)
	else
		ok, err = herdr.prompt(pane, text)
	end
	if not ok then
		if tostring(err):match("blocked") then
			err = "Claude is waiting on a question -- answer it in the Claude pane first"
		end
		return util.notify("not sent: " .. tostring(err), vim.log.levels.WARN)
	end
	if text:find("^/") then
		follow_command(pane, text, view)
	end
	hist_idx, hist_draft = nil, nil
	set_prompt("")
end

local function history()
	local out = {}
	for _, it in ipairs(st.reader and st.reader.items or {}) do
		if it.kind == "user" then
			table.insert(out, it.text)
		end
	end
	return out
end

-- Step through the prompts you've sent: -1 older, +1 newer. Stepping past
-- the newest brings back what you were writing before you started.
local function cycle(dir)
	local h = history()
	if #h == 0 then
		return
	end
	if not hist_idx then
		hist_draft = prompt_text()
	end
	hist_idx = math.max(1, math.min((hist_idx or (#h + 1)) + dir, #h + 1))
	set_prompt(h[hist_idx] or hist_draft or "")
	if hist_idx > #h then
		hist_idx, hist_draft = nil, nil
	end
	goto_prompt(false)
end

-- <C-c> in the prompt: clear it, like Claude's own input. `u` brings it back.
local function clear_prompt()
	if prompt_text() == "" then
		return
	end
	hist_idx, hist_draft = nil, nil
	set_prompt("")
	goto_prompt(false)
end

-- ---------------------------------------------------------------------------
-- gf: files (with :line) and URLs
-- ---------------------------------------------------------------------------

local function ref_under_cursor()
	local line = vim.api.nvim_get_current_line()
	local col = vim.api.nvim_win_get_cursor(0)[2] + 1
	local function around(pat)
		local init = 1
		while true do
			local s, e, cap = line:find(pat, init)
			if not s then
				return nil
			end
			if col >= s and col <= e then
				return cap or line:sub(s, e), e
			end
			init = e + 1
		end
	end
	local url = around("https?://[%w%-%._~:/%?#%[%]@!%$&'%*%+,;=%%]+")
	if url then
		return { url = (url:gsub("[%.,;:!%?%)%]'\"]+$", "")) }
	end
	-- [text](target)
	local target = around("%[[^%]]*%]%(([^%)]+)%)")
	if target then
		if target:match("^https?://") then
			return { url = target }
		end
		local path, lnum = target:match("^(.-)#L(%d+)$")
		if not path then
			path, lnum = target:match("^(.-):(%d+)$")
		end
		return { path = path or target, lnum = tonumber(lnum) }
	end
	local cfile = vim.fn.expand("<cfile>")
	if cfile == "" then
		return nil
	end
	-- The text right after the file name under the cursor: ":42" or "#L42".
	local s = line:find(cfile, math.max(1, col - #cfile), true)
	local after = s and line:sub(s + #cfile) or ""
	local lnum = after:match("^:(%d+)") or after:match("^#L(%d+)")
	return { path = cfile:gsub("^file://", ""), lnum = tonumber(lnum) }
end

local function resolve(path)
	path = vim.fn.expand(path)
	if path:sub(1, 1) == "/" then
		return vim.uv.fs_stat(path) and path
	end
	for _, base in ipairs({ st.cwd, vim.fn.getcwd() }) do
		if base then
			local p = base .. "/" .. path
			if vim.uv.fs_stat(p) then
				return vim.fn.fnamemodify(p, ":.")
			end
		end
	end
	local found = vim.fn.findfile(path, (st.cwd or ".") .. "/**")
	return found ~= "" and found or nil
end

-- how: "edit" (another window if there is one), "split" or "tab".
function M.goto_file(how)
	-- A diff line: the file at that line, wherever the cursor is on it.
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local spec = row <= st.n and st.specs and st.specs[row]
	local ref = spec and spec.loc and { path = spec.loc.path, lnum = spec.loc.lnum } or ref_under_cursor()
	if not ref then
		return util.notify("no file or link under the cursor", vim.log.levels.INFO)
	end
	if ref.url then
		return vim.ui.open(ref.url)
	end
	local path = resolve(ref.path)
	if not path then
		return util.notify("can't find " .. ref.path, vim.log.levels.WARN)
	end
	if how == "edit" then
		-- Open beside the conversation rather than over it.
		local prev = vim.fn.win_getid(vim.fn.winnr("#"))
		if prev ~= 0 and prev ~= vim.api.nvim_get_current_win() and vim.bo[vim.api.nvim_win_get_buf(prev)].buftype == "" then
			vim.api.nvim_set_current_win(prev)
		end
	end
	vim.cmd((how == "split" and "split " or how == "tab" and "tabedit " or "edit ") .. vim.fn.fnameescape(path))
	if ref.lnum then
		pcall(vim.api.nvim_win_set_cursor, 0, { ref.lnum, 0 })
		vim.cmd("normal! zz")
	end
end

-- ---------------------------------------------------------------------------
-- The buffer
-- ---------------------------------------------------------------------------

local function jump_prompt(dir)
	local lnum = vim.api.nvim_win_get_cursor(0)[1]
	local target
	for _, row in ipairs(st.user_rows) do
		if dir > 0 and row > lnum then
			target = row
			break
		elseif dir < 0 and row < lnum then
			target = row
		end
	end
	if not target and dir > 0 and lnum <= st.n then
		return goto_prompt(false)
	end
	if target then
		vim.cmd("normal! m'")
		vim.api.nvim_win_set_cursor(0, { target, 0 })
		vim.cmd("normal! zt")
	end
end

local function setup_buffer(buf)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "hide"
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = "lockedin"
	vim.bo[buf].textwidth = 0
	vim.bo[buf].tabstop = 4

	local map = function(mode, lhs, fn, desc, opts)
		vim.keymap.set(mode, lhs, fn, vim.tbl_extend("force", { buffer = buf, nowait = true, desc = desc }, opts or {}))
	end
	map({ "n", "i" }, "<C-s>", function()
		vim.cmd("stopinsert")
		M.submit()
	end, "Send to Claude")
	map("n", "<CR>", function()
		local row = vim.api.nvim_win_get_cursor(0)[1]
		local spec = st.specs and st.specs[row]
		if in_prompt() then
			M.submit()
		elseif row <= st.n and spec and spec.loc then
			M.goto_file("edit")
		else
			vim.cmd("normal! j")
		end
	end, "Send (in the prompt) / open a diff line's file")
	-- Typing anywhere above the prompt types into the prompt.
	for _, k in ipairs({ "i", "a", "o", "I", "A", "O" }) do
		map("n", k, function()
			return in_prompt() and k or "<Cmd>lua require('locked_in.view').focus_prompt()<CR>"
		end, "Write in the prompt", { expr = true })
	end
	map("i", "<C-v>", function()
		M.paste_image()
	end, "Paste the clipboard's image")
	map("n", "<C-p>", function()
		cycle(-1)
	end, "Previous prompt you sent")
	-- In insert mode, <C-g>u first ends the undo step of what you typed, so
	-- `u` brings the cleared text back.
	map("n", "<C-c>", function()
		if in_prompt() then
			clear_prompt()
		end
	end, "Clear the prompt")
	map("i", "<C-c>", function()
		return in_prompt() and "<C-g>u<Cmd>lua require('locked_in.view')._clear()<CR>" or "<Esc>"
	end, "Clear the prompt", { expr = true })
	-- <Up> on the prompt's first line / <Down> on its last: the history, like
	-- Claude's input. Anywhere else they move the cursor as usual.
	local function arrow(dir, key)
		return function()
			local row = vim.api.nvim_win_get_cursor(0)[1]
			local edge = dir < 0 and row == st.n + 1 or dir > 0 and row == vim.api.nvim_buf_line_count(st.buf)
			if in_prompt() and edge and (dir < 0 or hist_idx) then
				local brk = vim.fn.mode() == "i" and "<C-g>u" or ""
				return brk .. ("<Cmd>lua require('locked_in.view')._cycle(%d)<CR>"):format(dir)
			end
			return key
		end
	end
	map({ "n", "i" }, "<Up>", arrow(-1, "<Up>"), "Up, or the previous prompt you sent", { expr = true })
	map({ "n", "i" }, "<Down>", arrow(1, "<Down>"), "Down, or the next prompt you sent", { expr = true })
	-- <S-Up>/<S-Down>: to your previous / next prompt in the conversation,
	-- scrolled to the top of the window; past the last one, back to the input.
	map({ "n", "i" }, "<S-Up>", function()
		vim.cmd("stopinsert")
		jump_prompt(-1)
	end, "Previous prompt in the conversation")
	map({ "n", "i" }, "<S-Down>", function()
		vim.cmd("stopinsert")
		jump_prompt(1)
	end, "Next prompt in the conversation")
	map("n", "<C-n>", function()
		cycle(1)
	end, "Next prompt you sent")
	map("n", "]]", function()
		jump_prompt(1)
	end, "Next prompt you sent")
	map("n", "[[", function()
		jump_prompt(-1)
	end, "Previous prompt you sent")
	map("n", "gf", function()
		M.goto_file("edit")
	end, "Open file / URL")
	map("n", "gF", function()
		M.goto_file("edit")
	end, "Open file / URL")
	map("n", "<C-w>f", function()
		M.goto_file("split")
	end, "Open file in a split")
	map("n", "<C-w>gf", function()
		M.goto_file("tab")
	end, "Open file in a tab")
	map("n", "q", function()
		if #vim.api.nvim_tabpage_list_wins(0) > 1 then
			vim.cmd("close")
		else
			vim.cmd("bprevious")
		end
	end, "Close")

	vim.api.nvim_buf_attach(buf, false, {
		on_lines = function(_, _, _, first)
			if st.rendering or st.buf ~= buf then
				return
			end
			if first < st.n and not st.repair_pending then
				st.repair_pending = true
				vim.schedule(repair)
			end
		end,
	})
	local group = vim.api.nvim_create_augroup("locked_in_view", { clear = true })
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = group,
		buffer = buf,
		callback = function()
			if not st.repair_pending then
				draw_prompt()
			end
		end,
	})
	-- c, s, R and friends above the prompt: type into the prompt instead.
	vim.api.nvim_create_autocmd("InsertEnter", {
		group = group,
		buffer = buf,
		callback = function()
			if not in_prompt() then
				vim.schedule(function()
					goto_prompt(false)
				end)
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWinEnter", {
		group = group,
		buffer = buf,
		callback = function()
			local w = vim.wo[0][0]
			w.wrap, w.linebreak, w.breakindent = true, true, true
			w.breakindentopt = "shift:2"
			w.signcolumn = "no"
			w.foldenable = false
			w.conceallevel = 2
			w.concealcursor = ""
			w.spell = false
			w.list = false
			start_ticker()
			pull()
		end,
	})
	-- The ticker stops whenever the view is off screen, and BufWinEnter
	-- doesn't fire for every way back to it: entering it restarts it too.
	vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter", "FocusGained" }, {
		group = group,
		buffer = buf,
		callback = start_ticker,
	})
	vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_hl })
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = group,
		buffer = buf,
		callback = function()
			stop_watch()
			stop_ticker()
			close_placements()
			st.buf, st.session_id, st.reader, st.keys, st.lines, st.n = nil, nil, nil, {}, {}, 0
			pm.head, pm.tail, pm.conts, pm.head_sig, pm.tail_sig, pm.count = nil, nil, {}, nil, nil, nil
		end,
	})
end

local function get_buf()
	if st.buf and vim.api.nvim_buf_is_valid(st.buf) then
		return st.buf, false
	end
	set_hl()
	local buf = vim.fn.bufnr(NAME)
	if buf == -1 then
		buf = vim.api.nvim_create_buf(true, true)
		vim.api.nvim_buf_set_name(buf, NAME)
	end
	st.buf, st.keys, st.lines, st.n = buf, {}, {}, 0
	setup_buffer(buf)
	return buf, true
end

-- Open the conversation (in this window, or `mods` split) with the cursor in
-- the prompt. opts: { mods?, insert?, session? } -- session as from
-- session.current(); defaults to this space's.
function M.open(opts)
	opts = opts or {}
	local buf, fresh = get_buf()
	if fresh or not st.session_id or opts.session then
		attach(opts.session)
	end
	redraw()
	start_ticker()
	local win = vim.fn.bufwinid(buf)
	if win == -1 then
		if opts.mods and opts.mods ~= "" then
			vim.cmd(opts.mods .. " split")
		end
		vim.api.nvim_win_set_buf(0, buf)
	else
		vim.api.nvim_set_current_win(win)
	end
	goto_prompt(opts.insert)
	return buf
end

function M.focus_prompt()
	goto_prompt(true)
end

-- Add text to the prompt and start typing after it. Opens the conversation
-- beside the current window if it isn't on screen.
function M.append(text)
	local buf = get_buf()
	if vim.fn.bufwinid(buf) == -1 then
		M.open({ mods = "vertical botright" })
	end
	local cur = prompt_text()
	set_prompt(cur == "" and text or (cur .. "\n" .. text))
	goto_prompt(true)
end

-- For tests and other modules.
M._state = st
M._cycle = function(dir)
	cycle(dir)
end
M._clear = function()
	clear_prompt()
end

return M
