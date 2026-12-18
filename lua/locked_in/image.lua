-- Images in the prompt: taken from the clipboard, saved to a file, shown as a
-- small thumbnail drawn with half blocks (▀: top pixel as the foreground, the
-- one below as the background), so it works in any truecolor terminal, inside
-- herdr too.
--
-- Claude Code attaches an image when its path arrives as a paste of its own:
-- a path inside a longer paste stays text. view.submit() sends the prompt as
-- text / path / text pastes for that reason.

local M = {}

local EXT = { { "image/png", "png" }, { "image/jpeg", "jpg" }, { "image/gif", "gif" }, { "image/webp", "webp" } }
local IMAGE_EXT = { png = true, jpg = true, jpeg = true, gif = true, webp = true }

local function run(cmd)
	if vim.fn.executable(cmd[1]) ~= 1 then
		return nil
	end
	local ok, proc = pcall(vim.system, cmd, { text = false })
	if not ok then
		return nil
	end
	local res = proc:wait(3000)
	return res.code == 0 and res.stdout or nil
end

local function dir()
	local d = vim.fn.stdpath("cache") .. "/locked-in/images"
	vim.fn.mkdir(d, "p")
	return d
end

local function save_to(path, data)
	local f = io.open(path, "wb")
	if not f then
		return nil
	end
	f:write(data)
	f:close()
	return path
end

local function save(data, ext)
	return save_to(("%s/%s-%d.%s"):format(dir(), os.date("%Y%m%d-%H%M%S"), vim.uv.hrtime() % 1e6, ext), data)
end

function M.is_image_path(p)
	p = p and vim.fn.expand(vim.trim(p))
	local ext = p and p:match("%.(%w+)$")
	return ext and IMAGE_EXT[ext:lower()] and vim.uv.fs_stat(p) ~= nil and p or nil
end

-- A copied image file (file manager: text/uri-list) or a copied path to one.
local function from_text(text)
	for line in (text or ""):gmatch("[^\r\n]+") do
		local p = line:match("^file://(.+)$") or line
		p = p:gsub("%%(%x%x)", function(h)
			return string.char(tonumber(h, 16))
		end)
		local hit = M.is_image_path(p)
		if hit then
			return hit
		end
	end
end

-- The clipboard's image as a file path, or nil, err.
function M.from_clipboard()
	if vim.env.WAYLAND_DISPLAY and vim.fn.executable("wl-paste") == 1 then
		local types = run({ "wl-paste", "--list-types" }) or ""
		for _, t in ipairs(EXT) do
			local mime, ext = t[1], t[2]
			if types:find(mime, 1, true) then
				local data = run({ "wl-paste", "--no-newline", "--type", mime })
				return data and save(data, ext) or nil, "couldn't read the image from the clipboard"
			end
		end
		local hit = from_text(run({ "wl-paste", "--no-newline", "--type", "text/uri-list" }))
			or from_text(run({ "wl-paste", "--no-newline" }))
		return hit, not hit and "no image on the clipboard" or nil
	end
	if vim.fn.has("mac") == 1 then
		local data = run({ "pngpaste", "-" })
		if data and #data > 0 then
			return save(data, "png")
		end
		local hit = from_text(run({ "pbpaste" }))
		return hit, not hit and "no image on the clipboard (on macOS this needs pngpaste)" or nil
	end
	if vim.fn.executable("xclip") == 1 then
		local types = run({ "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o" }) or ""
		for _, t in ipairs(EXT) do
			local mime, ext = t[1], t[2]
			if types:find(mime, 1, true) then
				local data = run({ "xclip", "-selection", "clipboard", "-t", mime, "-o" })
				return data and save(data, ext) or nil, "couldn't read the image from the clipboard"
			end
		end
		local hit = from_text(run({ "xclip", "-selection", "clipboard", "-o" }))
		return hit, not hit and "no image on the clipboard" or nil
	end
	return nil, "no clipboard tool found (wl-paste, xclip or pngpaste)"
end

