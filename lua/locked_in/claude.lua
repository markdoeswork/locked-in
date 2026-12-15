-- A one-shot Claude call for other plugins (nvim-katas uses it as its `ai`
-- backend). It mirrors nvim-katas' marks.pi `ask(prompt, cwd, opts, callback)`
-- contract: callback(answer, err, meta) on the main loop, and a { cancel }
-- handle.
--
-- By default the call forks this space's live Claude session
-- (`--resume <id> --fork-session`), so it answers knowing everything the
-- conversation knows -- without the question landing in that conversation.
-- The fork isn't saved to disk (`--no-session-persistence`).
--
-- opts:
--   model     a Claude model alias ("haiku", "sonnet", "opus", ...)
--   fast      true -> fast mode
--   preprompt text placed before the prompt
--   tools     list of tool names; nil or {} means no tools
--   session   false -> don't fork the live session (a fresh, contextless call)

local util = require("locked_in.util")

local M = {}

function M.is_available()
	return vim.fn.executable(require("locked_in").config.claude_cmd) == 1
end

function M.install_hint()
	return "claude is not on PATH -- see https://docs.claude.com/claude-code"
end

function M.args(opts)
	local cfg = require("locked_in").config
	opts = opts or {}
	local args = { cfg.claude_cmd, "-p", "--output-format", "json", "--no-session-persistence" }
	local tools = opts.tools
	table.insert(args, "--tools")
	table.insert(args, (tools and #tools > 0) and table.concat(tools, ",") or "")
	local model = opts.model or cfg.kata_model
	if model and model ~= "" then
		vim.list_extend(args, { "--model", model })
	end
	local fast = opts.fast
	if fast == nil then
		fast = cfg.kata_fast
	end
	if fast then
		vim.list_extend(args, { "--settings", vim.json.encode({ fastMode = true }) })
	end
	if opts.session ~= false then
		local s = require("locked_in.session").current()
		if s and s.session_id then
			vim.list_extend(args, { "--resume", s.session_id, "--fork-session" })
		end
	end
	return args
end

function M.ask(prompt, cwd, opts, callback)
	opts = opts or {}
	if not M.is_available() then
		callback(nil, M.install_hint(), { timing = {} })
		return nil
	end
	if opts.preprompt and opts.preprompt ~= "" then
		prompt = opts.preprompt .. "\n\n" .. prompt
	end

	local started = vim.uv.hrtime()
	local cancelled = false
	local args = M.args(opts)
	local proc = vim.system(args, { cwd = cwd, text = true, stdin = prompt }, function(obj)
		local total = (vim.uv.hrtime() - started) / 1e9
		vim.schedule(function()
			local meta = { agent = "claude", provider = "anthropic", timing = { total = total } }
			if cancelled then
				return callback(nil, "cancelled", meta)
			end
			local res = util.decode(obj.stdout or "")
			if obj.code ~= 0 or not res then
				local said = res and res.result or vim.trim(obj.stderr or "")
				return callback(nil, said ~= "" and said or ("claude exited with code " .. obj.code), meta)
			end
			if res.is_error then
				return callback(nil, tostring(res.result or res.subtype or "claude returned an error"), meta)
			end
			local usage = res.usage or {}
			meta.tokens_in = usage.input_tokens
			meta.tokens_out = usage.output_tokens
			meta.tokens_cached = usage.cache_read_input_tokens
			meta.response_model = res.modelUsage and next(res.modelUsage) or nil
			meta.session_id = res.session_id
			meta.cost_usd = res.total_cost_usd
			callback(vim.trim(res.result or ""), nil, meta)
		end)
	end)

	return {
		cancel = function()
			cancelled = true
			pcall(function()
				proc:kill("sigterm")
			end)
		end,
	}
end

return M
