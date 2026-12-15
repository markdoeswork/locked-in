-- Branch signs: a mark in the gutter on every line that differs from where
-- the branch left the default branch (its merge-base with origin/HEAD, main or
-- master). That's what the PR changes, so the marks stay after you commit and
-- push. gitsigns keeps "changed since the last commit"; with the snacks/LazyVim
-- statuscolumn these land left of the line number and gitsigns' right of it:
--
--   ┃ 41  ▎   changed on the branch, and not committed yet
--   ┃ 42      changed on the branch, already committed
--
-- The diff runs against the buffer, so unsaved edits count. The base is
-- re-checked on BufEnter/FocusGained, which catches a checkout or rebase.

local M = {}

local ns = vim.api.nvim_create_namespace("locked_in_gutter")
local group = vim.api.nvim_create_augroup("locked_in_gutter", { clear = true })
local diff = vim.text and vim.text.diff or vim.diff

local config = {}
local enabled = false
local state = {} -- buf -> { root, rel, base, text, timer }
local repos = {} -- root -> { sha, checked, waiting }

local RECHECK_MS = 3000
local HL = {
	add = { "LockedInBranchAdd", { "GitSignsAdd", "Added", "diffAdded" } },
	change = { "LockedInBranchChange", { "GitSignsChange", "Changed", "diffChanged" } },
	delete = { "LockedInBranchDelete", { "GitSignsDelete", "Removed", "diffRemoved" } },
}

local function set_hl()
	for _, spec in pairs(HL) do
		for _, src in ipairs(spec[2]) do
			if not vim.tbl_isempty(vim.api.nvim_get_hl(0, { name = src })) then
				vim.api.nvim_set_hl(0, spec[1], { link = src, default = true })
				break
			end
		end
	end
end

-- Async git; cb(stdout or nil, result) on the main loop.
local function git(cwd, args, cb)
	vim.system(vim.list_extend({ "git", "-C", cwd }, args), { text = true }, vim.schedule_wrap(function(res)
		cb(res.code == 0 and res.stdout or nil, res)
	end))
end

-- The merge-base of HEAD with the default branch, cached per repo.
local function resolve_base(root, cb)
	git(root, { "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD" }, function(origin_head)
		local refs = {}
		if config.base then
			refs = { config.base }
		else
			if origin_head then
				table.insert(refs, vim.trim(origin_head))
			end
			vim.list_extend(refs, { "origin/main", "origin/master", "main", "master" })
		end
		local function try(i)
			if i > #refs then
				return cb(nil)
			end
			git(root, { "merge-base", "HEAD", refs[i] }, function(out)
				if out then
					cb(vim.trim(out))
				else
					try(i + 1)
				end
			end)
		end
		try(1)
	end)
end

-- cb(sha or nil). Reuses the cached base if it was checked recently, unless `force`.
local function ensure_base(root, force, cb)
	local repo = repos[root]
	if not repo then
		repo = { waiting = {} }
		repos[root] = repo
	end
	if not force and repo.checked and vim.uv.now() - repo.checked < RECHECK_MS then
		return cb(repo.sha)
	end
	table.insert(repo.waiting, cb)
	if #repo.waiting > 1 then
		return
	end
	resolve_base(root, function(sha)
		repo.sha, repo.checked = sha, vim.uv.now()
		local waiting = repo.waiting
		repo.waiting = {}
		for _, w in ipairs(waiting) do
			w(sha)
		end
	end)
end

local function clear(buf)
	if vim.api.nvim_buf_is_valid(buf) then
		vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	end
end

local function render(buf)
	local st = state[buf]
	if not enabled or not st or not st.text or not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local hunks = diff(st.text, table.concat(lines, "\n") .. "\n", { result_type = "indices" }) --[[@as integer[][] ]]
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	local signs = config.signs
	local function place(lnum, kind, text)
		vim.api.nvim_buf_set_extmark(buf, ns, lnum - 1, 0, {
			sign_text = text,
			sign_hl_group = HL[kind][1],
			priority = config.priority,
		})
	end
	for _, h in ipairs(hunks) do
		local count_a, start_b, count_b = h[2], h[3], h[4]
		if count_b == 0 then
			-- Lines removed: mark the line above the gap (or the first line).
			if start_b == 0 then
				place(1, "delete", signs.topdelete)
			else
				place(start_b, "delete", signs.delete)
			end
		else
			local kind = count_a == 0 and "add" or "change"
			for lnum = start_b, start_b + count_b - 1 do
				place(lnum, kind, signs[kind])
			end
		end
	end
