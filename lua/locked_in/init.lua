-- locked-in: stay in Neovim while working with Claude in herdr.
--
--   :Locked         the Claude conversation as a vim buffer, prompt at the bottom
--   :LockedPrompt   the same, with the cursor typing in the prompt
--   :LockedSend     start a prompt with file:line (+ selection)
--   :LockedLayout   put Claude's pane under this nvim pane
--   :LockedToggle   show/hide the Claude pane (zooms this nvim pane)
--   :LockedFocus    jump to the Claude pane
--   :LockedGutter   show/hide the branch signs (lines the branch changed)

local M = {}

M.defaults = {
	claude_cmd = "claude",
	-- Defaults for locked_in.claude.ask (the katas backend).
	kata_model = nil,
	kata_fast = false,
	-- Share of the height nvim keeps when :LockedLayout docks Claude below.
	layout_ratio = 0.75,
	-- Grow the docked Claude pane upward as its own prompt box gets taller
	-- (laggy; the Neovim prompt is the better input).
	dock_auto_grow = false,
	-- Images in the conversation and the prompt, at most this many cells.
	-- Shown sharp through snacks.nvim's image module when the terminal can
	-- (kitty graphics; herdr passes them through), else drawn with half
	-- blocks. `image_preview = false` shows only the [Image #N] text.
	image_preview = { cols = 48, rows = 14 },
	-- Gutter mark on every line the branch changed (vs its merge-base with the
	-- default branch), committed or not. gitsigns covers "since the last commit".
	gutter = {
		enabled = true,
		base = nil, -- a ref to diff against instead of origin/HEAD, main or master
		signs = { add = "┃", change = "┃", delete = "▁", topdelete = "▔" },
		priority = 5, -- below diagnostics
	},
	-- Set to false to skip the default keymaps.
	keymaps = {
		view = "<leader>il",
		prompt = "<leader>ip",
		layout = "<leader>iL",
		toggle = "<leader>ii",
		focus = "<leader>if",
		send = "<leader>is",
		gutter = "<leader>ig",
	},
}

M.config = vim.deepcopy(M.defaults)

-- Text describing where the cursor or selection is, for pasting into Claude.
function M.context(range)
	local file = vim.fn.expand("%:p:.")
	if file == "" then
		file = "[No Name]"
	end
	if range then
		local lines = vim.api.nvim_buf_get_lines(0, range[1] - 1, range[2], false)
		local ft = vim.bo.filetype
		local loc = range[1] == range[2] and ("@%s:%d"):format(file, range[1])
			or ("@%s:%d-%d"):format(file, range[1], range[2])
		return loc .. "\n```" .. ft .. "\n" .. table.concat(lines, "\n") .. "\n```\n"
	end
	return ("@%s:%d "):format(file, vim.api.nvim_win_get_cursor(0)[1])
end

-- Put the location / selection into the prompt to write around it.
function M.send(range)
	require("locked_in.view").append(M.context(range))
end

function M.setup(opts)
	M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
	require("locked_in.gutter").setup()

	local km = M.config.keymaps
	if not km then
		return
	end
	local set = function(mode, lhs, rhs, desc)
		if lhs then
			vim.keymap.set(mode, lhs, rhs, { desc = desc, silent = true })
		end
	end
	set("n", km.view, "<cmd>Locked<cr>", "Claude conversation")
	set("n", km.prompt, "<cmd>LockedPrompt<cr>", "Prompt Claude")
	set("n", km.layout, "<cmd>LockedLayout<cr>", "Dock Claude under nvim")
	set("n", km.toggle, "<cmd>LockedToggle<cr>", "Show/hide Claude")
	set("n", km.focus, "<cmd>LockedFocus<cr>", "Focus Claude")
	set("n", km.send, "<cmd>LockedSend<cr>", "Prompt Claude about this line")
	set("x", km.send, ":LockedSend<cr>", "Prompt Claude about the selection")
	set("n", km.gutter, "<cmd>LockedGutter<cr>", "Toggle branch signs")
end

return M
