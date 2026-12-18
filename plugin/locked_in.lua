if vim.g.loaded_locked_in then
	return
end
vim.g.loaded_locked_in = true

local cmd = vim.api.nvim_create_user_command

cmd("Locked", function(o)
	require("locked_in.view").open({ mods = o.mods ~= "" and o.mods or nil })
end, { desc = "The Claude conversation, with the prompt at the bottom" })

cmd("LockedPrompt", function(o)
	require("locked_in.view").open({ mods = o.mods ~= "" and o.mods or nil, insert = true })
end, { desc = "Jump to the prompt at the bottom of the conversation" })

cmd("LockedPasteImage", function()
	require("locked_in.view").paste_image()
end, { desc = "Put the clipboard's image in the prompt" })

cmd("LockedSend", function(o)
	require("locked_in").send(o.range > 0 and { o.line1, o.line2 } or nil)
end, { range = true, desc = "Start a Claude prompt with file:line (and selection)" })

cmd("LockedLayout", function()
	require("locked_in.session").layout(require("locked_in").config.layout_ratio)
end, { desc = "Put Claude's pane under this nvim pane" })

cmd("LockedDockStop", function()
	require("locked_in.dock").stop()
end, { desc = "Stop resizing the docked Claude pane" })

cmd("LockedToggle", function()
	require("locked_in.session").toggle()
end, { desc = "Show/hide the Claude pane" })

cmd("LockedFocus", function()
	require("locked_in.session").focus()
end, { desc = "Focus the Claude pane" })

cmd("LockedGutter", function()
	require("locked_in.gutter").toggle()
end, { desc = "Show/hide signs for lines the branch changed" })