-- An image held in the transcript, written to a file once (named by its
-- transcript key) so it can be shown at full resolution. Path, or nil.
function M.save_data(key, data, mime)
	local ext = ({ ["image/jpeg"] = "jpg", ["image/gif"] = "gif", ["image/webp"] = "webp" })[mime] or "png"
	local path = ("%s/t-%s.%s"):format(dir(), key:gsub("[^%w%-]", "-"), ext)
	if vim.uv.fs_stat(path) then
		return path
	end
	local ok, bytes = pcall(vim.base64.decode, data or "")
	return ok and save_to(path, bytes) or nil
end

-- Real images (kitty graphics, through snacks.nvim) instead of half blocks:
-- needs snacks' image module and a terminal it can draw in. herdr passes
-- kitty graphics through.
function M.real()
	local ok, supported = pcall(function()
		return Snacks.image.supports_terminal()
	end)
	return ok and supported == true
end

-- ---------------------------------------------------------------------------
-- Thumbnails
-- ---------------------------------------------------------------------------

local made = {} -- highlight groups already defined

function M.reset_hl()
	made = {}
end

local function hex(r, g, b)
	return ("%02x%02x%02x"):format(r, g, b)
end

-- LockedInPx<top rrggbb>[<bottom rrggbb>]: defined on first use, and again
-- after a colorscheme change cleared it (reset_hl).
function M.ensure(name)
	if not made[name] then
		local top, bottom = name:sub(11, 16), name:sub(17, 22)
		vim.api.nvim_set_hl(0, name, { fg = "#" .. top, bg = bottom ~= "" and ("#" .. bottom) or nil })
		made[name] = true
	end
	return name
end

local function group(top, bottom)
	return M.ensure("LockedInPx" .. top .. (bottom or ""))
end

-- P6 ppm -> width, height, pixel bytes.
local function parse_ppm(data)
	local fields, pos = {}, 1
	while #fields < 4 do
		local s, e, tok = data:find("^%s*(%S+)", pos)
		if not s then
			return nil
		end
		if tok:sub(1, 1) == "#" then
			e = data:find("\n", pos) or #data
		else
			table.insert(fields, tok)
		end
		pos = e + 1
	end
	if fields[1] ~= "P6" then
		return nil
	end
	return tonumber(fields[2]), tonumber(fields[3]), data:sub(pos + 1)
end

-- Rows of virt_text chunks, `cols` wide at most and `rows` tall at most.
function M.render(data)
	local w, h, px = parse_ppm(data)
	if not w then
		return nil
	end
	local function at(x, y)
		local i = (y * w + x) * 3 + 1
		local r, g, b = px:byte(i, i + 2)
		return r and hex(r, g, b)
	end
	local out = {}
	for y = 0, h - 1, 2 do
		local row = {}
		for x = 0, w - 1 do
			local top, bottom = at(x, y), y + 1 < h and at(x, y + 1) or nil
			local hl = group(top or "000000", bottom)
			-- Merge runs of the same colours into one chunk.
			local last = row[#row]
			if last and last[2] == hl then
				last[1] = last[1] .. "▀"
			else
				table.insert(row, { "▀", hl })
			end
		end
		table.insert(out, { width = w, chunks = row })
	end
	return out
end

-- Make the thumbnail in the background; cb(rows or nil, err) on the main
-- loop. `src` is a file path, or { data = base64 } for an image held in the
-- transcript.
function M.thumbnail(src, cols, rows, cb)
	local input, stdin = src, nil
	if type(src) == "table" then
		local ok, bytes = pcall(vim.base64.decode, src.data or "")
		if not ok then
			return cb(nil, "couldn't decode the image")
		end
		input, stdin = "-", bytes
	end
	local bin = vim.fn.executable("magick") == 1 and "magick" or vim.fn.executable("convert") == 1 and "convert" or nil
	if not bin then
		return cb(nil, "install ImageMagick for thumbnails")
	end
	local bg = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg
	vim.system({
		bin,
		input .. "[0]",
		"-background",
		bg and ("#%06x"):format(bg) or "#1e1e2e",
		"-flatten",
		"-thumbnail",
		("%dx%d"):format(cols, rows * 2),
		"-depth",
		"8",
		"ppm:-",
	}, { text = false, stdin = stdin }, vim.schedule_wrap(function(res)
		if res.code ~= 0 then
			return cb(nil, vim.trim(res.stderr or "thumbnail failed"))
		end
		local out = M.render(res.stdout or "")
		cb(out, not out and "couldn't read the thumbnail" or nil)
	end))
end

return M