end

local function schedule_render(buf)
	local st = state[buf]
	if not st or not st.text then
		return
	end
	st.timer = st.timer or vim.uv.new_timer()
	st.timer:start(50, 0, vim.schedule_wrap(function()
		render(buf)
	end))
end

local function detach(buf)
	local st = state[buf]
	if st and st.timer and not st.timer:is_closing() then
		st.timer:close()
	end
	state[buf] = nil
	clear(buf)
end

-- Work out the file's repo, base and base contents, then draw.
local function attach(buf, force)
	if not enabled or not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
		return
	end
	local path = vim.api.nvim_buf_get_name(buf)
	local dir = path ~= "" and vim.fs.dirname(path)
	if not dir or not vim.uv.fs_stat(dir) then
		return detach(buf)
	end
	git(dir, { "rev-parse", "--show-toplevel", "--show-prefix" }, function(out)
		local root, prefix = (out or ""):match("^([^\n]+)\n([^\n]*)")
		if not root or not vim.api.nvim_buf_is_valid(buf) then
			return detach(buf)
		end
		local rel = prefix .. vim.fs.basename(path)
		ensure_base(root, force, function(sha)
			if not sha then
				return detach(buf)
			end
			local st = state[buf]
			if st and st.root == root and st.rel == rel and st.base == sha and st.text then
				return render(buf)
			end
			-- Ignored files aren't part of any branch.
			git(root, { "check-ignore", "-q", "--", rel }, function(_, ignored)
				if ignored.code == 0 then
					return detach(buf)
				end
				git(root, { "cat-file", "-p", sha .. ":" .. rel }, function(text)
					if not enabled or not vim.api.nvim_buf_is_valid(buf) then
						return
					end
					st = state[buf] or {}
					state[buf] = st
					-- Not in the base: the branch added the whole file.
					st.root, st.rel, st.base, st.text = root, rel, sha, text or ""
					render(buf)
				end)
			end)
		end)
	end)
end

-- Re-resolve the base for this buffer's repo; redraw the repo's buffers if it moved.
local function recheck(buf)
	local st = state[buf]
	if not st then
		return
	end
	local root, before = st.root, st.base
	ensure_base(root, false, function(sha)
		if sha == before then
			return
		end
		for b, s in pairs(state) do
			if s.root == root then
				attach(b, false)
			end
		end
	end)
end

local function attach_all()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) then
			attach(buf, true)
		end
	end
end

function M.enable()
	local opts = require("locked_in").config.gutter
	config = type(opts) == "table" and opts or require("locked_in").defaults.gutter
	enabled = true
	set_hl()
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost", "BufFilePost" }, {
		group = group,
		callback = function(ev)
			attach(ev.buf, true)
		end,
	})
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = group,
		callback = function(ev)
			schedule_render(ev.buf)
		end,
	})
	vim.api.nvim_create_autocmd({ "BufEnter", "FocusGained" }, {
		group = group,
		callback = function(ev)
			recheck(ev.buf)
		end,
	})
	vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
		group = group,
		callback = function(ev)
			detach(ev.buf)
		end,
	})
	vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_hl })
	attach_all()
end

function M.disable()
	enabled = false
	vim.api.nvim_clear_autocmds({ group = group })
	for buf in pairs(state) do
		detach(buf)
	end
	repos = {}
end

function M.toggle()
	if enabled then
		M.disable()
	else
		M.enable()
	end
end

-- Called from locked_in.setup(); `gutter = false` or `enabled = false` leaves it off.
function M.setup()
	local opts = require("locked_in").config.gutter
	if enabled then
		M.disable()
	end
	if type(opts) == "table" and opts.enabled then
		M.enable()
	end
end

return M
