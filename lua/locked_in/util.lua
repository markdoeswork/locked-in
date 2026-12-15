-- Small shared helpers: running commands, decoding JSON, notifying.

local M = {}

function M.notify(msg, level)
	vim.notify("[locked-in] " .. msg, level or vim.log.levels.INFO)
end

-- Run a command synchronously. Returns stdout (string) or nil, err.
function M.run(cmd, opts)
	opts = opts or {}
	local ok, proc = pcall(vim.system, cmd, { text = true, cwd = opts.cwd, stdin = opts.stdin })
	if not ok then
		return nil, tostring(proc)
	end
	local res = proc:wait(opts.timeout or 10000)
	if res.code ~= 0 and not (opts.ok_codes and vim.tbl_contains(opts.ok_codes, res.code)) then
		local err = vim.trim(res.stderr or "")
		return nil, err ~= "" and err or (cmd[1] .. " exited with code " .. tostring(res.code))
	end
	return res.stdout or ""
end

-- Run a command and decode its stdout as JSON. Returns table or nil, err.
function M.run_json(cmd, opts)
	local out, err = M.run(cmd, opts)
	if not out then
		return nil, err
	end
	local ok, decoded = pcall(vim.json.decode, out, { luanil = { object = true, array = true } })
	if not ok then
		return nil, "could not parse JSON from " .. cmd[1]
	end
	return decoded
end

function M.read_file(path)
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local data = f:read("*a")
	f:close()
	return data
end

function M.decode(s)
	local ok, v = pcall(vim.json.decode, s, { luanil = { object = true, array = true } })
	return ok and v or nil
end

-- ISO-8601 ("2026-10-30T02:46:08.958Z" or "2026-10-29T22:47:01-04:00") to epoch seconds.
function M.iso_to_epoch(s)
	if type(s) ~= "string" then
		return nil
	end
	local y, mo, d, h, mi, sec, rest = s:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)%.?%d*(.*)$")
	if not y then
		return nil
	end
	-- os.time treats the table as local time; work out the local UTC offset and undo it.
	local t = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = sec, isdst = false })
	local utc_offset = os.time() - os.time(os.date("!*t") --[[@as osdateparam]])
	t = t + utc_offset
	local sign, oh, om = rest:match("^([+-])(%d%d):?(%d%d)$")
	if sign then
		local off = (tonumber(oh) * 3600 + tonumber(om) * 60)
		t = sign == "+" and t - off or t + off
	end
	return t
end

return M
