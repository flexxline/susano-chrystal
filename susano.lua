-- =========================================================================
-- CHRYSTAL v4.0 — SUSANO RUNTIME ADAPTER (susano.re Lua API, crash-safe)
-- Strictly matches official susano.re signatures, keeps font/texture loads
-- strictly OUTSIDE BeginFrame()..SubmitFrame(), avoids blocking overlay IPC,
-- and validates every coordinate/color/buffer before calling native C++.
-- =========================================================================
local function buildSusanoAdapter(Susano)
	assert(type(Susano) == 'table', 'Susano API table is unavailable')
	local _inFrame = false
	local _overlayEnabled = false
	local _activeFont = nil
	local _activeFontSize = 14
	local _texCache = rawget(_G, '__K0_SUSANO_TEX')
	if type(_texCache) ~= 'table' then
		_texCache = {}
		_G.__K0_SUSANO_TEX = _texCache
	end
	local _texFailed = {}
	local _texInFlight = {}
	local _readyTexUploads = {}
	local _texReqs = {}
	local _texReqSeq = 0
	local _httpReqs = {}
	local _httpReqSeq = 0
	local _fontCache = {}
	local _fontQueued = {}
	local _pendingFonts = {}
	local _prevBtn = {}

	local function okNum(v)
		return type(v) == 'number' and v == v and v ~= math.huge and v ~= -math.huge
	end

	local function normCol(c)
		if type(c) ~= 'table' then return 1, 1, 1, 1 end
		local r = tonumber(c[1]) or 255
		local g = tonumber(c[2]) or 255
		local b = tonumber(c[3]) or 255
		local a = c[4]
		if a == nil then a = 255 else a = tonumber(a) or 255 end
		if r > 1 or g > 1 or b > 1 or a > 1 then
			r, g, b, a = r / 255, g / 255, b / 255, a / 255
		end
		if r < 0 then r = 0 elseif r > 1 then r = 1 end
		if g < 0 then g = 0 elseif g > 1 then g = 1 end
		if b < 0 then b = 0 elseif b > 1 then b = 1 end
		if a < 0 then a = 0 elseif a > 1 then a = 1 end
		return r, g, b, a
	end

	local function isValidImageBytes(body)
		if type(body) ~= 'string' or #body <= 64 then return false end
		local b1, b2, b3, b4 = body:byte(1, 4)
		-- PNG (\137PNG), JPEG (\255\216), BMP (BM), GIF (GIF8)
		if b1 == 137 and b2 == 80 and b3 == 78 and b4 == 71 then return true end
		if b1 == 255 and b2 == 216 then return true end
		if b1 == 66 and b2 == 77 then return true end
		if b1 == 71 and b2 == 73 and b3 == 70 and b4 == 56 then return true end
		return false
	end

	local function readVk(vk)
		if type(Susano.GetAsyncKeyState) ~= 'function' or not okNum(vk) then return false, false end
		local ok, a, b = pcall(Susano.GetAsyncKeyState, vk)
		if not ok then return false, false end
		local down, pressed = false, false
		if type(a) == 'boolean' then
			down = a
		elseif type(a) == 'number' then
			down = (a == 1) or (a % 65536 >= 32768)
			if a % 2 == 1 and a ~= 1 then pressed = true end
		end
		if type(b) == 'boolean' then
			pressed = pressed or b
		elseif type(b) == 'number' then
			pressed = pressed or (b ~= 0)
		end
		return down, pressed
	end

	local function fontSlotFor(file)
		local low = tostring(file or ''):lower()
		if low:find('segoeuib', 1, true) or low:find('seguisb', 1, true) or low:find('consolab', 1, true) or low:find('bold', 1, true) then
			return 'bold', 'C:/Windows/Fonts/segoeuib.ttf'
		end
		return 'regular', 'C:/Windows/Fonts/segoeui.ttf'
	end

	local function estimateTextWidth(s, sz)
		local total = 0
		for i = 1, #s do
			local c = s:sub(i, i)
			if c == 'i' or c == 'l' or c == 'I' or c == '1' or c == '.' or c == ',' or c == ':' or c == ';' or c == '|' or c == '!' or c == "'" or c == '`' or c == ' ' then
				total = total + 0.30
			elseif c == 'm' or c == 'w' or c == 'M' or c == 'W' or c == '@' or c == '#' or c == '%' or c == '&' then
				total = total + 0.72
			elseif c >= 'A' and c <= 'Z' then
				total = total + 0.58
			else
				total = total + 0.50
			end
		end
		return total * sz
	end

	local A = { _raw = Susano }

	-- Pre-frame asset pump: strictly executes font & texture loads OUTSIDE BeginFrame..SubmitFrame
	function A.pumpAssets()
		if _inFrame then return end
		-- Load at most 1 queued Windows font per frame
		if #_pendingFonts > 0 then
			local job = table.remove(_pendingFonts, 1)
			if type(Susano.LoadFont) == 'function' then
				local ok, id = pcall(Susano.LoadFont, job.path, 20)
				if ok and type(id) == 'number' and id > 0 then
					_fontCache[job.slot] = id
				else
					_fontCache[job.slot] = false
				end
			else
				_fontCache[job.slot] = false
			end
		end
		-- Upload at most 1 validated image buffer per frame
		if #_readyTexUploads > 0 then
			local item = table.remove(_readyTexUploads, 1)
			local name = item.name
			_texInFlight[name] = nil
			local loadedTex = nil
			if type(Susano.LoadTextureFromBuffer) == 'function' and isValidImageBytes(item.bytes) then
				local okT, tex = pcall(Susano.LoadTextureFromBuffer, item.bytes)
				if okT and type(tex) == 'number' and tex > 0 then
					_texCache[name] = tex
					loadedTex = tex
				end
			end
			if not loadedTex then
				_texFailed[name] = true
			end
			for reqId, req in pairs(_texReqs) do
				if req.name == name then
					req.ready = true
					req.success = (loadedTex ~= nil)
					req.texture = loadedTex
				end
			end
		end
	end

	-- Frame Lifecycle
	function A.beginFrame()
		A.pumpAssets()
		if type(Susano.BeginFrame) == 'function' then
			_inFrame = true
			local ok = pcall(Susano.BeginFrame)
			if not ok then _inFrame = false end
		end
	end
	function A.submitFrame()
		if _inFrame and type(Susano.SubmitFrame) == 'function' then
			pcall(Susano.SubmitFrame)
		end
		_inFrame = false
		_activeFont = nil
	end
	function A.resetFrame()
		_inFrame = false
		_activeFont = nil
		if type(Susano.ResetFrame) == 'function' then
			pcall(Susano.ResetFrame)
		end
		if _overlayEnabled then
			_overlayEnabled = false
			if type(Susano.EnableOverlay) == 'function' then pcall(Susano.EnableOverlay, false) end
		end
	end

	-- Drawing Primitives (exact susano.re signatures + finite guards)
	function A.drawRectFilled(rect, col, rounding)
		if type(Susano.DrawRectFilled) ~= 'function' or type(rect) ~= 'table' then return end
		local x, y, w, h = rect[1], rect[2], rect[3], rect[4]
		if not (okNum(x) and okNum(y) and okNum(w) and okNum(h)) or w <= 0 or h <= 0 then return end
		local r, g, b, a = normCol(col)
		if a <= 0 then return end
		local rnd = (okNum(rounding) and rounding > 0) and rounding or 0
		pcall(Susano.DrawRectFilled, x, y, w, h, r, g, b, a, rnd)
	end

	function A.drawRect(p1, p2, col, rounding, _, thickness)
		if type(Susano.DrawRect) ~= 'function' or type(p1) ~= 'table' or type(p2) ~= 'table' then return end
		local x1, y1, x2, y2 = p1[1], p1[2], p2[1], p2[2]
		if not (okNum(x1) and okNum(y1) and okNum(x2) and okNum(y2)) then return end
		local w, h = x2 - x1, y2 - y1
		if w <= 0 or h <= 0 then return end
		local r, g, b, a = normCol(col)
		if a <= 0 then return end
		local th = (okNum(thickness) and thickness > 0) and thickness or 1
		local rnd = (okNum(rounding) and rounding > 0) and rounding or 0
		pcall(Susano.DrawRect, x1, y1, w, h, r, g, b, a, th, rnd)
	end

	-- Exact 21-arg susano.re DrawRectGradient: TL, TR, BR, BL RGBA + rounding
	function A.drawRectGradient(rect, c1, c2, vertical, rounding)
		if type(Susano.DrawRectGradient) ~= 'function' or type(rect) ~= 'table' then return end
		local x, y, w, h = rect[1], rect[2], rect[3], rect[4]
		if not (okNum(x) and okNum(y) and okNum(w) and okNum(h)) or w <= 0 or h <= 0 then return end
		local r1, g1, b1, a1 = normCol(c1)
		local r2, g2, b2, a2 = normCol(c2)
		local rnd = (okNum(rounding) and rounding > 0) and rounding or 0
		if vertical == true then
			-- TL=c1, TR=c1, BR=c2, BL=c2
			pcall(Susano.DrawRectGradient, x, y, w, h,
				r1, g1, b1, a1, r1, g1, b1, a1,
				r2, g2, b2, a2, r2, g2, b2, a2, rnd)
		else
			-- TL=c1, TR=c2, BR=c2, BL=c1
			pcall(Susano.DrawRectGradient, x, y, w, h,
				r1, g1, b1, a1, r2, g2, b2, a2,
				r2, g2, b2, a2, r1, g1, b1, a1, rnd)
		end
	end

	function A.drawBlurRect(x, y, w, h, r, g, b, a)
		if type(Susano.DrawBlurRect) ~= 'function' then return end
		if not (okNum(x) and okNum(y) and okNum(w) and okNum(h)) or w <= 0 or h <= 0 then return end
		pcall(Susano.DrawBlurRect, x, y, w, h, okNum(r) and r or 0, okNum(g) and g or 0, okNum(b) and b or 0, okNum(a) and a or 0.35)
	end

	function A.drawLine(p1, p2, col, thickness)
		if type(Susano.DrawLine) ~= 'function' or type(p1) ~= 'table' or type(p2) ~= 'table' then return end
		local x1, y1, x2, y2 = p1[1], p1[2], p2[1], p2[2]
		if not (okNum(x1) and okNum(y1) and okNum(x2) and okNum(y2)) then return end
		local r, g, b, a = normCol(col)
		if a <= 0 then return end
		local th = (okNum(thickness) and thickness > 0) and thickness or 1
		pcall(Susano.DrawLine, x1, y1, x2, y2, r, g, b, a, th)
	end

	function A.drawCircle(spec, col, segments, thickness, filled)
		if type(Susano.DrawCircle) ~= 'function' or type(spec) ~= 'table' then return end
		local x, y, rad = spec[1], spec[2], spec[3]
		if not (okNum(x) and okNum(y) and okNum(rad)) or rad <= 0 then return end
		local r, g, b, a = normCol(col)
		if a <= 0 then return end
		local th = (okNum(thickness) and thickness > 0) and thickness or 1
		local seg = (okNum(segments) and segments >= 4) and math.floor(segments) or 32
		pcall(Susano.DrawCircle, x, y, rad, filled == true, r, g, b, a, th, seg)
	end

	function A.drawText(str, pos, col, size, centered)
		if type(Susano.DrawText) ~= 'function' or type(pos) ~= 'table' then return end
		local s = tostring(str or '')
		if #s == 0 then return end
		local x, y = pos[1], pos[2]
		if not (okNum(x) and okNum(y)) then return end
		local r, g, b, a = normCol(col)
		if a <= 0 then return end
		local sz = (okNum(size) and size > 0) and size or _activeFontSize or 14
		if centered then
			x = x - estimateTextWidth(s, sz) * 0.5
		end
		if type(_activeFont) == 'number' and _activeFont > 0 then
			pcall(Susano.DrawText, x, y, s, sz, r, g, b, a, _activeFont)
		else
			pcall(Susano.DrawText, x, y, s, sz, r, g, b, a)
		end
	end

	-- Pure-Lua non-blocking text measurement (zero cross-thread Overlay IPC)
	function A.getTextWidth(str, size)
		local s = tostring(str or '')
		if #s == 0 then return 0 end
		local sz = (okNum(size) and size > 0) and size or _activeFontSize or 14
		return estimateTextWidth(s, sz)
	end

	function A.pushClipRect(p1, p2, intersect)
		if type(Susano.PushClipRect) ~= 'function' or type(p1) ~= 'table' or type(p2) ~= 'table' then return end
		local x1, y1, x2, y2 = p1[1], p1[2], p2[1], p2[2]
		if not (okNum(x1) and okNum(y1) and okNum(x2) and okNum(y2)) then return end
		local w = math.max(1, x2 - x1)
		local h = math.max(1, y2 - y1)
		pcall(Susano.PushClipRect, x1, y1, w, h, intersect ~= false)
	end

	function A.popClipRect()
		if type(Susano.PopClipRect) == 'function' then pcall(Susano.PopClipRect) end
	end

	function A.worldToScreen(x, y, z)
		if type(Susano.WorldToScreen) == 'function' and okNum(x) and okNum(y) and okNum(z) then
			local ok, on, sx, sy = pcall(Susano.WorldToScreen, x, y, z)
			if ok then
				if type(on) == 'boolean' and okNum(sx) and okNum(sy) then return on, sx, sy end
				if type(on) == 'table' and okNum(on.x) and okNum(on.y) then return true, on.x, on.y end
			end
		end
		return false, 0, 0
	end

	function A.getResolution()
		if type(GetActiveScreenResolution) == 'function' then
			local ok, w, h = pcall(GetActiveScreenResolution)
			if ok and okNum(w) and okNum(h) and w > 0 and h > 0 then
				return w, h
			end
		end
		return 1920, 1080
	end

	-- 2-slot queued Windows fonts (loaded strictly outside BeginFrame..SubmitFrame)
	function A.addWindowsFont(file, _)
		local slot, path = fontSlotFor(file)
		local cached = _fontCache[slot]
		if cached ~= nil then return cached or nil end
		if not _fontQueued[slot] then
			_fontQueued[slot] = true
			_pendingFonts[#_pendingFonts + 1] = { slot = slot, path = path }
		end
		return nil
	end

	function A.addFont(_, size)
		return A.addWindowsFont('segoeui.ttf', size)
	end

	-- Disabled: avoids blocking multi-MB Google Font downloads & mid-frame LoadFontFromBuffer crashes
	function A.addCustomFont(_, _, _)
		return nil
	end

	function A.setFont(fontId)
		if type(fontId) == 'number' and fontId > 0 then
			_activeFont = fontId
		else
			_activeFont = nil
		end
	end

	function A.resetFont()
		_activeFont = nil
	end

	-- Non-blocking pre-frame validated texture pipeline
	function A.addCustomTextureAsync(name, url)
		_texReqSeq = _texReqSeq + 1
		local reqId = _texReqSeq
		if _texCache[name] then
			_texReqs[reqId] = { name = name, ready = true, success = true, texture = _texCache[name] }
			return reqId
		end
		if _texFailed[name] then
			_texReqs[reqId] = { name = name, ready = true, success = false }
			return reqId
		end
		local hasThread = (type(Citizen) == 'table' and type(Citizen.CreateThread) == 'function')
		if not hasThread or type(Susano.HttpGet) ~= 'function' or type(Susano.LoadTextureFromBuffer) ~= 'function' then
			_texFailed[name] = true
			_texReqs[reqId] = { name = name, ready = true, success = false }
			return reqId
		end
		_texReqs[reqId] = { name = name, ready = false, success = false }
		if not _texInFlight[name] then
			_texInFlight[name] = true
			Citizen.CreateThread(function()
				local ok, st, body = pcall(Susano.HttpGet, tostring(url))
				if ok and st == 200 and isValidImageBytes(body) then
					_readyTexUploads[#_readyTexUploads + 1] = { name = name, bytes = body }
				else
					_texInFlight[name] = nil
					_texFailed[name] = true
					for _, r in pairs(_texReqs) do
						if r.name == name and not r.ready then
							r.ready = true
							r.success = false
						end
					end
				end
			end)
		end
		return reqId
	end

	function A.addCustomTexture(name, url)
		if _texCache[name] then return _texCache[name] end
		A.addCustomTextureAsync(name, url)
		return nil
	end

	function A.getAsyncTextureResult(reqId)
		local r = _texReqs[reqId]
		if not r then return { ready = true, success = false } end
		if r.ready then
			_texReqs[reqId] = nil
			return r
		end
		return { ready = false, success = false }
	end

	function A.cleanupAsyncTextureRequests()
		_texReqs = {}
	end

	function A.drawTexture(texId, p1, p2, col, rounding)
		if type(texId) ~= 'number' or texId <= 0 or type(Susano.DrawImage) ~= 'function' then return end
		if type(p1) ~= 'table' or type(p2) ~= 'table' then return end
		local x1, y1, x2, y2 = p1[1], p1[2], p2[1], p2[2]
		if not (okNum(x1) and okNum(y1) and okNum(x2) and okNum(y2)) then return end
		local w, h = x2 - x1, y2 - y1
		if w <= 0 or h <= 0 then return end
		local r, g, b, a = normCol(col)
		if a <= 0 then return end
		local rnd = (okNum(rounding) and rounding > 0) and rounding or 0
		pcall(Susano.DrawImage, texId, x1, y1, w, h, r, g, b, a, rnd)
	end

	-- Input & Overlay
	function A.getAsyncKeyState(vk)
		return readVk(vk)
	end

	function A.getKeyState(vk)
		local down, pressed = readVk(vk)
		return (down or pressed) and 32768 or 0
	end

	function A.isMouseDown(btn)
		local vk = (btn == 0) and 0x01 or ((btn == 1) and 0x02 or 0x04)
		local down = readVk(vk)
		return down == true
	end

	function A.isMouseClicked(btn)
		local vk = (btn == 0) and 0x01 or ((btn == 1) and 0x02 or 0x04)
		local down, pressed = readVk(vk)
		local was = _prevBtn[vk] == true
		_prevBtn[vk] = down
		return pressed or (down and not was)
	end

	function A.getMousePos()
		if type(Susano.GetCursorPos) ~= 'function' then return 0, 0 end
		local ok, a, b = pcall(Susano.GetCursorPos)
		if not ok then return 0, 0 end
		if type(a) == 'number' and type(b) == 'number' then
			return okNum(a) and a or 0, okNum(b) and b or 0
		end
		if a ~= nil then
			local okX, vx = pcall(function() return a.x end)
			local okY, vy = pcall(function() return a.y end)
			if okX and okY and okNum(vx) and okNum(vy) then
				return vx, vy
			end
		end
		return 0, 0
	end

	function A.toggleInputBlock(enabled)
		_overlayEnabled = (enabled == true)
		if type(Susano.EnableOverlay) == 'function' then pcall(Susano.EnableOverlay, _overlayEnabled) end
	end

	function A.toggleMouse(_) end
	function A.isGuiOpen() return false end

	-- Clipboard & Account Identity
	function A.copyToClipboard(str)
		if type(Susano.CopyToClipboard) == 'function' then
			return pcall(Susano.CopyToClipboard, tostring(str or ''))
		end
		return false
	end

	function A.getClipboard()
		if type(Susano.GetClipboardText) == 'function' then
			local ok, txt = pcall(Susano.GetClipboardText)
			if ok and type(txt) == 'string' then return txt end
		end
		return ''
	end

	function A.getDiscordId()
		if type(Susano.GetUUID) == 'function' then
			local ok, id = pcall(Susano.GetUUID)
			if ok and id ~= nil then return tostring(id) end
		end
		return nil
	end

	function A.getName()
		if type(Susano.GetUUID) == 'function' then
			local ok, id = pcall(Susano.GetUUID)
			if ok and id ~= nil then return 'Susano #' .. tostring(id) end
		end
		if type(GetPlayerName) == 'function' and type(PlayerId) == 'function' then
			local ok, nm = pcall(GetPlayerName, PlayerId())
			if ok and type(nm) == 'string' and nm ~= '' then return nm end
		end
		return 'User'
	end

	-- Sandboxed .ssn File I/O
	function A.writeFile(name, data)
		if type(Susano.WriteFile) == 'function' then
			local ok, res = pcall(Susano.WriteFile, tostring(name), tostring(data or ''))
			return ok and res == true
		end
		return false
	end

	function A.readFile(name)
		if type(Susano.ReadFile) == 'function' then
			local ok, res = pcall(Susano.ReadFile, tostring(name))
			if ok and type(res) == 'string' then return res end
		end
		return nil
	end

	-- Strictly 2-arg Susano HTTP helpers (never passes table headers)
	function A.httpGet(url)
		if type(Susano.HttpGet) ~= 'function' then return nil, 'HttpGet unavailable' end
		local ok, st, body = pcall(Susano.HttpGet, tostring(url))
		if not ok then return nil, tostring(st) end
		return st, body
	end

	function A.httpGetAsync(url)
		if type(Susano.HttpGet) ~= 'function' then return -1 end
		local u = tostring(url)
		_httpReqSeq = _httpReqSeq + 1
		local reqId = _httpReqSeq
		local hasThread = (type(Citizen) == 'table' and type(Citizen.CreateThread) == 'function')
		if hasThread then
			_httpReqs[reqId] = { ready = false, status = 0, success = false, data = '' }
			Citizen.CreateThread(function()
				local ok, st, data = pcall(Susano.HttpGet, u)
				if ok and type(st) == 'number' then
					_httpReqs[reqId] = { ready = true, status = st, success = (st >= 200 and st < 300), data = tostring(data or '') }
				else
					_httpReqs[reqId] = { ready = true, status = 0, success = false, data = tostring(data or st or '') }
				end
			end)
			return reqId
		end
		local ok, st, data = pcall(Susano.HttpGet, u)
		if ok and type(st) == 'number' then
			_httpReqs[reqId] = { ready = true, status = st, success = (st >= 200 and st < 300), data = tostring(data or '') }
		else
			_httpReqs[reqId] = { ready = true, status = 0, success = false, data = tostring(data or st or '') }
		end
		return reqId
	end

	function A.httpPostAsync(url, body, _)
		if type(Susano.HttpPost) ~= 'function' then return -1 end
		local u = tostring(url)
		local payload = tostring(body or '')
		_httpReqSeq = _httpReqSeq + 1
		local reqId = _httpReqSeq
		local hasThread = (type(Citizen) == 'table' and type(Citizen.CreateThread) == 'function')
		if hasThread then
			_httpReqs[reqId] = { ready = false, status = 0, success = false, data = '' }
			Citizen.CreateThread(function()
				local ok, st, data = pcall(Susano.HttpPost, u, payload)
				if ok and type(st) == 'number' then
					_httpReqs[reqId] = { ready = true, status = st, success = (st >= 200 and st < 300), data = tostring(data or '') }
				else
					_httpReqs[reqId] = { ready = true, status = 0, success = false, data = tostring(data or st or '') }
				end
			end)
			return reqId
		end
		local ok, st, data = pcall(Susano.HttpPost, u, payload)
		if ok and type(st) == 'number' then
			_httpReqs[reqId] = { ready = true, status = st, success = (st >= 200 and st < 300), data = tostring(data or '') }
		else
			_httpReqs[reqId] = { ready = true, status = 0, success = false, data = tostring(data or st or '') }
		end
		return reqId
	end

	function A.getAsyncResult(reqId)
		local r = _httpReqs[reqId]
		if not r then return { ready = true, status = 0, success = false, data = '' } end
		if r.ready then
			_httpReqs[reqId] = nil
			return r
		end
		return { ready = false, status = 0, success = false, data = '' }
	end

	-- Susano Events, Resources & Server Info
	function A.getAllEvents()
		if type(Susano.GetAllEvent) == 'function' then
			local ok, res = pcall(Susano.GetAllEvent)
			if ok and type(res) == 'table' then return res end
		end
		return {}
	end
	function A.findEvent(query)
		if type(Susano.FindEvent) == 'function' then
			local ok, res = pcall(Susano.FindEvent, query)
			if ok then return res end
		end
		return nil
	end
	function A.getInjectableResources()
		if type(Susano.GetInjectableResources) == 'function' then
			local ok, res = pcall(Susano.GetInjectableResources)
			if ok and type(res) == 'table' then return res end
		end
		return {}
	end
	function A.Execute(code, targetRes)
		if type(Susano.InjectResource) == 'function' and targetRes then
			return pcall(Susano.InjectResource, targetRes, code)
		end
		return false
	end
	function A.getServerHostname()
		if type(GetCurrentServerEndpoint) == 'function' then
			local ok, ep = pcall(GetCurrentServerEndpoint)
			if ok and type(ep) == 'string' then return ep end
		end
		return 'Unknown'
	end
	function A.getServerEndpoint()
		return A.getServerHostname()
	end
	function A.getResources()
		return A.getInjectableResources()
	end
	function A.hasResource(name)
		if type(GetResourceState) == 'function' then
			local ok, st = pcall(GetResourceState, name)
			return ok and st == 'started'
		end
		return false
	end
	function A.getAntiCheats() return {} end

	-- Susano Extra Natives & standard FiveM player fallbacks
	function A.setPosition(x, y, z)
		if type(PlayerPedId) == 'function' and type(SetEntityCoordsNoOffset) == 'function' then
			pcall(SetEntityCoordsNoOffset, PlayerPedId(), x, y, z, false, false, false)
		end
	end
	function A.godMode(on)
		if type(PlayerPedId) == 'function' and type(SetEntityInvincible) == 'function' then
			pcall(SetEntityInvincible, PlayerPedId(), on == true)
		end
	end
	function A.invisible(on)
		if type(PlayerPedId) == 'function' and type(SetEntityVisible) == 'function' then
			pcall(SetEntityVisible, PlayerPedId(), not (on == true), false)
		end
	end
	function A.freeCam(on)
		if type(Susano.LockCameraPos) == 'function' then
			pcall(Susano.LockCameraPos, on == true)
		end
	end
	function A.setCameraPos(x, y, z)
		if type(Susano.SetCameraPos) == 'function' then pcall(Susano.SetCameraPos, x, y, z) end
	end
	function A.getCameraAngles()
		if type(Susano.GetCameraAngles) == 'function' then
			local ok, a, b, c = pcall(Susano.GetCameraAngles)
			if ok then return a, b, c end
		end
		return nil
	end
	function A.pedSpoof(hash, spoofServer)
		if type(Susano.SpoofPed) == 'function' then
			return pcall(Susano.SpoofPed, hash or 0, spoofServer == true)
		end
		return false
	end
	function A.noClip(_) end
	function A.setNoClipSpeed(_) end
	function A.spinBot(_) end
	function A.setSpinbotSpeed(_) end
	function A.setFreecamSpeed(_) end
	function A.aimBot(_) end
	function A.setAimbotFov(_) end
	function A.setAimbotSmoothing(_) end
	function A.setAimbotBone(_) end
	function A.setAimbotKey(_) end
	function A.setAimbotVisibleOnly(_) end
	function A.setAimbotIgnoreVehicles(_) end

	return A
end

local _SUSANO_RAW = assert(rawget(_G, 'Susano') or rawget(_G, 'susano'), 'Susano API is unavailable in this execution context')
local _SUSANO_ADAPTER = buildSusanoAdapter(_SUSANO_RAW)

-- K0 Ham / F3 / Access panel and cut frame
-- One pointer for both views. The host retains its own cursor when it has focus.
local function drawPointer(h, x, y, scale)
	if not x or not y or x < 0 or y < 0 then return end
	scale = math.max(.82, math.min(1.3, scale))
	local function arrow(dx, dy, color, extra)
		for i = 0, 20 do
			local left = i < 16 and 0 or 6 + (i-16)*.44
			local right = i < 13 and 1 + i*.98 or 9 + (i-13)*.42
			local top = math.floor(y + dy + i * scale)
			local bottom = math.floor(y + dy + (i+1) * scale)
			if bottom > top then
				local function band(a,b)
					h.drawRectFilled({math.floor(x + dx + a*scale)-extra, top-extra,
						math.max(1,math.floor((b-a)*scale+.5))+2*extra,bottom-top+2*extra},color,0,0)
				end
				if i >= 13 and i < 16 then
					band(0,16-i)
					band(5+(i-13)*.42,right)
				else band(left,right) end
			end
		end
	end
	arrow(0,0,{0,0,0,200},1)
	arrow(0,0,{248,250,255,255},0)
end

-- Shared palette and flat geometry. Nothing is decoded until a visible frame.
local Banner={width=312,step=2,quality=3,extraColors={},
	pngName='crystal_velvet_banner_v1.png',
	pngUrl='https://cdn.discordapp.com/attachments/1560658348842422272/1583842822182805564/Emblema_C_violeta_sobre_topografia_digital.png?ex=6b27dc13&is=6b268a93&hm=c3373eacc8fad2b85a19932fd101d5246f671632d755e20869dc473fa718b093&',
	pngTex=nil,pngReq=nil,pngFailed=false}
function Banner:loadPng(h)
	if self.pngTex then return self.pngTex end
	if self.pngFailed or not h or type(h.drawTexture)~='function' then return nil end
	if self.pngReq~=nil then
		if type(h.getAsyncTextureResult)~='function' then self.pngFailed=true;return nil end
		local ok,res=pcall(h.getAsyncTextureResult,self.pngReq)
		if not ok or type(res)~='table' then
			self.pngReq=nil;self.pngFailed=true
			return nil
		end
		if res.ready then
			self.pngReq=nil
			if res.success and res.texture then
				self.pngTex=res.texture
				self.pngW,self.pngH=res.width,res.height
				return self.pngTex
			end
			self.pngFailed=true
		end
		return nil
	end
	if type(h.addCustomTextureAsync)=='function' and type(h.getAsyncTextureResult)=='function' then
		local ok,reqId=pcall(h.addCustomTextureAsync,self.pngName,self.pngUrl)
		if ok and type(reqId)=='number' and reqId>=0 then
			self.pngReq=reqId
		else
			self.pngFailed=true
		end
		return nil
	end
	if type(h.addCustomTexture)=='function' then
		local ok,tex=pcall(h.addCustomTexture,self.pngName,self.pngUrl)
		if ok and tex then
			self.pngTex=tex
			return self.pngTex
		end
		self.pngFailed=true
	else
		self.pngFailed=true
	end
	return nil
end
function Banner:prepare()
	return false
end
function Banner:layout(x,y,w,height,round)
	self.step=self.quality==3 and 2 or 1
	local scale=w/self.width
	local top=y+(height-w/3)*.24
	local batch,n=self.batch,0
	local extra,en,memo={},0,{}
	local q=self.quality or 3
	local smoothSubpixel=q~=3
	local x0,x1=smoothSubpixel and x or math.floor(x+.5),smoothSubpixel and (x+w) or math.floor(x+w+.5)
	local y0,y1=smoothSubpixel and y or math.floor(y+.5),smoothSubpixel and (y+height) or math.floor(y+height+.5)
	local function colorDiff(a,b)
		return math.max(math.abs(a[1]-b[1]),math.abs(a[2]-b[2]),math.abs(a[3]-b[3]))
	end
	local function blendColor(c1,c2,t)
		if t<=0.001 then return c1 end
		if t>=0.999 then return c2 end
		local key=math.floor(t*16+.5)
		local m1=memo[c1]; if not m1 then m1={};memo[c1]=m1 end
		local m2=m1[c2]; if not m2 then m2={};m1[c2]=m2 end
		local hit=m2[key]
		if hit then return hit end
		local u=1-t
		local out={math.floor(c1[1]*u+c2[1]*t+.5),math.floor(c1[2]*u+c2[2]*t+.5),
			math.floor(c1[3]*u+c2[3]*t+.5),c1[4]}
		en=en+1;extra[en]=out;m2[key]=out
		return out
	end
	for j=1,#self.rows,self.step do
		local rawU=top+(j-1)*scale
		local rawL=top+math.min(#self.rows,j+self.step-1)*scale
		local upper=math.max(y0,smoothSubpixel and rawU or math.floor(rawU+.5))
		local lower=math.min(y1,smoothSubpixel and rawL or math.floor(rawL+.5))
		if lower>upper then
			local dyTop=math.max(0,round-(upper-y0)-.5)
			local dyBot=math.max(0,round-(y1-lower)-.5)
			local dy=math.max(dyTop,dyBot)
			local rawPad=round-math.sqrt(math.max(0,round*round-dy*dy))
			local pad=smoothSubpixel and rawPad or math.floor(rawPad+.5)
			local left=x0+pad
			local row=self.rows[j]
			local nextRow=(q~=3) and self.rows[j+1] or nil
			local origLeft,nk,prevD=0,1,nil
			for i=1,#row,3 do
				local origRight=row[i]
				local rawR=x+origRight*scale
				local right=math.min(x1-pad,smoothSubpixel and rawR or math.floor(rawR+.5))
				if right>left then
					local c,d=row[i+1],row[i+2]
					if q==1 and prevD and colorDiff(prevD,c)>6 then
						c=blendColor(c,prevD,0.28)
					end
					if nextRow then
						local midX=(origLeft+origRight)*.5
						while nk<#nextRow and nextRow[nk]<midX do nk=nk+3 end
						local nc,nd=nextRow[nk+1] or c,nextRow[nk+2] or d
						local diff=math.max(colorDiff(c,nc),colorDiff(d,nd))
						local bands=1
						if q==1 then
							bands=diff>18 and 4 or (diff>5 and 2 or 1)
						elseif q==2 then
							bands=diff>16 and 2 or 1
						end
						if bands>1 then
							local spanH=(lower-upper)/bands
							for b=0,bands-1 do
								local t=b/bands
								local bTop=upper+spanH*b
								local bBot=b==bands-1 and lower or (upper+spanH*(b+1))
								batch[n+1],batch[n+2],batch[n+3]=left,bTop,right-left
								batch[n+4],batch[n+5],batch[n+6]=bBot-bTop,blendColor(c,nc,t),blendColor(d,nd,t)
								n=n+6
							end
						else
							batch[n+1],batch[n+2],batch[n+3]=left,upper,right-left
							batch[n+4],batch[n+5],batch[n+6]=lower-upper,c,d
							n=n+6
						end
					else
						batch[n+1],batch[n+2],batch[n+3]=left,upper,right-left
						batch[n+4],batch[n+5],batch[n+6]=lower-upper,c,d
						n=n+6
					end
					left=right
				end
				prevD=row[i+2]
				origLeft=origRight
			end
		end
	end
	self.extraColors=extra
	self.count=n
	self.lastX,self.lastY,self.lastW,self.lastH,self.lastR,self.lastStep,self.lastQuality=x,y,w,height,round,self.step,self.quality
end
function Banner:paint(h,x,y,w,height,alpha,rounding)
	if alpha<=0 or w<1 or height<1 then return true end
	rounding=rounding or 0
	local a=math.min(255,math.floor(255*alpha+.5))
	local tex=self:loadPng(h)
	if tex and type(h.drawTexture)=='function' then
		local ok=pcall(h.drawTexture,tex,{x,y},{x+w,y+height},{255,255,255,a},rounding)
		if ok then return true end
		self.pngTex=nil;self.pngFailed=true
	end
	if not self.rows then
		if self.failed then return false end
		self.failed=not self:prepare()
		if self.failed then return false end
	end
	if self.lastX~=x or self.lastY~=y or self.lastW~=w or self.lastH~=height or
		self.lastR~=rounding or self.lastStep~=self.step or self.lastQuality~=self.quality then
		self:layout(x,y,w,height,rounding)
		self.lastA=nil
	end
	if a~=self.lastA then
		for _,c in pairs(self.colors) do c[4]=a end
		for _,c in pairs(self.extraColors) do c[4]=a end
		self.lastA=a
	end
	local draw,b,rect=h.drawRectGradient,self.batch,self.rect
	for i=1,self.count,6 do
		rect[1],rect[2],rect[3],rect[4]=b[i],b[i+1],b[i+2],b[i+3]
		if draw then draw(rect,b[i+4],b[i+5],false)
		else h.drawRectFilled(rect,b[i+4],0,0) end
	end
	return true
end

local function startMenu()
	-- K0 CUT / REVISION 3 - F3, native Ham overlay, cached player ESP.
	-- Execute in a resource with Citizen/Wait, or call K0Ham.render(dt) in a host render loop.
	local H = _SUSANO_ADAPTER
	-- Disable FiveM resource-context KVP natives under Susano (prevents native CTD without fx::Resource)
	local _IS_SUSANO = (rawget(_G, 'Susano') or rawget(_G, 'susano')) ~= nil
	local GetResourceKvpString, SetResourceKvp, DeleteResourceKvp
	if not _IS_SUSANO then
		GetResourceKvpString = rawget(_G, 'GetResourceKvpString')
		SetResourceKvp = rawget(_G, 'SetResourceKvp')
		DeleteResourceKvp = rawget(_G, 'DeleteResourceKvp')
	end
	assert(type(H)=='table', 'Ham/ham API is unavailable in this execution context')
	local B = {clipDepth=0, fonts={}, drawCalls=0}
	local function bound(value, low, high)
		return math.max(low, math.min(high, value))
	end
	local function byte(value)
		return math.floor(bound(value,0,1)*255+.5)
	end
	local function color(r,g,b,a)
		return {byte(r),byte(g),byte(b),byte(a or 1)}
	end
	local function stroke(width)
		return bound(math.floor((width or 1)+.5),1,100)
	end
	function B.BeginFrame()
		B.drawCalls=0
		if H.beginFrame then H.beginFrame() end
	end
	function B.SubmitFrame()
		if H.submitFrame then H.submitFrame() end
	end
	function B.ResetFrame()
		while B.clipDepth>0 do B.PopClipRect() end
		H.resetFont()
		if H.resetFrame then H.resetFrame() end
	end
	function B.DrawRectFilled(x,y,w,h,r,g,b,a,rounding)
		if w<=0 or h<=0 or (a or 1)<=0 then return end
		H.drawRectFilled({x,y,w,h},color(r,g,b,a),bound(rounding or 0,0,100),0)
		B.drawCalls=B.drawCalls+1
	end
	function B.DrawRect(x,y,w,h,r,g,b,a,width,rounding)
		if w<=0 or h<=0 or (a or 1)<=0 then return end
		H.drawRect({x,y},{x+w,y+h},color(r,g,b,a),bound(rounding or 0,0,100),0,stroke(width))
		B.drawCalls=B.drawCalls+1
	end
	function B.DrawLine(x,y,xx,yy,r,g,b,a,width)
		if (a or 1)<=0 then return end
		H.drawLine({x,y},{xx,yy},color(r,g,b,a),stroke(width))
		B.drawCalls=B.drawCalls+1
	end
	function B.DrawCircle(x,y,radius,filled,r,g,b,a,width,segments)
		if radius<=0 or (a or 1)<=0 then return end
		H.drawCircle({x,y,radius},color(r,g,b,a),segments or 48,width or 1,filled==true)
		B.drawCalls=B.drawCalls+1
	end
	function B.PushClipRect(x,y,w,h)
		H.pushClipRect({x,y},{x+w,y+h},true)
		B.clipDepth=B.clipDepth+1
	end
	function B.PopClipRect()
		if B.clipDepth<=0 then return end
		H.popClipRect()
		B.clipDepth=B.clipDepth-1
	end
	-- Ham supplies rectangular scissoring. Curved masks are implemented geometrically.
	function B.RoundedSpan(x,y,w,h,radius,scanY)
		if scanY<y or scanY>y+h then return nil end
		local r=bound(radius or 0,0,math.min(w,h)/2)
		local inset=0
		if r>0 then
			local dy=0
			if scanY<y+r then dy=y+r-scanY
			elseif scanY>y+h-r then dy=scanY-(y+h-r) end
			inset=r-math.sqrt(math.max(0,r*r-dy*dy))
		end
		return x+inset,x+w-inset
	end
	function B.RoundedContains(x,y,w,h,radius,px,py)
		local left,right=B.RoundedSpan(x,y,w,h,radius,py)
		return left~=nil and px>=left and px<=right
	end
	function B.DrawMaskedDot(x,y,w,h,r,g,b,a,mask)
		local mx,my,mw,mh,mr=mask[1],mask[2],mask[3],mask[4],mask[5]
		local padding=.45
		mx=mx+padding;my=my+padding;mw=mw-padding*2;mh=mh-padding*2
		mr=math.max(0,mr-padding)
		local fullyInside=true
		for _,point in ipairs({{x,y},{x+w,y},{x,y+h},{x+w,y+h}}) do
			if not B.RoundedContains(mx,my,mw,mh,mr,point[1],point[2]) then
				fullyInside=false
				break
			end
		end
		if fullyInside then
			B.DrawRectFilled(x,y,w,h,r,g,b,a,math.min(w,h)*.15)
			return
		end
		local top=math.max(y,my)
		local bottom=math.min(y+h,my+mh)
		local yy=top
		while yy<bottom-.001 do
			local height=math.min(1,bottom-yy)
			local l0,r0=B.RoundedSpan(mx,my,mw,mh,mr,yy)
			local l1,r1=B.RoundedSpan(mx,my,mw,mh,mr,yy+height)
			if l0 and l1 then
				local left=math.max(x,l0,l1)
				local right=math.min(x+w,r0,r1)
				if right>left then B.DrawRectFilled(left,yy,right-left,height,r,g,b,a,0) end
			end
			yy=yy+height
		end
	end
	function B.WithRoundedClip(x,y,w,h,radius,callback)
		if w<=0 or h<=0 then return end
		local r=bound(radius or 0,0,math.min(w,h)/2)
		local function pass(left,top,width,height)
			if width<=0 or height<=0 then return end
			local initialDepth=B.clipDepth
			B.PushClipRect(left,top,width,height)
			local ok,err=pcall(callback)
			while B.clipDepth>initialDepth do B.PopClipRect() end
			if not ok then error(err,0) end
		end
		if r<.5 then pass(x,y,w,h);return end
		-- Disjoint bands avoid darker seams from repeated alpha compositing.
		local yy=y
		while yy<y+r-.001 do
			local band=math.min(1,y+r-yy)
			local left,right=B.RoundedSpan(x,y,w,h,r,yy)
			pass(left,yy,right-left,band)
			yy=yy+band
		end
		pass(x,y+r,w,math.max(0,h-2*r))
		yy=y+h-r
		while yy<y+h-.001 do
			local band=math.min(1,y+h-yy)
			local left,right=B.RoundedSpan(x,y,w,h,r,yy+band)
			pass(left,yy,right-left,band)
			yy=yy+band
		end
	end

	function B.fontSize(size)
		local n=bound(math.floor(size+.5),8,64)
		return n<16 and n or math.floor(n/2+.5)*2
	end
	function B.font(style,size)
		size=B.fontSize(size)
		-- Animate text using drawText size. Cache fonts only for stable pixel sizes.
		local key=style..':'..size
		if B.fonts[key]~=nil then return B.fonts[key] or nil end
		local path=style=='regular' and 'segoeui.ttf' or style=='menu' and 'seguisb.ttf' or style=='title' and 'segoeuib.ttf' or style=='bold' and 'consolab.ttf' or 'consola.ttf'
		local font
		if type(H.addWindowsFont)=='function' then
			local ok,result=pcall(H.addWindowsFont,path,size)
			if ok then font=result end
		end
		if not font and type(H.addFont)=='function' then
			local ok,result=pcall(H.addFont,(style=='bold' or style=='menu') and 1 or 3,size)
			if ok then font=result end
		end
		B.fonts[key]=font or false
		return font
	end
	function B.DrawText(x,y,value,size,r,g,b,a,style)
		if (a or 1)<=.002 then return end
		local font=B.font(style or 'body',size or 13)
		if font then H.setFont(font) end
		local ok,err=pcall(H.drawText,tostring(value),{x,y},color(r,g,b,a),size or 13,false,false,{0,0,0,255})
		H.resetFont()
		if not ok then error(err,0) end
		B.drawCalls=B.drawCalls+1
	end
	function B.textWidth(value,size,style)
		local font=B.font(style or 'body',size or 13)
		if font then H.setFont(font) end
		local ok,w=pcall(H.getTextWidth,tostring(value))
		H.resetFont()
		if ok and type(w)=='number' and font then
			local nativeSize=B.fontSize(size or 13)
			return w*(size or 13)/nativeSize
		end
		return #tostring(value)*(size or 13)*.54
	end
	function B.CopyToClipboard(value)
		return H.copyToClipboard(value)
	end
	-- Deliberately no image-buffer loader, UV drawing, file IO, blur or frame swap:
	-- those signatures do not exist in the supplied Ham reference.
	local Paint={}
	-- Clipped corners are geometry, including the fill and its outline.
	function Paint.cutRect(x,y,w,h,cut,c,alpha)
		cut=math.min(cut,w/2,h/2)
		B.DrawRectFilled(x,y+cut,w,h-cut*2,c[1],c[2],c[3],alpha,0)
		local offset=0
		while offset<cut do
			local band=math.min(1,cut-offset)
			local inset=cut-offset
			B.DrawRectFilled(x+inset,y+offset,w-inset*2,band,c[1],c[2],c[3],alpha,0)
			B.DrawRectFilled(x+inset,y+h-offset-band,w-inset*2,band,c[1],c[2],c[3],alpha,0)
			offset=offset+band
		end
	end
	function Paint.cutOutline(x,y,w,h,cut,c,alpha)
		local points={{x+cut,y},{x+w-cut,y},{x+w,y+cut},{x+w,y+h-cut},
			{x+w-cut,y+h},{x+cut,y+h},{x,y+h-cut},{x,y+cut}}
		for i,p in ipairs(points) do
			local q=points[i%#points+1]
			B.DrawLine(p[1],p[2],q[1],q[2],c[1],c[2],c[3],alpha,1)
		end
	end
	local U = {open=false, running=true, page=4, tab=1, x=100, y=70,
		scale=1, opacity=0, springs={}, ripples={}, focus=1, regions={}, previous={}, anim={},
		collapsed={}, binds={}, binding=nil, popup=nil, drag=nil, slider=nil,
		values={}, preset=1, toast=nil}
	U.renderer=B
	-- Forward declaration: the feature controller consults the stealth shield before
	-- the full module is constructed below with Warp and Outfit in scope.
	local Bypass
	local sampledKeys={}
	function B.GetAsyncKeyState(vk)
		local sample=sampledKeys[vk]
		if not sample then
			local down,edge=false,false
			if type(H.getAsyncKeyState)=='function' then
				down,edge=H.getAsyncKeyState(vk)
			else
				local state=H.getKeyState(vk)
				down=(state%65536>=32768)
			end
			if vk==1 or vk==2 or vk==4 then
				local button=vk==4 and 2 or vk-1
				if type(H.isMouseDown)=='function' then down=down or H.isMouseDown(button)==true end
				if type(H.isMouseClicked)=='function' then edge=H.isMouseClicked(button)==true end
			end
			sample={down,edge}
			sampledKeys[vk]=sample
		end
		return sample[1],sample[2]
	end
	function B.GetCursorPos()
		local x,y=H.getMousePos()
		return {x=x,y=y}
	end
	function B.EnableOverlay(enabled)
		H.toggleInputBlock(enabled)
		-- Ham owns its own cursor while its GUI is open. A host transition forces
		-- Input:setOverlay to resync when that GUI closes, even if we remain closed.
		if not H.isGuiOpen() then H.toggleMouse(false) end
	end
	local S = B

	local tabs={'Vector','Silent','Trigger','Damage'}
	local pages={'Aim settings','Visuals','Character','Vehicles','Session','Console','Settings'}
	local colors={white={.91,.94,.98},muted={.62,.57,.69},blue={.48,.093,.825},cyan={.865,.68,1}}

	local keys={{167,'F6'},{168,'F7'},{56,'F9'},{57,'F10'},{344,'F11'}}
	local hot,click,held,mx,my,sw,sh,dt,now
	local function clamp(v,a,b) return math.max(a,math.min(b,v)) end
	local function tween(id,target,speed)
		U.springs=U.springs or {}
		local state=U.springs[id]
		if not state then
			state={value=0,velocity=0}
			U.springs[id]=state
		end
		if U.settings and not U.settings.motion then
			state.value=target;state.velocity=0
			return target
		end
		-- Stable damped springs, integrated in small steps at every frame rate.
		local frequency=(speed or 16)*.85
		local remaining=math.min(dt or .016,.08)
		while remaining>0 do
			local step=math.min(remaining,1/120)
			state.velocity=state.velocity+((target-state.value)*frequency*frequency
				-2*frequency*.84*state.velocity)*step
			state.value=state.value+state.velocity*step
			remaining=remaining-step
		end
		return state.value
	end
	local function rgba(c,a) return c[1],c[2],c[3],(a or 1)*U.opacity end
	local function fill(x,y,w,h,c,a,r)
		S.DrawRectFilled(U.renderX+x*U.scale,U.renderY+y*U.scale,w*U.scale,h*U.scale,
			c[1],c[2],c[3],(a or 1)*U.opacity,(r or 0)*U.scale)
	end
	local function outline(x,y,w,h,c,a,r,width)
		S.DrawRect(U.renderX+x*U.scale,U.renderY+y*U.scale,w*U.scale,h*U.scale,
			c[1],c[2],c[3],(a or 1)*U.opacity,(width or 1)*U.scale,(r or 0)*U.scale)
	end
	local function line(x,y,xx,yy,c,a,w)
		S.DrawLine(U.renderX+x*U.scale,U.renderY+y*U.scale,U.renderX+xx*U.scale,U.renderY+yy*U.scale,
			c[1],c[2],c[3],(a or 1)*U.opacity,(w or 1)*U.scale)
	end
	local function circle(x,y,r,c,a,solid,w)
		S.DrawCircle(U.renderX+x*U.scale,U.renderY+y*U.scale,r*U.scale,solid or false,
			c[1],c[2],c[3],(a or 1)*U.opacity,(w or 1)*U.scale,32)
	end
	local function text(x,y,t,size,c,a,style)
		c=c or colors.white
		S.DrawText(U.renderX+x*U.scale,U.renderY+y*U.scale,t,(size or 13)*U.scale,
			c[1],c[2],c[3],(a or 1)*U.opacity,style or 'body')
	end
	local function width(t,size,style)
		return B.textWidth(t,(size or 13)*U.scale,style)/U.scale
	end
	local function right(x,y,t,size,c,style)
		text(x-width(t,size,style),y,t,size,c,1,style)
	end
	local function inside(x,y,w,h) return mx>=x and my>=y and mx<=x+w and my<=y+h end
	local function notify(message) U.toast={message,now+2600,now} end
	local function defaults()
		return {enabled=false,fov=false,marker=false,sticky=false,visible=false,occupants=true,
			ignore=1,pause=1,allWeapons=true,radius=30,speed=50,preset=1,bone=0,activation=2,boneChoice=1}
	end
	for i=1,4 do U.values[i]=defaults() end
	U.settings={blur=true,glow=true,motion=true,watermark=false,scale=100,panelOpacity=86}
	local function emit(id,v,tabIndex)
		if type(U.onChange)=='function' then
			local ok,err=pcall(U.onChange,id,v,tabIndex or U.tab)
			if not ok then notify('Callback error: '..tostring(err):sub(1,52)) end
		end
	end
	local function set(id,v)
	
		U.values[U.tab][id]=v
		if id=='preset' then
			local options={{30,50},{45,80},{15,20}}
			U.values[U.tab].radius=options[v][1];U.values[U.tab].speed=options[v][2]
		elseif id=='radius' or id=='speed' then U.values[U.tab].preset=1 end
		emit(id,v)
	end
	function Paint.mix(a,b,t)
		return {a[1]+(b[1]-a[1])*t,a[2]+(b[2]-a[2])*t,a[3]+(b[3]-a[3])*t}
	end
	-- Runtime services: input belongs to Ham, not to the game's NUI cursor.
	local Input = {
		down = {},
		edge = {},
		previous = {},
		native = true,
		cursorNative = true,
		overlayState = nil,
		x = 0,
		y = 0,
	}
	local controlKeys = {
		[172] = 0x26,
		[173] = 0x28,
		[174] = 0x25,
		[175] = 0x27,
		[191] = 0x0D,
		[200] = 0x1B,
		[237] = 0x01,
		[10] = 0x21,
		[11] = 0x22,
		[166] = 0x72,
		[167] = 0x75,
		[168] = 0x76,
		[56] = 0x78,
		[57] = 0x79,
		[344] = 0x7A,
	}
	function Input:poll()
		sampledKeys={}
		self.edge = {}
		if U.v4 and U.v4.FocusGuard then U.v4.FocusGuard:update() end
		if U.windowFocused == false then
			self.down = {}
			self.edge = {}
			self.previous = {}
			return
		end
		if self.native then
			-- Query once per frame: repeated OS queries can consume transition bits.
			local seen={}
			for _, vk in pairs(controlKeys) do
				if not seen[vk] then
				seen[vk]=true
				local isDown, wasPressed = S.GetAsyncKeyState(vk)
				isDown = isDown == true
				self.down[vk] = isDown
				self.edge[vk] = (isDown and not self.previous[vk])
					or (wasPressed == true and not self.previous[vk])
				self.previous[vk] = isDown
				end
			end
		end
	end
	function Input:pressed(control)
		return self.edge[controlKeys[control]]==true
	end
	function Input:held(control)
		return self.down[controlKeys[control]]==true
	end
	function Input:setOverlay(state)
		local hostOpen=H.isGuiOpen()
		local nuiFocused=type(IsNuiFocused)=='function' and IsNuiFocused() or false
		if self.overlayState==state and self.lastHostOpen==hostOpen and self.lastNuiFocused==nuiFocused then return end
		-- The host transition matters even when the desired state stays false.
		-- Otherwise closing Ham while our menu is closed can leave an old cursor.
		B.EnableOverlay(state)
		self.overlayState=state
		self.lastHostOpen=hostOpen
		self.lastNuiFocused=nuiFocused
	end
	function Input:release()
		-- Cleanup is unconditional and attempts each operation independently.
		pcall(H.toggleInputBlock,false)
		pcall(H.toggleMouse,false)
		self.overlayState=false
		self.lastHostOpen=nil
		self.lastNuiFocused=nil
		U.drag=nil
		U.slider=nil
		U.nativeSlider=nil
		U.popup=nil
		U.binding=nil
	end
	function Input:cursor()
		local x,y=H.getMousePos()
		assert(type(x)=='number' and type(y)=='number','Ham.getMousePos must return x,y')
		self.x=x;self.y=y
		return x,y
	end
	U.input = Input

	local Services = {
		logs = {},
		actionQueue = {},
		pendingModels = {},
		ownedEntities = {},
		savedPosition = nil,
		profiles = {},
		lastError = nil,
		logScroll = 0,
		status = 'Ready',
	}
	U.services = Services
	function Services:log(message, level)
		table.insert(self.logs, 1, {
			message = tostring(message),
			level = level or 'info',
			time = now or (U.clock or 0),
		})
		if #self.logs > 120 then table.remove(self.logs) end
	end
	local originalNotify = notify
	notify = function(message)
		Services:log(message)
		originalNotify(message)
	end
	local function invoke(name, ...)
		local fn = _G[name]
		if type(fn) ~= 'function' then
			error('Native unavailable: ' .. name, 2)
		end
		return fn(...)
	end
	local function ped()
		local handle = invoke('PlayerPedId')
		assert(handle and handle ~= 0, 'Player ped unavailable')
		return handle
	end
	local function currentVehicle()
		local vehicle = invoke('GetVehiclePedIsIn', ped(), false)
		assert(vehicle and vehicle ~= 0, 'Enter a vehicle first')
		return vehicle
	end
	function Services:queue(label, callback)
		self.actionQueue[#self.actionQueue + 1] = {
			label = label,
			callback = callback,
		}
	end
	function Services:runQueue()
		local task = table.remove(self.actionQueue, 1)
		if not task then return end
		local ok, result = xpcall(task.callback, debug.traceback)
		if ok then
			notify(type(result) == 'string' and result or (task.label .. ' completed'))
		else
			self.lastError = tostring(result)
			notify(task.label .. ': ' .. tostring(result):match('^[^\n]+'))
		end
	end
	function Services:loadModel(name, callback)
		local hash = invoke('GetHashKey', name)
		assert(invoke('IsModelInCdimage', hash), 'Unknown model: ' .. name)
		assert(#self.pendingModels < 3, 'Wait for pending model requests')
		invoke('RequestModel', hash)
		self.pendingModels[#self.pendingModels + 1] = {
			hash = hash,
			name = name,
			callback = callback,
			deadline = now + 8000,
		}
		self.status = 'Loading ' .. name
	end
	function Services:updateModels()
		for index = #self.pendingModels, 1, -1 do
			local item = self.pendingModels[index]
			local loaded = invoke('HasModelLoaded', item.hash)
			if loaded or now > item.deadline then
				table.remove(self.pendingModels, index)
				if loaded then
					local ok, err = xpcall(function()
						item.callback(item.hash)
					end, debug.traceback)
					if not ok then notify('Spawn failed: ' .. tostring(err):match('^[^\n]+')) end
				else
					notify('Model request timed out: ' .. item.name)
				end
				invoke('SetModelAsNoLongerNeeded', item.hash)
				self.status = #self.pendingModels > 0 and 'Loading models' or 'Ready'
			end
		end
	end
	local function copyTable(value)
		if type(value) ~= 'table' then return value end
		local result = {}
		for key, item in pairs(value) do result[key] = copyTable(item) end
		return result
	end
	function Services:saveProfile(slot)
		local profile={version=4,values=copyTable(U.values),settings=copyTable(U.settings),binds=copyTable(U.binds)}
		self.profiles[slot]=profile
		return 'Profile '..slot..' saved for this run; export to keep it'
	end
	local function validateProfile(profile)
		assert(type(profile) == 'table' and profile.version == 4, 'Unsupported profile')
		assert(type(profile.values) == 'table', 'Invalid profile values')
		for tab = 1, 4 do
			assert(type(profile.values[tab]) == 'table', 'Missing profile tab')
			for key, default in pairs(defaults()) do
				local value = profile.values[tab][key]
				assert(type(value) == type(default), 'Invalid field: ' .. key)
				if type(value) == 'number' then
					assert(value == value and value >= 0 and value <= 1000, 'Value out of range')
				end
			end
			local v=profile.values[tab]
			assert(v.ignore>=1 and v.ignore<=3 and v.ignore%1==0, 'Invalid Ignore option')
			assert(v.pause>=1 and v.pause<=3 and v.pause%1==0, 'Invalid Pause option')
			assert(v.preset>=1 and v.preset<=3 and v.preset%1==0, 'Invalid preset')
			assert(v.boneChoice>=1 and v.boneChoice<=3 and v.boneChoice%1==0,'Invalid bone choice')
			assert(v.radius>=1 and v.radius<=180 and v.speed>=0 and v.speed<=100,'Invalid aim range')
		end
		assert(type(profile.settings) == 'table', 'Invalid profile settings')
		for key,value in pairs(U.settings) do
			assert(type(profile.settings[key])==type(value), 'Invalid setting: '..key)
		end
		assert(profile.settings.scale >= 65 and profile.settings.scale <= 160, 'Invalid scale')
		assert(profile.settings.panelOpacity>=20 and profile.settings.panelOpacity<=99, 'Invalid opacity')
		assert(type(profile.binds) == 'table', 'Invalid shortcuts')
		for key,binding in pairs(profile.binds) do
			assert(type(key)=='string' and key:match('^[1-4]:[%w_]+$'), 'Invalid shortcut key')
			assert(type(binding)=='table' and type(binding[1])=='number', 'Invalid shortcut')
			assert(controlKeys[binding[1]] and binding[1]~=166, 'Reserved for menu')
			assert(type(binding[2])=='string' and #binding[2]<=6, 'Invalid shortcut label')
		end
	end
	function Services:loadProfile(slot)
		local profile=self.profiles[slot]
		validateProfile(profile)
		U.values=copyTable(profile.values)
		U.settings=copyTable(profile.settings)
		U.binds=copyTable(profile.binds)
		U.springs={}
		return 'Profile '..slot..' restored'
	end
	function Services:removeOwned()
		local count = 0
		for _, entity in ipairs(self.ownedEntities) do
			if invoke('DoesEntityExist', entity) then
				invoke('SetEntityAsMissionEntity', entity, true, true)
				invoke('DeleteEntity', entity)
				count = count + 1
			end
		end
		self.ownedEntities = {}
		return tostring(count) .. ' local entities removed'
	end

	U.visual = {
		crosshair = false,
		fps = false,
		coordinates = false,
		rainbow = false,
		radius = 4,
		thickness = 1,
		color = 1,
	}
	U.vehicle = {
		model = 1,
		warp = true,
	}
	U.profileSlot = 1
	U.showDiagnostics = false
	local actionHandlers = {}
	function U.registerAction(id, callback)
		assert(type(id) == 'string' and type(callback) == 'function')
		actionHandlers[id] = callback
	end
	function U.runAction(id)
		local callback = actionHandlers[id]
		if not callback then
			notify('No action registered: ' .. tostring(id))
			return
		end
		Services:queue(id, callback)
	end
	local vehicleModels = {'adder', 'sultan', 'bati', 'zentorno', 'buffalo', 'blista'}
	U.registerAction('Restore health', function()
		local player = ped()
		local maxHealth = invoke('GetEntityMaxHealth', player)
		invoke('SetEntityHealth', player, maxHealth)
	end)
	U.registerAction('Full armour', function()
		invoke('SetPedArmour', ped(), 100)
	end)
	U.registerAction('Clear blood', function()
		invoke('ClearPedBloodDamage', ped())
	end)
	U.registerAction('Stop animation', function()
		invoke('ClearPedTasks', ped())
	end)
	U.registerAction('Ragdoll', function()
		invoke('SetPedToRagdoll', ped(), 1200, 1200, 0, false, false, false)
	end)
	U.registerAction('Repair vehicle', function()
		local vehicle = currentVehicle()
		invoke('SetVehicleFixed', vehicle)
		invoke('SetVehicleDeformationFixed', vehicle)
	end)
	U.registerAction('Clean vehicle', function()
		invoke('SetVehicleDirtLevel', currentVehicle(), 0.0)
	end)
	U.registerAction('Toggle engine', function()
		local vehicle = currentVehicle()
		local running = invoke('GetIsVehicleEngineRunning', vehicle)
		invoke('SetVehicleEngineOn', vehicle, not running, true, false)
	end)
	U.registerAction('Spawn local vehicle', function()
		local name = vehicleModels[U.vehicle.model]
		Services:loadModel(name, function(hash)
			local player = ped()
			local position = invoke('GetOffsetFromEntityInWorldCoords', player, 0.0, 4.0, 0.0)
			local heading = invoke('GetEntityHeading', player)
			local create = _G.CreateVehicle
			assert(type(create) == 'function', 'Vehicle creation API missing')
			local vehicle = create(hash, position.x, position.y, position.z, heading, false, false, false)
			assert(vehicle and vehicle ~= 0, 'Vehicle creation failed')
			Services.ownedEntities[#Services.ownedEntities + 1] = vehicle
			invoke('SetVehicleOnGroundProperly', vehicle)
			if U.vehicle.warp then invoke('SetPedIntoVehicle', player, vehicle, -1) end
			notify('Local vehicle created: ' .. name)
		end)
		return 'Requested ' .. name
	end)
	U.registerAction('Spawn local ped', function()
		Services:loadModel('s_m_m_armoured_01', function(hash)
			local player = ped()
			local position = invoke('GetOffsetFromEntityInWorldCoords', player, 0.0, 3.0, 0.0)
			local heading = invoke('GetEntityHeading', player)
			local create = _G.CreatePed
			assert(type(create) == 'function', 'Ped creation API missing')
			local entity = create(26, hash, position.x, position.y, position.z, heading, false, false)
			assert(entity and entity ~= 0, 'Ped creation failed')
			Services.ownedEntities[#Services.ownedEntities + 1] = entity
			notify('Local ped created')
		end)
	end)
	U.registerAction('Remove local entities', function()
		return Services:removeOwned()
	end)
	U.registerAction('Save position', function()
		local player = ped()
		local p = invoke('GetEntityCoords', player)
		Services.savedPosition = {
			x = p.x,
			y = p.y,
			z = p.z,
			heading = invoke('GetEntityHeading', player),
		}
	end)
	U.registerAction('Return to position', function()
		local p = Services.savedPosition
		assert(p, 'Save a position first')
		local player = ped()
		invoke('SetEntityCoordsNoOffset', player, p.x, p.y, p.z, false, false, false)
		invoke('SetEntityHeading', player, p.heading)
	end)
	U.registerAction('Copy coordinates', function()
		local p = invoke('GetEntityCoords', ped())
		assert(S.CopyToClipboard, 'Clipboard API unavailable')
		S.CopyToClipboard(('vector3(%.3f, %.3f, %.3f)'):format(p.x, p.y, p.z))
	end)
	U.registerAction('Save profile', function()
		return Services:saveProfile(U.profileSlot)
	end)
	U.registerAction('Load profile', function()
		return Services:loadProfile(U.profileSlot)
	end)
	U.registerAction('Reset settings', function()
		for i = 1, 4 do U.values[i] = defaults() end
		U.settings.panelOpacity = 86
		U.settings.scale = 100
		U.settings.motion = true
		U.settings.blur = true
		U.settings.glow = true
		for key,value in pairs(U.player) do if type(value)=='boolean' then U.player[key]=false end end
		U.camera.enabled=false
		U.springs = {}
	end)
	U.registerAction('Clear log', function()
		Services.logs = {}
	end)
	U.registerAction('Copy log', function()
		assert(S.CopyToClipboard, 'Clipboard API unavailable')
		local lines = {}
		for _, item in ipairs(Services.logs) do
			lines[#lines + 1] = item.message
		end
		S.CopyToClipboard(table.concat(lines, '\n'))
	end)

	local function drawWorldOverlay()
		local v = U.values[U.tab]
		local c = ({colors.blue, colors.white, {.35,1,.75}})[U.visual.color]
		if U.visual.rainbow then
			local t=now/1200
			c={.55+.45*math.sin(t),.55+.45*math.sin(t+2.09),.55+.45*math.sin(t+4.18)}
		end
		if U.v4 and U.v4.drawWorld then
			U.v4.drawWorld()
			return
		end
		if v.fov then
			local radius = math.max(5,v.radius*5)
			S.DrawCircle(sw/2,sh/2,radius,false,c[1],c[2],c[3],.85,1.4,96)
		end
		if v.marker or U.visual.crosshair then
			local size = U.visual.radius
			local thick = U.visual.thickness
			S.DrawLine(sw/2-size-3,sh/2,sw/2-3,sh/2,c[1],c[2],c[3],1,thick)
			S.DrawLine(sw/2+3,sh/2,sw/2+size+3,sh/2,c[1],c[2],c[3],1,thick)
			S.DrawLine(sw/2,sh/2-size-3,sw/2,sh/2-3,c[1],c[2],c[3],1,thick)
			S.DrawLine(sw/2,sh/2+3,sw/2,sh/2+size+3,c[1],c[2],c[3],1,thick)
		end
		if U.visual.fps then
			S.DrawText(24,24,('K0 / %d FPS'):format(math.floor(1/math.max(.001,dt))),15,1,1,1,.9)
		end
		if U.visual.coordinates and type(PlayerPedId)=='function' and type(GetEntityCoords)=='function' then
			local p=GetEntityCoords(PlayerPedId())
			S.DrawText(24,48,('X %.2f  Y %.2f  Z %.2f'):format(p.x,p.y,p.z),14,1,1,1,.9)
		end
	end
	U.services:log('Crystal / Ham initialized')
	U.services:log('Ham input ready')

	-- Feature controller. Only named methods from the supplied Ham reference are used.
	local Features={last={},owned={},errors={}}
	U.features=Features
	U.player={god=false,noclip=false,invisible=false,spin=false,noclipSpeed=25,spinSpeed=10}
	U.camera={enabled=false,speed=20}
	local function hamCall(name,...)
		local callback=H[name]
		assert(type(callback)=='function','Ham function unavailable: '..name)
		return callback(...)
	end
	function Features:apply(name,value)
		if self.last[name]==value then return end
		if value==false and self.last[name]==nil then return end
		local ok,err=pcall(hamCall,name,value)
		if not ok then
			local message=name..': '..tostring(err)
			if self.errors[name]~=message then notify(message);self.errors[name]=message end
			return false
		end
		self.last[name]=value
		self.owned[name]=true
		self.errors[name]=nil
		return true
	end
	function Features:update()
		local noclip=U.player.noclip
		if Bypass and Bypass.shouldOwnNoClip and Bypass:shouldOwnNoClip() then noclip=false end
		self:apply('godMode',U.player.god)
		self:apply('noClip',noclip)
		self:apply('setNoClipSpeed',U.player.noclipSpeed/10)
		self:apply('invisible',U.player.invisible)
		self:apply('spinBot',U.player.spin)
		self:apply('setSpinbotSpeed',U.player.spinSpeed)
		self:apply('freeCam',U.camera.enabled and not U.inputSuppressed)
		self:apply('setFreecamSpeed',U.camera.speed/10)
		local v=U.values[1]
		local activation=({0x02,0x01,0x12})[v.ignore]
		self:apply('setAimbotFov',v.radius)
		self:apply('setAimbotSmoothing',v.speed/10)
		self:apply('setAimbotBone',v.boneChoice-1)
		self:apply('setAimbotKey',activation)
		self:apply('setAimbotVisibleOnly',v.visible)
		self:apply('setAimbotIgnoreVehicles',not v.occupants)
		local enabled=v.enabled and not U.friendPause and not U.inputSuppressed and (v.pause==2 or not U.open)
		if self:apply('aimBot',enabled)==false then v.enabled=false end
	end
	function Features:cleanup()
		for _,name in ipairs({'aimBot','godMode','noClip','invisible','spinBot','freeCam'}) do
			if self.owned[name] and self.last[name]==true then
				pcall(hamCall,name,false)
				self.last[name]=false
			end
		end
	end
	local requirements={
		['Restore health']={'PlayerPedId','GetEntityMaxHealth','SetEntityHealth'},
		['Full armour']={'PlayerPedId','SetPedArmour'},
		['Clear blood']={'PlayerPedId','ClearPedBloodDamage'},
		['Stop animation']={'PlayerPedId','ClearPedTasks'},
		['Ragdoll']={'PlayerPedId','SetPedToRagdoll'},
		['Repair vehicle']={'PlayerPedId','GetVehiclePedIsIn','SetVehicleFixed','SetVehicleDeformationFixed'},
		['Clean vehicle']={'PlayerPedId','GetVehiclePedIsIn','SetVehicleDirtLevel'},
		['Toggle engine']={'PlayerPedId','GetVehiclePedIsIn','GetIsVehicleEngineRunning','SetVehicleEngineOn'},
		['Spawn local vehicle']={'PlayerPedId','GetHashKey','IsModelInCdimage','RequestModel','HasModelLoaded','SetModelAsNoLongerNeeded','GetOffsetFromEntityInWorldCoords','GetEntityHeading','CreateVehicle','SetVehicleOnGroundProperly','SetPedIntoVehicle'},
		['Spawn local ped']={'PlayerPedId','GetHashKey','IsModelInCdimage','RequestModel','HasModelLoaded','SetModelAsNoLongerNeeded','GetOffsetFromEntityInWorldCoords','GetEntityHeading','CreatePed'},
		['Save position']={'PlayerPedId','GetEntityCoords','GetEntityHeading'},
		['Copy coordinates']={'PlayerPedId','GetEntityCoords'},
		['Remove local entities']={'DoesEntityExist','SetEntityAsMissionEntity','DeleteEntity'},
	}
	local originalRunAction=U.runAction
	function U.runAction(id)
		for _,name in ipairs(requirements[id] or {}) do
			if type(rawget(_G,name))~='function' then
				notify('Unavailable here; requires '..name)
				return false
			end
		end
		return originalRunAction(id)
	end
	-- Ham can set a position directly, including in isolated mode.
	U.registerAction('Return to position',function()
		local p=Services.savedPosition
		assert(p,'Save or paste a position first')
		local ped=type(PlayerPedId)=='function' and PlayerPedId() or 0
		if Bypass and ped~=0 and Bypass.cloakTeleport and Bypass:cloakTeleport(ped,p.x,p.y,p.z,p.heading) then
			return Bypass.teleportMode==2 and 'Desplazamiento fantasma iniciado' or 'Posicion restaurada'
		end
		hamCall('setPosition',p.x,p.y,p.z)
	end)
	U.registerAction('Paste position',function()
		local raw=hamCall('getClipboard')
		assert(type(raw)=='string' and #raw<1024,'Clipboard position is missing or too long')
		local values={}
		raw=raw:gsub('vector3','')
		for number in raw:gmatch('[-+]?%d*%.?%d+[eE]?[-+]?%d*') do
			local value=tonumber(number)
			if value then values[#values+1]=value end
		end
		assert(#values==3,'Paste three numbers: x, y, z')
		for _,value in ipairs(values) do assert(value==value and math.abs(value)<100000,'Coordinate out of range') end
		Services.savedPosition={x=values[1],y=values[2],z=values[3],heading=0}
		return 'Position pasted; use Return to position to move'
	end)
	-- Profiles use a small, whitelisted data format. Clipboard import never evaluates Lua.
	local function exportProfile()
		local lines={'K0HAM/1'}
		for i=1,4 do
			local keys={}
			for key in pairs(defaults()) do keys[#keys+1]=key end
			table.sort(keys)
			for _,key in ipairs(keys) do
				lines[#lines+1]='v'..i..'.'..key..'='..tostring(U.values[i][key])
			end
		end
		local keys={}
		for key in pairs(U.settings) do keys[#keys+1]=key end
		table.sort(keys)
		for _,key in ipairs(keys) do lines[#lines+1]='s.'..key..'='..tostring(U.settings[key]) end
		return table.concat(lines,'\n')
	end
	U.registerAction('Export profile',function()
		hamCall('copyToClipboard',exportProfile())
		return 'Profile copied; paste it somewhere to keep it'
	end)
	local function applyProfileText(raw)
		assert(type(raw)=='string' and #raw<20000,'Invalid profile size')
		assert(raw:match('^K0HAM/1[\r\n]'),'Not a K0 Ham profile')
		local candidate={version=4,values={},settings=copyTable(U.settings),binds={},esp=copyTable(U.espConfig),spectators=copyTable(U.spectators),
			native=U.native and copyTable(U.native.state) or {},tuning=U.native and copyTable(U.native.tuning) or {}}
		for i=1,4 do candidate.values[i]=defaults() end
		local seen={}
		for line in raw:gmatch('[^\r\n]+') do
			if line~='K0HAM/1' then
				local group,key,value=line:match('^([vselnt]%d*)%.([%w_]+)=([%w%.%-]+)$')
				assert(group and not seen[group..'.'..key],'Invalid or repeated profile field')
				seen[group..'.'..key]=true
				local destination
				if group=='s' then destination=candidate.settings
				elseif group=='e' then destination=candidate.esp
				elseif group=='l' then destination=candidate.spectators
				elseif group=='n' then destination=candidate.native
				elseif group=='t' then destination=candidate.tuning
				else
					local index=tonumber(group:sub(2))
					assert(index and index>=1 and index<=4,'Invalid profile tab')
					destination=candidate.values[index]
				end
				local default=destination[key]
				assert(default~=nil,'Unknown profile field')
				if type(default)=='boolean' then
					assert(value=='true' or value=='false','Expected a boolean')
					destination[key]=value=='true'
				else
					destination[key]=assert(tonumber(value),'Expected a number')
				end
			end
		end
		validateProfile(candidate)
		for i=1,4 do
			local v=candidate.values[i]
			assert(v.boneChoice>=1 and v.boneChoice<=3 and v.boneChoice%1==0,'Invalid bone choice')
			assert(v.radius>=1 and v.radius<=180 and v.speed>=0 and v.speed<=100,'Invalid aim range')
			assert(v.pause>=1 and v.pause<=2,'Invalid pause option')
		end
		U.esp:validateConfig(candidate.esp,candidate.spectators)
		if U.native then U.native:validate(candidate.native,candidate.tuning) end
		U.values=candidate.values
		U.settings=candidate.settings
		U.espConfig=candidate.esp
		U.spectators=candidate.spectators
		U.esp.nextScan=0
		if U.native then U.native:load(candidate.native,candidate.tuning) end
		U.springs={}
		return 'Profile imported'
	end
	U.registerAction('Import profile',function() return applyProfileText(hamCall('getClipboard')) end)
	U.registerAction('Copy server name',function()
		hamCall('copyToClipboard',hamCall('getServerHostname'))
	end)
	function U.exportProfile() return exportProfile() end
	function U.importProfile() U.runAction('Import profile') end
	local previousSaveProfile=Services.saveProfile
	function Services:saveProfile(slot)
		local message=previousSaveProfile(self,slot)
		self.profiles[slot].player=copyTable(U.player)
		self.profiles[slot].camera=copyTable(U.camera)
		return message
	end
	local previousLoadProfile=Services.loadProfile
	function Services:loadProfile(slot)
		local message=previousLoadProfile(self,slot)
		local p=self.profiles[slot]
		if p.player then U.player=copyTable(p.player) end
		if p.camera then U.camera=copyTable(p.camera) end
		return message
	end
	-- Player visuals adapted from the supplied cache/projection/box algorithm.
	-- Only Ham draws pixels; game natives below are read-only data sources.
	local ESP={
		targets={},
		staff={},
		smooth={},
		nextScan=0,
		missing=nil,
		scanError=nil,
		lastDiagnostic=nil,
		scanCount=0,
		available=false,
	}
	U.esp=ESP
	U.espConfig={
		enabled=true,showBox=true,boxStyle=1,showFill=true,
		showName=true,showDist=true,showId=false,showSeat=true,
		showVoice=true,showHp=true,showArmor=true,showHead=false,showSnap=false,
		colorIdx=1,rainbow=false,maxDist=250,boxScale=100,cornerLen=28,
		thickness=13,textScale=100,
	}
	U.spectators={enabled=true,page=1,dock=1,range=500}
	U.visualTab=1
	local espPalette={
		{name='Azure',r=55,g=175,b=255},
		{name='Gold',r=255,g=220,b=45},
		{name='Cyan',r=0,g=240,b=255},
		{name='Emerald',r=40,g=245,b=130},
		{name='Crimson',r=255,g=55,b=75},
		{name='Purple',r=195,g=85,b=255},
		{name='White',r=255,g=255,b=255},
	}
	local seatLabels={[-1]='COND',[0]='COPI',[1]='TRAS-I',[2]='TRAS-D'}
	local scanRequired={'GetActivePlayers','PlayerId','PlayerPedId','GetPlayerPed','DoesEntityExist','GetEntityCoords'}
	local function optionalNative(name,default,...)
		local fn=rawget(_G,name)
		if type(fn)~='function' then return default end
		local ok,value=pcall(fn,...)
		if ok and value~=nil then return value end
		return default
	end
	local function cleanLabel(value)
		if type(value)~='string' then return '' end
		return value:gsub('[%z\1-\31\127]',''):gsub('~.-~',''):gsub('%^%d','')
	end
	local function shortLabel(value,length)
		if #value<=length then return value end
		local stop=length
		while stop>0 do
			local byte=value:byte(stop+1)
			if not byte or byte<128 or byte>=192 then break end
			stop=stop-1
		end
		return value:sub(1,stop)..'...'
	end
	local function xyz(value)
		if not value then return nil end
		local x,y,z=tonumber(value.x),tonumber(value.y),tonumber(value.z)
		if not x or not y or not z or x~=x or y~=y or z~=z then return nil end
		if math.abs(x)>1e7 or math.abs(y)>1e7 or math.abs(z)>1e7 then return nil end
		return {x=x,y=y,z=z}
	end
	local function position(entity)
		return xyz(optionalNative('GetEntityCoords',nil,entity))
	end
	local function distanceSquared(a,b)
		local dx,dy,dz=a.x-b.x,a.y-b.y,a.z-b.z
		return dx*dx+dy*dy+dz*dz
	end
	local function stateName(entity)
		local accessor=rawget(_G,'Entity')
		if type(accessor)~='function' then return '' end
		local ok,name=pcall(function() return accessor(entity).state.name end)
		return ok and cleanLabel(name) or ''
	end
	local staffMatchPatterns={'staff','yami_gunner','yami_guner','erick_sierra','erik_sierra','eric_sierra'}
	local function isStaffName(value)
		if type(value)~='string' or value=='' then return false end
		local low=value:lower()
		local norm=low:gsub('%s+','_')
		for _,pat in ipairs(staffMatchPatterns) do
			if low:find(pat,1,true) or norm:find(pat,1,true) then return true end
		end
		return false
	end
	local function seatFor(entity)
		if not optionalNative('IsPedInAnyVehicle',false,entity,false) then return nil end
		local vehicle=optionalNative('GetVehiclePedIsIn',0,entity,false)
		if vehicle==0 then return nil end
		local passengers=bound(optionalNative('GetVehicleMaxNumberOfPassengers',0,vehicle),0,16)
		for seat=-1,passengers-1 do
			if optionalNative('GetPedInVehicleSeat',0,vehicle,seat)==entity then return seat end
		end
		return nil
	end
	function ESP:checkCapabilities()
		for _,name in ipairs(scanRequired) do
			if type(rawget(_G,name))~='function' then
				self.available=false
				self.missing=name
				return false
			end
		end
		self.available=true
		self.missing=nil
		return true
	end
	function ESP:scan()
		self.scanCount=self.scanCount+1
		if not self:checkCapabilities() then
			self.targets={};self.staff={};self.smooth={}
			return
		end
		local cfg=U.espConfig
		local me=PlayerId()
		local origin=position(PlayerPedId())
		if not origin then self.targets={};self.staff={};self.smooth={};return end
		if not cfg.enabled and not U.spectators.enabled then
			self.targets={};self.staff={};self.smooth={};return
		end
		local nextTargets,nextStaff,active={},{},{}
		local players=GetActivePlayers()
		if type(players)~='table' then error('GetActivePlayers must return a table') end
		for _,pid in ipairs(players) do
			if pid~=me then
				local entity=optionalNative('GetPlayerPed',0,pid)
				local exists=entity~=0 and optionalNative('DoesEntityExist',false,entity)
				local coords=exists and position(entity) or nil
				if coords then
					local dist2=distanceSquared(origin,coords)
					local inESP=cfg.enabled and dist2<=cfg.maxDist*cfg.maxDist
					local inStaff=U.spectators.enabled and dist2<=500*500
					if inESP or inStaff then
						local character=stateName(entity)
						local account=cleanLabel(optionalNative('GetPlayerName','',pid))
						local name=character~='' and character or account
						if name=='' then name='Player '..tostring(pid) end
						local sid=optionalNative('GetPlayerServerId',nil,pid)
						local dist=math.sqrt(dist2)
						local charStaff=isStaffName(character)
						if inStaff and (charStaff or isStaffName(account)) then
							nextStaff[#nextStaff+1]={pid=pid,ped=entity,name=name,account=account,
								distance=dist,serverId=sid,matchedName=charStaff and character or account}
						end
						local dead=optionalNative('IsPedDeadOrDying',false,entity,true)
						if inESP and not dead then
							local health=tonumber(optionalNative('GetEntityHealth',200,entity)) or 0
							local maximum=tonumber(optionalNative('GetEntityMaxHealth',200,entity)) or 200
							local base=maximum>100 and 100 or 0
							local hp=bound((health-base)/math.max(1,maximum-base),0,1)
							local armor=bound((tonumber(optionalNative('GetPedArmour',0,entity)) or 0)/100,0,1)
							local seat=cfg.showSeat and seatFor(entity) or nil
							local parts={}
							if cfg.showId and sid then parts[#parts+1]='#'..tostring(sid) end
							if cfg.showName then parts[#parts+1]=shortLabel(name:gsub('_',' '),42) end
							if cfg.showDist then parts[#parts+1]=('[%.0fm]'):format(dist) end
							if seat~=nil then parts[#parts+1]='('..(seatLabels[seat] or ('A'..seat))..')' end
							nextTargets[#nextTargets+1]={pid=pid,ped=entity,position=coords,distance=dist,
								hpPct=hp,armorPct=armor,seat=seat,label=table.concat(parts,' '),
								talking=cfg.showVoice and optionalNative('NetworkIsPlayerTalking',false,pid) or false}
							active[pid]=true
						end
					end
				end
			end
		end
		table.sort(nextTargets,function(a,b) return a.distance>b.distance end)
		table.sort(nextStaff,function(a,b)
			if a.distance==b.distance then return (a.matchedName..a.pid)<(b.matchedName..b.pid) end
			return a.distance<b.distance
		end)
		for pid in pairs(self.smooth) do if not active[pid] then self.smooth[pid]=nil end end
		self.targets=nextTargets
		self.staff=nextStaff
		self.scanError=nil
	end
	function ESP:update()
		if now<self.nextScan then return end
		self.nextScan=now+250
		local ok,err=pcall(function() self:scan() end)
		if not ok then
			self.scanError=tostring(err)
			self.targets={};self.staff={};self.smooth={}
			if self.lastDiagnostic~=self.scanError then
				Services:log('Visual scan: '..self.scanError,'error')
				self.lastDiagnostic=self.scanError
			end
		end
	end
	local function espColor()
		local cfg=U.espConfig
		if not cfg.rainbow then return espPalette[cfg.colorIdx] or espPalette[1] end
		local t=now/1000
		return {r=math.floor(127.5+127.5*math.sin(t*1.3)),
			g=math.floor(127.5+127.5*math.sin(t*1.3+2.094)),
			b=math.floor(127.5+127.5*math.sin(t*1.3+4.188))}
	end
	local function espText(x,y,value,size,c,centered)
		local width=B.textWidth(value,size,'body')
		if centered then x=x-width/2 end
		-- Both outline and text stay in the Ham overlay, never in native GTA text.
		B.DrawText(x+1,y+1,value,size,0,0,0,.85)
		B.DrawText(x,y,value,size,c.r/255,c.g/255,c.b/255,1)
	end
	local function drawEspBox(cx,cy,w,h,size,c,target)
		local cfg=U.espConfig
		local x,y=cx-w/2,cy-h/2
		local r,g,b=c.r/255,c.g/255,c.b/255
		local thick=math.max(1,cfg.thickness/10*size)
		if cfg.showFill then B.DrawRectFilled(x,y,w,h,.047,.063,.094,.35,0) end
		if cfg.showBox then
			if cfg.boxStyle==3 then
				B.DrawRect(x,y,w,h,r,g,b,1,thick,0)
			elseif cfg.boxStyle==2 then
				local lx,ly=w*cfg.cornerLen/100,h*cfg.cornerLen/100
				for _,side in ipairs({-1,1}) do
					local xx=cx+side*w/2
					B.DrawLine(xx,y,xx-side*lx,y,r,g,b,1,thick)
					B.DrawLine(xx,y,xx,y+ly,r,g,b,1,thick)
					B.DrawLine(xx,y+h,xx-side*lx,y+h,r,g,b,1,thick)
					B.DrawLine(xx,y+h,xx,y+h-ly,r,g,b,1,thick)
				end
			else
				local lx,ly=w*cfg.cornerLen/100,h*cfg.cornerLen/100
				local radius=math.min(5*size,lx*.45,ly*.45)
				for _,sx in ipairs({-1,1}) do
					for _,sy in ipairs({-1,1}) do
						local xx,yy=cx+sx*w/2,cy+sy*h/2
						B.DrawLine(xx-sx*radius,yy,xx-sx*lx,yy,r,g,b,1,thick)
						B.DrawLine(xx,yy-sy*radius,xx,yy-sy*ly,r,g,b,1,thick)
						local centerX,centerY=xx-sx*radius,yy-sy*radius
						for step=0,4 do
							local a=step/5*math.pi/2;local aa=(step+1)/5*math.pi/2
							B.DrawLine(centerX+sx*radius*math.cos(a),centerY+sy*radius*math.sin(a),
								centerX+sx*radius*math.cos(aa),centerY+sy*radius*math.sin(aa),r,g,b,1,thick)
						end
					end
				end
			end
		end
		local barW=math.max(2,2.2*size)
		if cfg.showHp then
			B.DrawRectFilled(x-6*size,y,barW,h,0,0,0,.65,1)
			local fill=h*target.hpPct
			B.DrawRectFilled(x-6*size,y+h-fill,barW,fill,1-target.hpPct,target.hpPct,.235,1,1)
		end
		if cfg.showArmor then
			B.DrawRectFilled(x+w+4*size,y,barW,h,0,0,0,.65,1)
			local fill=h*target.armorPct
			B.DrawRectFilled(x+w+4*size,y+h-fill,barW,fill,.216,.706,1,1,1)
		end
		if cfg.showHead then B.DrawCircle(cx,y+h*.12,2.4*size,true,r,g,b,1,1,16) end
		if cfg.showSnap then B.DrawLine(sw/2,sh-5,cx,y+h,r,g,b,.72,thick) end
	end
	function ESP:project(x,y,z)
		local ok,onScreen,px,py=pcall(H.worldToScreen,x,y,z)
		if not ok then
			local message=tostring(onScreen)
			if self.lastProjectionError~=message then
				Services:log('Projection skipped: '..message,'error')
				self.lastProjectionError=message
			end
			return false
		end
		if not onScreen or type(px)~='number' or type(py)~='number' then return false end
		if px~=px or py~=py or math.abs(px)>1e7 or math.abs(py)>1e7 then return false end
		return true,px,py
	end
	function ESP:drawPlayers()
		if not U.espConfig.enabled or not self.available then return end
		local cfg=U.espConfig
		local base=espColor()
		local follow=1-math.exp(-dt*103)
		local labels={}
		for _,target in ipairs(self.targets) do
			local entity=target.ped
			local skipEnemy=(U.v4 and U.v4.Enemies and U.v4.Enemies.shouldSkipBaseEsp and U.v4.Enemies:shouldSkipBaseEsp(target)) or false
			if not skipEnemy and optionalNative('DoesEntityExist',false,entity) then
				local coords=position(entity)
				if coords then
					local p=self.smooth[target.pid]
					if not p or distanceSquared(p,coords)>2500 then
						p={x=coords.x,y=coords.y,z=coords.z};self.smooth[target.pid]=p
					else
						p.x=p.x+(coords.x-p.x)*follow
						p.y=p.y+(coords.y-p.y)*follow
						p.z=p.z+(coords.z-p.z)*follow
					end
					local ok,cx,cy=self:project(p.x,p.y,p.z)
					if ok and type(cx)=='number' and type(cy)=='number' and cx==cx and cy==cy and math.abs(cx)<1e7 and math.abs(cy)<1e7 then
						local topX,topY3,topZ=p.x,p.y,p.z+.96
						local botX,botY3,botZ=p.x,p.y,p.z-.98
						if type(GetPedBoneCoords)=='function' then
							local okH,hc=pcall(GetPedBoneCoords,entity,31086,0.0,0.0,0.0)
							if okH and hc and hc.z then topX,topY3,topZ=hc.x,hc.y,hc.z+.22 end
							local okFL,fl=pcall(GetPedBoneCoords,entity,14201,0.0,0.0,0.0)
							local okFR,fr=pcall(GetPedBoneCoords,entity,52301,0.0,0.0,0.0)
							if okFL and fl and fl.z and okFR and fr and fr.z then
								botX,botY3,botZ=(fl.x+fr.x)*.5,(fl.y+fr.y)*.5,math.min(fl.z,fr.z)-.08
							elseif okFL and fl and fl.z then botX,botY3,botZ=fl.x,fl.y,fl.z-.08
							elseif okFR and fr and fr.z then botX,botY3,botZ=fr.x,fr.y,fr.z-.08 end
						end
						local onTop,_,top=self:project(topX,topY3,topZ)
						local onBottom,_,bottom=self:project(botX,botY3,botZ)
						local fade=math.max(0,1-target.distance/math.max(1,cfg.maxDist))
						local size=.5+.5*fade^.6
						local rawH,boxCy
						if onTop and onBottom then
							local tY,bY=math.min(top,bottom),math.max(top,bottom)
							rawH=bY-tY; boxCy=(tY+bY)*.5
						elseif onTop then
							rawH=math.abs(cy-top)*2; boxCy=top+rawH*.5
						elseif onBottom then
							rawH=math.abs(bottom-cy)*2; boxCy=bottom-rawH*.5
						else
							local fov=tonumber(optionalNative('GetGameplayCamFov',50)) or 50
							local focal=(sh*.5)/math.max(.1,math.tan(math.rad(fov*.5)))
							rawH=(1.94*focal)/math.max(.5,target.distance); boxCy=cy
						end
						local height=bound(rawH*cfg.boxScale/100,10,sh*1.35)
						local width=height*.48
						local c=target.talking and {r=80,g=215,b=255} or base
						drawEspBox(cx,boxCy,width,height,size,c,target)
						if target.label~='' then
							local fontSize=(11+4*fade^.6)*cfg.textScale/100
							local labelY=cy+height/2+5
							if target.seat~=nil then labelY=labelY+math.max(0,target.seat+1)*(fontSize+2) end
							local labelWidth=B.textWidth(target.label,fontSize,'body')
							local labelX=bound(cx-labelWidth/2,4,math.max(4,sw-labelWidth-4))
							local labelHeight=fontSize*1.2
							for attempt=1,10 do
								local collision=false
								for _,rect in ipairs(labels) do
									if labelX<rect[1]+rect[3]+3 and labelX+labelWidth+3>rect[1]
										and labelY<rect[2]+rect[4]+3 and labelY+labelHeight+3>rect[2] then
										labelY=rect[2]+rect[4]+4
										collision=true
									end
								end
								if not collision then break end
							end
							if labelY<sh-labelHeight-3 then
								labels[#labels+1]={labelX,labelY,labelWidth,labelHeight}
								espText(labelX,labelY,target.label,fontSize,c,false)
							end
						end
					end
				end
			end
		end
	end
	function ESP:drawStaff()
		if not U.spectators.enabled then return end
		local scale=bound(math.min(sw/1280,sh/800),.75,1.4)
		local width=258*scale
		local rows=math.max(1,math.min(10,math.floor((sh-150)/(28*scale))))
		local pages=math.max(1,math.ceil(#self.staff/rows))
		U.spectators.page=bound(U.spectators.page,1,pages)
		local first=(U.spectators.page-1)*rows+1
		local last=math.min(#self.staff,first+rows-1)
		local shown=math.max(0,last-first+1)
		local height=(72+math.max(1,shown)*28+22)*scale
		local x=U.spectators.dock==2 and 22 or sw-width-22
		local y=U.spectators.dock==3 and sh-height-22 or 24
		Paint.cutRect(x+2,y+5,width,height,7*scale,{0,0,0},.18)
		Paint.cutRect(x,y,width,height,7*scale,{.018,.021,.027},.97)
		Paint.cutOutline(x,y,width,height,7*scale,{.19,.21,.25},.6)
		B.DrawRectFilled(x+14*scale,y+17*scale,3*scale,17*scale,.66,.26,1,1,1)
		B.DrawText(x+25*scale,y+17*scale,'Spectator List',14*scale,.93,.96,1,1,'bold')
		local count=self.available and not self.scanError and tostring(#self.staff) or '--'
		B.DrawText(x+width-35*scale,y+18*scale,count,13*scale,.83,.54,1,1,'bold')
		B.DrawText(x+15*scale,y+43*scale,'Staff nearby / 500 m',11*scale,.53,.6,.71,1)
		if not self.available then
			B.DrawText(x+15*scale,y+76*scale,'Resource context required',11*scale,.9,.62,.36,1)
		elseif self.scanError then
			B.DrawText(x+15*scale,y+76*scale,'Scan unavailable',11*scale,.95,.5,.5,1)
		elseif shown==0 then
			B.DrawText(x+15*scale,y+76*scale,'No matching names nearby',11*scale,.5,.57,.67,1)
		else
			for index=first,last do
				local item=self.staff[index]
				local yy=y+(70+(index-first)*28)*scale
				B.DrawCircle(x+18*scale,yy+7*scale,2.4*scale,true,.72,.36,1,1,1,12)
				local label=shortLabel(item.matchedName,23)
				B.PushClipRect(x+29*scale,yy,width-95*scale,22*scale)
				B.DrawText(x+29*scale,yy,label,12*scale,.88,.92,.99,1)
				B.PopClipRect()
				local distance=('%dm'):format(math.floor(item.distance+.5))
				local tw=B.textWidth(distance,11*scale,'body')
				B.DrawText(x+width-14*scale-tw,yy+1*scale,distance,11*scale,.76,.63,.94,1)
			end
		end
		B.DrawText(x+15*scale,y+height-19*scale,'Name match / not confirmed spectating',9*scale,.4,.46,.55,1)
		if pages>1 then
			B.DrawText(x+15*scale,y+height-36*scale,('Page %d/%d / change in Visuals'):format(U.spectators.page,pages),9*scale,.5,.6,.75,1)
		end
	end
	function ESP:draw()
		self:drawPlayers()
		self:drawStaff()
		if U.v4 and U.v4.drawEspExtras then pcall(U.v4.drawEspExtras, self) end
	end
	function ESP:clear()
		self.targets={};self.staff={};self.smooth={}
	end
	-- Persist the visual model through the existing profiles and safe clipboard format.
	local espDefaults=copyTable(U.espConfig)
	local spectatorDefaults=copyTable(U.spectators)
	function ESP:validateConfig(cfg,list)
		assert(type(cfg)=='table' and type(list)=='table','Missing visual configuration')
		for key,default in pairs(espDefaults) do
			assert(type(cfg[key])==type(default),'Invalid visual field: '..key)
		end
		local ranges={boxStyle={1,3},colorIdx={1,7},maxDist={50,500},boxScale={50,200},
			cornerLen={14,46},thickness={6,30},textScale={50,200}}
		for key,limits in pairs(ranges) do
			local value=cfg[key]
			assert(value==value and value>=limits[1] and value<=limits[2],'Visual field out of range: '..key)
		end
		assert(cfg.boxStyle%1==0 and cfg.colorIdx%1==0,'Invalid visual option')
		for key,default in pairs(spectatorDefaults) do
			assert(type(list[key])==type(default),'Invalid list field: '..key)
		end
		assert(list.range==500,'Spectator name matching range is fixed at 500 m')
		assert(list.dock>=1 and list.dock<=3 and list.dock%1==0,'Invalid list position')
		assert(list.page>=1 and list.page%1==0 and list.page<=100000,'Invalid list page')
	end
	local saveWithHamFeatures=Services.saveProfile
	function Services:saveProfile(slot)
		local message=saveWithHamFeatures(self,slot)
		self.profiles[slot].esp=copyTable(U.espConfig)
		self.profiles[slot].spectators=copyTable(U.spectators)
		return message
	end
	local loadWithHamFeatures=Services.loadProfile
	function Services:loadProfile(slot)
		local candidate=self.profiles[slot]
		if candidate and candidate.esp then
			ESP:validateConfig(candidate.esp,candidate.spectators)
		end
		local message=loadWithHamFeatures(self,slot)
		if candidate.esp then
			U.espConfig=copyTable(candidate.esp)
			U.spectators=copyTable(candidate.spectators)
		end
		ESP.nextScan=0
		return message
	end
	local originalExportProfile=exportProfile
	exportProfile=function()
		local lines={originalExportProfile()}
		for _,group in ipairs({{'e',U.espConfig},{'l',U.spectators}}) do
			local names={}
			for key in pairs(group[2]) do names[#names+1]=key end
			table.sort(names)
			for _,key in ipairs(names) do
				lines[#lines+1]=group[1]..'.'..key..'='..tostring(group[2][key])
			end
		end
		return table.concat(lines,'\n')
	end
	local originalReset=actionHandlers['Reset settings']
	U.registerAction('Reset settings',function()
		originalReset()
		U.espConfig=copyTable(espDefaults)
		U.spectators=copyTable(spectatorDefaults)
		ESP.nextScan=0
	end)

	-- Client native features. Each enabled feature validates its own dependencies.
	local Native={state={jump=false,stamina=false,ragdoll=false,regenHealth=false,regenArmor=false,
		belt=false,vehicleGod=false,engine=false,noFall=false,boost=false,autopilot=false,fly=false,skipEnter=false,
		instantEnter=false,instantExit=false,antiAim=false,bypassAntiAim=false,friendlyFire=false},
		tuning={boost=15,fly=30,instantSpeed=30,instantKey=0},errors={},owned={},nextRegen=0}
	U.native=Native
	Native.requirements={
		jump={'PlayerId','SetSuperJumpThisFrame'},stamina={'PlayerId','RestorePlayerStamina'},
		ragdoll={'PlayerPedId','CanPedRagdoll','SetPedCanRagdoll'},
		regenHealth={'PlayerPedId','GetEntityHealth','GetEntityMaxHealth','SetEntityHealth','IsEntityDead'},
		regenArmor={'PlayerPedId','GetPedArmour','SetPedArmour','IsEntityDead'},
		belt={'PlayerPedId','GetPedConfigFlag','SetPedConfigFlag','DisableControlAction'},
		vehicleGod={'PlayerPedId','GetVehiclePedIsIn','GetEntityCanBeDamaged','SetEntityCanBeDamaged','DoesEntityExist'},
		engine={'PlayerPedId','GetVehiclePedIsIn','GetIsVehicleEngineRunning','SetVehicleEngineOn','DoesEntityExist'},
		noFall={'PlayerPedId','IsPedFalling','GetEntityProofs','SetEntityProofs'},
		boost={'PlayerPedId','GetVehiclePedIsIn','GetPedInVehicleSeat','SetVehicleCheatPowerIncrease'},
		autopilot={'PlayerPedId','GetVehiclePedIsIn','GetPedInVehicleSeat','GetFirstBlipInfoId','DoesBlipExist',
			'GetBlipInfoIdCoord','TaskVehicleDriveToCoordLongrange','ClearPedTasks','GetEntityCoords'},
		fly={'PlayerPedId','GetVehiclePedIsIn','GetPedInVehicleSeat','GetGameplayCamRot','SetEntityVelocity','IsControlPressed'},
		skipEnter={'PlayerPedId','GetVehiclePedIsTryingToEnter','GetSeatPedIsTryingToEnter','IsVehicleSeatFree','SetPedIntoVehicle'},
		instantEnter={'PlayerPedId','GetVehiclePedIsIn','GetEntityCoords','IsVehicleSeatFree','SetPedIntoVehicle'},
		instantExit={'PlayerPedId','GetVehiclePedIsIn','TaskLeaveVehicle'},
		antiAim={'PlayerPedId','SetPedCanBeTargetted'},
		bypassAntiAim={'PlayerPedId','PlayerId','GetActivePlayers','GetPlayerPed','DoesEntityExist','SetPedCanBeTargetted'},
		friendlyFire={'PlayerPedId','SetCanAttackFriendly'}}
	function Native:restore(key)
		if key=='autopilot' and self.drive then
			pcall(ClearPedTasks,self.drive.ped);self.drive=nil
		end
		local owned=self.owned[key]
		if not owned then return end
		if type(DoesEntityExist)~='function' or DoesEntityExist(owned.entity) then
			pcall(owned.restore,owned.entity,owned.original)
		end
		self.owned[key]=nil
	end
	function Native:toggle(key)
		if self.state[key] then self.state[key]=false;self:restore(key);return end
		for _,name in ipairs(self.requirements[key]) do
			if type(_G[name])~='function' then notify('Requires client native: '..name);return end
		end
		if key=='autopilot' then
			local ped=PlayerPedId();local vehicle=GetVehiclePedIsIn(ped,false)
			if vehicle==0 or GetPedInVehicleSeat(vehicle,-1)~=ped then notify('Autopilot: sit in the driver seat');return end
			if not DoesBlipExist(GetFirstBlipInfoId(8)) then notify('Autopilot: place a waypoint first');return end
			self.state.fly=false
		elseif key=='fly' then self.state.autopilot=false;self:restore('autopilot') end
		self.state[key]=true;self.errors[key]=nil
	end
	function Native:own(key,entity,getter,setter,value)
		local entry=self.owned[key]
		if entry and entry.entity~=entity then self:restore(key);entry=nil end
		if not entity or entity==0 then return end
		if not entry then
			entry={entity=entity,original=getter(entity),restore=setter}
			self.owned[key]=entry
		end
		if type(value)=='function' then value=value(entry.original) end
		setter(entity,value)
	end
	function Native:update()
		local regen=now>=self.nextRegen
		if regen then self.nextRegen=now+500 end
		for key,enabled in pairs(self.state) do
			if enabled then
				local ok,err=pcall(function()
					if key=='jump' then SetSuperJumpThisFrame(PlayerId())
					elseif key=='stamina' then RestorePlayerStamina(PlayerId(),1.0)
					elseif key=='ragdoll' then self:own(key,PlayerPedId(),CanPedRagdoll,SetPedCanRagdoll,false)
					elseif key=='regenHealth' and regen then
						local entity=PlayerPedId()
						if not IsEntityDead(entity) then SetEntityHealth(entity,math.min(GetEntityMaxHealth(entity),GetEntityHealth(entity)+5)) end
					elseif key=='regenArmor' and regen then
						local entity=PlayerPedId()
						if not IsEntityDead(entity) then SetPedArmour(entity,math.min(100,GetPedArmour(entity)+5)) end
					elseif key=='belt' then
						self:own(key,PlayerPedId(),function(p) return GetPedConfigFlag(p,32,true) end,
							function(p,v) SetPedConfigFlag(p,32,v) end,false)
						DisableControlAction(0,75,true);DisableControlAction(27,75,true)
					elseif key=='noFall' then
						local ped=PlayerPedId()
						if IsPedFalling(ped) then self.fallUntil=now+250 end
						if now<(self.fallUntil or 0) then
							self:own(key,ped,function(p)
								local ok,a,b,c,d,e,f,g,h=GetEntityProofs(p)
								assert(ok,'Could not read original damage protections')
								return {a,b,c,d,e,f,g,h}
							end,function(p,proofs) SetEntityProofs(p,table.unpack(proofs)) end,
							function(original) local protections=copyTable(original);protections[4]=true;return protections end)
						else self:restore(key) end
					elseif key=='skipEnter' then
						local ped=PlayerPedId();local vehicle=GetVehiclePedIsTryingToEnter(ped)
						if vehicle~=0 then
							local seat=GetSeatPedIsTryingToEnter(ped)
							if IsVehicleSeatFree(vehicle,seat,false) then SetPedIntoVehicle(ped,vehicle,seat) end
						end
					elseif key=='instantEnter' then
						if not U.open and not U.inputSuppressed and now>=(self.instantVehAt or 0) then
							local ped=PlayerPedId()
							if ped~=0 and GetVehiclePedIsIn(ped,false)==0 and (type(IsEntityDead)~='function' or not IsEntityDead(ped)) then
								local fPressed=(type(IsControlJustPressed)=='function' and IsControlJustPressed(0,23))
									or (type(IsDisabledControlJustPressed)=='function' and IsDisabledControlJustPressed(0,23))
								local trying=type(GetVehiclePedIsTryingToEnter)=='function' and GetVehiclePedIsTryingToEnter(ped) or 0
								if fPressed or trying~=0 then
									local bestVeh,bestDist2=0,15.0*15.0
									local pos=GetEntityCoords(ped)
									if trying~=0 and DoesEntityExist(trying) then
										bestVeh=trying
									elseif pos and type(GetGamePool)=='function' then
										local okPool,pool=pcall(GetGamePool,'CVehicle')
										if okPool and type(pool)=='table' then
											for _,veh in ipairs(pool) do
												if veh~=0 and DoesEntityExist(veh) then
													local vp=GetEntityCoords(veh)
													if vp then
														local dx,dy,dz=vp.x-pos.x,vp.y-pos.y,vp.z-pos.z
														local d2=dx*dx+dy*dy+dz*dz
														if d2<bestDist2 then bestDist2=d2;bestVeh=veh end
													end
												end
											end
										end
									elseif pos and type(GetClosestVehicle)=='function' then
										bestVeh=GetClosestVehicle(pos.x,pos.y,pos.z,15.0,0,71)
									end
									if bestVeh~=0 and DoesEntityExist(bestVeh) then
										local maxSeats=type(GetVehicleMaxNumberOfPassengers)=='function' and GetVehicleMaxNumberOfPassengers(bestVeh) or 3
										local targetSeat
										for s=-1,maxSeats-1 do
											if IsVehicleSeatFree(bestVeh,s,false) then targetSeat=s;break end
										end
										if targetSeat~=nil then
											if type(ClearPedTasksImmediately)=='function' then ClearPedTasksImmediately(ped) end
											SetPedIntoVehicle(ped,bestVeh,targetSeat)
											self.instantVehAt=now+250
										end
									end
								end
							end
						end
					elseif key=='instantExit' then
						if not U.open and not U.inputSuppressed and now>=(self.instantVehAt or 0) then
							local ped=PlayerPedId()
							local vehicle=ped~=0 and GetVehiclePedIsIn(ped,false) or 0
							if vehicle~=0 then
								local fPressed=(type(IsControlJustPressed)=='function' and IsControlJustPressed(0,23))
									or (type(IsDisabledControlJustPressed)=='function' and IsDisabledControlJustPressed(0,23))
								if fPressed then
									TaskLeaveVehicle(ped,vehicle,16)
									self.instantVehAt=now+250
								end
							end
						end
					elseif key=='boost' or key=='fly' or key=='autopilot' then
						local ped=PlayerPedId();local vehicle=GetVehiclePedIsIn(ped,false)
						local driver=vehicle~=0 and GetPedInVehicleSeat(vehicle,-1)==ped
						if not driver or (type(NetworkHasControlOfEntity)=='function' and not NetworkHasControlOfEntity(vehicle)) then
							if key=='autopilot' then self.state[key]=false;self:restore(key) end
							return
						end
						if key=='boost' then SetVehicleCheatPowerIncrease(vehicle,self.tuning.boost/10)
						elseif key=='fly' then
							local rot=GetGameplayCamRot(2)
							local yaw=math.rad(rot.z);local pitch=math.rad(rot.x)
							local function axis(positive,negative)
								if U.open or U.inputSuppressed then return 0 end
								return (IsControlPressed(0,positive) and 1 or 0)-(IsControlPressed(0,negative) and 1 or 0)
							end
							local forward,right,up=axis(32,33),axis(35,34),axis(22,36)
							local speed=self.tuning.fly
							local vx=(-math.sin(yaw)*math.cos(pitch)*forward+math.cos(yaw)*right)*speed
							local vy=(math.cos(yaw)*math.cos(pitch)*forward+math.sin(yaw)*right)*speed
							local vz=(math.sin(pitch)*forward+up)*speed
							local length=math.sqrt(vx*vx+vy*vy+vz*vz)
							if length>speed then vx=vx*speed/length;vy=vy*speed/length;vz=vz*speed/length end
							SetEntityVelocity(vehicle,vx,vy,vz)
						else
							local blip=GetFirstBlipInfoId(8)
							if not DoesBlipExist(blip) then self.state[key]=false;self:restore(key);return end
							local destination=GetBlipInfoIdCoord(blip)
							local drive=self.drive
							if not drive or drive.vehicle~=vehicle or drive.ped~=ped or
								math.abs(destination.x-drive.x)+math.abs(destination.y-drive.y)>5 then
								self:restore(key)
								TaskVehicleDriveToCoordLongrange(ped,vehicle,destination.x,destination.y,destination.z,25.0,447,10.0)
								self.drive={ped=ped,vehicle=vehicle,x=destination.x,y=destination.y}
							end
							local p=GetEntityCoords(vehicle)
							if (p.x-destination.x)^2+(p.y-destination.y)^2<144 then
								self.state[key]=false;self:restore(key);notify('Autopilot: destination reached')
							end
						end
					elseif key=='vehicleGod' or key=='engine' then
						local vehicle=GetVehiclePedIsIn(PlayerPedId(),false)
						if vehicle~=0 and type(NetworkHasControlOfEntity)=='function' and not NetworkHasControlOfEntity(vehicle) then
							self:restore(key);return
						end
						if key=='vehicleGod' then self:own(key,vehicle,GetEntityCanBeDamaged,SetEntityCanBeDamaged,false)
						else self:own(key,vehicle,GetIsVehicleEngineRunning,function(v,on) SetVehicleEngineOn(v,on,true,false) end,true) end
					elseif key=='antiAim' then
						local ped=PlayerPedId()
						if ped~=0 and (type(DoesEntityExist)~='function' or DoesEntityExist(ped)) then
							self:own(key,ped,function() return true end,function(p,v)
								SetPedCanBeTargetted(p,v)
								local byPlayer=type(SetPedCanBeTargettedByPlayer)=='function'
								local byTeam=type(SetPedCanBeTargettedByTeam)=='function' and type(GetPlayerTeam)=='function'
								if (byPlayer or byTeam) and type(GetActivePlayers)=='function' then
									local me=type(PlayerId)=='function' and PlayerId() or -1
									local seenTeams={}
									for _,pid in ipairs(GetActivePlayers()) do
										if pid~=me then
											if byPlayer then SetPedCanBeTargettedByPlayer(p,pid,v) end
											if byTeam then
												local team=GetPlayerTeam(pid)
												if type(team)=='number' and not seenTeams[team] then
													seenTeams[team]=true
													SetPedCanBeTargettedByTeam(p,team,v)
												end
											end
										end
									end
								end
							end,false)
						end
					elseif key=='bypassAntiAim' then
						local me=PlayerId()
						local myPed=PlayerPedId()
						if type(NetworkSetFriendlyFireOption)=='function' then NetworkSetFriendlyFireOption(true) end
						if type(SetPlayerLockon)=='function' then SetPlayerLockon(me,true) end
						local canFriendly=type(SetCanAttackFriendly)=='function'
						if canFriendly and myPed~=0 then SetCanAttackFriendly(myPed,true,true) end
						local byPlayer=type(SetPedCanBeTargettedByPlayer)=='function'
						local byTeam=type(SetPedCanBeTargettedByTeam)=='function' and type(GetPlayerTeam)=='function'
						local canDmg=type(SetEntityCanBeDamaged)=='function'
						local critHits=type(SetPedSuffersCriticalHits)=='function'
						local getVeh=type(GetVehiclePedIsIn)=='function'
						local getRel=type(GetPedRelationshipGroupHash)=='function' and type(SetRelationshipBetweenGroups)=='function'
						local myTeam=byTeam and GetPlayerTeam(me) or nil
						local myGroup=(getRel and myPed~=0) and GetPedRelationshipGroupHash(myPed) or nil
						local seenGroups={}
						for _,pid in ipairs(GetActivePlayers()) do
							if pid~=me then
								local targetPed=GetPlayerPed(pid)
								if targetPed~=0 and targetPed~=myPed and DoesEntityExist(targetPed) then
									SetPedCanBeTargetted(targetPed,true)
									if byPlayer then SetPedCanBeTargettedByPlayer(targetPed,me,true) end
									if myTeam then SetPedCanBeTargettedByTeam(targetPed,myTeam,true) end
									if byTeam then
										local targetTeam=GetPlayerTeam(pid)
										if type(targetTeam)=='number' and targetTeam~=myTeam then
											SetPedCanBeTargettedByTeam(targetPed,targetTeam,true)
										end
									end
									if canFriendly then SetCanAttackFriendly(targetPed,true,true) end
									if canDmg then SetEntityCanBeDamaged(targetPed,true) end
									if critHits then SetPedSuffersCriticalHits(targetPed,true) end
									if getVeh then
										local veh=GetVehiclePedIsIn(targetPed,false)
										if veh~=0 and DoesEntityExist(veh) and canDmg then
											SetEntityCanBeDamaged(veh,true)
										end
									end
									if myGroup and myGroup~=0 then
										local targetGroup=GetPedRelationshipGroupHash(targetPed)
										if targetGroup and targetGroup~=0 and not seenGroups[targetGroup] then
											seenGroups[targetGroup]=true
											SetRelationshipBetweenGroups(5,myGroup,targetGroup)
											SetRelationshipBetweenGroups(5,targetGroup,myGroup)
										end
									end
								end
							end
						end
					elseif key=='friendlyFire' then
						local ped=PlayerPedId()
						if type(NetworkSetFriendlyFireOption)=='function' then NetworkSetFriendlyFireOption(true) end
						if ped~=0 then
							self:own(key,ped,function() return false end,function(p,v)
								SetCanAttackFriendly(p,v,v)
							end,true)
						end
					end
				end)
				if not ok then
					self.state[key]=false;self:restore(key)
					notify(key..': '..tostring(err):match('^[^\n]+'))
				end
			end
		end
	end
	function Native:cleanup()
		for key in pairs(self.state) do self.state[key]=false;self:restore(key) end
	end
	function Native:validate(state,tuning)
		for key in pairs(state) do assert(self.requirements[key] and type(state[key])=='boolean','Invalid native option') end
		assert(type(tuning.boost)=='number' and tuning.boost>=10 and tuning.boost<=30,'Invalid torque multiplier')
		assert(type(tuning.fly)=='number' and tuning.fly>=5 and tuning.fly<=100,'Invalid flight speed')
		local amount, bind = tuning.instantSpeed or 30, tuning.instantKey or 0
		assert(type(amount)=='number' and amount % 1 == 0 and amount>=1 and amount<=300,'Invalid Instant Speed increment')
		assert(type(bind)=='number' and bind % 1 == 0 and ((bind>=0 and bind<=254) or bind==256 or bind==257),'Invalid Instant Speed bind')
	end
	function Native:load(state,tuning)
		self:validate(state,tuning)
		local snapshot=copyTable(state)
		self:cleanup()
		self.tuning=copyTable(tuning)
		self.tuning.instantSpeed=self.tuning.instantSpeed or 30
		self.tuning.instantKey=self.tuning.instantKey or 0
		for key,enabled in pairs(snapshot) do if enabled then self:toggle(key) end end
	end
	local saveBeforeNatives=Services.saveProfile
	function Services:saveProfile(slot)
		local message=saveBeforeNatives(self,slot)
		self.profiles[slot].native=copyTable(Native.state)
		self.profiles[slot].tuning=copyTable(Native.tuning)
		return message
	end
	local loadBeforeNatives=Services.loadProfile
	function Services:loadProfile(slot)
		local profile=self.profiles[slot]
		if profile and profile.native then Native:validate(profile.native,profile.tuning) end
		local message=loadBeforeNatives(self,slot)
		if profile.native then Native:load(profile.native,profile.tuning) end
		return message
	end
	local exportBeforeNatives=exportProfile
	exportProfile=function()
		local lines={exportBeforeNatives()}
		for _,group in ipairs({{'n',Native.state},{'t',Native.tuning}}) do
			local names={};for key in pairs(group[2]) do names[#names+1]=key end;table.sort(names)
			for _,key in ipairs(names) do lines[#lines+1]=group[1]..'.'..key..'='..tostring(group[2][key]) end
		end
		return table.concat(lines,'\n')
	end
	local resetBeforeNatives=actionHandlers['Reset settings']
	U.registerAction('Reset settings',function()
		Native:cleanup();Native.tuning={boost=15,fly=30,instantSpeed=30,instantKey=0};resetBeforeNatives()
	end)
	local function localVehicle()
		local vehicle=currentVehicle()
		if type(NetworkHasControlOfEntity)=='function' then assert(NetworkHasControlOfEntity(vehicle),'Vehicle needs local control') end
		return vehicle
	end
	U.registerAction('Repair vehicle',function()
		local vehicle=localVehicle();SetVehicleFixed(vehicle);SetVehicleDeformationFixed(vehicle)
	end)
	U.registerAction('Clean vehicle',function() SetVehicleDirtLevel(localVehicle(),0.0) end)
	U.registerAction('Toggle engine',function()
		local vehicle=localVehicle();SetVehicleEngineOn(vehicle,not GetIsVehicleEngineRunning(vehicle),true,false)
	end)
	requirements['Flip vehicle']={'PlayerPedId','GetVehiclePedIsIn','GetEntityHeading','SetEntityRotation','SetVehicleOnGroundProperly'}
	U.registerAction('Flip vehicle',function()
		local vehicle=localVehicle()
		SetEntityRotation(vehicle,0.0,0.0,GetEntityHeading(vehicle),2,true)
		assert(SetVehicleOnGroundProperly(vehicle),'Vehicle could not be placed on ground')
	end)
	requirements['Stop vehicle']={'PlayerPedId','GetVehiclePedIsIn','SetVehicleForwardSpeed'}
	U.registerAction('Stop vehicle',function() SetVehicleForwardSpeed(localVehicle(),0.0) end)
	requirements['Upgrade vehicle']={'PlayerPedId','GetVehiclePedIsIn','SetVehicleModKit','GetNumVehicleMods','SetVehicleMod','ToggleVehicleMod'}
	U.registerAction('Upgrade vehicle',function()
		local vehicle=localVehicle();SetVehicleModKit(vehicle,0)
		for _,slot in ipairs({11,12,13,15,16}) do
			local count=GetNumVehicleMods(vehicle,slot)
			if count>0 then SetVehicleMod(vehicle,slot,count-1,false) end
		end
		ToggleVehicleMod(vehicle,18,true)
	end)
	requirements['Suicide']={'PlayerPedId','SetEntityHealth'}
	U.registerAction('Suicide',function() SetEntityHealth(PlayerPedId(),0) end)
	-- Instant Speed applies one speed increment to the vehicle the local ped is driving.
	local InstantSpeed = {capture = nil, speedKey = 0, wasDown = false}
	local readInstantVirtualKey = H.readVirtualKey or B.GetAsyncKeyState
	local scrollControls = {[256] = 241, [257] = 242}
	local keyNames = {
		[1] = 'RATON IZQ.', [2] = 'RATON DER.', [4] = 'RATON MEDIO',
		[5] = 'RATON 4', [6] = 'RATON 5', [8] = 'RETROCESO', [9] = 'TAB',
		[13] = 'ENTER', [16] = 'SHIFT', [17] = 'CTRL', [18] = 'ALT',
		[27] = 'ESC', [32] = 'ESPACIO', [33] = 'RE PAG', [34] = 'AV PAG',
		[35] = 'FIN', [36] = 'INICIO', [37] = 'IZQUIERDA', [38] = 'ARRIBA',
		[39] = 'DERECHA', [40] = 'ABAJO', [45] = 'INSERT', [46] = 'SUPR',
		[160] = 'SHIFT IZQ.', [161] = 'SHIFT DER.', [162] = 'CTRL IZQ.',
		[163] = 'CTRL DER.', [164] = 'ALT IZQ.', [165] = 'ALT DER.',
		[256] = 'RUEDA ARRIBA', [257] = 'RUEDA ABAJO',
	}
	local captureKeys = {}
	for key = 1, 254 do
		-- Check left/right physical modifiers before their generic equivalents.
		if key ~= 16 and key ~= 17 and key ~= 18 then
			captureKeys[#captureKeys + 1] = key
		end
	end
	for _, key in ipairs({16, 17, 18, 256, 257}) do captureKeys[#captureKeys + 1] = key end

	local function instantKeyName(key)
		if key == 0 then return 'ASIGNAR' end
		if keyNames[key] then return keyNames[key] end
		if (key >= 48 and key <= 57) or (key >= 65 and key <= 90) then return string.char(key) end
		if key >= 96 and key <= 105 then return 'NUM ' .. (key - 96) end
		if key >= 112 and key <= 135 then return 'F' .. (key - 111) end
		return ('TECLA 0x%02X'):format(key)
	end

	local function readInstantKey(key)
		local control = scrollControls[key]
		if control then
			local enabled = type(IsControlJustPressed) == 'function' and IsControlJustPressed(0, control)
			local disabled = type(IsDisabledControlJustPressed) == 'function' and IsDisabledControlJustPressed(0, control)
			return false, enabled or disabled or false
		end
		if U.v4 and U.v4.FocusGuard and not U.v4.FocusGuard:allowKey(key) then return false, false end
		return readInstantVirtualKey(key)
	end

	local vehicleNatives = {
		ped = {'PlayerPedId', 0xD80958FC74E988A6},
		vehicle = {'GetVehiclePedIsIn', 0x9A9112A0FE9A4713},
		seat = {'GetPedInVehicleSeat', 0xBB40DD2270B65366},
		speed = {'GetEntitySpeed', 0xD5037BA82E12416F, 'ResultAsFloat'},
		set = {'SetVehicleForwardSpeed', 0xAB54A438726D25D5},
		control = {'NetworkHasControlOfEntity', 0x01BF60A500E28887},
	}
	local function nativeIsAvailable(native)
		if type(_G[native[1]]) == 'function' then return true end
		return type(Citizen) == 'table' and type(Citizen.InvokeNative) == 'function'
			and (not native[3] or type(Citizen[native[3]]) == 'function')
	end
	local function callVehicleNative(native, ...)
		local named = _G[native[1]]
		if type(named) == 'function' then return named(...) end
		if native[3] then
			local arguments = table.pack(...)
			arguments.n = arguments.n + 1
			arguments[arguments.n] = Citizen[native[3]]()
			return Citizen.InvokeNative(native[2], table.unpack(arguments, 1, arguments.n))
		end
		return Citizen.InvokeNative(native[2], ...)
	end
	local function instantAvailable()
		return nativeIsAvailable(vehicleNatives.ped) and nativeIsAvailable(vehicleNatives.vehicle)
			and nativeIsAvailable(vehicleNatives.seat) and nativeIsAvailable(vehicleNatives.speed)
			and nativeIsAvailable(vehicleNatives.set)
	end

	function InstantSpeed:beginCapture()
		self.capture = {}
		for _, key in ipairs(captureKeys) do
			self.capture[key] = readInstantKey(key)
		end
	end

	function InstantSpeed:readCapture()
		local winner
		for _, key in ipairs(captureKeys) do
			local down, edge = readInstantKey(key)
			if (down or edge) and not self.capture[key] then
				winner = key
				break
			end
			self.capture[key] = down
		end
		if winner==controlKeys[166] then
			notify('Reserved for menu')
			self.capture=nil
			return
		end
		if winner then
			Native.tuning.instantKey = winner
			self.capture = nil
			self.speedKey = 0
			notify('Instant Speed: ' .. instantKeyName(winner))
		end
	end

	function InstantSpeed:apply()
		if not instantAvailable() then return end
		local ped = callVehicleNative(vehicleNatives.ped)
		if type(ped) ~= 'number' or ped == 0 then return end
		local vehicle = callVehicleNative(vehicleNatives.vehicle, ped, false)
		if type(vehicle) ~= 'number' or vehicle == 0
			or callVehicleNative(vehicleNatives.seat, vehicle, -1, false) ~= ped then return end
		if nativeIsAvailable(vehicleNatives.control) then
			local control = callVehicleNative(vehicleNatives.control, vehicle)
			if control ~= true and control ~= 1 then return end
		end
		local speed = callVehicleNative(vehicleNatives.speed, vehicle)
		if type(speed) ~= 'number' or speed ~= speed or speed < 0 or speed == math.huge then return end
		local direction = 1
		if type(GetEntitySpeedVector) == 'function' then
			local relativeSpeed = GetEntitySpeedVector(vehicle, true)
			if relativeSpeed and type(relativeSpeed.y) == 'number' and relativeSpeed.y < -0.5 then direction = -1 end
		end
		callVehicleNative(vehicleNatives.set, vehicle, direction * (speed + Native.tuning.instantSpeed / 3.6))
	end

	function InstantSpeed:update(suppressed)
		local key = Native.tuning.instantKey
		if key == 0 or key==controlKeys[166] then
			self.speedKey, self.wasDown = 0, false
			return
		end
		local down, edge = readInstantKey(key)
		local rising = self.speedKey == key and not self.wasDown and (down or edge)
		self.speedKey, self.wasDown = key, down
		if suppressed or not rising then return end
		if type(IsPauseMenuActive) == 'function' and IsPauseMenuActive() then return end
		local ok, err = pcall(self.apply, self)
		if not ok then notify('Instant Speed: ' .. tostring(err):match('^[^\n]+')) end
	end

	local function drawFeatureStrip()
		local entries={{'GODMODE',U.player.god},{'NO FALL',Native.state.noFall},{'NO RAGDOLL',Native.state.ragdoll},
			{'REGENERATE ARMOR',Native.state.regenArmor},{'REGENERATE HEALTH',Native.state.regenHealth},
			{'SEATBELT',Native.state.belt},{'SUPER JUMP',Native.state.jump},{'AUTOPILOT',Native.state.autopilot},
			{'NO CLIP',U.player.noclip},{'FREE CAMERA',U.camera.enabled},{'VEHICLE GOD',Native.state.vehicleGod},
			{'SPEEDHACK',Native.state.boost},{'FLY',Native.state.fly},{'NO COLLISION',U.noCollision and U.noCollision.enabled or false},{'GLITCH AIM',U.glitchAim and U.glitchAim.enabled or false},{'STAFF SWARM',U.staffSwarm and U.staffSwarm.enabled or false},{'INSTANT ENTER',Native.state.instantEnter},{'INSTANT EXIT',Native.state.instantExit},{'FREEZE TIME',U.freezeTime and U.freezeTime.active or false},
			{'ANTI-AIM',Native.state.antiAim},{'BYPASS ANTI-AIM',Native.state.bypassAntiAim},{'PVP OVERRIDE',Native.state.friendlyFire},
			{'PEGASUS BYPASS',Bypass and Bypass.enabled or false},{'GHOST NOCLIP',Bypass and Bypass.ghostActive or false},
			{'COLD MODE',Bypass and Bypass.coldUntil and now<Bypass.coldUntil or false}}
		if U.velvetHUD and U.velvetHUD:drawActivePills(entries) then return end
		local x,y=4,4
		for _,entry in ipairs(entries) do
			local alpha=clamp(tween('status:'..entry[1],entry[2] and 1 or 0,16),0,1)
			if alpha>.01 then
				local w=B.textWidth(entry[1],10,'bold')+18
				if x+w>sw-4 then x=4;y=y+19 end
				B.DrawRectFilled(x,y,w,19,0,0,0,.95*alpha,0)
				B.DrawText(x+5,y+4,entry[1],10,.86,.86,.86,alpha,'bold')
				B.DrawCircle(x+w-5,y+9,1.3,true,.72,.29,1,alpha,1,12)
				x=x+w*alpha
			end
		end
	end
	local function drawCursor()
		if U.open and not U.inputSuppressed and (U.mouseCursorActive or (U.panel and (U.panel.welcome or U.panel.picker))) and (Input.x > 1 or Input.y > 1) then drawPointer(H,Input.x,Input.y,U.scale) end
	end
	local NoCollision={
		enabled=false,
		key=0,
		wasDown=false,
		vehicles=true,
		peds=true,
		objects=true,
		ghostAlpha=false,
		range=80,
		alphaApplied={},
	}
	U.noCollision=NoCollision
	function NoCollision:clearAlpha()
		if type(ResetEntityAlpha)~='function' then self.alphaApplied={};return end
		local exists=type(DoesEntityExist)=='function'
		for ent in pairs(self.alphaApplied) do
			if not exists or DoesEntityExist(ent) then pcall(ResetEntityAlpha,ent) end
		end
		self.alphaApplied={}
	end
	function NoCollision:stop()
		local was=self.enabled
		self.enabled=false
		self:clearAlpha()
		if was then notify('No-Collision DESACTIVADO') end
	end
	function NoCollision:toggle()
		if self.enabled then return self:stop() end
		if type(PlayerPedId)~='function' or type(SetEntityNoCollisionEntity)~='function' then
			notify('No-Collision necesita natives de FiveM')
			return
		end
		self.enabled=true
		notify('No-Collision ACTIVADO')
	end
	function NoCollision:update(suppressed)
		if self.key~=0 and self.key~=controlKeys[166] then
			local down,edge=readInstantKey(self.key)
			local rising=not self.wasDown and (down or edge)
			self.wasDown=down
			if not suppressed and rising and not (type(IsPauseMenuActive)=='function' and IsPauseMenuActive()) then
				self:toggle()
			end
		else
			self.wasDown=false
		end
		if not self.enabled then
			if next(self.alphaApplied) then self:clearAlpha() end
			return
		end
		local myPed=type(PlayerPedId)=='function' and PlayerPedId() or 0
		if myPed==0 then return end
		local myVeh=(type(GetVehiclePedIsIn)=='function') and GetVehiclePedIsIn(myPed,false) or 0
		local src=(myVeh~=0) and myVeh or myPed
		local exists=type(DoesEntityExist)=='function'
		if self.ghostAlpha and type(SetEntityAlpha)=='function' then
			if not self.alphaApplied[src] then
				pcall(SetEntityAlpha,src,175,false)
				self.alphaApplied[src]=true
			end
			for ent in pairs(self.alphaApplied) do
				if ent~=src then
					if (not exists or DoesEntityExist(ent)) and type(ResetEntityAlpha)=='function' then
						pcall(ResetEntityAlpha,ent)
					end
					self.alphaApplied[ent]=nil
				end
			end
		elseif next(self.alphaApplied) then
			self:clearAlpha()
		end
		if type(GetEntityCoords)~='function' or type(SetEntityNoCollisionEntity)~='function' then return end
		local pos=GetEntityCoords(src)
		if not pos or not pos.x or not pos.y or not pos.z then return end
		local maxDist2=self.range*self.range
		local function applyPool(poolName,skip1,skip2)
			if type(GetGamePool)~='function' then return end
			local ok,pool=pcall(GetGamePool,poolName)
			if not ok or type(pool)~='table' then return end
			for _,ent in ipairs(pool) do
				if ent~=0 and ent~=skip1 and ent~=skip2 and (not exists or DoesEntityExist(ent)) then
					local p=GetEntityCoords(ent)
					if p and p.x and p.y and p.z then
						local dx,dy,dz=p.x-pos.x,p.y-pos.y,p.z-pos.z
						if dx*dx+dy*dy+dz*dz<=maxDist2 then
							SetEntityNoCollisionEntity(src,ent,false)
							SetEntityNoCollisionEntity(ent,src,false)
							if src~=myPed then
								SetEntityNoCollisionEntity(myPed,ent,false)
							end
						end
					end
				end
			end
		end
		if self.vehicles then applyPool('CVehicle',myVeh,0) end
		if self.peds then applyPool('CPed',myPed,0) end
		if self.objects then applyPool('CObject',0,0) end
	end

	local Waypoints={list={},selected=1}
	U.waypoints=Waypoints
	function Waypoints:cleanName(s)
		if type(s)~='string' then return nil end
		s=s:gsub('[%c|]',''):match('^%s*(.-)%s*$')
		if #s>0 and #s<=32 then return s end
	end
	function Waypoints:serialize()
		local lines={}
		for _,wp in ipairs(self.list) do
			lines[#lines+1]=('%s|%.3f|%.3f|%.3f|%.2f'):format(wp.name,wp.x,wp.y,wp.z,wp.heading or 0)
		end
		return table.concat(lines,'\n')
	end
	function Waypoints:loadRaw(raw)
		self.list={}
		if type(raw)~='string' or raw=='' then return end
		for line in raw:gmatch('[^\r\n]+') do
			local name,x,y,z,h=line:match('^([^|]+)|([%-%d%.]+)|([%-%d%.]+)|([%-%d%.]+)|([%-%d%.]+)$')
			local cn=self:cleanName(name)
			local nx,ny,nz,nh=tonumber(x),tonumber(y),tonumber(z),tonumber(h)
			if cn and nx and ny and nz and #self.list<32 then
				self.list[#self.list+1]={name=cn,x=nx,y=ny,z=nz,heading=nh or 0}
			end
		end
	end
	function Waypoints:saveAll()
		if type(self.persistSave)=='function' then
			return self.persistSave('waypoints',self:serialize())
		end
		return false
	end
	function Waypoints:addCurrent(name)
		if #self.list>=32 then notify('Máximo 32 rutas guardadas');return false end
		if type(PlayerPedId)~='function' or type(GetEntityCoords)~='function' then
			notify('Faltan funciones de posición de FiveM');return false
		end
		local ped=PlayerPedId()
		local p=GetEntityCoords(ped)
		if not p or not p.x or not p.y or not p.z then notify('Posición no disponible');return false end
		local h=type(GetEntityHeading)=='function' and GetEntityHeading(ped) or 0
		local label=self:cleanName(name) or ('Ruta #'..(#self.list+1))
		self.list[#self.list+1]={name=label,x=p.x,y=p.y,z=p.z,heading=h}
		local saved=self:saveAll()
		notify((saved and 'Ruta guardada: ' or 'Ruta guardada (sesión): ')..label)
		return true
	end
	function Waypoints:remove(index)
		local item=table.remove(self.list,index)
		if item then
			self:saveAll()
			notify('Ruta eliminada: '..item.name)
		end
	end
	function Waypoints:teleportCoords(x,y,z,heading)
		if type(PlayerPedId)~='function' then notify('Faltan funciones de FiveM');return end
		local ped=PlayerPedId()
		local veh=type(GetVehiclePedIsIn)=='function' and GetVehiclePedIsIn(ped,false) or 0
		local target=ped
		if veh and veh~=0 and type(GetPedInVehicleSeat)=='function' and GetPedInVehicleSeat(veh,-1)==ped then
			target=veh
		end
		if type(RequestCollisionAtCoord)=='function' then pcall(RequestCollisionAtCoord,x,y,z) end
		if type(SetEntityCoordsNoOffset)=='function' then
			SetEntityCoordsNoOffset(target,x,y,z,false,false,false)
		elseif type(SetEntityCoords)=='function' then
			SetEntityCoords(target,x,y,z,false,false,false,false)
		end
		if heading and type(SetEntityHeading)=='function' then SetEntityHeading(target,heading) end
		if target==veh and type(SetVehicleOnGroundProperly)=='function' then pcall(SetVehicleOnGroundProperly,veh) end
	end
	function Waypoints:teleportMapBlip()
		if type(GetFirstBlipInfoId)~='function' or type(DoesBlipExist)~='function' or type(GetBlipInfoIdCoord)~='function' then
			notify('Faltan natives de mapa de FiveM');return
		end
		local blip=GetFirstBlipInfoId(8)
		if not blip or not DoesBlipExist(blip) then notify('Marca un punto en el mapa primero');return end
		local c=GetBlipInfoIdCoord(blip)
		if not c or not c.x or not c.y then return end
		local z=c.z or 100.0
		if type(GetGroundZFor_3dCoord)=='function' then
			for _,probeZ in ipairs({1000.0,800.0,600.0,400.0,200.0,100.0,50.0}) do
				if type(RequestCollisionAtCoord)=='function' then pcall(RequestCollisionAtCoord,c.x,c.y,probeZ) end
				local found,gz=GetGroundZFor_3dCoord(c.x,c.y,probeZ,false)
				if found and gz and gz~=0 then z=gz+1.0;break end
			end
		end
		self:teleportCoords(c.x,c.y,z,nil)
		notify('Teletransportado al marcador del mapa')
	end
	function Waypoints:beginAdd(panel)
		if #self.list>=32 then notify('Máximo 32 rutas guardadas');return end
		local k={}
		for i=48,90 do if i<=57 or i>=65 then k[i]=readInstantKey(i) end end
		for _,i in ipairs({8,13,27,32,189,190,109}) do k[i]=readInstantKey(i) end
		panel.editing={waypoint=true,value='',prev=k}
	end
	function Waypoints:editName(panel)
		local e=panel.editing
		local k={}
		for i=48,90 do if i<=57 or i>=65 then k[i]=readInstantKey(i) end end
		for _,i in ipairs({8,13,27,32,189,190,109}) do k[i]=readInstantKey(i) end
		local function pressed(code) return k[code] and not e.prev[code] end
		if pressed(27) or (click and (inside(0,panel.card2Y,panel.W,panel.headerH) or inside(0,panel.listTop+panel.rowH*3,panel.W,panel.rowH))) then panel.editing=nil;return end
		if pressed(13) or (click and inside(0,panel.listTop+panel.rowH,panel.W,panel.rowH)) then
			local label=self:cleanName(e.value)
			e.prev=k
			if not label then notify('Escribe un nombre para la ruta');return end
			panel.editing=nil
			self:addCurrent(label)
			return
		end
		local ctrl=readInstantKey(17)
		local shift=readInstantKey(16)
		if (ctrl and pressed(86)) or (click and inside(0,panel.listTop+panel.rowH*2,panel.W,panel.rowH)) then
			local ok,raw=pcall(H.getClipboard)
			local clean=ok and self:cleanName(raw) or nil
			if clean then e.value=clean else notify('Pega un nombre de hasta 32 caracteres') end
		elseif pressed(8) then
			e.value=e.value:gsub('[%z\1-\127\194-\244][\128-\191]*$','')
		elseif not ctrl and #e.value<32 then
			for i=48,90 do
				if pressed(i) then e.value=e.value..string.char((i>=65 and not shift) and i+32 or i);break end
			end
			if pressed(189) or pressed(109) then e.value=e.value..(shift and '_' or '-')
			elseif pressed(32) then e.value=e.value..' '
			elseif pressed(190) then e.value=e.value..'.' end
		end
		e.prev=k
	end

	local GlitchAim={
		enabled=false,
		key=0x02,
		glitchDraw=true,
		showFov=false,
		boneChoice=1,
		fov=160,
		smooth=45,
		flickSens=50,
		visibleOnly=true,
		ignoreVehicles=false,
		lockedPid=nil,
		lockedData=nil,
		flickCooldown=0,
	}
	U.glitchAim=GlitchAim
	do
		local boneIds={31086,24818,11816}
		local skeletonBones={
			31086,39317,24818,11816,
			45509,61163,18905,
			40269,28252,57005,
			58271,63931,14201,
			51826,36864,52301,
		}
		local skeletonPairs={
			{1,2},{2,3},{3,4},
			{2,5},{5,6},{6,7},
			{2,8},{8,9},{9,10},
			{4,11},{11,12},{12,13},
			{4,14},{14,15},{15,16},
		}
		local atan2fn=math.atan2 or math.atan
		function GlitchAim:clear()
			self.lockedPid=nil
			self.lockedData=nil
			self.hoverData=nil
		end
		function GlitchAim:isFriend(pid,ped)
			if not Panel or not Panel.lookup or not next(Panel.lookup) then return false end
			local acc=cleanLabel(optionalNative('GetPlayerName','',pid))
			if acc~='' and Panel.lookup[acc:lower()] then return true end
			local ch=(ped and ped~=0) and stateName(ped) or ''
			if ch~='' and Panel.lookup[ch:lower()] then return true end
			return false
		end
		function GlitchAim:collect(myPed,me)
			local list={}
			if type(GetActivePlayers)~='function' or type(GetPlayerPed)~='function' then return list end
			local ok,players=pcall(GetActivePlayers)
			if not ok or type(players)~='table' then return list end
			local boneId=boneIds[self.boneChoice] or 31086
			local canLos=type(HasEntityClearLosToEntity)=='function'
			local canBone=type(GetPedBoneCoords)=='function'
			local cx,cy=sw/2,sh/2
			for _,pid in ipairs(players) do
				if pid~=me then
					local ped=GetPlayerPed(pid)
					if ped and ped~=0 and ped~=myPed and optionalNative('DoesEntityExist',false,ped)
						and not optionalNative('IsPedDeadOrDying',false,ped,true)
						and not self:isFriend(pid,ped) then
						local inVeh=optionalNative('IsPedInAnyVehicle',false,ped,false)
						if not (self.ignoreVehicles and inVeh) then
							local vis=not self.visibleOnly or not canLos or canLos(myPed,ped,17)==true
							if vis then
								local pos=position(ped)
								if pos then
									local bx,by,bz=pos.x,pos.y,pos.z+0.55
									if canBone then
										local okB,bc=pcall(GetPedBoneCoords,ped,boneId,0.0,0.0,0.0)
										if okB and bc and bc.x and bc.y and bc.z then bx,by,bz=bc.x,bc.y,bc.z end
									end
									local onScr,sx,sy=ESP:project(bx,by,bz)
									if onScr then
										local dx,dy=sx-cx,sy-cy
										local dist2=dx*dx+dy*dy
										list[#list+1]={
											pid=pid,ped=ped,pos=pos,
											bx=bx,by=by,bz=bz,
											sx=sx,sy=sy,dist2=dist2,
										}
									end
								end
							end
						end
					end
				end
			end
			return list
		end
		function GlitchAim:update(suppressed)
			if not self.enabled or suppressed or U.friendPause then
				self:clear()
				return
			end
			if type(IsPauseMenuActive)=='function' and IsPauseMenuActive() then
				self:clear()
				return
			end
			local myPed=type(PlayerPedId)=='function' and PlayerPedId() or 0
			local me=type(PlayerId)=='function' and PlayerId() or -1
			if myPed==0 or (type(IsEntityDead)=='function' and IsEntityDead(myPed)) then
				self:clear()
				return
			end
			local candidates=self:collect(myPed,me)
			local heldKey=self.key~=0 and self.key~=controlKeys[166] and readInstantKey(self.key)
			if not heldKey then
				self.lockedPid=nil
				self.lockedData=nil
				self.hoverData=nil
				if self.glitchDraw then
					local aimHit
					if type(GetEntityPlayerIsFreeAimingAt)=='function' then
						local okA,hitEnt=pcall(GetEntityPlayerIsFreeAimingAt,me)
						if okA and hitEnt and hitEnt~=0 then
							for _,c in ipairs(candidates) do
								if c.ped==hitEnt then aimHit=c;break end
							end
						end
					end
					if not aimHit then
						local best,bestD2=nil,self.fov*self.fov
						for _,c in ipairs(candidates) do
							if c.dist2<=bestD2 then bestD2=c.dist2;best=c end
						end
						aimHit=best
					end
					self.hoverData=aimHit
				end
				return
			end
			self.hoverData=nil
			local current
			if self.lockedPid then
				for _,c in ipairs(candidates) do
					if c.pid==self.lockedPid then current=c;break end
				end
			end
			if not current then
				local best,bestD2=nil,self.fov*self.fov
				for _,c in ipairs(candidates) do
					if c.dist2<=bestD2 then bestD2=c.dist2;best=c end
				end
				current=best
				self.lockedPid=current and current.pid or nil
			else
				local mxDelta,myDelta=0,0
				if type(GetDisabledControlNormal)=='function' then
					mxDelta=GetDisabledControlNormal(0,1) or 0
					myDelta=GetDisabledControlNormal(0,2) or 0
				end
				if mxDelta==0 and myDelta==0 and type(GetControlNormal)=='function' then
					mxDelta=GetControlNormal(0,1) or 0
					myDelta=GetControlNormal(0,2) or 0
				end
				local thresh=0.26+(100-self.flickSens)*0.011
				local mag=math.sqrt(mxDelta*mxDelta+myDelta*myDelta)
				if mag>=thresh and now>=(self.flickCooldown or 0) then
					local nx,ny=mxDelta/mag,myDelta/mag
					local bestNext,bestScore=nil,math.huge
					for _,c in ipairs(candidates) do
						if c.pid~=current.pid then
							local vx,vy=c.sx-current.sx,c.sy-current.sy
							local proj=vx*nx+vy*ny
							if proj>18 then
								local perp=math.abs(vx*ny-vy*nx)
								local score=proj+perp*1.4
								if score<bestScore then bestScore=score;bestNext=c end
							end
						end
					end
					if bestNext then
						current=bestNext
						self.lockedPid=current.pid
						self.flickCooldown=now+220
					end
				end
			end
			self.lockedData=current
			if not current then return end
			if type(GetGameplayCamCoord)=='function' and type(GetGameplayCamRot)=='function'
				and type(SetGameplayCamRelativeHeading)=='function' and type(SetGameplayCamRelativePitch)=='function' then
				local camPos=GetGameplayCamCoord()
				local camRot=GetGameplayCamRot(2)
				if camPos and camRot then
					local vx,vy,vz=current.bx-camPos.x,current.by-camPos.y,current.bz-camPos.z
					local distXY=math.sqrt(vx*vx+vy*vy)
					if distXY>0.01 then
						local tPitch=math.deg(atan2fn(vz,distXY))
						local tYaw=math.deg(atan2fn(-vx,vy))
						local dYaw=((tYaw-camRot.z+540)%360)-180
						local dPitch=clamp(tPitch-camRot.x,-89,89)
						local alpha=self.smooth>=98 and 1.0 or (1-math.exp(-dt*(3+self.smooth*0.42)))
						local relH=(type(GetGameplayCamRelativeHeading)=='function' and GetGameplayCamRelativeHeading() or 0)
						local relP=(type(GetGameplayCamRelativePitch)=='function' and GetGameplayCamRelativePitch() or 0)
						SetGameplayCamRelativeHeading(relH+dYaw*alpha)
						SetGameplayCamRelativePitch(clamp(relP+dPitch*alpha,-89,89),1.0)
					end
				end
			end
		end
		function GlitchAim:draw()
			if not self.enabled then return end
			if self.showFov then
				B.DrawCircle(sw/2,sh/2,self.fov,false,0.72,0.29,1.0,0.45,1.2,72)
			end
			local cur=self.lockedData or self.hoverData
			if not self.glitchDraw or not cur then return end
			local ped=cur.ped
			if not ped or ped==0 or not optionalNative('DoesEntityExist',false,ped) then return end
			local t=now*0.015
			local pulse=0.65+0.35*math.sin(t*0.7)
			local locked=self.lockedData~=nil
			-- Full-body glowing skeleton contour
			local pts={}
			local boneOk=0
			if type(GetPedBoneCoords)=='function' then
				for idx,bid in ipairs(skeletonBones) do
					local okB,bc=pcall(GetPedBoneCoords,ped,bid,0.0,0.0,0.0)
					if okB and bc and bc.x and bc.y and bc.z then
						local onS,px,py=ESP:project(bc.x,bc.y,bc.z)
						if onS then
							pts[idx]={px,py}
							boneOk=boneOk+1
						end
					end
				end
			end
			if boneOk>=8 then
				for i,pair in ipairs(skeletonPairs) do
					local p1,p2=pts[pair[1]],pts[pair[2]]
					if p1 and p2 then
						local jx=math.sin(t*3.6+i*1.7)*(locked and 2.2 or 1.1)
						local jy=math.cos(t*2.9+i*1.3)*(locked and 1.4 or 0.7)
						-- Outer glow + mid glow + bright glitch core
						B.DrawLine(p1[1],p1[2],p2[1],p2[2],0.68,0.22,1.0,0.22*pulse,7.0)
						B.DrawLine(p1[1],p1[2],p2[1],p2[2],0.45,0.78,1.0,0.45*pulse,3.8)
						B.DrawLine(p1[1]+jx,p1[2]+jy,p2[1]+jx,p2[2]+jy,0.92,0.96,1.0,0.95,1.5)
					end
				end
				if pts[1] then
					local hx,hy=pts[1][1],pts[1][2]
					local hr=(pts[2] and math.max(5,math.abs(pts[2][2]-hy)*0.95)) or 9
					B.DrawCircle(hx,hy,hr+3,false,0.68,0.22,1.0,0.25*pulse,4.0,20)
					B.DrawCircle(hx,hy,hr,false,0.55,0.92,1.0,0.85,1.5,20)
				end
			else
				local onTop,_,topY=ESP:project(cur.pos.x,cur.pos.y,cur.pos.z+0.95)
				local onBot,_,botY=ESP:project(cur.pos.x,cur.pos.y,cur.pos.z-0.95)
				local _,cx,cy=ESP:project(cur.pos.x,cur.pos.y,cur.pos.z)
				if not cx or not cy then cx,cy=cur.sx,cur.sy end
				local boxH=(onTop and onBot) and bound(math.abs(botY-topY),sh*0.04,sh*0.32) or (sh*0.14)
				local boxW=boxH*0.44*(sw/sh)
				local x,y=cx-boxW/2,cy-boxH/2
				for layer=3,1,-1 do
					local pad=layer*2.4
					local jx=math.sin(t*2.7+layer*1.9)*2.0
					local jy=math.cos(t*2.3+layer*1.3)*1.1
					B.DrawRect(x-pad+jx,y-pad+jy,boxW+pad*2,boxH+pad*2,0.68,0.22,1.0,(0.15*(4-layer))*pulse,layer*1.5,4)
				end
			end
			-- Flying horizontal glitch bars across the body
			local onTop,_,topY=ESP:project(cur.pos.x,cur.pos.y,cur.pos.z+0.95)
			local onBot,_,botY=ESP:project(cur.pos.x,cur.pos.y,cur.pos.z-0.95)
			local _,cx,cy=ESP:project(cur.pos.x,cur.pos.y,cur.pos.z)
			if cx and cy then
				local boxH=(onTop and onBot) and bound(math.abs(botY-topY),sh*0.04,sh*0.32) or (sh*0.14)
				local boxW=boxH*0.44*(sw/sh)
				local yTop=cy-boxH/2
				for b=1,4 do
					local u=((t*0.24+b*0.27)%1)
					local barY=yTop+u*boxH
					local barOff=math.sin(t*4.5+b*3.1)*9.0
					local barW=boxW*(0.35+0.4*math.abs(math.cos(t+b)))
					local barX=cx-barW/2+barOff
					B.DrawLine(barX,barY,barX+barW,barY,0.88,0.58,1.0,0.68,1.4)
				end
			end
			-- Flying glitch reticle on target bone
			local rx,ry=cur.sx,cur.sy
			local rSize=11+2.5*math.sin(t*1.2)
			B.DrawCircle(rx,ry,rSize+4,false,0.68,0.22,1.0,0.32*pulse,2.6,24)
			B.DrawCircle(rx,ry,rSize,false,0.45,0.95,1.0,0.92,1.4,24)
			for k=0,3 do
				local ang=t*0.35+k*math.pi/2
				local ca,sa=math.cos(ang),math.sin(ang)
				local jitter=math.sin(t*5.0+k)*2.2
				B.DrawLine(rx+ca*(rSize-3+jitter),ry+sa*(rSize-3+jitter),
					rx+ca*(rSize+6+jitter),ry+sa*(rSize+6+jitter),0.95,0.65,1.0,0.95,1.6)
			end
			B.DrawCircle(rx,ry,2.2,true,1.0,1.0,1.0,0.95,1,12)
		end
	end

	local FreezeTime={
		active=false,
		key=0,
		wasDown=false,
		freezePeds=true,
		freezeVehs=true,
		ghost=true,
		pauseClock=true,
		visualFx=true,
		frozenPeds={},
		frozenVehs={},
		hidden={},
		clockSnap=nil,
		clockPaused=false,
		fxActive=false,
	}
	U.freezeTime=FreezeTime
	function FreezeTime:stop()
		local hadState=self.active or next(self.frozenPeds) or next(self.frozenVehs) or next(self.hidden) or self.clockPaused or self.fxActive
		self.active=false
		if type(FreezeEntityPosition)=='function' then
			local exists=type(DoesEntityExist)=='function'
			for ped in pairs(self.frozenPeds) do
				if not exists or DoesEntityExist(ped) then pcall(FreezeEntityPosition,ped,false) end
			end
			for veh in pairs(self.frozenVehs) do
				if not exists or DoesEntityExist(veh) then pcall(FreezeEntityPosition,veh,false) end
			end
		end
		self.frozenPeds={}
		self.frozenVehs={}
		if type(SetEntityVisible)=='function' then
			local exists=type(DoesEntityExist)=='function'
			for ent in pairs(self.hidden) do
				if not exists or DoesEntityExist(ent) then pcall(SetEntityVisible,ent,true,false) end
			end
		end
		self.hidden={}
		if self.clockPaused and type(PauseClock)=='function' then
			pcall(PauseClock,false)
		end
		self.clockSnap=nil
		self.clockPaused=false
		if self.fxActive and type(ClearTimecycleModifier)=='function' then
			pcall(ClearTimecycleModifier)
		end
		self.fxActive=false
		if hadState then notify('Freeze Time DESACTIVADO') end
	end
	function FreezeTime:start()
		if type(PlayerPedId)~='function' or type(FreezeEntityPosition)~='function' then
			notify('Freeze Time necesita natives de FiveM')
			return
		end
		self.active=true
		self.frozenPeds={}
		self.frozenVehs={}
		if self.pauseClock then
			if type(GetClockHours)=='function' and type(GetClockMinutes)=='function' and type(GetClockSeconds)=='function' then
				self.clockSnap={GetClockHours(),GetClockMinutes(),GetClockSeconds()}
			end
			if type(PauseClock)=='function' then
				pcall(PauseClock,true)
				self.clockPaused=true
			end
		end
		if self.visualFx and type(SetTimecycleModifier)=='function' then
			pcall(SetTimecycleModifier,'spectator5')
			if type(SetTimecycleModifierStrength)=='function' then pcall(SetTimecycleModifierStrength,0.35) end
			self.fxActive=true
		end
		notify('Freeze Time ACTIVADO')
	end
	function FreezeTime:toggle()
		if self.active then self:stop() else self:start() end
	end
	function FreezeTime:pinEntity(ent,cache)
		local snap=cache[ent]
		if not snap then
			local p=type(GetEntityCoords)=='function' and GetEntityCoords(ent) or nil
			if not p or not p.x or not p.y or not p.z then return end
			local h=type(GetEntityHeading)=='function' and GetEntityHeading(ent) or nil
			snap={x=p.x,y=p.y,z=p.z,h=h}
			cache[ent]=snap
		end
		FreezeEntityPosition(ent,true)
		if type(SetEntityVelocity)=='function' then SetEntityVelocity(ent,0.0,0.0,0.0) end
		if type(SetEntityCoordsNoOffset)=='function' then
			SetEntityCoordsNoOffset(ent,snap.x,snap.y,snap.z,false,false,false)
		end
		if snap.h and type(SetEntityHeading)=='function' then SetEntityHeading(ent,snap.h) end
	end
	function FreezeTime:update(suppressed)
		if self.key~=0 and self.key~=controlKeys[166] then
			local down,edge=readInstantKey(self.key)
			local rising=not self.wasDown and (down or edge)
			self.wasDown=down
			if not suppressed and rising and not (type(IsPauseMenuActive)=='function' and IsPauseMenuActive()) then
				self:toggle()
			end
		else
			self.wasDown=false
		end
		if not self.active then return end
		if self.pauseClock then
			if type(PauseClock)=='function' then pcall(PauseClock,true) end
			if self.clockSnap and type(NetworkOverrideClockTime)=='function' then
				pcall(NetworkOverrideClockTime,self.clockSnap[1],self.clockSnap[2],self.clockSnap[3])
			end
		end
		local myPed=type(PlayerPedId)=='function' and PlayerPedId() or 0
		local myVeh=(myPed~=0 and type(GetVehiclePedIsIn)=='function') and GetVehiclePedIsIn(myPed,false) or 0
		local exists=type(DoesEntityExist)=='function'
		if self.ghost and type(SetEntityVisible)=='function' and type(SetEntityLocallyVisible)=='function' then
			if myPed~=0 and (not exists or DoesEntityExist(myPed)) then
				SetEntityVisible(myPed,false,false)
				SetEntityLocallyVisible(myPed)
				self.hidden[myPed]=true
			end
			if myVeh~=0 and (not exists or DoesEntityExist(myVeh)) then
				SetEntityVisible(myVeh,false,false)
				SetEntityLocallyVisible(myVeh)
				self.hidden[myVeh]=true
			end
			for ent in pairs(self.hidden) do
				if ent~=myPed and ent~=myVeh then
					if not exists or DoesEntityExist(ent) then SetEntityVisible(ent,true,false) end
					self.hidden[ent]=nil
				end
			end
		elseif next(self.hidden) and type(SetEntityVisible)=='function' then
			for ent in pairs(self.hidden) do
				if not exists or DoesEntityExist(ent) then SetEntityVisible(ent,true,false) end
			end
			self.hidden={}
		end
		if self.freezePeds then
			if type(GetActivePlayers)=='function' and type(GetPlayerPed)=='function' then
				local me=type(PlayerId)=='function' and PlayerId() or -1
				local ok,list=pcall(GetActivePlayers)
				if ok and type(list)=='table' then
					for _,pid in ipairs(list) do
						if pid~=me then
							local p=GetPlayerPed(pid)
							if p~=0 and p~=myPed and (not exists or DoesEntityExist(p)) then
								self:pinEntity(p,self.frozenPeds)
							end
						end
					end
				end
			end
			if type(GetGamePool)=='function' then
				local ok,pool=pcall(GetGamePool,'CPed')
				if ok and type(pool)=='table' then
					for _,p in ipairs(pool) do
						if p~=0 and p~=myPed and (not exists or DoesEntityExist(p)) then
							self:pinEntity(p,self.frozenPeds)
						end
					end
				end
			end
		end
		if self.freezeVehs and type(GetGamePool)=='function' then
			local ok,pool=pcall(GetGamePool,'CVehicle')
			if ok and type(pool)=='table' then
				for _,veh in ipairs(pool) do
					if veh~=0 and veh~=myVeh and (not exists or DoesEntityExist(veh)) then
						self:pinEntity(veh,self.frozenVehs)
					end
				end
			end
		end
	end

	-- Local destination picker. Never creates an entity or takes network control.
	local Warp={enabled=false,key=0x58,range=80,height=0,enterVehicle=true,down=false,
		rightDown=false,keyBlocked=false,point=nil,normal=nil,entity=nil,pending=nil,
		valid=false,queued=nil,warned=false,pointDist=nil,targetKind=nil,lockAt=nil,
		lastPosition=nil,effectAt=nil}
	U.warp=Warp
	local function warpSound(name)
		if type(PlaySoundFrontend)=='function' then
			pcall(PlaySoundFrontend,-1,name,'HUD_FRONTEND_DEFAULT_SOUNDSET',true)
		end
	end
	local function warpTeleport(ped,x,y,z,heading)
		if Bypass and Bypass.cloakTeleport and Bypass:cloakTeleport(ped,x,y,z,heading) then return true end
		SetEntityCoords(ped,x,y,z,false,false,false,false)
		if heading and type(SetEntityHeading)=='function' then SetEntityHeading(ped,heading) end
		return false
	end
	local function warpColor(t)
		local k=.5+.5*math.sin(t*1.35)
		return .62+.30*k,.34+.46*k,1
	end
	local function warpBasis(nx,ny,nz)
		local len=math.sqrt(nx*nx+ny*ny+nz*nz)
		if len<1e-6 then nx,ny,nz=0,0,1;len=1 end
		nx,ny,nz=nx/len,ny/len,nz/len
		local ax,ay,az=0,0,1
		if math.abs(nz)>.9 then ax,ay,az=1,0,0 end
		local ux,uy,uz=ny*az-nz*ay,nz*ax-nx*az,nx*ay-ny*ax
		local ul=math.sqrt(ux*ux+uy*uy+uz*uz)
		if ul<1e-6 then ux,uy,uz=1,0,0;ul=1 end
		ux,uy,uz=ux/ul,uy/ul,uz/ul
		local vx,vy,vz=ny*uz-nz*uy,nz*ux-nx*uz,nx*uy-ny*ux
		return nx,ny,nz,ux,uy,uz,vx,vy,vz
	end
	function Warp:available()
		for _,id in ipairs({'PlayerPedId','GetVehiclePedIsIn','GetGameplayCamCoord',
			'GetGameplayCamRot','StartShapeTestLosProbe','GetShapeTestResult',
			'SetEntityCoords','DisableControlAction','DisablePlayerFiring','PlayerId'}) do
			if type(_G[id])~='function' then return false,id end
		end
		return true
	end
	function Warp:clear()
		self.point=nil
		self.normal=nil
		self.entity=nil
		self.pending=nil
		self.valid=false
		self.queued=nil
		self.pointDist=nil
		self.targetKind=nil
		self.lockAt=nil
	end
	function Warp:screenPoint(x,y,z)
		local p={sx=x,sy=y,sz=z}
		if type(H.worldToScreen)=='function' then
			local ok,on,px,py=pcall(H.worldToScreen,x,y,z)
			if ok and on and type(px)=='number' and type(py)=='number' and px==px and py==py
				and math.abs(px)<1e7 and math.abs(py)<1e7 then
				p.x,p.y=px,py
			end
		end
		return p
	end
	function Warp:segment(p,q,r,g,b,a,width)
		if not p or not q then return end
		if p.x and q.x then
			B.DrawLine(p.x,p.y,q.x,q.y,r,g,b,a,width or 1)
		elseif type(DrawLine)=='function' then
			DrawLine(p.sx,p.sy,p.sz,q.sx,q.sy,q.sz,
				math.floor(bound(r,0,1)*255+.5),math.floor(bound(g,0,1)*255+.5),
				math.floor(bound(b,0,1)*255+.5),math.floor(bound(a,0,1)*255+.5))
		end
	end
	function Warp:face(p,q,r0,s,r,g,b,a)
		if type(DrawPoly)~='function' then return end
		local ri,gi,bi=math.floor(bound(r,0,1)*255+.5),math.floor(bound(g,0,1)*255+.5),math.floor(bound(b,0,1)*255+.5)
		local ai=math.floor(bound(a,0,255)+.5)
		local function tri(m,n,o)
			DrawPoly(m.sx,m.sy,m.sz,n.sx,n.sy,n.sz,o.sx,o.sy,o.sz,ri,gi,bi,ai)
		end
		tri(p,q,r0);tri(p,r0,s)
	end
	function Warp:drawHologram(pt,n,t)
		local nx,ny,nz,ux,uy,uz,vx,vy,vz=warpBasis(n.x,n.y,n.z)
		local cr,cg,cb=warpColor(t)
		local function point(cu,cv,cn,worldZ)
			return self:screenPoint(
				pt.x+ux*cu+vx*cv+nx*cn,
				pt.y+uy*cu+vy*cv+ny*cn,
				pt.z+uz*cu+vz*cv+nz*cn+(worldZ or 0))
		end
		-- Rotating energy rings that hug the impacted surface.
		local ring,segs={},24
		local spin=t*.75
		for i=1,segs do
			local ang=spin+(i-1)/segs*math.pi*2
			local radius=.46+.055*math.sin(t*3.4+(i-1)*.55)
			ring[i]=point(math.cos(ang)*radius,math.sin(ang)*radius,.045,.02)
		end
		for i=1,segs do
			local k=.55+.45*math.sin(t*2.2+i*.4)
			self:segment(ring[i],ring[i%segs+1],cr*.75+.25*k,cg*.75+.25*k,cb,.42+.38*k,1.25)
		end
		local inner,segs2={},16
		local spin2=-t*1.25
		for i=1,segs2 do
			local ang=spin2+(i-1)/segs2*math.pi*2
			local radius=.29+.025*math.sin(t*5+i)
			inner[i]=point(math.cos(ang)*radius,math.sin(ang)*radius,.05,.03)
		end
		for i=1,segs2 do
			self:segment(inner[i],inner[i%segs2+1],cr*.8+.2,cg*.8+.2,cb,.34,1)
		end
		-- Tapered light cage rising along the surface normal.
		local topH=1.15+.08*math.sin(t*2.6)
		local cageBottom,cageTop={},{}
		for i=0,3 do
			local ang=t*.42+i*math.pi/2+math.pi/4
			local bx,bz=math.cos(ang)*.32,math.sin(ang)*.32
			local tx,tz=math.cos(ang)*.12,math.sin(ang)*.12
			cageBottom[i+1]=point(bx,bz,.05,.02)
			cageTop[i+1]=point(tx,tz,topH,0)
			self:segment(cageBottom[i+1],cageTop[i+1],cr,cg,cb,.38,1.1)
		end
		for i=1,4 do
			local j=i%4+1
			self:segment(cageTop[i],cageTop[j],cr,cg,cb,.56,1.2)
		end
		-- Floating wireframe cube with translucent faces.
		local bob=.06*math.sin(t*2.4)
		local size=.23
		local angle=t*.9
		local ca,sa=math.cos(angle),math.sin(angle)
		local corners={}
		for i=0,7 do
			local lx=(i%4<2) and -size or size
			local ly=(i%4==0 or i%4==3) and -size or size
			local lz=(i<4) and -size or size
			local rx,ry=lx*ca-ly*sa,lx*sa+ly*ca
			corners[i+1]=point(rx,ry,.62+bob+lz,0)
		end
		local faces={
			{1,2,3,4,18},{5,6,7,8,46},{1,2,6,5,22},{2,3,7,6,28},
			{3,4,8,7,22},{4,1,5,8,18},
		}
		for _,f in ipairs(faces) do
			self:face(corners[f[1]],corners[f[2]],corners[f[3]],corners[f[4]],cr*.55,cg*.55,cb,f[5])
		end
		local edges={{1,2},{2,3},{3,4},{4,1},{5,6},{6,7},{7,8},{8,5},
			{1,5},{2,6},{3,7},{4,8}}
		for _,e in ipairs(edges) do
			self:segment(corners[e[1]],corners[e[2]],cr*.72+.28,cg*.72+.28,cb,.92,1.6)
		end
		for i=1,8 do
			local c=corners[i]
			if c.x then B.DrawCircle(c.x,c.y,i==1 and 2.2 or (i==5 and 2.6 or 1.5),true,1,1,1,.9,1,12) end
		end
		-- Orbiting sparks around the target.
		for i=1,10 do
			local ang=t*(.9+(i%3)*.25)+i*2.399
			local radius=.55+.15*math.sin(t*2+i)
			local h=.15+.85*(.5+.5*math.sin(t*1.6+i*1.7))
			local spark=point(math.cos(ang)*radius,math.sin(ang)*radius,h,0)
			if spark.x then
				B.DrawCircle(spark.x,spark.y,1.4,true,cr,cg,cb,.72,1,8)
			end
		end
		return point(0,0,.62+bob+size+.18,0)
	end
	function Warp:vehicleSpace(veh)
		local right,forward,up,pos
		if type(GetEntityMatrix)=='function' then
			local ok,rr,ff,uu,pp=pcall(GetEntityMatrix,veh)
			if ok and rr and ff and uu and pp and rr.x and ff.x and uu.x and pp.x then
				right={x=rr.x,y=rr.y,z=rr.z}
				forward={x=ff.x,y=ff.y,z=ff.z}
				up={x=uu.x,y=uu.y,z=uu.z}
				pos={x=pp.x,y=pp.y,z=pp.z}
			end
		end
		if not pos then
			if type(GetEntityCoords)~='function' then return nil end
			local ok,p=pcall(GetEntityCoords,veh)
			if not ok or not p or not p.x then return nil end
			local heading=0
			if type(GetEntityHeading)=='function' then
				local okh,h=pcall(GetEntityHeading,veh)
				if okh and type(h)=='number' then heading=h end
			end
			local a=math.rad(heading)
			local c,s=math.cos(a),math.sin(a)
			right={x=c,y=s,z=0}
			forward={x=-s,y=c,z=0}
			up={x=0,y=0,z=1}
			pos={x=p.x,y=p.y,z=p.z}
		end
		local lo,hi
		if type(GetModelDimensions)=='function' and type(GetEntityModel)=='function' then
			local ok,a,b=pcall(function() return GetModelDimensions(GetEntityModel(veh)) end)
			if ok and a and b and a.x and b.x and b.x>a.x and b.y>a.y and b.z>a.z then
				lo={x=a.x,y=a.y,z=a.z}
				hi={x=b.x,y=b.y,z=b.z}
			end
		end
		if not lo then
			lo,hi={x=-1,y=-2.25,z=-.72},{x=1,y=2.25,z=.85}
		end
		local function toWorld(lx,ly,lz)
			return self:screenPoint(
				pos.x+right.x*lx+forward.x*ly+up.x*lz,
				pos.y+right.y*lx+forward.y*ly+up.y*lz,
				pos.z+right.z*lx+forward.z*ly+up.z*lz)
		end
		return toWorld,lo,hi,pos,right,forward,up
	end
	function Warp:wheelPositions(veh)
		local list={}
		if type(GetEntityBoneIndexByName)~='function' or type(GetWorldPositionOfEntityBone)~='function' then return list end
		for _,name in ipairs({'wheel_lf','wheel_rf','wheel_lr','wheel_rr','wheel_lm','wheel_rm'}) do
			local ok,idx=pcall(GetEntityBoneIndexByName,veh,name)
			if ok and type(idx)=='number' and idx~=-1 then
				local okp,p=pcall(GetWorldPositionOfEntityBone,veh,idx)
				if okp and p and p.x then list[#list+1]={x=p.x,y=p.y,z=p.z} end
			end
		end
		return list
	end
	function Warp:isVehicle(entity)
		if not entity or entity==0 then return false end
		if type(DoesEntityExist)=='function' then
			local ok,alive=pcall(DoesEntityExist,entity)
			if not ok or not alive then return false end
		end
		if type(IsEntityAVehicle)=='function' then
			local ok,v=pcall(IsEntityAVehicle,entity)
			if ok and (v==true or v==1) then return true end
		end
		if type(GetEntityModel)=='function' and type(IsModelAVehicle)=='function' then
			local ok,m=pcall(GetEntityModel,entity)
			if ok and m and m~=0 then
				local ok2,v=pcall(IsModelAVehicle,m)
				if ok2 then return v==true or v==1 end
			end
		end
		return false
	end
	function Warp:resolveVehicle(pt,entity)
		if self:isVehicle(entity) then return entity end
		if not pt or type(GetClosestVehicle)~='function' then return nil end
		local ok,veh=pcall(GetClosestVehicle,pt.x,pt.y,pt.z,1.7,0,70)
		if ok and self:isVehicle(veh) then return veh end
		return nil
	end
	function Warp:carWidth(u,hw)
		-- Footprint half-width along the body length (u in -1..1): tapered
		-- bumpers, widest at the doors and a bulge over the wheel arches.
		local a=math.min(1,math.abs(u))
		local cap=math.sqrt(math.max(0,1-a^4))
		local taper=1-.17*a*a
		local arch=1+.055*math.exp(-((a-.43)/.19)^2)
		return hw*math.max(.025,cap*taper*arch)
	end
	function Warp:roofProfile(u)
		-- Side-view silhouette: low hood/trunk ends and a flat cabin roof.
		local a=math.abs(u)
		if a<=.30 then return 1 end
		if a<=.80 then return 1-.60*((a-.30)/.50)^1.25 end
		return .40-.08*((a-.80)/.20)
	end
	function Warp:carLoop(hw,hl,radius,per)
		-- Car silhouette, not a box: rounded bumpers, tapered hood/trunk and
		-- wider wheel-arch shoulders. Radius is kept only for API compatibility.
		local pts={}
		local steps=math.max(14,per or 18)
		for i=0,steps do
			local u=-1+2*i/steps
			pts[#pts+1]={x=self:carWidth(u,hw),y=u*hl}
		end
		for i=steps-1,1,-1 do
			local u=-1+2*i/steps
			pts[#pts+1]={x=-self:carWidth(u,hw),y=u*hl}
		end
		return pts
	end
	function Warp:drawVehicleHologram(veh,t)
		if not veh or veh==0 then return nil end
		if type(DoesEntityExist)=='function' then
			local ok,alive=pcall(DoesEntityExist,veh)
			if not ok or not alive then return nil end
		end
		local toWorld,lo,hi,pos,right,forward,up=self:vehicleSpace(veh)
		if not toWorld then return nil end
		local cr,cg,cb=warpColor(t*1.4+.35)
		local r,g,b=.32+.68*cr,.62+.38*cg,.72+.28*cb
		local function mix(v,to,k) return v+(to-v)*k end
		local function flick(seed,rate)
			local a=.56+.34*math.sin(t*(rate or 12.7)+seed)
			local g1=math.sin(t*43.1+seed*5.7)*math.sin(t*9.3+seed*2.1)
			if g1>.72 then a=a*.16 end
			return clamp(a,0,1)
		end
		local midX,midY=(lo.x+hi.x)*.5,(lo.y+hi.y)*.5
		local halfW=(hi.x-lo.x)*.5+.07
		local halfL=(hi.y-lo.y)*.5+.07
		local z0=lo.z+.05
		local height=math.max(.45,hi.z-lo.z)
		local corner=math.min(halfW,halfL)*.56
		local function loopLine(pts,z,alpha,width,seed)
			local n=#pts
			for i=1,n do
				local p,q=pts[i],pts[i%n+1]
				local wave=.55+.45*math.sin(i/n*math.pi*8-t*4.2+seed)
				local aa=alpha*flick(seed+i*.71,9.1)*wave
				local white=.42*wave
				self:segment(toWorld(midX+p.x,midY+p.y,z),toWorld(midX+q.x,midY+q.y,z),
					mix(r,1,white),mix(g,1,white),mix(b,1,white),aa,width)
			end
		end
		-- Car-shaped contours hug the real body footprint: no box, no hitbox,
		-- no vertical cage bars. Upper scan slices shrink toward the cabin.
		local basePts=self:carLoop(halfW,halfL,corner,18)
		local outerPts=self:carLoop(halfW+.13,halfL+.13,corner,18)
		loopLine(outerPts,z0+.04,.26,1.1,2.3)
		loopLine(basePts,z0+.11,.96,2.2,0)
		loopLine(basePts,z0+.26,.42,1.2,1.4)
		-- Side-view wireframe: hood, windshield, roof and trunk lines on both
		-- flanks so the hologram reads as a car body, not a cube.
		for side=-1,1 do
			local prevTop,prevBelt
			local segs=28
			for i=0,segs do
				local u=-1+2*i/segs
				local x=side*(self:carWidth(u,halfW)*.97)
				local y=u*halfL
				local prof=self:roofProfile(u)
				local topP=toWorld(midX+x,midY+y,z0+.14+height*prof*.92)
				local beltP=toWorld(midX+x,midY+y,z0+.16+height*.05*prof)
				if prevTop then
					local aa=.70*flick(side*1.7+i*.33,9.7)
					self:segment(prevTop,topP,mix(r,1,.34),mix(g,1,.34),mix(b,1,.34),aa,1.55)
					self:segment(prevBelt,beltP,r,g,b,.34*flick(side*2.3+i*.41,11.3),1)
				end
				prevTop,prevBelt=topP,beltP
			end
		end
		-- Roof rails and crossbars over the cabin.
		local roofZ=z0+.14+height*.92
		local roofSegs=10
		local roofLeft,roofRight={},{}
		for i=0,roofSegs do
			local u=-.32+.64*i/roofSegs
			local rx=self:carWidth(u,halfW)*.70
			local ry=u*halfL
			roofLeft[i+1]=toWorld(midX+rx,midY+ry,roofZ+.015)
			roofRight[i+1]=toWorld(midX-rx,midY+ry,roofZ+.015)
		end
		for i=1,roofSegs do
			local aa=.58*flick(i*.55,10.9)
			self:segment(roofLeft[i],roofLeft[i+1],mix(r,1,.32),mix(g,1,.32),mix(b,1,.32),aa,1.5)
			self:segment(roofRight[i],roofRight[i+1],mix(r,1,.32),mix(g,1,.32),mix(b,1,.32),aa,1.5)
		end
		for i=1,roofSegs,3 do
			self:segment(roofLeft[i],roofRight[i],r,g,b,.42*flick(i*1.3,10.3),1.2)
		end
		for k=0,3 do
			local phase=(t*.34+k/4)%1
			local z=z0+.16+(height-.16)*phase
			local wscale=1-.24*phase
			local lscale=1-.05*phase
			local pts=self:carLoop(math.max(.2,halfW*wscale),math.max(.2,halfL*lscale),corner,12)
			local fade=.64*math.sin(phase*math.pi)
			if fade>.02 then loopLine(pts,z,fade,1.6,k*2.4) end
		end
		local wheels=self:wheelPositions(veh)
		local wr=clamp(height*.23,.25,.46)
		if #wheels==0 then
			local wx=math.max(.2,halfW-.34)
			local wy=math.max(.3,halfL-.74)
			for _,c in ipairs({{-wx,wy},{wx,wy},{-wx,-wy},{wx,-wy}}) do
				local wp=toWorld(midX+c[1],midY+c[2],lo.z+wr)
				wheels[#wheels+1]={x=wp.sx,y=wp.sy,z=wp.sz}
			end
		end
		for wi,wp in ipairs(wheels) do
			local seed=wi*3.7
			local baseAlpha=flick(seed,13.3)
			local function wheelPoint(ang,rad)
				local ca,sa=math.cos(ang)*rad,math.sin(ang)*rad
				return self:screenPoint(
					wp.x+forward.x*ca+up.x*sa,
					wp.y+forward.y*ca+up.y*sa,
					wp.z+forward.z*ca+up.z*sa)
			end
			for ring=1,2 do
				local rad=wr*(ring==1 and 1 or .66)
				local segs=ring==1 and 14 or 10
				local spin=t*(ring==1 and 1.5 or -2.1)+seed
				for s=0,segs-1 do
					local a0=spin+s/segs*math.pi*2
					local a1=spin+(s+1)/segs*math.pi*2
					local dash=.35+.65*math.abs(math.sin(s*1.7-t*7.5+seed))
					local aa=baseAlpha*dash*(ring==1 and .92 or .46)
					self:segment(wheelPoint(a0,rad),wheelPoint(a1,rad),r,g,b,aa,ring==1 and 1.8 or 1.1)
				end
			end
			local hub=self:screenPoint(wp.x,wp.y,wp.z)
			if hub.x then
				B.DrawCircle(hub.x,hub.y,1.7+baseAlpha*1.5,true,1,1,1,.55*baseAlpha,1,10)
				B.DrawCircle(hub.x,hub.y,7+2.5*math.sin(t*6+seed),false,r,g,b,.18*baseAlpha,1,18)
			end
		end
		local top=hi.z+.52
		return self:screenPoint(
			pos.x+up.x*top,
			pos.y+up.y*top,
			pos.z+up.z*top)
	end
	function Warp:drawTag(px,py,pt,t,kind)
		local cr,cg,cb=warpColor(t)
		local dist=self.pointDist or 0
		local title=('%.1f m  //  %s'):format(dist,kind or 'SUPERFICIE')
		local coords=('X %.1f   Y %.1f   Z %.1f'):format(pt.x,pt.y,pt.z)
		local w=math.max(B.textWidth(title,11,'menu'),B.textWidth(coords,9,'bold'))+20
		local h=36
		local x=math.floor(clamp(px-w/2,6,math.max(6,sw-w-6)))
		local y=math.floor(clamp(py-h-20,6,math.max(6,sh-h-6)))
		B.DrawLine(px,py+18,px,y+h+2,cr,cg,cb,.5,1.2)
		local lock=clamp((now-(self.lockAt or now))/180,0,1)
		local size=18+8*(1-lock)+2*math.sin(t*5)
		for _,sx in ipairs({-1,1}) do
			for _,sy in ipairs({-1,1}) do
				local xx,yy=px+sx*size,py+sy*size
				B.DrawLine(xx,yy,xx-sx*9,yy,cr,cg,cb,.95,1.6)
				B.DrawLine(xx,yy,xx,yy-sy*9,cr,cg,cb,.95,1.6)
			end
		end
		B.DrawCircle(px,py,2.2+1.4*math.sin(t*7)^2,true,1,1,1,.95,1,16)
		Paint.cutRect(x,y,w,h,5,{.02,.016,.038},.84)
		Paint.cutOutline(x,y,w,h,5,{cr,cg,cb},.72)
		B.DrawText(x+10,y+5,title,11,1,1,1,1,'menu')
		B.DrawText(x+10,y+20,coords,9,.66,.74,.9,.9,'bold')
	end
	function Warp:drawReticle(t,hasPoint)
		local cx,cy=sw/2,sh/2
		local cr,cg,cb=warpColor(t+.8)
		local base=hasPoint and 9 or 15
		local spin=t*(hasPoint and -.8 or 1.7)
		for k=0,3 do
			local a0=spin+k*math.pi/2+math.pi*.18
			local a1=a0+math.pi*.28
			for s=0,5 do
				local aa=a0+(a1-a0)*s/5
				local ab=a0+(a1-a0)*(s+1)/5
				B.DrawLine(cx+base*math.cos(aa),cy+base*math.sin(aa),
					cx+base*math.cos(ab),cy+base*math.sin(ab),cr,cg,cb,.85,1.4)
			end
		end
		for k=0,3 do
			local a=k*math.pi/2+math.pi/4
			B.DrawLine(cx+math.cos(a)*(base+3),cy+math.sin(a)*(base+3),
				cx+math.cos(a)*(base+8),cy+math.sin(a)*(base+8),cr,cg,cb,.55,1)
		end
		B.DrawCircle(cx,cy,hasPoint and 1.9 or 2.4,true,1,1,1,.95,1,16)
		if not hasPoint then
			local pulse=1-math.abs(math.sin(t*2.6))*.28
			B.DrawCircle(cx,cy,15*pulse,false,cr,cg,cb,.3,1,32)
		end
	end
	function Warp:drawHud(t,hasPoint)
		local w,h=356,64
		local x=math.floor((sw-w)*.5)
		local y=math.floor(sh-112)
		local cr,cg,cb=warpColor(t)
		Paint.cutRect(x+2,y+5,w,h,7,{0,0,0},.32)
		Paint.cutRect(x,y,w,h,7,{.025,.02,.045},.88)
		Paint.cutOutline(x,y,w,h,7,{cr,cg,cb},.72)
		local cx,cy=x+34,y+h/2
		local spin=t*(hasPoint and 1.2 or 2.4)
		B.DrawCircle(cx,cy,13,false,cr,cg,cb,.3,1,32)
		for k=0,2 do
			local a0=spin+k*math.pi*2/3
			local a1=a0+math.pi*.5
			for s=0,6 do
				local aa=a0+(a1-a0)*s/6
				local ab=a0+(a1-a0)*(s+1)/6
				B.DrawLine(cx+13*math.cos(aa),cy+13*math.sin(aa),
					cx+13*math.cos(ab),cy+13*math.sin(ab),cr,cg,cb,.9,1.6)
			end
		end
		B.DrawCircle(cx,cy,hasPoint and 4.2 or 2.2,true,1,1,1,.95,1,16)
		if hasPoint then
			B.DrawCircle(cx,cy,18+2*math.sin(t*5),false,cr,cg,cb,.22,1,32)
		end
		B.DrawText(x+58,y+9,'CLICK WARP',10,cr,cg,cb,.95,'bold')
		local status,sr,sg,sb
		if self.queued then
			status='FIJANDO OBJETIVO...';sr,sg,sb=1,.82,.45
		elseif hasPoint then
			status=self.targetKind and ('OBJETIVO FIJADO  //  '..self.targetKind) or 'OBJETIVO FIJADO'
			sr,sg,sb=1,1,1
		elseif self.pending then
			status='TRAZANDO RAYO...';sr,sg,sb=.72,.78,.92
		else
			status='ESCANEANDO SUPERFICIE...';sr,sg,sb=.72,.78,.92
		end
		B.DrawText(x+58,y+24,status,12,sr,sg,sb,1,'menu')
		if hasPoint then
			local dtxt=('%.1f m'):format(self.pointDist or 0)
			local tw=B.textWidth(dtxt,17,'bold')
			B.DrawText(x+w-13-tw,y+7,dtxt,17,1,1,1,1,'bold')
			local coords=('X %.1f   Y %.1f   Z %.1f'):format(self.point.x,self.point.y,self.point.z)
			local cw=B.textWidth(coords,9,'bold')
			B.DrawText(x+w-13-cw,y+30,coords,9,.66,.74,.9,.9,'bold')
		else
			local tw=B.textWidth('--- m',17,'bold')
			B.DrawText(x+w-13-tw,y+7,'--- m',17,.55,.6,.75,.65,'bold')
		end
		local hint=hasPoint
			and (self.targetKind=='VEHICULO'
				and 'LMB VIAJAR   |   RMB CANCELAR   |   HOLOGRAMA CARROCERIA'
				or ('LMB VIAJAR   |   RMB CANCELAR   |   ALTURA +'..tostring(self.height or 0)..'m'))
			or ('MANTEN '..instantKeyName(self.key)..'   |   APUNTA A UNA SUPERFICIE')
		B.DrawText(x+14,y+h-15,hint,9,.58,.52,.72,.95,'bold')
		local barW=(w-20)*(.15+.85*math.abs(math.sin(t*2.2)))
		B.DrawRectFilled(x+10,y+h-3,barW,1.2,cr,cg,cb,.9,0)
		if self.queued then
			local remain=clamp((self.queued-now)/350,0,1)
			B.DrawRectFilled(x+10,y+1,(w-20)*remain,1.4,1,.82,.45,.85,0)
		end
	end
	function Warp:drawEffects(t)
		if not self.effectAt then return end
		local age=now-self.effectAt
		if age<0 or age>520 then self.effectAt=nil;return end
		local k=clamp(age/520,0,1)
		local cr,cg,cb=warpColor(t)
		B.DrawRectFilled(0,0,sw,sh,.45,.25,1,.14*(1-k)^2,0)
		local cx,cy=sw/2,sh/2
		for i=1,3 do
			local kk=clamp(k*1.25-(i-1)*.12,0,1)
			if kk>0 then
				B.DrawCircle(cx,cy,26+kk*sw*.22,false,cr,cg,cb,(1-kk)*.7,1.2,64)
			end
		end
		for i=0,11 do
			local a=i/12*math.pi*2+t*.3
			local inner=26+k*sw*.10
			local outer=inner+18*(1-k)
			B.DrawLine(cx+math.cos(a)*inner,cy+math.sin(a)*inner,
				cx+math.cos(a)*outer,cy+math.sin(a)*outer,1,1,1,.72*(1-k),1.4)
		end
		local alpha=clamp((270-age)/270,0,1)
		if alpha>0 then
			local msg='SALTO COMPLETADO'
			local w=B.textWidth(msg,11,'bold')+34
			local x=math.floor((sw-w)*.5)
			local y=math.floor(sh/2+56)
			Paint.cutRect(x,y,w,26,6,{.02,.015,.04},.82*alpha)
			Paint.cutOutline(x,y,w,26,6,{cr,cg,cb},.75*alpha)
			B.DrawText(x+17,y+7,msg,11,cr,cg,cb,alpha,'bold')
		end
	end
	function Warp:back()
		local p=self.lastPosition
		if not p then notify('Click Warp: no hay punto anterior.');return end
		local ped=type(PlayerPedId)=='function' and PlayerPedId() or 0
		if ped==0 or type(SetEntityCoords)~='function' then
			notify('Click Warp: posicion no disponible.');return
		end
		warpTeleport(ped,p.x,p.y,p.z,p.heading)
		self.lastPosition=nil
		self.effectAt=now
		warpSound('BACK')
		notify('Click Warp: punto anterior restaurado')
	end
	function Warp:update(suppressed)
		local t=now*.001
		local mouse,edge=readInstantKey(1)
		local clickNow=not self.down and (mouse or edge)
		self.down=mouse
		local keyDown=readInstantKey(self.key)
		local rightDown=readInstantKey(2)
		if self.keyBlocked and not keyDown then self.keyBlocked=false end
		if keyDown and not self.keyBlocked and rightDown and not self.rightDown then
			self.keyBlocked=true
			self:clear()
			notify('Click Warp cancelado')
		end
		self.rightDown=rightDown
		local active=not suppressed and self.enabled and self.key~=controlKeys[166]
			and keyDown and not self.keyBlocked
		if active and type(IsPauseMenuActive)=='function' and IsPauseMenuActive() then active=false end
		if self.pending then
			local state,hit,point,normal,entity=GetShapeTestResult(self.pending)
			if state~=1 or now-(self.rayT or 0)>380 then
				self.pending=nil
				if self.valid and state==2 and (hit==true or hit==1) and point then
					local changed=not self.point or math.abs(self.point.x-point.x)
						+math.abs(self.point.y-point.y)+math.abs(self.point.z-point.z)>.05
					self.point=point
					self.normal=normal or {x=0,y=0,z=1}
					self.entity=entity
					local vehicle=self:resolveVehicle(point,entity)
					if vehicle then self.entity=vehicle end
					if changed then
						self.lockAt=now
						self.targetKind=vehicle and 'VEHICULO'
							or ((entity and entity~=0) and 'ENTIDAD' or 'SUPERFICIE')
					end
					if self.cam then
						local dx,dy,dz=point.x-self.cam.x,point.y-self.cam.y,point.z-self.cam.z
						self.pointDist=math.sqrt(dx*dx+dy*dy+dz*dz)
					end
				elseif state==2 then
					self.point=nil
					self.normal=nil
					self.entity=nil
					self.pointDist=nil
					self.targetKind=nil
					self.lockAt=nil
					if self.queued then
						self.queued=nil
						if active then notify('No hay superficie dentro del alcance.') end
					end
				end
			end
		end
		if not active then
			self:clear()
			self:drawEffects(t)
			return
		end
		DisableControlAction(0,24,true)
		DisableControlAction(0,257,true)
		DisablePlayerFiring(PlayerId(),true)
		if type(IsDisabledControlJustPressed)=='function' then
			clickNow=clickNow or IsDisabledControlJustPressed(0,24)==true
		end
		local ped=PlayerPedId()
		if not ped or ped==0 or GetVehiclePedIsIn(ped,false)~=0
			or (type(IsEntityDead)=='function' and IsEntityDead(ped)) then
			if not self.warned then notify('Click Warp solo funciona a pie.') end
			self.warned=true
			self:clear()
			self:drawEffects(t)
			return
		end
		self.warned=false
		if self.queued and now>self.queued then self.queued=nil end
		if self.point and (clickNow or self.queued) then
			local p=self.point
			local n=self.normal or {x=0,y=0,z=1}
			local targetEntity=self.entity
			if type(GetEntityCoords)=='function' then
				local here=GetEntityCoords(ped)
				if here then
					self.lastPosition={x=here.x,y=here.y,z=here.z,
						heading=type(GetEntityHeading)=='function' and GetEntityHeading(ped) or 0}
				end
			end
			self:clear()
			if self.enterVehicle and targetEntity and targetEntity~=0
				and self:isVehicle(targetEntity)
				and type(IsVehicleSeatFree)=='function' and type(SetPedIntoVehicle)=='function' then
				local maxSeats=type(GetVehicleMaxNumberOfPassengers)=='function'
					and GetVehicleMaxNumberOfPassengers(targetEntity) or 3
				local freeSeat
				for seat=-1,maxSeats-1 do
					if IsVehicleSeatFree(targetEntity,seat,false) then freeSeat=seat;break end
				end
				if freeSeat~=nil then
					if type(ClearPedTasksImmediately)=='function' then ClearPedTasksImmediately(ped) end
					SetPedIntoVehicle(ped,targetEntity,freeSeat)
					self.effectAt=now
					warpSound('SELECT')
					self:drawEffects(t)
					return
				end
				notify('Vehículo lleno; teletransportado fuera.')
			end
			local ox,oy,oz=n.x*0.5,n.y*0.5,math.max(0.05,n.z*0.5)
			warpTeleport(ped,p.x+ox,p.y+oy,p.z+oz+(self.height or 0),nil)
			self.effectAt=now
			warpSound('SELECT')
			self:drawEffects(t)
			return
		end
		if not self.pending then
			local cam,rot=GetGameplayCamCoord(),GetGameplayCamRot(2)
			self.cam={x=cam.x,y=cam.y,z=cam.z}
			local pitch,yaw=math.rad(rot.x),math.rad(rot.z)
			local dx=-math.sin(yaw)*math.cos(pitch)
			local dy=math.cos(yaw)*math.cos(pitch)
			local dz=math.sin(pitch)
			local d=self.range
			local handle=StartShapeTestLosProbe(cam.x,cam.y,cam.z,cam.x+dx*d,cam.y+dy*d,cam.z+dz*d,-1,ped,4)
			if handle and handle~=0 then
				self.pending=handle
				self.valid=true
				self.rayT=now
			end
		end
		if clickNow then
			if self.pending and self.valid then
				self.queued=now+350
			else
				notify('Apunta a una superficie dentro del alcance.')
			end
		end
		self:drawReticle(t,self.point~=nil)
		if self.point then
			local anchor
			local veh=self.entity
			if self.targetKind=='VEHICULO' and veh and veh~=0 and self:isVehicle(veh) then
				anchor=self:drawVehicleHologram(veh,t)
			end
			if not anchor then
				anchor=self:drawHologram(self.point,self.normal or {x=0,y=0,z=1},t)
			end
			if anchor and anchor.x then self:drawTag(anchor.x,anchor.y,self.point,t,self.targetKind) end
		end
		self:drawHud(t,self.point~=nil)
		self:drawEffects(t)
	end

	-- Outfit clone: snapshots components, props, head data and attached back items,
	-- applies them to the local ped and restores the previous look on demand.
	local Outfit={
		cloned=false,current=nil,original=nil,
		slot=1,slots={'Slot 1','Slot 2','Slot 3'},
		prefix='k0.crystal.one.v1.outfit.',mem={},
		clonedObjects={},pendingSpawns={},scan=nil,
	}
	U.outfit=Outfit
	local function outfitNum(v)
		v=tonumber(v)
		if not v or v~=v or v==math.huge or v==-math.huge then return 0 end
		return v
	end
	local function outfitInt(v,lo,hi,default)
		v=tonumber(v)
		if not v or v~=v then return default end
		v=math.floor(v+.5)
		if lo and v<lo then v=lo end
		if hi and v>hi then v=hi end
		return v
	end
	local function outfitLine(s)
		s=cleanLabel(tostring(s or '')):gsub('[%c]',' '):gsub('%s+',' ')
		if #s>32 then s=s:sub(1,32) end
		return s
	end
	local function outfitHash(v)
		v=tonumber(v)
		if not v or v~=v or v==0 then return 0 end
		v=math.floor(v)
		if v<0 then v=v+4294967296 end
		return outfitInt(v,0,4294967295,0)
	end
	function Outfit:readSlot(i)
		i=outfitInt(i,1,#self.slots,1)
		local key=self.prefix..i
		if self.mem[key] then return self.mem[key] end
		if type(GetResourceKvpString)=='function' then
			local ok,v=pcall(GetResourceKvpString,key)
			if ok and type(v)=='string' and #v>0 and #v<=8192 then
				self.mem[key]=v
				return v
			end
		end
		return nil
	end
	function Outfit:writeSlot(i,raw)
		i=outfitInt(i,1,#self.slots,1)
		local key=self.prefix..i
		self.mem[key]=raw
		if type(SetResourceKvp)=='function' then
			local ok=pcall(SetResourceKvp,key,raw)
			return ok and true or false
		end
		return false
	end
	function Outfit:eraseSlot(i)
		i=outfitInt(i,1,#self.slots,1)
		local key=self.prefix..i
		self.mem[key]=nil
		if type(DeleteResourceKvp)=='function' then pcall(DeleteResourceKvp,key)
		elseif type(SetResourceKvp)=='function' then pcall(SetResourceKvp,key,'') end
	end
	function Outfit:slotLabel()
		local raw=self:readSlot(self.slot)
		if not raw then return 'Vacio' end
		local name=raw:match('^OUTFIT/1\r?\nn ([^\r\n]*)')
		if name and name:match('%S') then return name end
		return 'Guardado'
	end
	function Outfit:stateLabel()
		if self.scan then return 'Escaneando...' end
		if self.cloned then
			local name=self.current and self.current.name or ''
			return 'Clonado'..(name~='' and (': '..name) or '')
		end
		return 'Original'
	end
	function Outfit:serialize(data)
		if type(data)~='table' then return nil end
		local out={'OUTFIT/1','n '..outfitLine(data.name or '')}
		for id=0,11 do
			local c=data.components and data.components[id]
			if c then
				out[#out+1]=('c %d %d %d %d'):format(id,outfitInt(c.drawable,0,65535,0),
					outfitInt(c.texture,0,65535,0),outfitInt(c.palette,0,7,0))
			end
		end
		for id=0,7 do
			local p=data.props and data.props[id]
			if p then
				out[#out+1]=('p %d %d %d'):format(id,outfitInt(p.index,0,65535,0),outfitInt(p.texture,0,65535,0))
			end
		end
		if data.headBlend then
			local vals={}
			for i=1,9 do vals[i]=tostring(outfitNum(data.headBlend[i])) end
			out[#out+1]='b '..table.concat(vals,' ')
		end
		for i=0,19 do
			local v=data.features and data.features[i]
			if v~=nil then out[#out+1]=('f %d %s'):format(i,tostring(outfitNum(v))) end
		end
		for i=0,12 do
			local o=data.overlays and data.overlays[i]
			if o then
				out[#out+1]=('o %d %d %d %d %d %s'):format(i,outfitInt(o.value,0,255,0),
					outfitInt(o.colourType,0,3,0),outfitInt(o.colour1,0,255,0),
					outfitInt(o.colour2,0,255,0),tostring(outfitNum(o.opacity)))
			end
		end
		if data.hair then
			out[#out+1]=('h %d %d'):format(outfitInt(data.hair.color,0,255,0),outfitInt(data.hair.highlight,0,255,0))
		end
		if data.eye~=nil then out[#out+1]=('e %d'):format(outfitInt(data.eye,0,31,0)) end
		for i,obj in ipairs(data.objects or {}) do
			if i>16 then break end
			out[#out+1]=('x %s %s %s %s %s %s %s %s'):format(
				tostring(outfitHash(obj.hash)),
				tostring(obj.boneName and obj.boneName:match('^[%w_]+$') and obj.boneName or 'spine3'),
				tostring(outfitNum(obj.ox)),tostring(outfitNum(obj.oy)),tostring(outfitNum(obj.oz)),
				tostring(outfitNum(obj.rx)),tostring(outfitNum(obj.ry)),tostring(outfitNum(obj.rz)))
		end
		return table.concat(out,'\n')..'\n'
	end
	function Outfit:deserialize(raw)
		if type(raw)~='string' or #raw<8 or #raw>8192 then return nil end
		local lines={}
		for line in raw:gmatch('[^\r\n]+') do
			lines[#lines+1]=line
			if #lines>96 then return nil end
		end
		if lines[1]~='OUTFIT/1' then return nil end
		local data={components={},props={},features={},overlays={},objects={},name=''}
		for li=2,#lines do
			local line=lines[li]
			local tag=line:sub(1,1)
			if tag=='n' and line:sub(2,2)==' ' then
				data.name=outfitLine(line:sub(3))
			elseif tag=='c' or tag=='p' or tag=='f' or tag=='o' or tag=='x' then
				local t={}
				for tok in line:gmatch('%S+') do t[#t+1]=tok end
				if tag=='c' and #t==5 then
					local id=outfitInt(t[2],0,11,-1)
					if id>=0 then data.components[id]={drawable=outfitInt(t[3],0,65535,0),
						texture=outfitInt(t[4],0,65535,0),palette=outfitInt(t[5],0,7,0)} end
				elseif tag=='p' and #t==4 then
					local id=outfitInt(t[2],0,7,-1)
					if id>=0 then data.props[id]={index=outfitInt(t[3],0,65535,0),texture=outfitInt(t[4],0,65535,0)} end
				elseif tag=='f' and #t==3 then
					local id=outfitInt(t[2],0,19,-1)
					if id>=0 then data.features[id]=outfitNum(t[3]) end
				elseif tag=='o' and #t==7 then
					local id=outfitInt(t[2],0,12,-1)
					if id>=0 then data.overlays[id]={value=outfitInt(t[3],0,255,0),colourType=outfitInt(t[4],0,3,0),
						colour1=outfitInt(t[5],0,255,0),colour2=outfitInt(t[6],0,255,0),opacity=clamp(outfitNum(t[7]),0,1)} end
				elseif tag=='x' and #t>=9 and #data.objects<16 then
					local hash=outfitHash(t[2])
					if hash>0 then
						local boneName=t[3]:match('^[%w_]+$') or 'spine3'
						data.objects[#data.objects+1]={hash=hash,boneName=boneName,
							ox=clamp(outfitNum(t[4]),-5,5),oy=clamp(outfitNum(t[5]),-5,5),oz=clamp(outfitNum(t[6]),-5,5),
							rx=clamp(outfitNum(t[7]),-360,360),ry=clamp(outfitNum(t[8]),-360,360),rz=clamp(outfitNum(t[9]),-360,360)}
					end
				end
			elseif tag=='b' then
				local t={}
				for tok in line:gmatch('%S+') do t[#t+1]=tok end
				if #t==10 then
					data.headBlend={}
					for i=1,9 do data.headBlend[i]=outfitNum(t[i+1]) end
				end
			elseif tag=='h' then
				local t={}
				for tok in line:gmatch('%S+') do t[#t+1]=tok end
				if #t==3 then data.hair={color=outfitInt(t[2],0,255,0),highlight=outfitInt(t[3],0,255,0)} end
			elseif tag=='e' then
				data.eye=outfitInt(line:match('^e%s+(%S+)'),0,31,0)
			end
		end
		if not data.components[0] and not data.components[3] and not data.components[11] and #data.objects==0 then
			return nil
		end
		return data
	end
	function Outfit:snapshot(ped,label)
		if not ped or ped==0 then return nil end
		local data={name=outfitLine(label or ''),components={},props={},features={},overlays={},objects={}}
		if type(GetPedDrawableVariation)=='function' then
			for id=0,11 do
				local d=optionalNative('GetPedDrawableVariation',0,ped,id)
				if type(d)=='number' and d>=0 then
					data.components[id]={drawable=outfitInt(d,0,65535,0),
						texture=outfitInt(optionalNative('GetPedTextureVariation',0,ped,id),0,65535,0),
						palette=outfitInt(optionalNative('GetPedPaletteVariation',0,ped,id),0,7,0)}
				end
			end
		end
		if type(GetPedPropIndex)=='function' then
			for id=0,7 do
				local idx=optionalNative('GetPedPropIndex',-1,ped,id)
				if type(idx)=='number' and idx>=0 then
					data.props[id]={index=outfitInt(idx,0,65535,0),
						texture=outfitInt(optionalNative('GetPedPropTextureIndex',0,ped,id),0,65535,0)}
				end
			end
		end
		if type(GetPedHeadBlendData)=='function' then
			local ok,a,b,c,d,e,f,g,h,i=pcall(GetPedHeadBlendData,ped)
			if ok and type(a)=='number' and type(i)=='number' then data.headBlend={a,b,c,d,e,f,g,h,i} end
		end
		if type(GetPedFaceFeature)=='function' then
			for id=0,19 do
				local ok,v=pcall(GetPedFaceFeature,ped,id)
				if ok and type(v)=='number' then data.features[id]=outfitNum(v) end
			end
		end
		if type(GetPedHeadOverlayData)=='function' then
			for id=0,12 do
				local ok,v,ct,c1,c2,op=pcall(GetPedHeadOverlayData,ped,id)
				if ok and type(v)=='number' then
					data.overlays[id]={value=outfitInt(v,0,255,0),colourType=outfitInt(ct,0,3,0),
						colour1=outfitInt(c1,0,255,0),colour2=outfitInt(c2,0,255,0),opacity=clamp(outfitNum(op),0,1)}
				end
			end
		end
		if type(GetPedHairColor)=='function' then
			local ok,c=pcall(GetPedHairColor,ped)
			local okh,h=pcall(GetPedHairHighlightColor,ped)
			if ok and type(c)=='number' then
				data.hair={color=outfitInt(c,0,255,0),highlight=outfitInt(okh and h or c,0,255,0)}
			end
		end
		if type(GetPedEyeColor)=='function' then
			local ok,e=pcall(GetPedEyeColor,ped)
			if ok and type(e)=='number' then data.eye=outfitInt(e,0,31,0) end
		end
		return data
	end
	function Outfit:pedBasis(ped)
		local right,forward,up,pos
		if type(GetEntityMatrix)=='function' then
			local ok,rr,ff,uu,pp=pcall(GetEntityMatrix,ped)
			if ok and rr and ff and uu and pp and rr.x and ff.x and uu.x and pp.x then
				right={x=rr.x,y=rr.y,z=rr.z};forward={x=ff.x,y=ff.y,z=ff.z}
				up={x=uu.x,y=uu.y,z=uu.z};pos={x=pp.x,y=pp.y,z=pp.z}
			end
		end
		if not pos then
			local p=position(ped)
			if not p then return nil end
			local a=math.rad(optionalNative('GetEntityHeading',0,ped))
			local c,s=math.cos(a),math.sin(a)
			right={x=c,y=s,z=0};forward={x=-s,y=c,z=0};up={x=0,y=0,z=1};pos=p
		end
		return pos,right,forward,up
	end
	local outfitBones={'spine3','spine2','spine1','spine','pelvis','skel_root','hand_r','hand_l','thigh_r','thigh_l','root'}
	function Outfit:scanObjects(ped)
		local items={}
		if type(GetGamePool)~='function' then return items end
		local ok,pool=pcall(GetGamePool,'CObject')
		if not ok or type(pool)~='table' then return items end
		local pos,right,forward,up=self:pedBasis(ped)
		if not pos then return items end
		local pedRot=optionalNative('GetEntityRotation',{x=0,y=0,z=0},ped,2)
		-- Cache bone world positions once instead of querying them per object.
		local boneWorld={}
		if type(GetEntityBoneIndexByName)=='function' and type(GetWorldPositionOfEntityBone)=='function' then
			for _,name in ipairs(outfitBones) do
				local idx=optionalNative('GetEntityBoneIndexByName',-1,ped,name)
				if type(idx)=='number' and idx~=-1 then
					local bp=optionalNative('GetWorldPositionOfEntityBone',nil,ped,idx)
					if bp and bp.x then boneWorld[name]={x=bp.x,y=bp.y,z=bp.z} end
				end
			end
		end
		local spine=boneWorld['spine3'] or {x=pos.x,y=pos.y,z=pos.z+1.15}
		local function isAttached(obj)
			if type(GetEntityAttachedTo)=='function' then
				local current=obj
				for _=1,3 do
					local okA,parent=pcall(GetEntityAttachedTo,current)
					if not okA or not parent or parent==0 then break end
					if parent==ped then return true end
					current=parent
				end
			end
			if type(IsEntityAttachedToEntity)=='function' then
				local okB,flag=pcall(IsEntityAttachedToEntity,obj,ped)
				if okB and (flag==true or flag==1) then return true end
			end
			return false
		end
		-- Full pool scan: rails/backpacks streamed by inventory scripts can sit
		-- far past the first thousand objects in busy servers.
		local max=math.min(#pool,4096)
		local candidates={}
		for i=1,max do
			local obj=pool[i]
			if type(obj)=='number' and obj~=0 and optionalNative('DoesEntityExist',false,obj) then
				local attached=isAttached(obj)
				local op=position(obj)
				if op then
					local hash=optionalNative('GetEntityModel',0,obj)
					if type(hash)=='number' and hash~=0 then
						local dx,dy,dz=op.x-spine.x,op.y-spine.y,op.z-spine.z
						local lx=dx*right.x+dy*right.y+dz*right.z
						local ly=dx*forward.x+dy*forward.y+dz*forward.z
						local lz=dx*up.x+dy*up.y+dz*up.z
						-- Unattached inventory props can still be visually parented
						-- server-side without reporting a parent here. Accept anything
						-- tight to the torso and behind/on the back plane.
						local onBack=not attached and lx*lx+ly*ly+lz*lz<.85*.85
							and ly<.15 and math.abs(lx)<.7
						if attached or onBack then
							local ox,oy,oz=op.x-pos.x,op.y-pos.y,op.z-pos.z
							local centerDist=math.sqrt(ox*ox+oy*oy+oz*oz)
							if centerDist<=2.0 and op.z>=pos.z-1.0 and op.z<=pos.z+2.3 then
								local boneName,bx,by,bz='spine3',spine.x,spine.y,spine.z
								local best=1e18
								for _,name in ipairs(outfitBones) do
									local bp=boneWorld[name]
									if bp then
										local ddx,ddy,ddz=op.x-bp.x,op.y-bp.y,op.z-bp.z
										local d=ddx*ddx+ddy*ddy+ddz*ddz
										if d<best then best=d;boneName=name;bx,by,bz=bp.x,bp.y,bp.z end
									end
								end
								local ddx,ddy,ddz=op.x-bx,op.y-by,op.z-bz
								local rot=optionalNative('GetEntityRotation',pedRot,obj,2)
								candidates[#candidates+1]={priority=attached and 0 or 1,dist=best,
									hash=outfitHash(hash),boneName=boneName,
									ox=ddx*right.x+ddy*right.y+ddz*right.z,
									oy=ddx*forward.x+ddy*forward.y+ddz*forward.z,
									oz=ddx*up.x+ddy*up.y+ddz*up.z,
									rx=outfitNum(rot.x)-outfitNum(pedRot.x),
									ry=outfitNum(rot.y)-outfitNum(pedRot.y),
									rz=outfitNum(rot.z)-outfitNum(pedRot.z)}
							end
						end
					end
				end
			end
		end
		table.sort(candidates,function(a,b)
			if a.priority~=b.priority then return a.priority<b.priority end
			return a.dist<b.dist
		end)
		for i=1,math.min(#candidates,16) do
			local c=candidates[i]
			items[#items+1]={hash=c.hash,boneName=c.boneName,ox=c.ox,oy=c.oy,oz=c.oz,
				rx=c.rx,ry=c.ry,rz=c.rz}
		end
		return items
	end
	function Outfit:applyData(ped,data)
		if not ped or ped==0 or type(data)~='table' then return false end
		if type(SetPedComponentVariation)=='function' then
			local full=data.components~=nil
			local function applyComp(id,drawable,texture,palette)
				-- DLC/collection drawables need their variation data requested before
				-- the setter, otherwise the slot silently keeps the old clothing.
				if type(SetPedPreloadVariationData)=='function' then
					pcall(SetPedPreloadVariationData,ped,id,drawable,texture)
				end
				pcall(SetPedComponentVariation,ped,id,drawable,texture,palette)
			end
			for id=0,11 do
				local c=data.components and data.components[id]
				if c then
					local drawable=math.max(0,outfitInt(c.drawable,0,65535,0))
					local texture=math.max(0,outfitInt(c.texture,0,65535,0))
					local palette=outfitInt(c.palette,0,7,0)
					local maxDraw,maxTex
					if type(GetNumberOfPedDrawableVariations)=='function' then
						local ok,max=pcall(GetNumberOfPedDrawableVariations,ped,id)
						if ok and type(max)=='number' and max>0 then maxDraw=max end
					end
					if type(GetNumberOfPedTextureVariations)=='function' then
						local probe=maxDraw and math.min(drawable,maxDraw-1) or drawable
						local ok,max=pcall(GetNumberOfPedTextureVariations,ped,id,probe)
						if ok and type(max)=='number' and max>0 then maxTex=max end
					end
					if maxDraw and drawable>=maxDraw then
						-- DLC/custom collection clothing can exceed the base variation
						-- count (backpacks, bags, LV items). Try raw first, then verify
						-- by reading the slot back before falling back to a clamp.
						applyComp(id,drawable,texture,palette)
						local applied=true
						if type(GetPedDrawableVariation)=='function' then
							local okGot,got=pcall(GetPedDrawableVariation,ped,id)
							if okGot and type(got)=='number' and got~=drawable then applied=false end
						end
						if not applied then
							drawable=maxDraw-1
							if maxTex and texture>=maxTex then texture=maxTex-1 end
							applyComp(id,drawable,texture,palette)
						end
					else
						if maxTex and texture>=maxTex then texture=maxTex-1 end
						applyComp(id,drawable,texture,palette)
					end
				elseif full then
					-- Target had no drawable in this slot; clear it instead of leaving the previous one.
					applyComp(id,0,0,0)
				end
			end
		end
		if type(SetPedPropIndex)=='function' then
			for id=0,7 do
				if type(ClearPedProp)=='function' then pcall(ClearPedProp,ped,id) end
			end
			for id=0,7 do
				local p=data.props and data.props[id]
				if p then
					local index=math.max(0,outfitInt(p.index,0,65535,0))
					local texture=math.max(0,outfitInt(p.texture,0,65535,0))
					local maxProp,maxTex
					if type(GetNumberOfPedPropDrawableVariations)=='function' then
						local ok,max=pcall(GetNumberOfPedPropDrawableVariations,ped,id)
						if ok and type(max)=='number' and max>0 then maxProp=max end
					end
					if type(GetNumberOfPedPropTextureVariations)=='function' then
						local probe=maxProp and math.min(index,maxProp-1) or index
						local ok,max=pcall(GetNumberOfPedPropTextureVariations,ped,id,probe)
						if ok and type(max)=='number' and max>0 then maxTex=max end
					end
					if maxProp and index>=maxProp then
						pcall(SetPedPropIndex,ped,id,index,texture,true)
						local applied=true
						if type(GetPedPropIndex)=='function' then
							local okGot,got=pcall(GetPedPropIndex,ped,id)
							if okGot and type(got)=='number' and got~=index then applied=false end
						end
						if not applied then
							index=maxProp-1
							if maxTex and texture>=maxTex then texture=maxTex-1 end
							pcall(SetPedPropIndex,ped,id,index,texture,true)
						end
					else
						if maxTex and texture>=maxTex then texture=maxTex-1 end
						pcall(SetPedPropIndex,ped,id,index,texture,true)
					end
				end
			end
		end
		if data.headBlend and type(SetPedHeadBlendData)=='function' then
			local b=data.headBlend
			pcall(SetPedHeadBlendData,ped,outfitInt(b[1],0,65535,0),outfitInt(b[2],0,65535,0),
				outfitInt(b[3],0,65535,0),outfitInt(b[4],0,65535,0),outfitInt(b[5],0,65535,0),
				outfitInt(b[6],0,65535,0),outfitNum(b[7]),outfitNum(b[8]),outfitNum(b[9]))
		end
		if type(SetPedFaceFeature)=='function' then
			for id=0,19 do
				local v=data.features and data.features[id]
				if v~=nil then pcall(SetPedFaceFeature,ped,id,outfitNum(v)) end
			end
		end
		if type(SetPedHeadOverlay)=='function' then
			for id=0,12 do
				local o=data.overlays and data.overlays[id]
				if o then
					pcall(SetPedHeadOverlay,ped,id,outfitInt(o.value,0,255,0),clamp(outfitNum(o.opacity),0,1))
					if type(SetPedHeadOverlayColor)=='function' then
						pcall(SetPedHeadOverlayColor,ped,id,outfitInt(o.colourType,0,3,0),
							outfitInt(o.colour1,0,255,0),outfitInt(o.colour2,0,255,0))
					end
				end
			end
		end
		if data.hair and type(SetPedHairColor)=='function' then
			pcall(SetPedHairColor,ped,outfitInt(data.hair.color,0,255,0),outfitInt(data.hair.highlight,0,255,0))
		end
		if data.eye~=nil and type(SetPedEyeColor)=='function' then
			pcall(SetPedEyeColor,ped,outfitInt(data.eye,0,31,0))
		end
		return true
	end
	function Outfit:clearObjects()
		for i=#self.clonedObjects,1,-1 do
			local obj=self.clonedObjects[i]
			if type(obj)=='number' and obj~=0 and optionalNative('DoesEntityExist',false,obj) then
				if type(SetEntityAsMissionEntity)=='function' then pcall(SetEntityAsMissionEntity,obj,true,true) end
				if type(DeleteEntity)=='function' then pcall(DeleteEntity,obj) end
				if optionalNative('DoesEntityExist',false,obj) and type(DeleteObject)=='function' then pcall(DeleteObject,obj) end
			end
		end
		self.clonedObjects={}
		self.pendingSpawns={}
	end
	function Outfit:queueObjects(data)
		if type(CreateObject)~='function' or type(RequestModel)~='function' or type(HasModelLoaded)~='function' then
			if data.objects and #data.objects>0 then notify('Objetos de espalda: faltan natives de creacion.') end
			return
		end
		for i,obj in ipairs(data.objects or {}) do
			if i>16 then break end
			local hash=outfitHash(obj.hash)
			if hash>0 then
				pcall(RequestModel,hash)
				self.pendingSpawns[#self.pendingSpawns+1]={hash=hash,boneName=obj.boneName or 'spine3',
					ox=clamp(outfitNum(obj.ox),-5,5),oy=clamp(outfitNum(obj.oy),-5,5),oz=clamp(outfitNum(obj.oz),-5,5),
					rx=clamp(outfitNum(obj.rx),-360,360),ry=clamp(outfitNum(obj.ry),-360,360),rz=clamp(outfitNum(obj.rz),-360,360),
					deadline=now+5000}
			end
		end
	end
	function Outfit:processSpawns()
		if #self.pendingSpawns==0 then return end
		local ped=type(PlayerPedId)=='function' and PlayerPedId() or 0
		if ped==0 then return end
		local pos=position(ped)
		if not pos then return end
		for i=#self.pendingSpawns,1,-1 do
			local item=self.pendingSpawns[i]
			local loaded=optionalNative('HasModelLoaded',false,item.hash)
			if loaded or now>item.deadline then
				if loaded then
					local obj=optionalNative('CreateObject',0,item.hash,pos.x,pos.y,pos.z+.6,true,true,false)
					if obj and obj~=0 then
						if type(SetEntityAsMissionEntity)=='function' then pcall(SetEntityAsMissionEntity,obj,true,true) end
						local bone=type(GetEntityBoneIndexByName)=='function'
							and optionalNative('GetEntityBoneIndexByName',-1,ped,item.boneName) or -1
						if type(bone)~='number' or bone==-1 then bone=0 end
						if type(AttachEntityToEntity)=='function' then
							pcall(AttachEntityToEntity,obj,ped,bone,item.ox,item.oy,item.oz,
								item.rx,item.ry,item.rz,true,true,false,false,2,true)
						end
						self.clonedObjects[#self.clonedObjects+1]=obj
					end
				else
					notify('No se pudo cargar un objeto del outfit.')
				end
				if type(SetModelAsNoLongerNeeded)=='function' then pcall(SetModelAsNoLongerNeeded,item.hash) end
				table.remove(self.pendingSpawns,i)
			end
		end
	end
	function Outfit:beginScan(pid,label)
		if type(GetPlayerPed)~='function' then notify('GetPlayerPed no disponible.');return end
		local me=type(PlayerId)=='function' and PlayerId() or -1
		if pid==me then notify('Elige otro jugador.');return end
		local target=optionalNative('GetPlayerPed',0,pid)
		if not target or target==0 or not optionalNative('DoesEntityExist',false,target) then
			notify('Jugador no disponible o fuera de alcance.');return
		end
		local myPed=type(PlayerPedId)=='function' and PlayerPedId() or 0
		if myPed~=0 and target==myPed then notify('Elige otro jugador.');return end
		local p=position(target)
		if not p then notify('No se pudo localizar al jugador.');return end
		local data=self:snapshot(target,label)
		if not data then notify('No se pudo leer el outfit.');return end
		data.objects=self:scanObjects(target)
		self.scan={start=now,duration=700,applyAt=now+700,pid=pid,label=label or '',ped=target,pos=p,data=data}
		notify('Escaneando outfit de '..((label and label~='') and label or 'jugador')..'...')
	end
	function Outfit:applyOutfit(data)
		local myPed=type(PlayerPedId)=='function' and PlayerPedId() or 0
		if myPed==0 then notify('Ped local no disponible.');return false end
		if not self.cloned then self.original=self:snapshot(myPed,'Original') end
		self:clearObjects()
		self:applyData(myPed,data)
		self.current=data
		self.cloned=true
		self:queueObjects(data)
		return true
	end
	function Outfit:revert(quiet)
		local had=self.cloned or #self.clonedObjects>0
		self.scan=nil
		self:clearObjects()
		if self.cloned and self.original then
			local myPed=type(PlayerPedId)=='function' and PlayerPedId() or 0
			if myPed~=0 then self:applyData(myPed,self.original) end
		end
		self.cloned=false
		self.current=nil
		if not quiet then notify(had and 'Skin original restaurada.' or 'No hay outfit clonado.') end
	end
	function Outfit:saveSlot()
		if not self.current then notify('Escanea o carga un outfit primero.');return end
		local raw=self:serialize(self.current)
		if not raw then notify('No se pudo serializar el outfit.');return end
		local disk=self:writeSlot(self.slot,raw)
		notify(disk and ('Outfit guardado en '..self.slots[self.slot]) or ('Outfit guardado en '..self.slots[self.slot]..' (sesion).'))
	end
	function Outfit:loadSlot()
		local raw=self:readSlot(self.slot)
		if not raw then notify(self.slots[self.slot]..' esta vacio.');return end
		local data=self:deserialize(raw)
		if not data then notify('Slot corrupto o incompatible.');return end
		self.scan=nil
		if self:applyOutfit(data) then
			notify('Outfit cargado: '..(data.name~='' and data.name or self.slots[self.slot]))
		end
	end
	function Outfit:removeSlot()
		self:eraseSlot(self.slot)
		notify('Slot '..self.slot..' borrado.')
	end
	function Outfit:update()
		self:processSpawns()
		local s=self.scan
		if s and now>=s.applyAt then
			self.scan=nil
			if self:applyOutfit(s.data) then
				local count=#(s.data.objects or {})
				notify('Outfit clonado: '..(s.data.name~='' and s.data.name or 'objetivo')
					..(count>0 and ('  (+'..count..' accesorios)') or ''))
			end
		end
	end
	function Outfit:draw()
		local s=self.scan
		if not s then return end
		local ped=s.ped
		local p=(ped and ped~=0 and optionalNative('DoesEntityExist',false,ped)) and position(ped) or s.pos
		if not p then return end
		local progress=clamp((now-s.start)/math.max(1,s.duration),0,1)
		local t=now*.001
		local cr,cg,cb=warpColor(t*1.3+.2)
		local bottom=p.z+.02
		local top=p.z+1.78
		local z=top+(bottom-top)*progress
		for k=0,2 do
			local rz=clamp(z+(k-1)*.11,bottom,top)
			local radius=(k==1 and .46 or .36)+.02*math.sin(t*7+k)
			local alpha=k==1 and .95 or .38
			local segs=18
			local spin=t*(k==1 and 2.5 or -1.5)
			local prev
			for i=0,segs do
				local a=spin+i/segs*math.pi*2
				local pt=Warp:screenPoint(p.x+math.cos(a)*radius,p.y+math.sin(a)*radius,rz)
				if prev then
					local aa=alpha*(.45+.55*math.abs(math.sin(i*1.1-t*6.5+k)))
					Warp:segment(prev,pt,cr,cg,cb,aa,k==1 and 1.9 or 1.2)
				end
				prev=pt
			end
		end
		Warp:segment(Warp:screenPoint(p.x-.55,p.y,z),Warp:screenPoint(p.x+.55,p.y,z),1,1,1,.55,1.4)
		Warp:segment(Warp:screenPoint(p.x+.5,p.y,bottom),Warp:screenPoint(p.x+.5,p.y,top),cr,cg,cb,.22,1)
		local anchor=Warp:screenPoint(p.x,p.y,p.z+1.3)
		if anchor and anchor.x then
			local label='ESCANEANDO OUTFIT  '..math.floor(progress*100)..'%'
			local w=B.textWidth(label,10,'bold')+18
			local x=math.floor(clamp(anchor.x-w/2,6,math.max(6,sw-w-6)))
			local y=math.floor(clamp(anchor.y-26,6,math.max(6,sh-42)))
			Paint.cutRect(x,y,w,21,4,{.02,.016,.038},.82)
			Paint.cutOutline(x,y,w,21,4,{cr,cg,cb},.78)
			B.DrawText(x+9,y+5,label,10,1,1,1,1,'bold')
		end
	end
	function Outfit:cleanup()
		self.scan=nil
		self:clearObjects()
		if self.cloned and self.original then
			local myPed=type(PlayerPedId)=='function' and PlayerPedId() or 0
			if myPed~=0 then pcall(self.applyData,self,myPed,self.original) end
		end
		self.cloned=false
		self.current=nil
		self.pendingSpawns={}
	end

	-- Pegasus / AC stealth shield. Client-side layer only: movement cloaking,
	-- probe response, resource scanning and outbound event filtering.
	Bypass={
		enabled=true,ghostNoClip=true,noclipMode=2,
		teleportCloak=true,teleportMode=2,teleportSpeed=24,
		eventFirewall=true,autoCold=true,probeListener=true,
		sanitizer=true,antiAimCloak=true,panicKey=0,
		kvp='k0.crystal.one.v1.shield',
		coldUntil=0,coldReason=nil,ghostActive=false,collisionOff=false,
		probes=0,blocked=0,cloakedTeleports=0,detected={},handlers={},orig={},log={},
		probeDown=false,targetIndex=0,lastNotify=0,
		probeNames={
			'pegasus:client:check','pegasus:check','pegasus:detect','pegasus:log','pegasus:report',
			'Pegasus:client:check','Pegasus:check','pegasus_ac:check','pegasus-ac:check',
			'pegasus:client:takeScreenshot','pegasus:client:requestScreenshot','pegasus:client:requestScreenshotUpload',
			'pegasus:requestScreenshot','pegasus:requestScreenshotUpload','pegasus:client:gs','pegasus:gs',
			'pegasus:client:log','pegasus:client:report','pegasus:client:flag','pegasus:client:alert',
			'pegasus:client:ban','pegasus:client:kick','pegasus:client:heartbeat','pegasus:client:handshake',
			'pegasus:client:init','pegasus:auth','pegasus:client:auth','pegasus:detection','pegasus:client:detect',
			'fiveguard:check','fiveguard:detect','fiveguard:client:check','fiveguard:client:screenshot',
			'fg:check','fg:detect','fg:client:check','fg:client:screenshot',
			'waveshield:check','waveshield:detect','waveshield:client:check','waveshield:client:screenshot',
			'wave:check','wave:detect','wave:client:check','wave:client:screenshot',
			'redengine:check','redengine:detect','redengine:client:check','redengine:client:screenshot',
			'ac:check','ac:detect','ac:log','ac:flag','ac:report','ac:violation','ac:client:check',
			'ac:client:screenshot','ac:client:heartbeat','ac:client:handshake',
			'anticheat:check','anticheat:detect','anticheat:log','anticheat:flag','anticheat:report',
			'anticheat:client:check','anticheat:client:screenshot',
			'anti-cheat:check','anti-cheat:log','anti-cheat:detect','anti-cheat:client:screenshot',
			'screenshot-basic:requestScreenshot','screenshot-basic:requestScreenshotUpload',
			'screenshot-basic:client:requestScreenshot','screenshot-basic:client:requestScreenshotUpload',
		},
		acResources={
			{'pegasus','Pegasus'},{'pegasusac','Pegasus'},{'pegasus-ac','Pegasus'},{'pegasus_ac','Pegasus'},
			{'peg-ac','Pegasus'},{'pg_ac','Pegasus'},{'pgac','Pegasus'},{'pg-ac','Pegasus'},
			{'fiveguard','FiveGuard'},{'five-guard','FiveGuard'},{'fg-ac','FiveGuard'},{'fg_ac','FiveGuard'},{'fgac','FiveGuard'},
			{'waveshield','WaveShield'},{'wave-shield','WaveShield'},{'wave_shield','WaveShield'},
			{'redengine','RedEngine'},{'red-engine','RedEngine'},{'red_engine','RedEngine'},
			{'phoenixac','AC'},{'phoenix-ac','AC'},{'phoenix_ac','AC'},{'sentinelac','AC'},{'sentinel-ac','AC'},
			{'hawkac','AC'},{'hawk-ac','AC'},{'atlasac','AC'},{'atlas-ac','AC'},{'quantumac','AC'},
			{'spartanac','AC'},{'spartan-ac','AC'},{'guardianac','AC'},{'zeusac','AC'},{'karmaac','AC'},
			{'anticheat','AC'},{'anti-cheat','AC'},{'anti_cheat','AC'},
			{'ac_fivem','AC'},{'fivem-ac','AC'},{'fivem_ac','AC'},
			{'screenshot-basic','Screenshot'},{'screenshotbasic','Screenshot'},{'discord-logs','Logger'},{'discordlogs','Logger'},
			{'fivem-logs','Logger'},{'fivem_logs','Logger'},{'logsystem','Logger'},{'webhook','Logger'},
			{'auditlog','Logger'},{'audit-log','Logger'},{'adminlogs','Logger'},{'admin-logs','Logger'},
		},
		blockPatterns={'pegasus','fiveguard','five-guard','waveshield','wave-shield','redengine','red-engine',
			'anticheat','anti-cheat','anti_cheat','screenshot','detection','detect','violation','exploit',
			'noclip','teleport','godmode','god-mode','speedhack','injection','injector','modmenu',
			'ac:',':ac','ac_','_ac:','admin:','staff:','logs:','log:','report','heartbeat','handshake'},
	}
	U.bypass=Bypass
	function Bypass:cold()
		return self.coldUntil>0 and now<self.coldUntil
	end
	function Bypass:pushLog(text)
		self.log=self.log or {}
		local sec=math.floor((now or 0)/1000)%3600
		table.insert(self.log,1,{t=string.format('%02d:%02d',math.floor(sec/60),sec%60),text=tostring(text):sub(1,84)})
		while #self.log>8 do table.remove(self.log) end
	end
	function Bypass:configString()
		local function b(v) return v and '1' or '0' end
		return table.concat({'1',b(self.enabled),b(self.ghostNoClip),tostring(self.noclipMode),
			b(self.teleportCloak),tostring(self.teleportMode),
			tostring(math.floor((tonumber(self.teleportSpeed) or 24)+.5)),
			b(self.eventFirewall),b(self.autoCold),b(self.probeListener),
			b(self.sanitizer),b(self.antiAimCloak),
			tostring(math.floor(tonumber(self.panicKey) or 0))},',')
	end
	function Bypass:save()
		local raw=self:configString()
		self.savedRaw=raw
		if type(SetResourceKvp)=='function' then pcall(SetResourceKvp,self.kvp,raw) end
	end
	function Bypass:load()
		if type(GetResourceKvpString)~='function' then return end
		local ok,raw=pcall(GetResourceKvpString,self.kvp)
		if not ok or type(raw)~='string' or #raw<2 or #raw>192 then return end
		local f={}
		for token in raw:gmatch('[^,]+') do
			if #f>=14 then break end
			f[#f+1]=tonumber(token)
		end
		if f[1]~=1 then return end
		local function flag(i,default)
			if type(f[i])=='number' then return f[i]==1 end
			return default
		end
		self.enabled=flag(2,self.enabled)
		self.ghostNoClip=flag(3,self.ghostNoClip)
		if f[4]==1 or f[4]==2 then self.noclipMode=f[4] end
		self.teleportCloak=flag(5,self.teleportCloak)
		if f[6]==1 or f[6]==2 then self.teleportMode=f[6] end
		if type(f[7])=='number' and f[7]>=8 and f[7]<=60 then self.teleportSpeed=f[7] end
		self.eventFirewall=flag(8,self.eventFirewall)
		self.autoCold=flag(9,self.autoCold)
		self.probeListener=flag(10,self.probeListener)
		self.sanitizer=flag(11,self.sanitizer)
		self.antiAimCloak=flag(12,self.antiAimCloak)
		if type(f[13])=='number' and f[13]>=0 and f[13]<=254 and f[13]~=27 and f[13]~=3 then
			self.panicKey=math.floor(f[13])
		end
		self.savedRaw=self:configString()
	end
	function Bypass:saveIfDirty()
		if now<(self.saveNext or 0) then return end
		self.saveNext=now+1200
		if self:configString()~=self.savedRaw then self:save() end
	end
	function Bypass:threatLabel()
		local count=#self.detected
		if self:cold() then
			return 'COLD '..math.ceil((self.coldUntil-now)/1000)..'s'
		end
		if count==0 then return 'CLEAN' end
		for _,item in ipairs(self.detected) do
			if item.category=='Pegasus' then return 'PEGASUS DETECTED' end
		end
		return tostring(count)..' monitor'..(count==1 and '' or 's')
	end
	function Bypass:acLabel()
		if #self.detected==0 then return 'Ninguno detectado' end
		local names={}
		for i=1,math.min(#self.detected,3) do names[#names+1]=self.detected[i].name end
		local label=table.concat(names,', ')
		if #self.detected>3 then label=label..' +'..tostring(#self.detected-3) end
		return label
	end
	function Bypass:shieldSummary()
		if not self.enabled then return 'Off' end
		local parts={}
		if self.ghostNoClip then parts[#parts+1]='noclip' end
		if self.teleportCloak then parts[#parts+1]='tp' end
		if self.eventFirewall then parts[#parts+1]='fw' end
		if self.antiAimCloak then parts[#parts+1]='aim' end
		if self.autoCold then parts[#parts+1]='cold' end
		if self.sanitizer then parts[#parts+1]='clean' end
		return #parts>0 and table.concat(parts,' / ') or 'Standby'
	end
	function Bypass:scanResources()
		if now<(self.scanNext or 0) then return end
		self.scanNext=now+2500
		if type(GetNumResources)~='function' or type(GetResourceByFindIndex)~='function' then return end
		local okCount,rawCount=pcall(GetNumResources)
		local count=okCount and tonumber(rawCount) or 0
		if count<0 then count=0 end
		if count>4096 then count=4096 end
		local found={}
		for i=0,count-1 do
			local ok,name=pcall(GetResourceByFindIndex,i)
			if ok and type(name)=='string' then
				local lower=name:lower()
				for _,entry in ipairs(self.acResources) do
					if lower==entry[1] or lower:find(entry[1],1,true) then
						local state='unknown'
						if type(GetResourceState)=='function' then
							state=tostring(optionalNative('GetResourceState','unknown',name))
						end
						found[#found+1]={name=name:sub(1,48),category=entry[2],state=state:sub(1,16)}
						break
					end
				end
			end
		end
		table.sort(found,function(a,b) return a.name<b.name end)
		self.detected=found
		self.scans=(self.scans or 0)+1
	end
	function Bypass:isBlockedEvent(name)
		if type(name)~='string' or #name<3 or #name>128 then return false end
		local lower=name:lower()
		for _,pattern in ipairs(self.blockPatterns) do
			if lower:find(pattern,1,true) then return true end
		end
		return false
	end
	function Bypass:isBlockedPayload(payload)
		local visits=0
		local function scan(value,depth)
			if visits>=48 or depth>3 then return false end
			visits=visits+1
			if type(value)=='string' then
				if #value<=160 and self:isBlockedEvent(value) then return true end
			elseif type(value)=='table' then
				for k,v in pairs(value) do
					if visits>=48 then break end
					if type(k)=='string' and self:isBlockedEvent(k) then return true end
					if scan(v,depth+1) then return true end
				end
			end
			return false
		end
		return scan(payload,0)
	end
	function Bypass:installHooks()
		if self.hooksInstalled then return end
		self.hooksInstalled=true
		for _,name in ipairs({'TriggerServerEvent','TriggerEvent','SendNUIMessage','TriggerLatentServerEvent'}) do
			local original=rawget(_G,name)
			if type(original)=='function' then
				self.orig[name]=original
				rawset(_G,name,function(first,...)
					if self.enabled and self.eventFirewall and not self:cold() then
						local blocked=false
						if name=='SendNUIMessage' then
							blocked=type(first)=='table' and self:isBlockedPayload(first)
						elseif type(first)=='string' then
							blocked=self:isBlockedEvent(first)
						end
						if blocked then
							self.blocked=(self.blocked or 0)+1
							self.lastBlocked=type(first)=='string' and first:sub(1,64) or name
							self.lastBlockedAt=now
							if now-(self.lastLogAt or 0)>700 then
								self.lastLogAt=now
								self:pushLog('FW '..name..' <- '..self.lastBlocked)
							end
							return
						end
					end
					return original(first,...)
				end)
			end
		end
	end
	function Bypass:uninstallHooks()
		if not self.orig then return end
		for name,fn in pairs(self.orig) do pcall(rawset,_G,name,fn) end
		self.orig={}
		self.hooksInstalled=false
	end
	function Bypass:installProbes()
		if self.probesInstalled then return end
		self.probesInstalled=true
		if type(RegisterNetEvent)~='function' or type(AddEventHandler)~='function' then return end
		for i=1,math.min(#self.probeNames,96) do
			local eventName=self.probeNames[i]
			local ok,handler=pcall(function()
				RegisterNetEvent(eventName)
				return AddEventHandler(eventName,function() self:onProbe(eventName) end)
			end)
			if ok and handler then self.handlers[#self.handlers+1]=handler end
		end
	end
	function Bypass:onProbe(name)
		if not (self.enabled and self.probeListener) then return end
		self.probes=(self.probes or 0)+1
		self.lastProbe=name
		self.lastProbeAt=now
		self:pushLog('PROBE '..name)
		if now-(self.lastNotify or 0)>1600 then
			self.lastNotify=now
			notify('AC probe detectado: '..name)
		end
		if self.autoCold then self:engageCold(4500,'probe') end
	end
	function Bypass:engageCold(ms,reason)
		if not self.enabled then return end
		local untilAt=now+clamp(tonumber(ms) or 4000,500,30000)
		self.coldUntil=math.max(self.coldUntil or 0,untilAt)
		self.coldReason=reason or 'probe'
		local changed={}
		local function off(label,flag,clear)
			if flag then clear();changed[#changed+1]=label end
		end
		off('noclip',U.player.noclip,function() U.player.noclip=false end)
		off('invisible',U.player.invisible,function() U.player.invisible=false end)
		off('spin',U.player.spin,function() U.player.spin=false end)
		off('freecam',U.camera.enabled,function() U.camera.enabled=false end)
		if U.values and U.values[1] and U.values[1].enabled then
			U.values[1].enabled=false
			changed[#changed+1]='aimbot'
		end
		for _,key in ipairs({'antiAim','bypassAntiAim','fly','boost','autopilot','jump','vehicleGod','noFall'}) do
			if Native.state[key] then
				local ok=pcall(Native.toggle,Native,key)
				if ok then changed[#changed+1]=key end
			end
		end
		if Warp.enabled then
			Warp.enabled=false
			Warp:clear()
			if Warp.effectAt then Warp.effectAt=nil end
			changed[#changed+1]='warp'
		end
		if Outfit and Outfit.scan then Outfit.scan=nil end
		self:teardownGhost(true)
		self:cancelTeleport('cold')
		self.lastCold=#changed>0 and table.concat(changed,', ') or 'sin cambios'
		self:pushLog('COLD '..tostring(reason or 'probe')..' / '..tostring(#changed)..' off')
		notify('Cold mode ('..tostring(self.coldReason)..'): '..tostring(#changed)..' funciones ocultas')
	end
	function Bypass:panic()
		self:engageCold(12000,'manual')
	end
	local function bypassMove(ped,x,y,z)
		if type(SetEntityCoordsNoOffset)=='function' then
			pcall(SetEntityCoordsNoOffset,ped,x,y,z,false,false,false)
		elseif type(SetEntityCoords)=='function' then
			pcall(SetEntityCoords,ped,x,y,z,false,false,false,false)
		else
			return false
		end
		if type(SetEntityVelocity)=='function' then pcall(SetEntityVelocity,ped,0.0,0.0,0.0) end
		return true
	end
	local function bypassApplyNow(ped,x,y,z,heading)
		bypassMove(ped,x,y,z)
		if type(ClearPedTasksImmediately)=='function' then pcall(ClearPedTasksImmediately,ped) end
		if heading and type(SetEntityHeading)=='function' then pcall(SetEntityHeading,ped,heading) end
	end
	function Bypass:shouldOwnNoClip()
		if not (self.enabled and self.ghostNoClip) then return false end
		if self:cold() then return false end
		if not U.player.noclip then return false end
		if type(PlayerPedId)~='function' then return false end
		local ped=PlayerPedId()
		if not ped or ped==0 then return false end
		if type(GetVehiclePedIsIn)=='function' and GetVehiclePedIsIn(ped,false)~=0 then return false end
		if type(IsEntityDead)=='function' and IsEntityDead(ped) then return false end
		return type(SetEntityCoords)=='function' or type(SetEntityCoordsNoOffset)=='function'
	end
	function Bypass:beginGhost(ped)
		self.ghostActive=true
		self.collisionOff=true
		self.gn={ped=ped,vx=0,vy=0,vz=0,accX=0,accY=0,accZ=0,nextStep=0,
			pos=optionalNative('GetEntityCoords',{x=0,y=0,z=0},ped),started=now}
		if type(SetEntityCollision)=='function' then pcall(SetEntityCollision,ped,false,true) end
		if type(SetPedCanRagdoll)=='function' then pcall(SetPedCanRagdoll,ped,false) end
		if type(ClearPedTasksImmediately)=='function' then pcall(ClearPedTasksImmediately,ped) end
		if type(SetEntityVelocity)=='function' then pcall(SetEntityVelocity,ped,0.0,0.0,0.0) end
		self.ghostAt=now
		notify('Ghost Noclip ON  /  '..(self.noclipMode==2 and 'Servidor' or 'Cliente'))
	end
	function Bypass:teardownGhost(silent)
		if not self.ghostActive then
			self.gn=nil
			return
		end
		self.ghostActive=false
		local gn=self.gn
		self.gn=nil
		local ped=(gn and gn.ped) or (type(PlayerPedId)=='function' and PlayerPedId() or 0)
		if ped and ped~=0 then
			if type(SetEntityCollision)=='function' then pcall(SetEntityCollision,ped,true,true) end
			if type(SetPedCanRagdoll)=='function' then pcall(SetPedCanRagdoll,ped,true) end
			if type(SetEntityVelocity)=='function' then pcall(SetEntityVelocity,ped,0.0,0.0,0.0) end
		end
		self.collisionOff=false
		if not silent then notify('Ghost Noclip OFF') end
	end
	function Bypass:updateGhostNoclip(suppressed)
		local want=self:shouldOwnNoClip()
		if not want then
			if self.ghostActive then self:teardownGhost(false) end
			return
		end
		local ped=PlayerPedId()
		if not ped or ped==0 then return end
		if not self.ghostActive or not self.gn or self.gn.ped~=ped then self:beginGhost(ped) end
		local gn=self.gn
		if not gn then return end
		local activeInput=not suppressed and not U.inputSuppressed
		local forward,strafe,vertical=0,0,0
		local down=type(IsControlPressed)=='function' and IsControlPressed or nil
		local boosting=activeInput and down and down(0,21) and true or false
		if activeInput and down and not (type(IsPauseMenuActive)=='function' and IsPauseMenuActive()) then
			forward=(down(0,32) and 1 or 0)-(down(0,33) and 1 or 0)
			strafe=(down(0,35) and 1 or 0)-(down(0,34) and 1 or 0)
			vertical=(down(0,22) and 1 or 0)-(down(0,36) and 1 or 0)
		end
		local rot=optionalNative('GetGameplayCamRot',{x=0,y=0,z=0},2)
		local yaw=math.rad(tonumber(rot.z) or 0)
		local pitch=math.rad(tonumber(rot.x) or 0)
		local cy,sy=math.cos(yaw),math.sin(yaw)
		local cp,sp=math.cos(pitch),math.sin(pitch)
		local fx,fy,fz=-sy,cy,-sp
		local rx,ry=cy,sy
		local dx=fx*forward+rx*strafe
		local dy=fy*forward+ry*strafe
		local dz=fz*forward+vertical
		local length=math.sqrt(dx*dx+dy*dy+dz*dz)
		local speed=clamp((tonumber(U.player.noclipSpeed) or 25)*.9,4,90)
		if boosting then speed=speed*2.2 end
		if length>1e-5 then dx,dy,dz=dx/length*speed,dy/length*speed,dz/length*speed
		else dx,dy,dz=0,0,0 end
		local blend=1-math.exp(-dt*12)
		gn.vx=gn.vx+(dx-gn.vx)*blend
		gn.vy=gn.vy+(dy-gn.vy)*blend
		gn.vz=gn.vz+(dz-gn.vz)*blend
		local p=optionalNative('GetEntityCoords',nil,ped) or gn.pos
		if not p or not p.x then return end
		if self.noclipMode==1 then
			local nx,ny,nz=p.x+gn.vx*dt,p.y+gn.vy*dt,p.z+gn.vz*dt
			bypassMove(ped,nx,ny,nz)
			gn.pos={x=nx,y=ny,z=nz}
		else
			gn.accX=gn.accX+gn.vx*dt
			gn.accY=gn.accY+gn.vy*dt
			gn.accZ=gn.accZ+gn.vz*dt
			local accLen=math.sqrt(gn.accX*gn.accX+gn.accY*gn.accY+gn.accZ*gn.accZ)
			if accLen>6 then
				local scale=6/accLen
				gn.accX,gn.accY,gn.accZ=gn.accX*scale,gn.accY*scale,gn.accZ*scale
			end
			if now>=gn.nextStep then
				local interval=.04
				gn.nextStep=now+interval*1000
				local limit=clamp((tonumber(self.teleportSpeed) or 24)*interval,.25,1.4)
				local ax,ay,az=gn.accX,gn.accY,gn.accZ
				local ad=math.sqrt(ax*ax+ay*ay+az*az)
				if ad>limit then ax,ay,az=ax/ad*limit,ay/ad*limit,az/ad*limit end
				if ad>1e-5 then
					local nx,ny,nz=p.x+ax,p.y+ay,p.z+az
					bypassMove(ped,nx,ny,nz)
					gn.pos={x=nx,y=ny,z=nz}
					gn.accX,gn.accY,gn.accZ=gn.accX-ax,gn.accY-ay,gn.accZ-az
				end
			end
		end
		if type(DisablePlayerFiring)=='function' and type(PlayerId)=='function' then
			pcall(DisablePlayerFiring,PlayerId(),true)
		end
	end
	function Bypass:cloakTeleport(ped,x,y,z,heading)
		if not (self.enabled and self.teleportCloak) or self:cold() then return false end
		if type(ped)~='number' or ped==0 then return false end
		x,y,z=tonumber(x),tonumber(y),tonumber(z)
		if not x or not y or not z or x~=x or y~=y or z~=z
			or math.abs(x)>100000 or math.abs(y)>100000 or math.abs(z)>100000 then return false end
		heading=tonumber(heading)
		if self.tp then self:cancelTeleport('replace') end
		local here=optionalNative('GetEntityCoords',nil,ped)
		local distance=999
		if here and here.x then
			local hx,hy,hz=here.x-x,here.y-y,here.z-z
			distance=math.sqrt(hx*hx+hy*hy+hz*hz)
		end
		self.cloakedTeleports=(self.cloakedTeleports or 0)+1
		self.lastTeleportAt=now
		if now-(self.lastTpLog or 0)>1200 then
			self.lastTpLog=now
			self:pushLog('TP '..(self.teleportMode==2 and 'sigilo' or 'instant')..' '..string.format('%.0fm',distance))
		end
		if self.teleportMode==1 or distance<1.4 then
			bypassApplyNow(ped,x,y,z,heading)
			return true
		end
		local speed=clamp(tonumber(self.teleportSpeed) or 24,4,60)
		self.tp={ped=ped,x=x,y=y,z=z,heading=heading,speed=speed,started=now,
			deadline=now+clamp(600+distance/speed*1400,1000,30000)}
		if type(ClearPedTasksImmediately)=='function' then pcall(ClearPedTasksImmediately,ped) end
		return true
	end
	function Bypass:processTeleport()
		local tp=self.tp
		if not tp then return end
		if not self.enabled or self:cold() then self:cancelTeleport('shield');return end
		if now>tp.deadline then
			self:cancelTeleport('timeout')
			notify('Teleport cloak: tiempo agotado')
			return
		end
		if type(DoesEntityExist)=='function' and not DoesEntityExist(tp.ped) then self.tp=nil;return end
		if type(IsEntityDead)=='function' and IsEntityDead(tp.ped) then self.tp=nil;return end
		local p=optionalNative('GetEntityCoords',nil,tp.ped)
		if not p or not p.x then self.tp=nil;return end
		local dx,dy,dz=tp.x-p.x,tp.y-p.y,tp.z-p.z
		local distance=math.sqrt(dx*dx+dy*dy+dz*dz)
		if distance<=.05 then self:finishTeleport();return end
		local step=clamp(tp.speed*clamp(dt,.001,.08),.052,4)
		local nx,ny,nz
		if distance<=step then nx,ny,nz=tp.x,tp.y,tp.z
		else nx,ny,nz=p.x+dx/distance*step,p.y+dy/distance*step,p.z+dz/distance*step end
		bypassMove(tp.ped,nx,ny,nz)
		if distance<=step then self:finishTeleport() end
	end
	function Bypass:finishTeleport()
		local tp=self.tp
		self.tp=nil
		if not tp then return end
		if tp.heading and type(SetEntityHeading)=='function' then pcall(SetEntityHeading,tp.ped,tp.heading) end
		if type(SetEntityVelocity)=='function' then pcall(SetEntityVelocity,tp.ped,0.0,0.0,0.0) end
		self.lastTeleportDone=now
	end
	function Bypass:cancelTeleport(reason)
		self.tp=nil
		if reason then self.lastCancel=reason end
	end
	function Bypass:maintainTargeting()
		if not (self.enabled and self.antiAimCloak) or self:cold() then return end
		if not (Native.state.antiAim or Native.state.bypassAntiAim) then
			self.targetNext=0
			return
		end
		if now<(self.targetNext or 0) then return end
		self.targetNext=now+90
		if type(PlayerPedId)~='function' or type(GetActivePlayers)~='function' then return end
		local me=type(PlayerId)=='function' and PlayerId() or -1
		local myPed=PlayerPedId()
		if not myPed or myPed==0 then return end
		local ok,list=pcall(GetActivePlayers)
		if not ok or type(list)~='table' then return end
		local n=math.min(#list,32)
		if n==0 then return end
		pcall(function()
			if Native.state.bypassAntiAim then
				local start=((self.targetIndex or 0)%n)+1
				local count=math.min(n,8)
				for k=0,count-1 do
					local pid=list[(start+k-1)%n+1]
					if pid~=me then
						local targetPed=type(GetPlayerPed)=='function' and GetPlayerPed(pid) or 0
						if targetPed and targetPed~=0 and (type(DoesEntityExist)~='function' or DoesEntityExist(targetPed)) then
							if type(SetPedCanBeTargetted)=='function' then SetPedCanBeTargetted(targetPed,true) end
							if type(SetPedCanBeTargettedByPlayer)=='function' then SetPedCanBeTargettedByPlayer(targetPed,me,true) end
							if type(SetCanAttackFriendly)=='function' then SetCanAttackFriendly(targetPed,true,true) end
							if type(SetEntityCanBeDamaged)=='function' then SetEntityCanBeDamaged(targetPed,true) end
							if type(SetPedSuffersCriticalHits)=='function' then SetPedSuffersCriticalHits(targetPed,true) end
						end
					end
				end
				self.targetIndex=(start+count-1)%n
			end
			if Native.state.antiAim then
				if type(SetPedCanBeTargetted)=='function' then SetPedCanBeTargetted(myPed,false) end
				if type(SetPedCanBeTargettedByPlayer)=='function' then
					for i=1,math.min(n,16) do
						local pid=list[i]
						if pid~=me then SetPedCanBeTargettedByPlayer(myPed,pid,false) end
					end
				end
			end
		end)
	end
	function Bypass:sanitize()
		if not (self.enabled and self.sanitizer) or self:cold() then return end
		if now<(self.sanitizeNext or 0) then return end
		self.sanitizeNext=now+333
		if type(PlayerPedId)~='function' then return end
		local ped=PlayerPedId()
		if not ped or ped==0 then return end
		if type(DoesEntityExist)=='function' and not DoesEntityExist(ped) then return end
		if not self.ghostActive and self.collisionOff then
			if type(SetEntityCollision)=='function' then pcall(SetEntityCollision,ped,true,true) end
			self.collisionOff=false
		end
		if not U.player.invisible and not (FreezeTime and FreezeTime.active) and not self.ghostActive then
			if type(ResetEntityAlpha)=='function' then pcall(ResetEntityAlpha,ped) end
		end
		if not Native.state.antiAim and not Native.state.bypassAntiAim then
			if type(SetPedCanBeTargetted)=='function' then pcall(SetPedCanBeTargetted,ped,true) end
			if type(SetPlayerLockon)=='function' and type(PlayerId)=='function' then
				pcall(SetPlayerLockon,PlayerId(),true)
			end
		end
		if type(GetEntityHealth)=='function' and type(SetEntityHealth)=='function' and type(GetEntityMaxHealth)=='function' then
			local okHealth,health=pcall(GetEntityHealth,ped)
			local okMax,maximum=pcall(GetEntityMaxHealth,ped)
			if okHealth and okMax and type(health)=='number' and type(maximum)=='number' and health>maximum then
				pcall(SetEntityHealth,ped,maximum)
			end
		end
		if type(GetPedArmour)=='function' and type(SetPedArmour)=='function' then
			local okArmour,armour=pcall(GetPedArmour,ped)
			if okArmour and type(armour)=='number' and armour>100 then pcall(SetPedArmour,ped,100) end
		end
	end
	function Bypass:update(suppressed)
		if not self.installed then
			self.installed=true
			self:load()
			self:installHooks()
			self:scanResources()
		end
		if self.probeListener then self:installProbes() end
		self:scanResources()
		self:saveIfDirty()
		if self.coldUntil>0 and now>=self.coldUntil then
			self.coldUntil=0
			self.coldReason=nil
			notify('Cold mode OFF')
		end
		if self.panicKey~=0 and self.panicKey~=controlKeys[166] and not suppressed then
			local down,edge=readInstantKey(self.panicKey)
			if (down or edge) and not self.probeDown then self:panic() end
			self.probeDown=down
		else
			self.probeDown=false
		end
		self:processTeleport()
		self:updateGhostNoclip(suppressed)
		self:maintainTargeting()
		self:sanitize()
	end
	function Bypass:cleanup()
		self:teardownGhost(true)
		self:cancelTeleport('cleanup')
		self:uninstallHooks()
		if type(RemoveEventHandler)=='function' then
			for _,handler in ipairs(self.handlers or {}) do pcall(RemoveEventHandler,handler) end
		end
		self.handlers={}
		self.probesInstalled=false
		self.coldUntil=0
	end
	pcall(Bypass.load,Bypass)

	-- Cosmetic label shared via state bags; never emits empty frames so viewers do not fall back to the original name.
	local Alias={enabled=false,styles=false,mode=1,delay=200,timer=1,target=1,preset=1,start=0,
		value='Civil Enperras',key='civilEnperrasAnim',outputs={},
		modes={'Pulso','Escritura','Marquesina','Mayúsculas','Onda','Glitch','Scanner','Decode','Espejo','Alternado','Neón','Reloj','Latido','Rebote','Leet','Radar','Binario','Cinta','Inverso','Estrella','Carga','Cortina','Pulso 3D','Morse','Eco','Latido VIP','Corona','Fijo'},
		targets={'Ambos','Viewer','state.name'},
		presets={'Staff_Tomas','Staff_Creilet','Staff_Marlonsz','Staff_Oxigeno','Staff_Xalex'},
		timers={'Manual','30 s','1 min','5 min','15 min'}}
	U.alias=Alias
	do
		local seconds={0,30,60,300,900}
		local function clock()
			if type(GetGameTimer)=='function' then return GetGameTimer() end
			return now or 0
		end
		local function split(s)
			local pieces={}
			for c in s:gmatch('[%z\1-\127\194-\244][\128-\191]*') do pieces[#pieces+1]=c end
			return pieces
		end
		local upper={['á']='Á',['é']='É',['í']='Í',['ó']='Ó',['ú']='Ú',['ü']='Ü',['ñ']='Ñ'}
		local lower={['Á']='á',['É']='é',['Í']='í',['Ó']='ó',['Ú']='ú',['Ü']='ü',['Ñ']='ñ'}
		local function toUpperUtf8(s)
			return (s:upper():gsub('\195.',upper))
		end
		local function toLowerUtf8(s)
			return (s:lower():gsub('\195.',lower))
		end
		function Alias:keys()
			if self.target==2 then return {'civilEnperrasAnim'} end
			if self.target==3 then return {'name'} end
			return {'civilEnperrasAnim','name'}
		end
		function Alias:restart()
			self.start=clock()
			self.cache=nil
		end
		local glitchChars={'#','%','@','*','!','?','$','&'}
		local neonFrames={{'‹ ',' ›'},{'« ',' »'},{'◈ ',' ◈'},{'✦ ',' ✦'}}
		local spinFrames={'|','/','-','\\'}
		local leetMap={a='4',A='4',e='3',E='3',i='1',I='1',o='0',O='0',s='5',S='5',t='7',T='7'}
		local radarFrames={{'(( ',' ))'},{'(· ',' ·)'},{'· ',' ·'},{'‹ ',' ›'}}
		local cintaFrames={{'> ',' <'},{'>> ',' <<'},{'>>> ',' <<<'},{'>> ',' <<'}}
		local starFrames={{'★ ',' ★'},{'☆ ',' ☆'},{'✧ ',' ✧'},{'✦ ',' ✦'}}
		local pulse3dFrames={{'▲ ',' ▲'},{'◆ ',' ◆'},{'● ',' ●'},{'▼ ',' ▼'}}
		local vipFrames={'[VIP] ','«VIP» ','★VIP★ ','◈VIP◈ '}
		local crownFrames={{'♛ ',' ♛'},{'♚ ',' ♚'},{'◈ ',' ◈'},{'✦ ',' ✦'}}
		function Alias:sample(s)
			if not self.styles or self.mode==#self.modes or s=='' then return s end
			local step=math.floor(math.max(0,clock()-self.start)/self.delay)
			if self.mode==1 then
				if step%4<3 then return s end
				local dimmed=s:gsub('%S','·')
				return dimmed~='' and dimmed or s
			end
			if self.mode==4 then return step%2==0 and s or toUpperUtf8(s) end
			if self.mode==11 then
				local f=neonFrames[(step%#neonFrames)+1]
				return f[1]..s..f[2]
			end
			if self.mode==12 then
				local sp=spinFrames[(step%#spinFrames)+1]
				return sp..' '..s..' '..sp
			end
			if self.mode==16 then
				local f=radarFrames[(step%#radarFrames)+1]
				return f[1]..s..f[2]
			end
			if self.mode==18 then
				local f=cintaFrames[(step%#cintaFrames)+1]
				return f[1]..s..f[2]
			end
			if self.mode==20 then
				local f=starFrames[(step%#starFrames)+1]
				return f[1]..s..f[2]
			end
			if self.mode==21 then
				local bars={'[■□□□] ','[■■□□] ','[■■■□] ','[■■■■] ','[□■■■] ','[□□■■] ','[□□□■] '}
				return bars[(step%#bars)+1]..s
			end
			if self.mode==23 then
				local f=pulse3dFrames[(step%#pulse3dFrames)+1]
				return f[1]..s..f[2]
			end
			if self.mode==26 then
				local p=step%4
				local heart=(p==0 or p==2) and '♥' or '♡'
				return vipFrames[(step%#vipFrames)+1]..heart..' '..s..' '..heart
			end
			if self.mode==27 then
				local f=crownFrames[(step%#crownFrames)+1]
				return f[1]..s..f[2]
			end
			if self.cache~=s then
				self.cache=s
				self.letters=split(s)
				local sep={' ',' ','•',' ',' '}
				local ring={}
				for _,ch in ipairs(self.letters) do ring[#ring+1]=ch end
				for _,ch in ipairs(sep) do ring[#ring+1]=ch end
				self.ring=ring
				self.marqueeWin=math.min(math.max(#self.letters,10),18)
			end
			local n=#self.letters
			if n==0 then return s end
			if self.mode==2 then
				local span=2*n+3
				local t=step%span
				local count=t<n and (t+1) or (t<n+3 and n or math.max(1,span-t))
				local chunk=table.concat(self.letters,'',1,count)
				return (count<n and step%2==0) and (chunk..'|') or chunk
			end
			if self.mode==5 then
				local active=(step%n)+1
				local out={}
				for i=1,n do
					local ch=self.letters[i]
					out[i]=i==active and toUpperUtf8(ch) or toLowerUtf8(ch)
				end
				return table.concat(out)
			end
			if self.mode==6 then
				local out={}
				for i=1,n do
					local ch=self.letters[i]
					local h=(step*37+i*73)%17
					if ch~=' ' and h<3 then
						out[i]=glitchChars[((step+i*3)%#glitchChars)+1]
					else
						out[i]=ch
					end
				end
				return table.concat(out)
			end
			if self.mode==7 then
				local cycle=math.max(1,2*(n-1))
				local pos=step%cycle
				if pos>=n then pos=cycle-pos end
				pos=pos+1
				local out={}
				for i=1,n do
					local ch=self.letters[i]
					out[i]=i==pos and ('['..toUpperUtf8(ch)..']') or ch
				end
				return table.concat(out)
			end
			if self.mode==8 then
				local span=n+5
				local rev=step%span
				local out={}
				for i=1,n do
					local ch=self.letters[i]
					if i<=rev or ch==' ' then
						out[i]=ch
					else
						out[i]=glitchChars[((step*5+i*11)%#glitchChars)+1]
					end
				end
				return table.concat(out)
			end
			if self.mode==9 then
				local half=math.max(1,math.ceil(n/2))
				local t=step%(half+3)
				local rad=math.min(half-1,t)
				local mid=math.ceil(n/2)
				local lo=math.max(1,mid-rad)
				local hi=math.min(n,mid+rad)
				return table.concat(self.letters,'',lo,hi)
			end
			if self.mode==10 then
				local parity=step%2
				local out={}
				for i=1,n do
					local ch=self.letters[i]
					out[i]=((i%2)==parity) and toUpperUtf8(ch) or toLowerUtf8(ch)
				end
				return table.concat(out)
			end
			if self.mode==13 then
				local phase=step%4
				if phase==0 or phase==3 then return s end
				if phase==1 then return table.concat(self.letters,' ') end
				return '· '..table.concat(self.letters,' ')..' ·'
			end
			if self.mode==14 then
				local span=math.max(1,n-1)
				local cycle=math.max(1,2*(span-1))
				local pos=step%cycle
				if pos>=span then pos=cycle-pos end
				pos=pos+1
				local out={}
				for i=1,n do
					if i==pos then out[#out+1]='[' end
					out[#out+1]=self.letters[i]
					if i==math.min(n,pos+1) then out[#out+1]=']' end
				end
				return table.concat(out)
			end
			if self.mode==15 then
				local wave=step%(n+4)
				local out={}
				for i=1,n do
					local ch=self.letters[i]
					out[i]=(i<=wave and i>wave-4 and leetMap[ch]) or ch
				end
				return table.concat(out)
			end
			if self.mode==17 then
				local rev=step%(n+5)
				local out={}
				for i=1,n do
					local ch=self.letters[i]
					if i<=rev or ch==' ' then out[i]=ch
					else out[i]=((step+i)%2==0) and '0' or '1' end
				end
				return table.concat(out)
			end
			if self.mode==19 then
				local phase=step%(n+4)
				local out={}
				for i=1,n do
					if i<=phase then out[i]=self.letters[i]
					else out[i]=self.letters[n-i+1] end
				end
				return table.concat(out)
			end
			if self.mode==22 then
				local half=math.max(1,math.ceil(n/2))
				local k=math.min(half,(step%(half+3))+1)
				local out={}
				for i=1,n do
					if i<=k or i>(n-k) or self.letters[i]==' ' then out[i]=self.letters[i]
					else out[i]='·' end
				end
				return table.concat(out)
			end
			if self.mode==24 then
				local pos=(step%n)+1
				local out={}
				for i=1,n do
					if i==pos and self.letters[i]~=' ' then
						out[i]=((step%2)==0) and '•' or '—'
					else
						out[i]=self.letters[i]
					end
				end
				return table.concat(out)
			end
			if self.mode==25 then
				local k=(step%3)
				local pre=k==0 and '' or string.rep('·',k)..' '
				local suf=k==0 and '' or ' '..string.rep('·',k)
				return pre..s..suf
			end
			local ring=self.ring
			local rn=#ring
			local pos=step%rn
			local out={}
			for i=1,self.marqueeWin do
				out[i]=ring[(pos+i-1)%rn+1]
			end
			local frame=table.concat(out)
			return frame:find('%S') and frame or s
		end
		function Alias:timerChange(i)
			self.timer=i
			self.deadline=self.enabled and i~=1 and clock()+seconds[i]*1000 or nil
		end
		function Alias:restore()
			local clean=true
			for _,out in ipairs(self.outputs) do
				local ok=pcall(function()
					if out.last~=nil then
						out.state:set(out.key,out.original,true)
					end
				end)
				clean=clean and ok
			end
			self.outputs={}
			self.ped=nil
			if not clean then notify('No se pudo restaurar la etiqueta anterior') end
		end
		function Alias:stop()
			self.enabled=false
			self.deadline=nil
			self.nextRefresh=0
			self.nextStaffCheck=0
			self:restore()
		end
		function Alias:staffNearby()
			if ESP and ESP.staff and #ESP.staff>0 then return true end
			local nowClock=clock()
			if nowClock<(self.nextStaffCheck or 0) then return false end
			self.nextStaffCheck=nowClock+250
			if type(GetActivePlayers)~='function' or type(PlayerPedId)~='function' then return false end
			local me=type(PlayerId)=='function' and PlayerId() or -1
			local origin=position(PlayerPedId())
			if not origin then return false end
			local range=(U.spectators and U.spectators.range or 500)
			local maxDist2=range*range
			local ok,list=pcall(GetActivePlayers)
			if not ok or type(list)~='table' then return false end
			for _,pid in ipairs(list) do
				if pid~=me then
					local other=optionalNative('GetPlayerPed',0,pid)
					local account=cleanLabel(optionalNative('GetPlayerName','',pid))
					local character=other~=0 and stateName(other) or ''
					if isStaffName(account) or isStaffName(character) then
						local coords=other~=0 and optionalNative('DoesEntityExist',false,other) and position(other) or nil
						if coords and distanceSquared(origin,coords)<=maxDist2 then
							return true
						end
					end
				end
			end
			return false
		end
		function Alias:attach(ped)
			self:restore()
			local keys=self:keys()
			local function add(read)
				pcall(function()
					local bag=read()
					if bag and type(bag.set)=='function' then
						for _,key in ipairs(keys) do
							self.outputs[#self.outputs+1]={state=bag,key=key,original=bag[key],last=nil}
						end
					end
				end)
			end
			add(function() return LocalPlayer.state end)
			if ped then add(function() return Entity(ped).state end) end
			self.ped=ped
			return #self.outputs>0
		end
		function Alias:update()
			if not self.enabled then return end
			if self:staffNearby() then
				self:stop()
				notify('Nombre desactivado. Jugador Staff cercano.')
				return
			end
			local nowClock=clock()
			if self.deadline and nowClock>=self.deadline then
				self:stop()
				notify('Tiempo agotado. Nombre desactivado.')
				return
			end
			local ped=type(PlayerPedId)=='function' and PlayerPedId() or nil
			if ped==0 then ped=nil end
			if self.ped~=ped or #self.outputs==0 then
				if not self:attach(ped) then
					self:stop()
					notify('Sin estado compartido de FiveM. Solo vista previa.')
					return
				end
			end
			local value=self:sample(self.value)
			if not value or not value:find('%S') then value=self.value end
			local refreshDue=nowClock>=(self.nextRefresh or 0)
			if refreshDue then self.nextRefresh=nowClock+500 end
			for _,out in ipairs(self.outputs) do
				if refreshDue or out.last~=value then
					out.state:set(out.key,value,true)
					out.last=value
				end
			end
		end
		function Alias:tick()
			if not self.enabled then return end
			if not pcall(self.update,self) then
				self:stop()
				notify('No se pudo compartir el nombre.')
			end
		end
		function Alias:toggle()
			if self.enabled then return self:stop() end
			self.nextStaffCheck=0
			if self:staffNearby() then
				notify('Nombre desactivado. Jugador Staff cercano.')
				return
			end
			if U.staffSwarm and U.staffSwarm.enabled then U.staffSwarm:stop() end
			self.enabled=true
			self.nextRefresh=0
			self:restart()
			self:timerChange(self.timer)
		end
		local special={
			[32]={' ',' '},[189]={'-','_'},[190]={'.',':'},[188]={',',';'},
			[109]={'-','-'},[107]={'+','+'},[106]={'*','*'},[111]={'/','/'},
			[187]={'+','*'},[192]={'ñ','Ñ'},[226]={'<','>'}
		}
		local shifted={'=','!','"','·','$','%','&','/','(',')'}
		local function snapshot()
			local k={}
			for i=48,90 do if i<=57 or i>=65 then k[i]=readInstantKey(i) end end
			for i=96,105 do k[i]=readInstantKey(i) end
			for i in pairs(special) do k[i]=readInstantKey(i) end
			for _,i in ipairs({8,13,27,46,35,36,37,39}) do k[i]=readInstantKey(i) end
			return k
		end
		function Alias:begin(panel)
			panel.editing={alias=true,value=self.value,before=self.value,after='',prev=snapshot(),all=true}
			panel.pos=1
		end
		function Alias:edit(panel)
			local e=panel.editing
			local k=snapshot()
			local previous=e.prev
			e.prev=k
			local function pressed(vk) return k[vk] and not previous[vk] end
			local ctrl,shift=readInstantKey(17),readInstantKey(16)
			local row=click and mx>=0 and mx<=panel.W and math.floor((my-panel.listTop)/panel.rowH)+1 or -1
			if pressed(27) or row==4 or (click and inside(0,panel.card2Y,panel.W,panel.headerH)) then
				panel.editing=nil;panel.pos=2;return
			end
			if pressed(13) or row==2 then
				if not e.value:find('%S') then notify('Escribe un nombre');return end
				self.value=e.value
				self:restart()
				panel.editing=nil;panel.pos=2;return
			end
			local insert
			if ctrl and pressed(65) then e.all=true;return
			elseif (ctrl and pressed(86)) or row==3 then
				local ok,s=pcall(H.getClipboard)
				if not ok or type(s)~='string' or #s>96 or s:find('[%z\1-\31\127]') or
					(utf8 and utf8.len and not utf8.len(s)) or table.concat(split(s))~=s then
					notify('Pega una sola línea de hasta 96 bytes.');return
				end
				insert=s
				e.all=true
			elseif pressed(8) or pressed(46) then
				if e.all then e.before,e.after='',''
				elseif pressed(8) then e.before=e.before:gsub('[%z\1-\127\194-\244][\128-\191]*$','')
				else e.after=e.after:gsub('^[%z\1-\127\194-\244][\128-\191]*','') end
				e.all=false
			elseif pressed(36) or (e.all and pressed(37)) then e.before,e.after,e.all='',e.value,false
			elseif pressed(35) or (e.all and pressed(39)) then e.before,e.after,e.all=e.value,'',false
			elseif pressed(37) then
				local c=e.before:match('[%z\1-\127\194-\244][\128-\191]*$') or ''
				e.before,e.after=e.before:sub(1,#e.before-#c),c..e.after
			elseif pressed(39) then
				local c=e.after:match('^[%z\1-\127\194-\244][\128-\191]*') or ''
				e.before,e.after=e.before..c,e.after:sub(#c+1)
			elseif not ctrl then
				for i=65,90 do if pressed(i) then insert=string.char(shift and i or i+32);break end end
				for i=0,9 do
					if pressed(48+i) then insert=shift and shifted[i+1] or tostring(i) end
					if pressed(96+i) then insert=tostring(i) end
				end
				for i,chars in pairs(special) do if pressed(i) then insert=chars[shift and 2 or 1] end end
			end
			if insert then
				if e.all then e.before,e.after,e.all='','',false end
				if #e.before+#insert+#e.after>96 then notify('Máximo de 96 bytes');return end
				e.before=e.before..insert
			end
			e.value=e.before..e.after
		end
	end

	local StaffSwarm={
		enabled=false,
		count=3,
		mode=1,
		delay=160,
		target=1,
		sep=1,
		compact=true,
		limitIdx=2,
		slot=1,
		index=1,
		nextStep=0,
		nextRefresh=0,
		outputs={},
		ped=nil,
		modes={'Bulk (línea única)','Bulk (multi-línea)','Rotar rápido'},
		seps={' | ',', ',' / '},
		limits={0,23,32,48},
		limitLabels={'Sin límite','23 chars','32 chars','48 chars'},
		targets={'Ambos','state.name','Viewer'},
		defaults={'Staff_Tomas','Staff_Creilet','Staff_Marlonsz','Staff_Oxigeno','Staff_Xalex','Admin_Nexus','Mod_Kuro','Helper_Zeta'},
		presetIdx={1,2,3,4,5},
		names={'Staff_Tomas','Staff_Creilet','Staff_Marlonsz','Staff_Oxigeno','Staff_Xalex'},
	}
	U.staffSwarm=StaffSwarm
	do
		local function clock()
			if type(GetGameTimer)=='function' then return GetGameTimer() end
			return now or 0
		end
		local function cleanSlot(s)
			if type(s)~='string' then return nil end
			s=s:gsub('[%z\1-\31\127]',''):match('^%s*(.-)%s*$')
			if #s>0 and #s<=48 then return s end
		end
		function StaffSwarm:keys()
			if self.target==2 then return {'name'} end
			if self.target==3 then return {'civilEnperrasAnim'} end
			return {'name','civilEnperrasAnim'}
		end
		function StaffSwarm:restore()
			local clean=true
			for _,out in ipairs(self.outputs) do
				local ok=pcall(function()
					if out.last~=nil then
						out.state:set(out.key,out.original,true)
					end
				end)
				clean=clean and ok
			end
			self.outputs={}
			self.ped=nil
			if not clean then notify('No se pudieron restaurar las etiquetas') end
		end
		function StaffSwarm:stop()
			local was=self.enabled
			self.enabled=false
			self.nextStep=0
			self.nextRefresh=0
			self:restore()
			if was then notify('Staff Swarm DESACTIVADO') end
		end
		function StaffSwarm:attach(ped)
			self:restore()
			local keys=self:keys()
			local function add(read)
				pcall(function()
					local bag=read()
					if bag and type(bag.set)=='function' then
						for _,key in ipairs(keys) do
							self.outputs[#self.outputs+1]={state=bag,key=key,original=bag[key],last=nil}
						end
					end
				end)
			end
			add(function() return LocalPlayer.state end)
			if ped then add(function() return Entity(ped).state end) end
			self.ped=ped
			return #self.outputs>0
		end
		function StaffSwarm:payload()
			local count=clamp(self.count,2,5)
			if self.mode==1 or self.mode==2 then
				local sep=self.mode==2 and '\n' or (self.seps[self.sep] or ' | ')
				local maxLen=self.limits[self.limitIdx] or 0
				local list,len={},0
				for i=1,count do
					local entry=self.names[i] or self.defaults[i]
					if self.compact and i>1 then
						local stripped=entry:gsub('^[Ss][Tt][Aa][Ff][Ff][_%s]+','')
						if stripped~='' then entry=stripped end
					end
					local addLen=#entry+(#list>0 and #sep or 0)
					if maxLen>0 and #list>0 and len+addLen>maxLen then break end
					list[#list+1]=entry
					len=len+addLen
				end
				return table.concat(list,sep)
			end
			local nowClock=clock()
			if nowClock>=(self.nextStep or 0) then
				self.nextStep=nowClock+self.delay
				self.index=(self.index%count)+1
			end
			local idx=clamp(self.index,1,count)
			return self.names[idx] or self.defaults[idx]
		end
		function StaffSwarm:update()
			if not self.enabled then return end
			if Alias:staffNearby() then
				self.enabled=false
				self.nextStep=0
				self.nextRefresh=0
				self:restore()
				notify('Staff Swarm desactivado. Jugador Staff cercano.')
				return
			end
			local ped=type(PlayerPedId)=='function' and PlayerPedId() or nil
			if ped==0 then ped=nil end
			if self.ped~=ped or #self.outputs==0 then
				if not self:attach(ped) then
					self:stop()
					notify('Sin estado compartido de FiveM.')
					return
				end
			end
			local value=self:payload()
			local nowClock=clock()
			local refreshDue=nowClock>=(self.nextRefresh or 0)
			if refreshDue then self.nextRefresh=nowClock+500 end
			for _,out in ipairs(self.outputs) do
				if refreshDue or out.last~=value then
					out.state:set(out.key,value,true)
					out.last=value
				end
			end
		end
		function StaffSwarm:tick()
			if not self.enabled then return end
			if not pcall(self.update,self) then
				self:stop()
				notify('Error en Staff Swarm.')
			end
		end
		function StaffSwarm:toggle()
			if self.enabled then return self:stop() end
			Alias.nextStaffCheck=0
			if Alias:staffNearby() then
				notify('Staff Swarm bloqueado. Jugador Staff cercano.')
				return
			end
			if Alias.enabled then Alias:stop() end
			self.enabled=true
			self.index=1
			self.nextStep=0
			self.nextRefresh=0
			notify('Staff Swarm ACTIVADO ('..clamp(self.count,2,5)..' admins)')
		end
		function StaffSwarm:beginEdit(panel,slotIdx)
			local k={}
			for i=48,90 do if i<=57 or i>=65 then k[i]=readInstantKey(i) end end
			for _,i in ipairs({8,13,27,32,189,190,109}) do k[i]=readInstantKey(i) end
			panel.editing={swarm=true,slot=slotIdx,value=self.names[slotIdx] or '',prev=k}
		end
		function StaffSwarm:editSlot(panel)
			local e=panel.editing
			local k={}
			for i=48,90 do if i<=57 or i>=65 then k[i]=readInstantKey(i) end end
			for _,i in ipairs({8,13,27,32,189,190,109}) do k[i]=readInstantKey(i) end
			local function pressed(code) return k[code] and not e.prev[code] end
			if pressed(27) or (click and (inside(0,panel.card2Y,panel.W,panel.headerH) or inside(0,panel.listTop+panel.rowH*3,panel.W,panel.rowH))) then panel.editing=nil;return end
			if pressed(13) or (click and inside(0,panel.listTop+panel.rowH,panel.W,panel.rowH)) then
				local val=cleanSlot(e.value)
				e.prev=k
				if not val then notify('Escribe un nombre válido');return end
				self.names[e.slot]=val
				self.nextRefresh=0
				panel.editing=nil
				notify('Slot '..e.slot..' -> '..val)
				return
			end
			local ctrl=readInstantKey(17)
			local shift=readInstantKey(16)
			if (ctrl and pressed(86)) or (click and inside(0,panel.listTop+panel.rowH*2,panel.W,panel.rowH)) then
				local ok,raw=pcall(H.getClipboard)
				local clean=ok and cleanSlot(raw) or nil
				if clean then e.value=clean else notify('Pega un nombre de hasta 48 caracteres') end
			elseif pressed(8) then
				e.value=e.value:gsub('[%z\1-\127\194-\244][\128-\191]*$','')
			elseif not ctrl and #e.value<48 then
				for i=48,90 do
					if pressed(i) then e.value=e.value..string.char((i>=65 and not shift) and i+32 or i);break end
				end
				if pressed(189) or pressed(109) then e.value=e.value..(shift and '_' or '-')
				elseif pressed(32) then e.value=e.value..' '
				elseif pressed(190) then e.value=e.value..'.' end
			end
			e.prev=k
		end
	end

	-- Follow a selected player from 230m below with a scripted orbit camera, interior pinning, and persistent re-acquire.
	local Follow={active=false,target=nil,targetSid=nil,selected=nil,players={},nextScan=0,lastMove=0,cam=nil,yaw=0,pitch=18,dist=4.5,persistent=true,waiting=false,lastPos=nil,pinnedInterior=nil}
	U.follow=Follow
	function Follow:scan()
		if now<self.nextScan then return end
		self.nextScan=now+750
		self.players={}
		if type(GetActivePlayers)~='function' or type(GetPlayerName)~='function' then return end
		local me=type(PlayerId)=='function' and PlayerId() or -1
		local ok,list=pcall(GetActivePlayers)
		if not ok or type(list)~='table' then return end
		for _,id in ipairs(list) do
			if id~=me then
				local good,name=pcall(GetPlayerName,id)
				local account=good and cleanLabel(name):match('^%s*(.-)%s*$') or ''
				if account~='' then
					local ped=optionalNative('GetPlayerPed',0,id)
					local character=ped~=0 and stateName(ped):match('^%s*(.-)%s*$') or ''
					local label=account
					if character~='' and character~=account then
						label=account..' ('..character..')'
					end
					self.players[#self.players+1]={id=id,name=account,label=label}
				end
			end
		end
		table.sort(self.players,function(a,b) return a.name:lower()<b.name:lower() end)
		if #self.players>32 then
			for i=#self.players,33,-1 do self.players[i]=nil end
		end
	end
	function Follow:hiddenZ(z)
		return math.max(-155.0,z-230)
	end
	function Follow:setPedCoords(ped,x,y,z)
		if type(GetVehiclePedIsIn)=='function' then
			local veh=GetVehiclePedIsIn(ped,false)
			if veh and veh~=0 then
				if type(TaskLeaveVehicle)=='function' then pcall(TaskLeaveVehicle,ped,veh,16) end
				if type(ClearPedTasksImmediately)=='function' then pcall(ClearPedTasksImmediately,ped) end
			end
		end
		if type(SetEntityCoordsNoOffset)=='function' then
			pcall(SetEntityCoordsNoOffset,ped,x,y,z,false,false,false)
		elseif type(SetEntityCoords)=='function' then
			pcall(SetEntityCoords,ped,x,y,z,false,false,false,false)
		end
	end
	function Follow:updateCamera(target,pos)
		if not self.cam or type(SetCamCoord)~='function' then return end
		if not U.open and not U.inputSuppressed then
			local lookX,lookY=0,0
			if type(GetDisabledControlNormal)=='function' then
				lookX=GetDisabledControlNormal(0,1) or 0
				lookY=GetDisabledControlNormal(0,2) or 0
			end
			if lookX==0 and lookY==0 and type(GetControlNormal)=='function' then
				lookX=GetControlNormal(0,1) or 0
				lookY=GetControlNormal(0,2) or 0
			end
			self.yaw=(self.yaw-lookX*6.5)%360
			self.pitch=clamp(self.pitch+lookY*4.5,-75,80)
			local zoomIn=(type(IsControlJustPressed)=='function' and IsControlJustPressed(0,241))
				or (type(IsDisabledControlJustPressed)=='function' and IsDisabledControlJustPressed(0,241))
			local zoomOut=(type(IsControlJustPressed)=='function' and IsControlJustPressed(0,242))
				or (type(IsDisabledControlJustPressed)=='function' and IsDisabledControlJustPressed(0,242))
			if zoomIn then self.dist=clamp(self.dist-0.6,2.0,18.0) end
			if zoomOut then self.dist=clamp(self.dist+0.6,2.0,18.0) end
		end
		local radYaw=math.rad(self.yaw)
		local radPitch=math.rad(self.pitch)
		local d=self.dist
		if type(IsPedInAnyVehicle)=='function' and IsPedInAnyVehicle(target,false) then d=d+1.5 end
		local cx=pos.x+d*math.cos(radPitch)*math.sin(radYaw)
		local cy=pos.y-d*math.cos(radPitch)*math.cos(radYaw)
		local cz=pos.z+0.65+d*math.sin(radPitch)
		SetCamCoord(self.cam,cx,cy,cz)
		if type(PointCamAtCoord)=='function' then
			PointCamAtCoord(self.cam,pos.x,pos.y,pos.z+0.55)
		elseif type(PointCamAtEntity)=='function' then
			PointCamAtEntity(self.cam,target,0.0,0.0,0.55,true)
		end
		if type(SetFocusEntity)=='function' then
			pcall(SetFocusEntity,target)
		elseif type(SetFocusPosAndVel)=='function' then
			pcall(SetFocusPosAndVel,pos.x,pos.y,pos.z,0.0,0.0,0.0)
		end
	end
	function Follow:syncInterior(pos)
		if type(GetInteriorAtCoords)~='function' then return end
		local okI,interior=pcall(GetInteriorAtCoords,pos.x,pos.y,pos.z)
		if not okI or type(interior)~='number' then return end
		if self.pinnedInterior and self.pinnedInterior~=interior and type(UnpinInterior)=='function' then
			pcall(UnpinInterior,self.pinnedInterior)
			self.pinnedInterior=nil
		end
		if interior~=0 and self.pinnedInterior~=interior then
			if type(PinInteriorInMemory)=='function' then pcall(PinInteriorInMemory,interior) end
			if type(RefreshInterior)=='function' then pcall(RefreshInterior,interior) end
			self.pinnedInterior=interior
		end
	end
	function Follow:clearInterior()
		if self.pinnedInterior and type(UnpinInterior)=='function' then
			pcall(UnpinInterior,self.pinnedInterior)
		end
		self.pinnedInterior=nil
	end
	function Follow:resolveTarget()
		local target=self.target and GetPlayerPed(self.target) or 0
		if target and target~=0 and (type(DoesEntityExist)~='function' or DoesEntityExist(target)) then
			return target
		end
		if self.targetSid and type(GetPlayerFromServerId)=='function' then
			local okP,pid=pcall(GetPlayerFromServerId,self.targetSid)
			if okP and pid and pid~=-1 then
				local p=GetPlayerPed(pid)
				if p and p~=0 and (type(DoesEntityExist)~='function' or DoesEntityExist(p)) then
					self.target=pid
					return p
				end
			end
		end
		return 0
	end
	function Follow:stop()
		if not self.active then return end
		self:clearInterior()
		if self.cam then
			if type(RenderScriptCams)=='function' then pcall(RenderScriptCams,false,false,0,true,false) end
			if type(DestroyCam)=='function' then pcall(DestroyCam,self.cam,false) end
			self.cam=nil
		end
		if type(ClearFocus)=='function' then pcall(ClearFocus) end
		if type(NetworkConcealPlayer)=='function' and type(PlayerId)=='function' then
			pcall(NetworkConcealPlayer,PlayerId(),false,false)
		end
		local ped=type(PlayerPedId)=='function' and PlayerPedId() or 0
		if ped~=0 then
			if self.origin then
				if type(RequestCollisionAtCoord)=='function' then
					pcall(RequestCollisionAtCoord,self.origin.x,self.origin.y,self.origin.z)
				end
				self:setPedCoords(ped,self.origin.x,self.origin.y,self.origin.z)
				self.restoring={x=self.origin.x,y=self.origin.y,z=self.origin.z,heading=self.heading,untilTime=now+700}
			end
			if self.heading and type(SetEntityHeading)=='function' then
				pcall(SetEntityHeading,ped,self.heading)
			end
			if not self.restoring then
				if type(FreezeEntityPosition)=='function' then pcall(FreezeEntityPosition,ped,false) end
				if type(SetEntityCollision)=='function' then pcall(SetEntityCollision,ped,true,true) end
			end
			if type(SetEntityVisible)=='function' then pcall(SetEntityVisible,ped,true,false) end
		end
		self.active=false
		self.target=nil
		self.targetSid=nil
		self.waiting=false
		self.lastPos=nil
		self.origin=nil
		self.heading=nil
	end
	function Follow:start(id)
		self:stop()
		if type(PlayerPedId)~='function' or type(GetPlayerPed)~='function'
			or type(GetEntityCoords)~='function' or type(SetEntityCoords)~='function' then
			notify('Faltan funciones de posición de FiveM')
			return
		end
		local ped=PlayerPedId()
		local target=GetPlayerPed(id)
		if not ped or ped==0 or not target or target==0 or target==ped then
			notify('Jugador no disponible')
			return
		end
		local here=GetEntityCoords(ped)
		local pos=GetEntityCoords(target)
		if not here or not here.x or not here.y or not here.z
			or not pos or not pos.x or not pos.y or not pos.z then
			notify('No se pudo obtener la posición del objetivo')
			return
		end
		self.origin={x=here.x,y=here.y,z=here.z}
		self.heading=type(GetEntityHeading)=='function' and GetEntityHeading(ped) or nil
		self.target=id
		self.targetSid=optionalNative('GetPlayerServerId',nil,id)
		self.waiting=false
		self.lastPos={x=pos.x,y=pos.y,z=pos.z}
		self.active=true
		self.yaw=type(GetEntityHeading)=='function' and (GetEntityHeading(target)%360) or 0
		self.pitch=18
		self.dist=4.5
		self.lastMove=-100000
		self:syncInterior(pos)
		if type(ClearPedTasksImmediately)=='function' then pcall(ClearPedTasksImmediately,ped) end
		if type(NetworkConcealPlayer)=='function' and type(PlayerId)=='function' then
			pcall(NetworkConcealPlayer,PlayerId(),true,true)
		end
		if type(FreezeEntityPosition)=='function' then pcall(FreezeEntityPosition,ped,true) end
		if type(SetEntityCollision)=='function' then pcall(SetEntityCollision,ped,false,false) end
		if type(SetEntityVisible)=='function' then pcall(SetEntityVisible,ped,false,false) end
		self:setPedCoords(ped,pos.x,pos.y,self:hiddenZ(pos.z))
		if type(CreateCam)=='function' and type(RenderScriptCams)=='function' then
			local okCam,cam=pcall(CreateCam,'DEFAULT_SCRIPTED_CAMERA',true)
			if okCam and cam and cam~=0 then
				self.cam=cam
				self:updateCamera(target,pos)
				pcall(RenderScriptCams,true,false,0,true,false)
			end
		end
		self:update()
	end
	function Follow:update()
		if not self.active then
			if self.restoring then
				local ped=type(PlayerPedId)=='function' and PlayerPedId() or 0
				local r=self.restoring
				if ped~=0 then
					if type(RequestCollisionAtCoord)=='function' then pcall(RequestCollisionAtCoord,r.x,r.y,r.z) end
					self:setPedCoords(ped,r.x,r.y,r.z)
					if r.heading and type(SetEntityHeading)=='function' then pcall(SetEntityHeading,ped,r.heading) end
					local loaded=type(HasCollisionLoadedAroundEntity)=='function' and HasCollisionLoadedAroundEntity(ped)
					if loaded or now>=r.untilTime then
						if type(FreezeEntityPosition)=='function' then pcall(FreezeEntityPosition,ped,false) end
						if type(SetEntityCollision)=='function' then pcall(SetEntityCollision,ped,true,true) end
						if type(SetEntityVisible)=='function' then pcall(SetEntityVisible,ped,true,false) end
						self.restoring=nil
					end
				else
					self.restoring=nil
				end
			end
			return
		end
		self.restoring=nil
		local ped=PlayerPedId()
		if not ped or ped==0 then
			self:stop()
			return
		end
		if type(DisableControlAction)=='function' then
			for _,ctrl in ipairs({24,25,30,31,32,33,34,35,140,141,142,257}) do
				DisableControlAction(0,ctrl,true)
			end
		end
		local target=self:resolveTarget()
		local pos=target~=0 and GetEntityCoords(target) or nil
		if not pos or not pos.x or not pos.y or not pos.z then
			if not self.persistent or not self.lastPos then
				self:stop()
				return
			end
			if not self.waiting then
				self.waiting=true
				notify('Objetivo en interior/otro mundo; esperando...')
			end
			if type(FreezeEntityPosition)=='function' then pcall(FreezeEntityPosition,ped,true) end
			if type(SetEntityCollision)=='function' then pcall(SetEntityCollision,ped,false,false) end
			if type(SetEntityVisible)=='function' then pcall(SetEntityVisible,ped,false,false) end
			self:setPedCoords(ped,self.lastPos.x,self.lastPos.y,self:hiddenZ(self.lastPos.z))
			return
		end
		if self.waiting then
			self.waiting=false
			notify('Objetivo localizado de nuevo')
		end
		self.lastPos={x=pos.x,y=pos.y,z=pos.z}
		if type(RequestCollisionAtCoord)=='function' then pcall(RequestCollisionAtCoord,pos.x,pos.y,pos.z) end
		self:syncInterior(pos)
		self:updateCamera(target,pos)
		if type(FreezeEntityPosition)=='function' then pcall(FreezeEntityPosition,ped,true) end
		if type(SetEntityCollision)=='function' then pcall(SetEntityCollision,ped,false,false) end
		if type(SetEntityVisible)=='function' then pcall(SetEntityVisible,ped,false,false) end
		self:setPedCoords(ped,pos.x,pos.y,self:hiddenZ(pos.z))
		if now-self.lastMove<80 then return end
		self.lastMove=now
		if ESP and ESP.staff and #ESP.staff>0 then
			self:stop()
			notify('Seguimiento detenido. Jugador Staff cercano.')
			return
		end
		if type(GetActivePlayers)=='function' then
			local me=type(PlayerId)=='function' and PlayerId() or -1
			local ok,list=pcall(GetActivePlayers)
			if ok and type(list)=='table' then
				for _,id in ipairs(list) do
					if id~=me then
						local other=GetPlayerPed(id)
						local account=cleanLabel(optionalNative('GetPlayerName','',id))
						local character=(other and other~=0) and stateName(other) or ''
						if isStaffName(account) or isStaffName(character) then
							if other and other~=0 then
								local p=GetEntityCoords(other)
								if p and p.x and p.y and p.z then
									local dx,dy,dz=p.x-pos.x,p.y-pos.y,p.z-pos.z
									if dx*dx+dy*dy+dz*dz<=500*500 then
										self:stop()
										notify('Seguimiento detenido. Jugador Staff cercano.')
										return
									end
								end
							end
						end
					end
				end
			end
		end
	end

	local Panel={name='Main Menu',pos=1,stack={},accent={.68,.28,.99},soft={.862,.68,1},
		posX=22,posY=14,docked=true,side=1,showIcons=true,shine=true,
		scroll=0,limit=10,W=340,bannerH=114,gap=8,card2Y=122,headerH=32,listTop=154,rowH=30,footerH=40,
		history={},repeatAt={}}
	U.panel=Panel
	function Panel:change(dir)
		self.outgoing=self.visible
		self.dir=dir
		self.transition=0
		self.press=nil
		self.y=nil
		self.scrollPaint=nil
		self.repeatAt={}
		self.rangeDrag=nil
	end
	function Panel:enter(name)
		self:change(1)
		self.stack[#self.stack+1]={self.name,self.pos,self.scroll}
		self.name,self.pos,self.scroll=name,1,0
		self.limit=name=='Friends' and 8 or 10
	end
	function Panel:back()
		local prev=table.remove(self.stack)
		if prev then
			self:change(-1)
			self.name,self.pos,self.scroll=table.unpack(prev)
			self.limit=self.name=='Friends' and 8 or 10
		else U.open=false end
	end
	function Panel:rows()
		local rows={}
		local function row(label,value,run,kind,ico)
			rows[#rows+1]={label=label,value=value,run=run,kind=kind,ico=ico}
		end
		local function go(name,id)
			row(name,nil,function() self:enter(name) end,'link',id)
		end
		local function toggle(name,obj,key)
			row(name,obj[key],function() obj[key]=not obj[key] end,'toggle')
		end
		local function range(label,v,lo,hi,step,write,suffix,divisor)
			hi=math.max(lo+step,hi)
			local value=divisor and ('%.1f'):format(v/divisor) or tostring(v)
			row(label,value..(suffix or ''),function(dir,ratio)
				local n=ratio and lo+step*math.floor(.5+ratio*(hi-lo)/step) or v+dir*step
				n=clamp(n,lo,hi)
				if n~=v then write(n) end
			end,'adjust')
			rows[#rows].ratio=clamp((v-lo)/(hi-lo),0,1)
		end
		local function number(label,obj,key,lo,hi,step,suffix,divisor)
			range(label,obj[key],lo,hi,step,function(n) obj[key]=n end,suffix,divisor)
		end
		local function choice(label,obj,key,list,write)
			row(label,list[obj[key]] or '-',function(dir)
				local nextValue=(obj[key]+dir-1)%#list+1
				if write then write(nextValue) else obj[key]=nextValue end
			end,'choice')
		end
		local function action(id)
			row(id,nil,function() U.runAction(id) end,'action')
		end
		local function unavailable(name,ico)
			row(name,'Unavailable',nil,'off',ico)
		end
		local function native(label,key)
			for _,fn in ipairs(Native.requirements[key]) do
				if not Native.state[key] and type(_G[fn])~='function' then return unavailable(label) end
			end
			row(label,Native.state[key],function() Native:toggle(key) end,'toggle')
		end
		local function stat(label,getter,setter,limit)
			if not (PlayerPedId and getter and setter) then return unavailable(label) end
			local ped=PlayerPedId()
			local ok,value=pcall(getter,ped)
			if not ok or type(value)~='number' then return unavailable(label) end
			range(label,value,0,limit or optionalNative('GetEntityMaxHealth',200,ped),1,
				function(v) setter(ped,v) end)
		end
		local function warpLink()
			row('Click Warp',Warp.enabled and 'On' or 'Off',function() self:enter('Click Warp') end,'link')
		end
		local name=self.name
		if name=='Main Menu' then
			for i,label in ipairs({'Player','Vehicle','Combat','Online','Chaos','Visuals',
				'FUN','Scripting','Bypasses','Settings'}) do
				go(label,i)
			end
		elseif name=='Bypasses' then
			row('Pegasus Shield',Bypass.enabled,function()
				Bypass.enabled=not Bypass.enabled
				if not Bypass.enabled then
					Bypass:teardownGhost(true)
					Bypass:cancelTeleport('disabled')
					notify('Pegasus Shield OFF')
				else
					notify('Pegasus Shield ON  /  '..Bypass:shieldSummary())
				end
				Bypass:save()
			end,'toggle')
			row('Escudo',Bypass:shieldSummary(),nil,'log')
			row('Monitor AC',Bypass:threatLabel(),function() self:enter('AC Monitor') end,'link')
			row('Ghost noclip',Bypass.ghostNoClip,function() Bypass.ghostNoClip=not Bypass.ghostNoClip;Bypass:save() end,'toggle')
			choice('Modo noclip',Bypass,'noclipMode',{'Cliente','Servidor'},function(v) Bypass.noclipMode=v;Bypass:save() end)
			row('Teleport cloak',Bypass.teleportCloak,function() Bypass.teleportCloak=not Bypass.teleportCloak;Bypass:save() end,'toggle')
			choice('Modo teleport',Bypass,'teleportMode',{'Instantaneo','Sigilo'},function(v) Bypass.teleportMode=v;Bypass:save() end)
			range('Velocidad sigilo',Bypass.teleportSpeed,8,60,2,function(n) Bypass.teleportSpeed=n;Bypass:save() end,' m/s')
			row('Event firewall',Bypass.eventFirewall,function() Bypass.eventFirewall=not Bypass.eventFirewall;Bypass:save() end,'toggle')
			row('Auto cold mode',Bypass.autoCold,function() Bypass.autoCold=not Bypass.autoCold;Bypass:save() end,'toggle')
			row('AC probe listener',Bypass.probeListener,function() Bypass.probeListener=not Bypass.probeListener;Bypass:save() end,'toggle')
			row('Sanitizer',Bypass.sanitizer,function() Bypass.sanitizer=not Bypass.sanitizer;Bypass:save() end,'toggle')
			row('Anti-aim cloak',Bypass.antiAimCloak,function() Bypass.antiAimCloak=not Bypass.antiAimCloak;Bypass:save() end,'toggle')
			row('Panic key',instantKeyName(Bypass.panicKey or 0),function()
				self.capture='bypass'
				self.prior={}
				for _,k in ipairs(captureKeys) do if k<256 then self.prior[k]=readInstantKey(k) end end
			end,'bind')
			native('Bypass AntiAim','bypassAntiAim')
			native('Anti-Aim','antiAim')
			native('Force PvP / Friendly Fire','friendlyFire')
			native('No ragdoll','ragdoll')
			native('Seatbelt','belt')
		elseif name=='AC Monitor' then
			local function brief(s,n)
				s=tostring(s or '-')
				if #s>n then return s:sub(1,n-1)..'~' end
				return s
			end
			row('Shield',Bypass.enabled and 'ACTIVO' or 'APAGADO',function()
				Bypass.enabled=not Bypass.enabled;Bypass:save()
			end,'toggle')
			row('Estado',Bypass:threatLabel(),nil,'log')
			row('Recursos',brief(Bypass:acLabel(),34),nil,'log')
			choice('Modo noclip',Bypass,'noclipMode',{'Cliente','Servidor'},function(v) Bypass.noclipMode=v;Bypass:save() end)
			row('Cold mode',Bypass:cold() and 'ACTIVO' or 'Listo',function() Bypass:engageCold(8000,'manual') end,'action')
			row('Probar escaneo',tostring(#Bypass.detected),function() Bypass.scanNext=0;Bypass:scanResources();notify('AC: '..Bypass:acLabel()) end,'action')
			row('Escaneos',tostring(Bypass.scans or 0),nil,'log')
			row('Sondas bloqueadas',tostring(Bypass.probes or 0),nil,'log')
			row('Eventos filtrados',tostring(Bypass.blocked or 0),nil,'log')
			row('Teleports ocultos',tostring(Bypass.cloakedTeleports or 0),nil,'log')
			row('Ultima sonda',brief(Bypass.lastProbe,34),nil,'log')
			row('Ultimo evento',brief(Bypass.lastBlocked,34),nil,'log')
			row('Ultimo cold',brief(Bypass.lastCold,34),nil,'log')
			for i=1,math.min(5,#Bypass.log) do
				local entry=Bypass.log[i]
				row(brief(entry.text,36),entry.t,nil,'log')
			end
			row('Reset contadores',nil,function()
				Bypass.probes,Bypass.blocked,Bypass.cloakedTeleports=0,0,0
				Bypass.log={}
				notify('Contadores del escudo reiniciados')
			end,'action')
			row('Volver',nil,function() self:back() end,'action')
		elseif name=='Player' then
			warpLink()
			row('Outfit Clone',Outfit.cloned and 'ON' or 'OFF',function() self:enter('Outfit Clone') end,'link')
			action('Restore health');action('Full armour');action('Clear blood');action('Stop animation')
			go('Player settings')
		elseif name=='Player settings' then
			stat('Health',GetEntityHealth,SetEntityHealth)
			stat('Armour',GetPedArmour,SetPedArmour,100)
			toggle('Godmode',U.player,'god')
			native('Super jump','jump');native('Regenerate health','regenHealth')
			native('Regenerate armour','regenArmor');native('Unlimited stamina','stamina')
			native('No ragdoll','ragdoll');native('No fall','noFall');native('Seatbelt','belt')
			action('Stop animation');action('Suicide')
		elseif name=='Vehicle' then
			row('No Collision',NoCollision.enabled and 'ON' or 'OFF',function() self:enter('No Collision') end,'link',2)
			native('Instant Enter Vehicle','instantEnter')
			native('Instant Exit','instantExit')
			go('Instant Speed')
			action('Toggle engine');action('Repair vehicle');action('Clean vehicle')
			action('Flip vehicle');action('Stop vehicle');action('Upgrade vehicle')
			go('Vehicle settings')
		elseif name=='Vehicle settings' then
			go('Vehicle tools')
			row('No Collision',NoCollision.enabled and 'ON' or 'OFF',function() self:enter('No Collision') end,'link',2)
			native('Godmode','vehicleGod');native('Enable engine','engine')
			native('Speedhack','boost');native('Autopilot','autopilot')
			native('Fly','fly');native('Instant Enter Vehicle','instantEnter')
			native('Instant Exit','instantExit');native('Skip enter animation','skipEnter')
		elseif name=='No Collision' then
			row('No-Collision',NoCollision.enabled,function() NoCollision:toggle() end,'toggle')
			row('Atajo (opcional)',instantKeyName(NoCollision.key),function()
				self.capture='nocollision'
				self.prior={}
				for _,k in ipairs(captureKeys) do if k<256 then self.prior[k]=readInstantKey(k) end end
			end,'bind')
			row('Limpiar atajo',nil,function() NoCollision.key=0;NoCollision.wasDown=false end,'action')
			toggle('Atravesar vehículos',NoCollision,'vehicles')
			toggle('Atravesar jugadores / peds',NoCollision,'peds')
			toggle('Atravesar objetos / farolas',NoCollision,'objects')
			toggle('Transparencia fantasma',NoCollision,'ghostAlpha')
			number('Radio de detección',NoCollision,'range',20,150,10,' m')
		elseif name=='Vehicle tools' then
			choice('Model',U.vehicle,'model',vehicleModels)
			toggle('Enter after creation',U.vehicle,'warp')
			action('Spawn local vehicle');action('Clean vehicle')
			number('Torque',Native.tuning,'boost',10,30,1,'x',10)
			number('Flight speed',Native.tuning,'fly',5,100,5,' m/s')
			go('Instant Speed')
		elseif name=='Instant Speed' then
			row('Shortcut',instantKeyName(Native.tuning.instantKey),function()
				InstantSpeed:beginCapture();self.capture='speed'
			end,'bind')
			number('Speed per press',Native.tuning,'instantSpeed',1,300,1,' km/h')
			row('Clear shortcut',nil,function() Native.tuning.instantKey=0;InstantSpeed.speedKey=0 end,'action')
		elseif name=='Combat' then
			row('Glitch Aimbot',GlitchAim.enabled and 'ON' or 'OFF',function() self:enter('Glitch Aimbot') end,'link',3)
			toggle('Crosshair',U.visual,'crosshair')
			number('Size',U.visual,'radius',1,18,1,' px')
			number('Thickness',U.visual,'thickness',1,4,1,' px')
			go('More settings')
			go('Friends')
			native('Anti-Aim','antiAim');native('Bypass AntiAim','bypassAntiAim');native('Force PvP / Friendly Fire','friendlyFire')
		elseif name=='Glitch Aimbot' then
			row('Glitch Aimbot',GlitchAim.enabled,function() GlitchAim.enabled=not GlitchAim.enabled;if not GlitchAim.enabled then GlitchAim:clear() end end,'toggle')
			row('Keybind (mantener)',instantKeyName(GlitchAim.key),function()
				self.capture='glitchaim'
				self.prior={}
				for _,k in ipairs(captureKeys) do if k<256 then self.prior[k]=readInstantKey(k) end end
			end,'bind')
			toggle('Contorno Glitch',GlitchAim,'glitchDraw')
			toggle('Mostrar FOV',GlitchAim,'showFov')
			choice('Hueso objetivo',GlitchAim,'boneChoice',{'Cabeza','Pecho','Pelvis'})
			number('FOV captura',GlitchAim,'fov',50,450,10,' px')
			number('Suavizado',GlitchAim,'smooth',5,100,5,'%')
			number('Sens. cambio',GlitchAim,'flickSens',10,100,5,'%')
			toggle('Solo visibles',GlitchAim,'visibleOnly')
			toggle('Ignorar vehículos',GlitchAim,'ignoreVehicles')
		elseif name=='More settings' then
			local opts=U.values[1]
			local function flag(label,key)
				row(label,opts[key],function() set(key,not opts[key]) end,'toggle')
			end
			flag('Vector aimbot','enabled')
			local binding=U.binds['1:enabled']
			row('Shortcut',binding and binding[2] or 'Assign',function() self.capture='shortcut' end,'bind')
			go('Friends')
			if opts.enabled then
				range('Radius',opts.radius,1,180,1,function(v) set('radius',v) end)
				range('Smooth',opts.speed,0,100,1,function(v) set('speed',v) end,'',10)
				choice('Target bone',opts,'boneChoice',{'Bone 0','Bone 1','Bone 2'})
				flag('Draw radius','fov')
				choice('Activation',opts,'ignore',{'RMB','LMB','ALT'})
				flag('Vehicle occupants','occupants');flag('Is visible','visible')
				choice('Pause when',opts,'pause',{'Menu open','Never'})
				flag('Draw crosshair','marker')
			end
		elseif name=='Friends' then
			if self.editing then
				row('Name',self.editing.value,nil,'field')
				row('Save name','Enter',nil,'action')
				row('Paste','Ctrl + V',nil,'action')
				row('Cancel','Esc',nil,'log')
			else
				row('Add friend',#self.friends..' / 32',function()
					self.pos=1;self.scroll=0;self:startName()
				end,'action')
				row('Full aim pause',self.pauseReason or 'No names',nil,'log')
				for i,friend in ipairs(self.friends) do
					row(friend,'Remove',function()
						self.removeIndex=i
						self:enter('Remove friend')
					end,'link')
				end
			end
		elseif name=='Remove friend' then
			row('Cancel',nil,function() self:back() end,'action')
			row('Remove',nil,function()
				table.remove(self.friends,self.removeIndex)
				self:saveFriends()
				self:back()
				notify('Name removed')
			end,'action')
			row(self.friends[self.removeIndex] or '',nil,nil,'log')
		elseif name=='Online' then
			action('Copy server name');action('Copy coordinates')
			go('Session')
			go('Friends')
		elseif name=='Session' then
			go('Profiles')
			go('Waypoints')
			action('Save position');action('Return to position');action('Paste position')
			action('Copy coordinates');action('Spawn local ped')
		elseif name=='Chaos' then
			action('Ragdoll');action('Stop animation')
			action('Spawn local ped');action('Remove local entities')
		elseif name=='Visuals' then
			toggle('FPS counter',U.visual,'fps')
			toggle('Coordinates',U.visual,'coordinates')
			toggle('Crosshair',U.visual,'crosshair')
			toggle('Rainbow color',U.visual,'rainbow')
			go('Visual settings')
		elseif name=='Visual settings' then
			go('Players');go('Indicators');go('Style');go('Spectators')
		elseif name=='Players' then
			local cfg=U.espConfig
			toggle('Player visuals',cfg,'enabled')
			toggle('Health bar',cfg,'showHp');toggle('Armour bar',cfg,'showArmor')
			toggle('Boxes',cfg,'showBox');toggle('Lines',cfg,'showSnap')
			toggle('Box fill',cfg,'showFill');toggle('Head marker',cfg,'showHead')
			toggle('Names',cfg,'showName');toggle('ID',cfg,'showId')
			toggle('Distance',cfg,'showDist');toggle('Vehicle seat',cfg,'showSeat')
			choice('Box style',cfg,'boxStyle',{'Curved','Corners','Full'})
			number('Max distance',cfg,'maxDist',50,500,25,' m')
		elseif name=='Indicators' then
			local cfg=U.espConfig
			toggle('Health bar',cfg,'showHp');toggle('Armour bar',cfg,'showArmor')
			toggle('Voice highlight',cfg,'showVoice');toggle('Head dot',cfg,'showHead')
			toggle('Snaplines',cfg,'showSnap');toggle('Crosshair',U.visual,'crosshair')
			toggle('Frame counter',U.visual,'fps');toggle('Coordinates',U.visual,'coordinates')
			number('Crosshair size',U.visual,'radius',2,16,1,' px')
		elseif name=='Style' then
			local cfg=U.espConfig
			number('Box scale',cfg,'boxScale',50,200,10,'%')
			number('Corner length',cfg,'cornerLen',14,46,2,'%')
			number('Line width',cfg,'thickness',6,30,1,' px',10)
			number('Text scale',cfg,'textScale',50,200,10,'%')
			choice('Theme',cfg,'colorIdx',{'Azure','Gold','Cyan','Emerald','Crimson','Purple','White'})
			toggle('Animated color',cfg,'rainbow')
		elseif name=='Spectators' then
			toggle('Spectator list',U.spectators,'enabled')
			choice('Position',U.spectators,'dock',{'Top right','Top left','Bottom right'})
			row('Page',tostring(U.spectators.page),function(dir)
				U.spectators.page=math.max(1,U.spectators.page+dir)
			end,'choice')
		elseif name=='FUN' then
			go('Waypoints')
			row('No Collision',NoCollision.enabled and 'ON' or 'OFF',function() self:enter('No Collision') end,'link',2)
			row('Freeze Time',FreezeTime.active and 'ON' or 'OFF',function() self:enter('Freeze Time') end,'link',17)
			row('Nombre animado',Alias.enabled and 'ON' or 'OFF',function() self:enter('Nombre animado') end,'link',18)
			row('Staff Swarm',StaffSwarm.enabled and 'ON' or 'OFF',function() self:enter('Staff Swarm') end,'link',4)
			row('Spectate',Follow.active and 'ON' or 'OFF',function() self:enter('Spectate') end,'link')
			row('Outfit Clone',Outfit.cloned and 'ON' or 'OFF',function() self:enter('Outfit Clone') end,'link')
			warpLink()
			action('Save position');action('Return to position');action('Copy coordinates');action('Paste position')
			go('World')
		elseif name=='Waypoints' then
			if self.editing then
				row('Nombre',self.editing.value,nil,'field')
				row('Guardar ruta','Enter',nil,'action')
				row('Pegar','Ctrl + V',nil,'action')
				row('Cancelar','Esc',nil,'action')
			else
				row('Guardar posición actual',#Waypoints.list..' / 32',function()
					self.pos=1;self.scroll=0;Waypoints:beginAdd(self)
				end,'action')
				row('Guardar rápido',nil,function() Waypoints:addCurrent(nil) end,'action')
				row('Ir al marcador del mapa',nil,function() Waypoints:teleportMapBlip() end,'action')
				local myPos=(type(PlayerPedId)=='function' and type(GetEntityCoords)=='function') and position(PlayerPedId()) or nil
				for i,wp in ipairs(Waypoints.list) do
					local distStr='Abrir'
					if myPos then
						local dx,dy,dz=wp.x-myPos.x,wp.y-myPos.y,wp.z-myPos.z
						distStr=('%.0f m'):format(math.sqrt(dx*dx+dy*dy+dz*dz))
					end
					row(wp.name,distStr,function()
						Waypoints.selected=i
						self:enter('Waypoint Detail')
					end,'link')
				end
				if #Waypoints.list==0 then row('Sin rutas guardadas','Añade una arriba',nil,'log') end
			end
		elseif name=='Waypoint Detail' then
			local wp=Waypoints.list[Waypoints.selected]
			if not wp then
				row('Ruta no encontrada',nil,function() self:back() end,'action')
			else
				row('Teletransportar aquí',nil,function()
					Waypoints:teleportCoords(wp.x,wp.y,wp.z,wp.heading)
					notify('TP a '..wp.name)
				end,'action')
				row('Copiar coordenadas',nil,function()
					assert(S.CopyToClipboard,'Clipboard API unavailable')
					S.CopyToClipboard(('vector3(%.3f, %.3f, %.3f)'):format(wp.x,wp.y,wp.z))
					notify('Coordenadas copiadas')
				end,'action')
				row('Eliminar ruta',nil,function()
					Waypoints:remove(Waypoints.selected)
					self:back()
				end,'action')
				row('Coords',('%.1f, %.1f, %.1f'):format(wp.x,wp.y,wp.z),nil,'log')
			end
		elseif name=='Freeze Time' then
			row('Freeze Time',FreezeTime.active,function() FreezeTime:toggle() end,'toggle')
			row('Atajo (opcional)',instantKeyName(FreezeTime.key),function()
				self.capture='freeze'
				self.prior={}
				for _,k in ipairs(captureKeys) do if k<256 then self.prior[k]=readInstantKey(k) end end
			end,'bind')
			row('Limpiar atajo',nil,function() FreezeTime.key=0;FreezeTime.wasDown=false end,'action')
			toggle('Congelar jugadores',FreezeTime,'freezePeds')
			toggle('Congelar vehículos',FreezeTime,'freezeVehs')
			toggle('Oculto al activar',FreezeTime,'ghost')
			toggle('Pausar reloj',FreezeTime,'pauseClock')
			toggle('Efecto visual',FreezeTime,'visualFx')
		elseif name=='Spectate' then
			Follow:scan()
			toggle('Seguimiento persistente',Follow,'persistent')
			if Follow.active then
				row(Follow.waiting and 'Dejar de seguir (esperando)' or 'Dejar de seguir',nil,function() Follow:stop() end,'action')
			end
			for _,player in ipairs(Follow.players) do
				row(player.label,player.id==Follow.target and 'ON' or 'Seguir',function()
					Follow:start(player.id)
					U.open=false
				end,'action')
			end
			if #Follow.players==0 then row('Sin jugadores disponibles','',nil,'log') end
		elseif name=='Outfit Clone' then
			row('Estado',Outfit:stateLabel(),nil,'log')
			row('Volver a skin original',nil,function() Outfit:revert() end,'action')
			choice('Slot',Outfit,'slot',Outfit.slots)
			row('Guardar outfit clonado',Outfit:slotLabel(),function() Outfit:saveSlot() end,'action')
			row('Cargar outfit guardado',Outfit:slotLabel(),function() Outfit:loadSlot() end,'action')
			row('Borrar slot',nil,function() Outfit:removeSlot() end,'action')
			row('Escanear jugador',nil,function() self:enter('Outfit Players') end,'link')
		elseif name=='Outfit Players' then
			Follow:scan()
			for _,player in ipairs(Follow.players) do
				row(player.label,Outfit.scan and Outfit.scan.pid==player.id and 'Escaneando' or 'Escanear',function()
					Outfit:beginScan(player.id,player.name)
					U.open=false
				end,'action')
			end
			if #Follow.players==0 then row('Sin jugadores disponibles','',nil,'log') end
		elseif name=='Nombre animado' then
			if self.editing then
				row('Texto',self.editing.value,nil,'field')
				row('Guardar','Enter',nil,'action')
				row('Pegar','Ctrl + V',nil,'action')
				row('Cancelar','Esc',nil,'action')
			else
				row('Nombre activo',Alias.enabled,function() Alias:toggle() end,'toggle')
				row('Texto',Alias.value,function() Alias:begin(self) end,'alias')
				choice('Atajo rápido',Alias,'preset',Alias.presets,function(i)
					Alias.preset=i
					Alias.value=Alias.presets[i]
					Alias.nextRefresh=0
					Alias:restart()
				end)
				choice('Destino',Alias,'target',Alias.targets,function(i)
					Alias.target=i
					if Alias.enabled then Alias:attach(Alias.ped) end
				end)
				row('Estilos',Alias.styles,function()
					Alias.styles=not Alias.styles
					Alias:restart()
				end,'toggle')
				if Alias.styles then
					choice('Efecto',Alias,'mode',Alias.modes,function(i) Alias.mode=i;Alias:restart() end)
					if Alias.mode~=#Alias.modes then
						range('Intervalo',Alias.delay,80,600,20,function(n) Alias.delay=n;Alias:restart() end,' ms')
					end
				end
				choice('Apagado',Alias,'timer',Alias.timers,function(i) Alias:timerChange(i) end)
			end
		elseif name=='Staff Swarm' then
			if self.editing and self.editing.swarm then
				row('Nombre',self.editing.value,nil,'field')
				row('Guardar','Enter',nil,'action')
				row('Pegar','Ctrl + V',nil,'action')
				row('Cancelar','Esc',nil,'action')
			else
				row('Activar Staff Swarm',StaffSwarm.enabled,function() StaffSwarm:toggle() end,'toggle')
				number('Cantidad admins',StaffSwarm,'count',2,5,1,'')
				choice('Modo',StaffSwarm,'mode',StaffSwarm.modes,function(i)
					StaffSwarm.mode=i;StaffSwarm.nextRefresh=0
				end)
				if StaffSwarm.mode==3 then
					range('Velocidad',StaffSwarm.delay,80,1000,20,function(n) StaffSwarm.delay=n end,' ms')
				else
					if StaffSwarm.mode==1 then
						choice('Separador',StaffSwarm,'sep',StaffSwarm.seps,function(i)
							StaffSwarm.sep=i;StaffSwarm.nextRefresh=0
						end)
					end
					toggle('Compacto (sin repetir Staff_)',StaffSwarm,'compact')
					choice('Límite chars',StaffSwarm,'limitIdx',StaffSwarm.limitLabels,function(i)
						StaffSwarm.limitIdx=i;StaffSwarm.nextRefresh=0
					end)
				end
				choice('Destino',StaffSwarm,'target',StaffSwarm.targets,function(i)
					StaffSwarm.target=i
					if StaffSwarm.enabled then StaffSwarm:attach(StaffSwarm.ped) end
				end)
				row('Configurar nombres ('..StaffSwarm.count..')',nil,function() self:enter('Staff Swarm Slots') end,'link',4)
			end
		elseif name=='Staff Swarm Slots' then
			if self.editing and self.editing.swarm then
				row('Nombre',self.editing.value,nil,'field')
				row('Guardar','Enter',nil,'action')
				row('Pegar','Ctrl + V',nil,'action')
				row('Cancelar','Esc',nil,'action')
			else
				for i=1,clamp(StaffSwarm.count,2,5) do
					row('Admin '..i,StaffSwarm.names[i] or StaffSwarm.defaults[i],function()
						StaffSwarm.slot=i
						self:enter('Staff Swarm Slot')
					end,'link')
				end
				row('Restaurar defaults',nil,function()
					for i=1,5 do
						StaffSwarm.presetIdx[i]=i
						StaffSwarm.names[i]=StaffSwarm.defaults[i]
					end
					StaffSwarm.nextRefresh=0
					notify('Nombres por defecto restaurados')
				end,'action')
			end
		elseif name=='Staff Swarm Slot' then
			local idx=clamp(StaffSwarm.slot,1,5)
			if self.editing and self.editing.swarm then
				row('Nombre',self.editing.value,nil,'field')
				row('Guardar','Enter',nil,'action')
				row('Pegar','Ctrl + V',nil,'action')
				row('Cancelar','Esc',nil,'action')
			else
				row('Actual',StaffSwarm.names[idx] or '',nil,'log')
				row('Escribir nombre',nil,function()
					self.pos=1;self.scroll=0;StaffSwarm:beginEdit(self,idx)
				end,'action')
				choice('Lista defecto',StaffSwarm.presetIdx,idx,StaffSwarm.defaults,function(v)
					StaffSwarm.presetIdx[idx]=v
					StaffSwarm.names[idx]=StaffSwarm.defaults[v]
					StaffSwarm.nextRefresh=0
				end)
			end
		elseif name=='World' then
			toggle('No clip',U.player,'noclip');toggle('Free camera',U.camera,'enabled')
			number('Noclip speed',U.player,'noclipSpeed',5,100,5,'x',10)
			number('Camera speed',U.camera,'speed',5,100,5,'x',10)
			action('Save position');action('Return to position');action('Copy coordinates');action('Paste position')
			go('Appearance');go('Profiles')
		elseif name=='Click Warp' then
			row('Enabled',Warp.enabled,function()
				local ok,missing=Warp:available()
				if not Warp.enabled and not ok then
					notify('Click Warp necesita FiveM: '..missing);return
				end
				Warp.enabled=not Warp.enabled
				Warp:clear()
				if not Warp.enabled then Warp.effectAt=nil end
			end,'toggle')
			row('Hold key',instantKeyName(Warp.key),function()
				self.capture='warp'
				self.prior={}
				for _,k in ipairs(captureKeys) do if k<256 then self.prior[k]=readInstantKey(k) end end
			end,'bind')
			number('Max distance',Warp,'range',5,150,5,' m')
			number('Altura extra',Warp,'height',0,10,1,' m')
			toggle('Entrar al vehiculo',Warp,'enterVehicle')
			row('Volver al punto anterior',Warp.lastPosition and 'Listo' or 'Sin marca',function()
				Warp:back()
			end,'action')
			row('Estado',not Warp.enabled and 'Off' or (Warp.point and 'Objetivo fijado' or 'Escaneando'),nil,'log')
		elseif name=='Scripting' then
			go('Input monitor')
			action('Copy log');action('Clear log');go('Activity')
		elseif name=='Input monitor' then
			row('Input','Ham VK',nil,'log')
			row('Screen',('%d x %d'):format(sw,sh),nil,'log')
			row('Cursor X / Y',('%.0f / %.0f'):format(Input.x,Input.y),nil,'log')
			row('Panel X / Y',('%.0f / %.0f'):format(mx,my),nil,'log')
			row('Scale',('%.0f%%'):format(U.scale*100),nil,'log')
			row('Selection',tostring(self.pos),nil,'log')
			row('Left mouse',held and 'Down' or 'Up',nil,'log')
			row('Frame',('%.1f ms'):format(dt*1000),nil,'log')
			row('Draw calls',tostring(self.drawCount or 0),nil,'log')
			row('Banner','Built in',nil,'log')
		elseif name=='Activity' then
			action('Copy log');action('Clear log')
			if #Services.logs==0 then row('No recent actions',nil,nil,'log') end
			for i=1,math.min(12,#Services.logs) do
				local e=Services.logs[i]
				local sec=math.floor(e.time/1000)
				row(e.message:gsub('[%c]',' '),('%02d:%02d'):format(math.floor(sec/60)%100,sec%60),nil,'log')
			end
		elseif name=='Settings' then
			toggle('Animations',U.settings,'motion')
			number('Menu scale',U.settings,'scale',65,160,5,'%')
			number('Panel opacity',U.settings,'panelOpacity',20,99,1,'%')
			row('Reset position','Left center',function() self.docked=true;self.side=1 end,'action')
			go('Profiles')
			go('Friends')
			go('Appearance')
			choice('Banner quality',Banner,'quality',{'x10','x5','x3'},function(v) Banner.quality=v;Banner.step=v==3 and 2 or 1 end)
			row('Menu shortcut',self:keyLabel(),function() self:chooseKey() end,'bind')
			row('Unload',nil,function() U.stop() end,'action')
		elseif name=='Appearance' then
			choice('Color theme',U.crystalFX,'theme',{'Crystal Violet','Arctic Cyan','Crimson Velvet','Emerald Prism','Sunset Rose','Cobalt Aurora','Obsidian Gold','Chroma Spectrum'})
			choice('Animation speed',U.crystalFX,'animSpeed',{'Snappy','Smooth','Cinematic'})
			toggle('Animations',U.settings,'motion')
			toggle('Surface contrast',U.settings,'blur')
			toggle('Edge lighting',U.settings,'glow')
			toggle('Aurora FX',U.crystalFX,'aurora')
			toggle('Crystal particles',U.crystalFX,'particles')
			toggle('Crystal lattice',U.crystalFX,'lattice')
			toggle('Click ripples',U.crystalFX,'ripples')
			toggle('Rim glint',U.crystalFX,'glint')
			toggle('3D parallax',U.crystalFX,'parallax')
			toggle('Context card',U.crystalFX,'tooltip')
			toggle('Watermark',U.settings,'watermark')
			toggle('Glass HUD',U.crystalFX,'hudGlass')
			toggle('Cursor trail',U.crystalFX,'cursorTrail')
			toggle('Ambient vignette',U.crystalFX,'ambientVignette')
			toggle('Google typography',U.crystalFX,'googleFonts')
			number('Menu scale',U.settings,'scale',65,160,5,'%')
			number('Panel opacity',U.settings,'panelOpacity',20,99,1,'%')
			choice('Banner quality',Banner,'quality',{'x10','x5','x3'},function(v) Banner.quality=v;Banner.step=v==3 and 2 or 1 end)
			row('Paste banner URL',nil,function()
				local ok,raw=pcall(H.getClipboard)
				local good,msg=Banner:setCustomUrl(ok and raw or nil)
				notify(msg)
			end,'action')
			row('Reset banner PNG',nil,function() notify(Banner:resetUrl()) end,'action')
			toggle('Banner reflection',self,'shine')
			toggle('Menu icons',self,'showIcons')
			choice('Dock',self,'side',{'Left','Right'},function(v) self.side=v;self.docked=true end)
			go('Input monitor')
		elseif name=='Profiles' then
			row('Configuration','0'..U.profileSlot,function(dir) U.profileSlot=(U.profileSlot+dir-1)%3+1 end,'choice')
			action('Save profile');action('Load profile')
			action('Export profile');action('Import profile')
			row('Slot status',self:slotState(),nil,'log')
			row('Storage',self:storage(),nil,'log')
		end
		return rows
	end

	function Panel:readBind()
		if Input:pressed(200) then
			self.capture=nil;InstantSpeed.capture=nil;return
		end
		if self.capture=='shortcut' then
			for _,key in ipairs(keys) do
				if Input:pressed(key[1]) and controlKeys[key[1]]~=controlKeys[166] then U.binds['1:enabled']=key;self.capture=nil;return end
			end
			return
		end
		if self.capture=='speed' then
			InstantSpeed:readCapture()
			if not InstantSpeed.capture then self.capture=nil end
			return
		end
		if self.capture=='bypass' then
			for _,k in ipairs(captureKeys) do
				if k<256 then
					local down,edge=readInstantKey(k)
					if (down or edge) and not self.prior[k] then
						if k==1 or k==controlKeys[166] or k==27 or k==3 then
							notify('Tecla reservada para el menu o cancelar.')
						else
							Bypass.panicKey=k
							Bypass:save()
							notify('Panic key  /  '..instantKeyName(k))
							self.capture=nil
						end
						self.prior[k]=true
						return
					end
					self.prior[k]=down
				end
			end
			return
		end
		for _,k in ipairs(captureKeys) do
			if k<256 then
				local down,edge=readInstantKey(k)
				if (down or edge) and not self.prior[k] then
					if k==1 or k==controlKeys[166] or k==27 then
						notify('Reservado para confirmar, abrir o cancelar.')
					else
						if self.capture=='freeze' then
							FreezeTime.key=k
							FreezeTime.wasDown=true
						elseif self.capture=='nocollision' then
							NoCollision.key=k
							NoCollision.wasDown=true
						elseif self.capture=='glitchaim' then
							GlitchAim.key=k
						else
							Warp.key=k
						end
						self.capture=nil
					end
					self.prior[k]=true
					return
				end
				self.prior[k]=down
			end
		end
	end

	-- Local preferences. Never export the account, license, session or friends.
	do
		local store={mem={},disk=type(GetResourceKvpString)=='function' and type(SetResourceKvp)=='function'}
		local prefix='k0.crystal.one.v1.'
		local function read(id)
			if store.mem[id] then return store.mem[id] end
			if store.disk then
				local ok,v=pcall(GetResourceKvpString,prefix..id)
				if not ok then store.disk=false
				elseif type(v)=='string' and #v>0 and #v<24576 then store.mem[id]=v end
			end
			return store.mem[id]
		end
		local function save(id,v)
			store.mem[id]=v
			if not store.disk then return false end
			local ok=pcall(SetResourceKvp,prefix..id,v)
			local valid,result=pcall(GetResourceKvpString,prefix..id)
			if not ok or not valid or result~=v then store.disk=false end
			return store.disk
		end
		local cached=tonumber(read('menuKey'))
		if cached and cached>=2 and cached<255 and cached%1==0 and cached~=27 and cached~=3 then
			controlKeys[166]=cached
		end
		function Panel:rememberKey(k)
			save('menuKey',tostring(k))
		end
		Waypoints.persistSave=save
		Waypoints:loadRaw(read('waypoints'))
		local function checkInt(n,lo,hi)
			n=tonumber(n)
			assert(n and n>=lo and n<=hi and n%1==0,'Invalid setting')
			return n
		end
		local function makeConfig()
			local x=math.floor(10000*Panel.posX/sw+.5)
			local y=math.floor(10000*Panel.posY/sh+.5)
			local fields={Panel.docked and 1 or 0,x,y,Warp.key,Warp.range,U.visual.radius,
				U.visual.thickness,U.visual.color,U.vehicle.model,U.player.noclipSpeed,
				U.player.spinSpeed,U.camera.speed,U.binds['1:enabled'] and U.binds['1:enabled'][1] or 0}
			for _,flag in ipairs({U.visual.crosshair,U.visual.fps,U.visual.coordinates,U.visual.rainbow,
				U.vehicle.warp,U.player.god,U.player.noclip,U.player.invisible,U.player.spin,U.camera.enabled}) do
				fields[#fields+1]=flag and 1 or 0
			end
			fields[24],fields[25]=Banner.quality,Panel.side
			fields[26],fields[27]=Panel.shine and 1 or 0,Panel.showIcons and 1 or 0
			fields[28],fields[29]=Warp.enterVehicle and 1 or 0,Warp.height
			return 'CRYSTAL/2 '..table.concat(fields,',')..'\n'..exportProfile()
		end
		local function restore(raw)
			assert(type(raw)=='string' and #raw<24576,'Invalid profile')
			if raw:match('^K0HAM/1[\r\n]') then return applyProfileText(raw) end
			local header,text=raw:match('^CRYSTAL/2 ([%d,]+)\r?\n(.+)$')
			assert(header and not header:find(',,') and header:match('^%d.*%d$'),'Invalid profile header')
			local limits={{0,1},{0,10000},{0,10000},{2,254},{5,150},{1,18},{1,4},{1,3},
				{1,#vehicleModels},{5,100},{1,50},{5,100},{0,344}}
			local val={}
			for field in header:gmatch('%d+') do
				local limit=limits[#val+1] or (#val==23 and {1,3} or #val==24 and {1,2} or #val==28 and {0,10} or {0,1})
				val[#val+1]=checkInt(field,limit[1],limit[2])
			end
			assert((#val==23 or #val==27 or #val==29) and val[4]~=27,'Invalid configuration')
			local shortcut
			for _,key in ipairs(keys) do if key[1]==val[13] then shortcut=key end end
			assert(val[13]==0 or shortcut,'Invalid key')
			applyProfileText(text)
			Panel.docked=val[1]==1
			Panel.posX,Panel.posY=val[2]*sw/10000,val[3]*sh/10000
			Warp.key,Warp.range=val[4],val[5]
			Warp.enterVehicle,Warp.height=true,0
			if #val>=29 then Warp.enterVehicle,Warp.height=val[28]==1,val[29] end
			if Warp.key==controlKeys[166] then Warp.key=Warp.key==88 and 90 or 88 end
			if #val>=27 then
				Banner.quality,Panel.side=val[24],val[25]
				Banner.step=Banner.quality==3 and 2 or 1
				Panel.shine,Panel.showIcons=val[26]==1,val[27]==1
			end
			U.visual.radius,U.visual.thickness,U.visual.color=val[6],val[7],val[8]
			U.vehicle.model=val[9]
			U.player.noclipSpeed,U.player.spinSpeed,U.camera.speed=val[10],val[11],val[12]
			U.binds['1:enabled']=shortcut
			U.visual.crosshair,U.visual.fps,U.visual.coordinates,U.visual.rainbow=val[14]==1,val[15]==1,val[16]==1,val[17]==1
			U.vehicle.warp=val[18]==1
			U.player.god,U.player.noclip,U.player.invisible,U.player.spin=val[19]==1,val[20]==1,val[21]==1,val[22]==1
			U.camera.enabled=val[23]==1
		end
		function Panel:storage()
			return store.disk and 'Local' or 'Session'
		end
		function Panel:slotState()
			return read('slot'..U.profileSlot) and 'Saved' or 'Empty'
		end
		U.registerAction('Save profile',function()
			local slot=U.profileSlot
			local persisted=save('slot'..slot,makeConfig())
			return persisted and ('Profile '..slot..' saved locally') or 'Session only. Export to keep this profile.'
		end)
		U.registerAction('Load profile',function()
			local raw=read('slot'..U.profileSlot)
			if not raw then return 'This slot is empty' end
			restore(raw)
			return 'Profile '..U.profileSlot..' loaded'
		end)
		U.registerAction('Export profile',function()
			hamCall('copyToClipboard',makeConfig())
			return 'Settings copied. Friends remain private.'
		end)
		U.registerAction('Import profile',function()
			restore(hamCall('getClipboard'))
			return 'Settings imported. Save to keep them.'
		end)
		U.exportProfile=makeConfig
		Panel.friends={}
		local function clean(s)
			if type(s)~='string' then return end
			s=s:match('^%s*(.-)%s*$')
			if #s>0 and #s<=32 and not s:find('[%c]') then return s end
		end
		for value in (read('friends') or ''):gmatch('[^\n]+') do
			local name=clean(value)
			if name and #Panel.friends<32 then Panel.friends[#Panel.friends+1]=name end
		end
		function Panel:saveFriends()
			self.lookup={}
			for _,s in ipairs(self.friends) do self.lookup[s:lower()]=true end
			local data=table.concat(self.friends,'\n')
			return save('friends',#data==0 and '\n' or data)
		end
		function Panel:checkFriends()
			U.friendPause=false
			if #self.friends==0 then self.pauseReason='No names';return end
			if not self.lookup then
				self.lookup={}
				for _,s in ipairs(self.friends) do self.lookup[s:lower()]=true end
			end
			-- Ham has no per-player exclusion API. Only inhibit the entire feature.
			U.friendPause=true
			self.pauseReason='Roster unavailable'
			if type(GetActivePlayers)~='function' or type(GetPlayerName)~='function' then return end
			local ok,list=pcall(GetActivePlayers)
			if not ok or type(list)~='table' or #list==0 then return end
			for _,id in ipairs(list) do
				local good,name=pcall(GetPlayerName,id)
				name=good and clean(name)
				if not name then return end
				if self.lookup[name:lower()] then self.pauseReason='Friend present';return end
			end
			self.pauseReason='No match'
			U.friendPause=false
		end
		local function keymap()
			local k={}
			for i=48,90 do if i<=57 or i>=65 then k[i]=readInstantKey(i) end end
			for _,i in ipairs({8,13,27,32,189,190,109}) do k[i]=readInstantKey(i) end
			return k
		end
		function Panel:startName()
			if #self.friends>=32 then notify('Maximum 32 names');return end
			self.editing={value='',prev=keymap()}
		end
		function Panel:editFriend()
			local e=self.editing
			local k=keymap()
			local function pressed(code) return k[code] and not e.prev[code] end
			if pressed(27) or (click and (inside(0,self.card2Y,self.W,self.headerH) or inside(0,self.listTop+self.rowH*3,self.W,self.rowH))) then self.editing=nil;return end
			if pressed(13) or (click and inside(0,self.listTop+self.rowH,self.W,self.rowH)) then
				local name=clean(e.value)
				e.prev=k
				if not name then notify('Enter a player name');return end
				for _,other in ipairs(self.friends) do
					if other:lower()==name:lower() then notify('Already in Friends');return end
				end
				table.insert(self.friends,name)
				self.editing=nil
				notify(self:saveFriends() and 'Friend saved locally' or 'Friend saved for this session')
				return
			end
			local ctrl=readInstantKey(17)
			local shift=readInstantKey(16)
			if (ctrl and pressed(86)) or (click and inside(0,self.listTop+self.rowH*2,self.W,self.rowH)) then
				local ok,raw=pcall(H.getClipboard)
				if ok and clean(raw) then e.value=clean(raw) else notify('Paste a single name, up to 32 bytes') end
			elseif pressed(8) then
				e.value=e.value:gsub('[%z\1-\127\194-\244][\128-\191]*$','')
			elseif not ctrl and #e.value<32 then
				for i=48,90 do
					if pressed(i) then e.value=e.value..string.char((i>=65 and not shift) and i+32 or i);break end
				end
				if pressed(189) or pressed(109) then e.value=e.value..(shift and '_' or '-')
				elseif pressed(32) then e.value=e.value..' '
				elseif pressed(190) then e.value=e.value..'.' end
			end
			e.prev=k
		end
	end

	-- =========================================================================
	-- CRYSTAL VELVET BENTO VISUAL ENGINE v2.0 — PART 1: THEMES, COLOR & FONTS
	-- Pure visual architecture for Ham native overlay (zero feature changes).
	-- =========================================================================
	local CrystalFX = {
		theme = 1,
		animSpeed = 2,      -- 1 = Snappy, 2 = Smooth, 3 = Cinematic
		aurora = true,
		particles = true,
		lattice = true,
		ripples = true,
		glint = true,
		parallax = true,
		tooltip = true,
		hudGlass = true,
		watermarkDock = 1,  -- 1 = Top Right, 2 = Top Left
		googleFonts = true,
	}
	U.crystalFX = CrystalFX

	-- Color mathematics & perceptual blending utilities
	local ColorMath = {}

	function ColorMath.clamp01(v)
		if v < 0 then return 0 end
		if v > 1 then return 1 end
		return v
	end

	function ColorMath.mix(a, b, t)
		t = ColorMath.clamp01(t)
		local u = 1 - t
		return {
			a[1] * u + b[1] * t,
			a[2] * u + b[2] * t,
			a[3] * u + b[3] * t,
		}
	end

	function ColorMath.mix4(a, b, t)
		t = ColorMath.clamp01(t)
		local u = 1 - t
		return {
			a[1] * u + b[1] * t,
			a[2] * u + b[2] * t,
			a[3] * u + b[3] * t,
			(a[4] or 1) * u + (b[4] or 1) * t,
		}
	end

	function ColorMath.brighten(c, amount)
		local k = ColorMath.clamp01(amount or 0.15)
		return {
			c[1] + (1 - c[1]) * k,
			c[2] + (1 - c[2]) * k,
			c[3] + (1 - c[3]) * k,
		}
	end

	function ColorMath.dim(c, amount)
		local k = 1 - ColorMath.clamp01(amount or 0.25)
		return {c[1] * k, c[2] * k, c[3] * k}
	end

	function ColorMath.withAlpha(c, a)
		return {c[1], c[2], c[3], a}
	end

	function ColorMath.hslToRgb(h, s, l)
		h = h % 1
		if s <= 0 then return {l, l, l} end
		local function hue2rgb(p, q, t)
			if t < 0 then t = t + 1 end
			if t > 1 then t = t - 1 end
			if t < 1 / 6 then return p + (q - p) * 6 * t end
			if t < 1 / 2 then return q end
			if t < 2 / 3 then return p + (q - p) * (2 / 3 - t) * 6 end
			return p
		end
		local q = l < 0.5 and (l * (1 + s)) or (l + s - l * s)
		local p = 2 * l - q
		return {
			hue2rgb(p, q, h + 1 / 3),
			hue2rgb(p, q, h),
			hue2rgb(p, q, h - 1 / 3),
		}
	end

	-- 8 curated Crystal Glass palettes + live spring-morphed active palette
	local CrystalThemes = {
		names = {
			'Crystal Violet',
			'Arctic Cyan',
			'Crimson Velvet',
			'Emerald Prism',
			'Sunset Rose',
			'Cobalt Aurora',
			'Obsidian Gold',
			'Chroma Spectrum',
		},
		presets = {
			{
				name = 'Crystal Violet',
				accent = {.68, .28, .99},
				soft = {.865, .68, 1.00},
				glowA = {.64, .28, 1.00},
				glowB = {.44, .56, 1.00},
				glowC = {.82, .34, .96},
				glassDark = {.046, .038, .070},
				glassLight = {.076, .064, .106},
				pillBase = {.44, .30, .68},
				pillGradL = {.64, .36, .99},
				pillGradR = {.22, .16, .36},
				border = {.78, .73, .94},
				rim = {.95, .91, 1.00},
				bar = {.86, .56, 1.00},
				prog = {.76, .46, 1.00},
				dim = {.65, .62, .74},
			},
			{
				name = 'Arctic Cyan',
				accent = {.14, .78, .98},
				soft = {.62, .93, 1.00},
				glowA = {.12, .74, .98},
				glowB = {.28, .48, 1.00},
				glowC = {.34, .96, .88},
				glassDark = {.032, .052, .074},
				glassLight = {.056, .084, .112},
				pillBase = {.18, .44, .60},
				pillGradL = {.18, .76, .98},
				pillGradR = {.10, .24, .36},
				border = {.64, .88, .98},
				rim = {.88, .98, 1.00},
				bar = {.40, .90, 1.00},
				prog = {.22, .84, .99},
				dim = {.58, .69, .76},
			},
			{
				name = 'Crimson Velvet',
				accent = {.96, .20, .38},
				soft = {1.00, .64, .72},
				glowA = {.94, .18, .36},
				glowB = {.74, .18, .58},
				glowC = {1.00, .40, .34},
				glassDark = {.066, .034, .048},
				glassLight = {.104, .056, .076},
				pillBase = {.58, .20, .32},
				pillGradL = {.96, .24, .42},
				pillGradR = {.32, .12, .18},
				border = {.96, .70, .78},
				rim = {1.00, .90, .93},
				bar = {1.00, .44, .56},
				prog = {.96, .28, .44},
				dim = {.74, .60, .66},
			},
			{
				name = 'Emerald Prism',
				accent = {.16, .86, .56},
				soft = {.62, .98, .80},
				glowA = {.14, .84, .54},
				glowB = {.14, .66, .86},
				glowC = {.42, .96, .64},
				glassDark = {.032, .062, .054},
				glassLight = {.054, .096, .084},
				pillBase = {.18, .50, .38},
				pillGradL = {.18, .86, .58},
				pillGradR = {.10, .28, .22},
				border = {.64, .94, .82},
				rim = {.88, 1.00, .94},
				bar = {.38, .96, .72},
				prog = {.22, .90, .62},
				dim = {.58, .72, .67},
			},
			{
				name = 'Sunset Rose',
				accent = {.98, .38, .64},
				soft = {1.00, .74, .84},
				glowA = {.98, .36, .62},
				glowB = {.96, .54, .34},
				glowC = {.82, .34, .92},
				glassDark = {.068, .038, .058},
				glassLight = {.104, .062, .090},
				pillBase = {.60, .26, .44},
				pillGradL = {.98, .40, .66},
				pillGradR = {.34, .16, .26},
				border = {.98, .74, .84},
				rim = {1.00, .92, .96},
				bar = {1.00, .56, .76},
				prog = {.98, .46, .68},
				dim = {.75, .62, .69},
			},
			{
				name = 'Cobalt Aurora',
				accent = {.28, .52, 1.00},
				soft = {.68, .82, 1.00},
				glowA = {.26, .50, 1.00},
				glowB = {.54, .32, .98},
				glowC = {.24, .78, .98},
				glassDark = {.036, .044, .078},
				glassLight = {.060, .074, .118},
				pillBase = {.24, .36, .66},
				pillGradL = {.32, .56, 1.00},
				pillGradR = {.14, .20, .38},
				border = {.70, .80, .98},
				rim = {.90, .95, 1.00},
				bar = {.48, .70, 1.00},
				prog = {.36, .60, 1.00},
				dim = {.60, .66, .78},
			},
			{
				name = 'Obsidian Gold',
				accent = {.96, .72, .22},
				soft = {1.00, .88, .58},
				glowA = {.94, .68, .20},
				glowB = {.84, .44, .18},
				glowC = {1.00, .84, .42},
				glassDark = {.062, .052, .034},
				glassLight = {.096, .082, .054},
				pillBase = {.56, .42, .18},
				pillGradL = {.96, .72, .24},
				pillGradR = {.30, .24, .12},
				border = {.94, .84, .62},
				rim = {1.00, .96, .86},
				bar = {1.00, .82, .42},
				prog = {.96, .74, .26},
				dim = {.74, .69, .58},
			},
			{
				name = 'Chroma Spectrum',
				dynamic = true,
				accent = {.68, .28, .99},
				soft = {.865, .68, 1.00},
				glowA = {.64, .28, 1.00},
				glowB = {.44, .56, 1.00},
				glowC = {.82, .34, .96},
				glassDark = {.046, .040, .064},
				glassLight = {.074, .066, .098},
				pillBase = {.44, .30, .68},
				pillGradL = {.64, .36, .99},
				pillGradR = {.22, .16, .36},
				border = {.80, .76, .94},
				rim = {.96, .94, 1.00},
				bar = {.86, .56, 1.00},
				prog = {.76, .46, 1.00},
				dim = {.66, .64, .74},
			},
		},
		live = nil,
	}

	function CrystalThemes:clonePreset(p)
		local out = {}
		for k, v in pairs(p) do
			if type(v) == 'table' then
				out[k] = {v[1], v[2], v[3]}
			else
				out[k] = v
			end
		end
		return out
	end

	function CrystalThemes:targetPreset()
		local idx = clamp(CrystalFX.theme or 1, 1, #self.presets)
		local p = self.presets[idx] or self.presets[1]
		if not p.dynamic then return p end
		local t = (now or 0) * .000085
		local acc = ColorMath.hslToRgb(t % 1, 0.86, 0.60)
		local sft = ColorMath.hslToRgb((t + 0.04) % 1, 0.92, 0.80)
		local gB  = ColorMath.hslToRgb((t + 0.18) % 1, 0.82, 0.58)
		local gC  = ColorMath.hslToRgb((t + 0.84) % 1, 0.84, 0.62)
		return {
			accent = acc,
			soft = sft,
			glowA = acc,
			glowB = gB,
			glowC = gC,
			glassDark = {.044, .038, .062},
			glassLight = {.072, .064, .096},
			pillBase = ColorMath.dim(acc, 0.36),
			pillGradL = acc,
			pillGradR = ColorMath.dim(gB, 0.62),
			border = ColorMath.brighten(acc, 0.45),
			rim = ColorMath.brighten(sft, 0.55),
			bar = sft,
			prog = acc,
			dim = {.66, .64, .74},
		}
	end

	function CrystalThemes:update()
		local tgt = self:targetPreset()
		if not self.live then
			self.live = self:clonePreset(tgt)
		else
			local rate = U.settings.motion and (1 - math.exp(-(dt or .016) * 9.5)) or 1
			for k, v in pairs(tgt) do
				if type(v) == 'table' then
					local cur = self.live[k]
					if not cur then
						self.live[k] = {v[1], v[2], v[3]}
					else
						cur[1] = cur[1] + (v[1] - cur[1]) * rate
						cur[2] = cur[2] + (v[2] - cur[2]) * rate
						cur[3] = cur[3] + (v[3] - cur[3]) * rate
					end
				end
			end
		end
		Panel.accent = self.live.accent
		Panel.soft = self.live.soft
		return self.live
	end

	-- Google Fonts Modern Sans Typography Loader (Plus Jakarta Sans + Outfit)
	local GoogleTypography = {
		cache = {},
		failed = {},
		sources = {
			menu = {
				name = 'PlusJakartaSans-Variable.ttf',
				url = 'https://raw.githubusercontent.com/google/fonts/main/ofl/plusjakartasans/PlusJakartaSans%5Bwght%5D.ttf',
			},
			title = {
				name = 'Outfit-Variable.ttf',
				url = 'https://raw.githubusercontent.com/google/fonts/main/ofl/outfit/Outfit%5Bwght%5D.ttf',
			},
			regular = {
				name = 'PlusJakartaSans-Variable.ttf',
				url = 'https://raw.githubusercontent.com/google/fonts/main/ofl/plusjakartasans/PlusJakartaSans%5Bwght%5D.ttf',
			},
		},
	}

	function GoogleTypography:resolve(style, size)
		if not CrystalFX.googleFonts or type(H.addCustomFont) ~= 'function' then return nil end
		local spec = self.sources[style]
		if not spec or self.failed[spec.name] then return nil end
		local sz = B.fontSize(size)
		local key = spec.name .. ':' .. sz
		if self.cache[key] ~= nil then return self.cache[key] or nil end
		local ok, font = pcall(H.addCustomFont, spec.name, spec.url, sz)
		if ok and font then
			self.cache[key] = font
			return font
		end
		self.failed[spec.name] = true
		self.cache[key] = false
		return nil
	end

	-- Upgrade B.font transparently to prefer Google Fonts for UI typography
	local baseFontResolver = B.font
	function B.font(style, size)
		local gf = GoogleTypography:resolve(style or 'body', size or 13)
		if gf then return gf end
		return baseFontResolver(style, size)
	end

	-- Direct Google Fonts Material Icons loader via Ham.addCustomFont
	local function utf8Char(cp)
		if cp < 0x80 then return string.char(cp)
		elseif cp < 0x800 then
			return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
		else
			return string.char(
				0xE0 + math.floor(cp / 4096),
				0x80 + (math.floor(cp / 64) % 64),
				0x80 + (cp % 64)
			)
		end
	end

	local GoogleIcons = {
		fonts = {},
		verified = nil,
		otfName = 'MaterialIconsOutlined-Regular.otf',
		otfUrl = 'https://raw.githubusercontent.com/google/material-design-icons/master/font/MaterialIconsOutlined-Regular.otf',
		ttfName = 'MaterialIcons-Regular.ttf',
		ttfUrl = 'https://raw.githubusercontent.com/google/material-design-icons/master/font/MaterialIcons-Regular.ttf',
		glyphs = {
			[1]  = utf8Char(0xe7fd), -- person
			[2]  = utf8Char(0xe531), -- directions_car
			[3]  = utf8Char(0xe1b3), -- gps_fixed
			[4]  = utf8Char(0xe80b), -- public
			[5]  = utf8Char(0xea0b), -- bolt
			[6]  = utf8Char(0xe8f4), -- visibility
			[7]  = utf8Char(0xe65f), -- auto_awesome
			[8]  = utf8Char(0xe86f), -- code
			[9]  = utf8Char(0xe9e0), -- shield
			[10] = utf8Char(0xe8b8), -- settings
			[12] = utf8Char(0xe5cc), -- chevron_right
			[13] = utf8Char(0xe2c7), -- folder
			[14] = utf8Char(0xe40a), -- palette
			[15] = utf8Char(0xe569), -- near_me
			[16] = utf8Char(0xe6e1), -- show_chart
			[17] = utf8Char(0xe3e7), -- flash_on
			[18] = utf8Char(0xe262), -- text_fields
			[19] = utf8Char(0xe32a), -- security
			[20] = utf8Char(0xe8e8), -- verified_user
			[21] = utf8Char(0xe7ef), -- group
			[22] = utf8Char(0xf19e), -- checkroom
			[23] = utf8Char(0xe53c), -- layers_clear
			[24] = utf8Char(0xe0c8), -- location_on
			[25] = utf8Char(0xe9f4), -- hub
		},
	}

	function GoogleIcons:getFont(pxSize)
		if self.verified == false or type(H.addCustomFont) ~= 'function' then return nil end
		local sz = bound(math.floor((pxSize or 17) / 2 + .5) * 2, 12, 32)
		if self.fonts[sz] ~= nil then return self.fonts[sz] or nil end
		local font
		local ok, res = pcall(H.addCustomFont, self.otfName, self.otfUrl, sz)
		if ok and res then font = res end
		if not font then
			local ok2, res2 = pcall(H.addCustomFont, self.ttfName, self.ttfUrl, sz)
			if ok2 and res2 then font = res2 end
		end
		if font and self.verified == nil then
			local okW, gw = pcall(function()
				H.setFont(font)
				local w1 = H.getTextWidth(self.glyphs[1])
				H.resetFont()
				return w1
			end)
			if okW and type(gw) == 'number' and gw >= sz * 0.70 then
				self.verified = true
			else
				self.verified = false
				font = nil
			end
		end
		self.fonts[sz] = font or false
		return font
	end

	function GoogleIcons:draw(id, x, y, c, size)
		local glyph = self.glyphs[id]
		if not glyph then return false end
		local drawSize = (size or 17.5) * U.scale
		local font = self:getFont(drawSize)
		if not font then return false end
		local gx = U.renderX + x * U.scale - drawSize * 0.50
		local gy = U.renderY + y * U.scale - drawSize * 0.52
		H.setFont(font)
		local ok = pcall(H.drawText, glyph, {gx, gy}, color(c[1], c[2], c[3], U.opacity),
			drawSize, false, false, {0, 0, 0, 0})
		H.resetFont()
		if ok then
			B.drawCalls = B.drawCalls + 1
			return true
		end
		return false
	end

	-- Runtime Banner URL switcher (paste PNG URL from clipboard or reset default)
	local defaultBannerUrl = Banner.pngUrl
	local defaultBannerName = Banner.pngName
	function Banner:setCustomUrl(url)
		if type(url) ~= 'string' then return false, 'URL inválida' end
		url = url:match('^%s*(.-)%s*$')
		if not url:match('^https?://') or #url > 2048 then
			return false, 'Pega una URL http(s) directa de PNG'
		end
		self.pngUrl = url
		self.pngName = 'crystal_custom_' .. tostring(math.floor((now or 0) % 100000)) .. '.png'
		self.pngTex = nil
		self.pngReq = nil
		self.pngFailed = false
		return true, 'Descargando nuevo banner PNG...'
	end

	function Banner:resetUrl()
		self.pngUrl = defaultBannerUrl
		self.pngName = defaultBannerName
		self.pngTex = nil
		self.pngReq = nil
		self.pngFailed = false
		return 'Banner PNG restaurado'
	end

	-- =========================================================================
	-- CRYSTAL VELVET BENTO VISUAL ENGINE v2.0 — PART 2: PHYSICS & GLASS SHADERS
	-- Damped spring solver, 3D cursor parallax, living crystal lattice,
	-- harmonic aurora caustics, dual-edge specular rim glints & ripple waves.
	-- =========================================================================
	local VelvetAnim = {
		springs = {},
		ripples = {},
		particles = {},
		bannerDust = {},
		rowHover = {},
		rowNudge = {},
		toastStack = {},
		fpsHistory = {},
		fpsTimer = 0,
		fpsSmooth = 60,
		lastToastRef = nil,
		openTime = 0,
		wasOpen = false,
		selSpring = {val = 0, vel = 0},
		ghostSpring = {val = 0, vel = 0},
		heightSpring = {val = 512, vel = 0},
		scrollSpring = {val = 0, vel = 0},
		progressSpring = {val = 0.1, vel = 0},
		parallaxX = {val = 0, vel = 0},
		parallaxY = {val = 0, vel = 0},
		tooltipX = {val = 18, vel = 0},
		tooltipAlpha = {val = 0, vel = 0},
		cardSprings = {
			{y = {val = 20, vel = 0}, alpha = {val = 0, vel = 0}},
			{y = {val = 28, vel = 0}, alpha = {val = 0, vel = 0}},
			{y = {val = 36, vel = 0}, alpha = {val = 0, vel = 0}},
			{y = {val = 24, vel = 0}, alpha = {val = 0, vel = 0}},
		},
		pickerHover = {0, 0, 0},
		dashHover = {web = 0, chat = 0, kb = 0, mouse = 0},
		magneticX = {val = 170, vel = 0},
	}
	U.velvetAnim = VelvetAnim

	-- Speed multiplier from CrystalFX.animSpeed (1=Snappy, 2=Smooth, 3=Cinematic)
	function VelvetAnim:speedProfile()
		local mode = CrystalFX.animSpeed or 2
		if mode == 1 then return 1.40, 1.18 end
		if mode == 3 then return 0.64, 0.84 end
		return 1.00, 1.00
	end

	-- Comprehensive Easing & Interpolation Library
	local function vClamp(v, lo, hi)
		if v < lo then return lo end
		if v > hi then return hi end
		return v
	end

	local function vLerp(a, b, t)
		return a + (b - a) * t
	end

	local function vInvLerp(a, b, v)
		if math.abs(b - a) < 1e-6 then return 0 end
		return vClamp((v - a) / (b - a), 0, 1)
	end

	local function easeOut(t)
		t = vClamp(t, 0, 1)
		local u = 1 - t
		return 1 - u * u * u
	end

	local function easeOutQuart(t)
		t = vClamp(t, 0, 1)
		local u = 1 - t
		return 1 - u * u * u * u
	end

	local function easeOutQuint(t)
		t = vClamp(t, 0, 1)
		local u = 1 - t
		return 1 - u * u * u * u * u
	end

	local function easeOutExpo(t)
		t = vClamp(t, 0, 1)
		if t >= 1 then return 1 end
		return 1 - 2 ^ (-10 * t)
	end

	local function easeOutCirc(t)
		t = vClamp(t, 0, 1)
		local u = t - 1
		return math.sqrt(math.max(0, 1 - u * u))
	end

	local function easeOutBack(t, overshoot)
		t = vClamp(t, 0, 1)
		local c1 = overshoot or 1.45
		local c3 = c1 + 1
		local u = t - 1
		return 1 + c3 * u * u * u + c1 * u * u
	end

	local function easeInOutCubic(t)
		t = vClamp(t, 0, 1)
		if t < 0.5 then return 4 * t * t * t end
		local u = -2 * t + 2
		return 1 - (u * u * u) / 2
	end

	local function easeInOutSine(t)
		t = vClamp(t, 0, 1)
		return -(math.cos(math.pi * t) - 1) * 0.5
	end

	local function smooth(t)
		t = vClamp(t, 0, 1)
		return t * t * (3 - 2 * t)
	end

	local function smootherStep(t)
		t = vClamp(t, 0, 1)
		return t * t * t * (t * (t * 6 - 15) + 10)
	end

	local function follow(current, target, rate)
		if not current or not U.settings.motion or math.abs(target - current) < .002 then
			return target
		end
		local kMul = VelvetAnim:speedProfile()
		return target + (current - target) * math.exp(-(dt or .016) * rate * kMul)
	end

	-- Second-order damped spring integrator with fixed sub-stepping
	function VelvetAnim:stepSpring(sp, target, stiffness, damping)
		if not sp then return target, 0 end
		if not U.settings.motion then
			sp.val = target
			sp.vel = 0
			return target, 0
		end
		local kMul, dMul = self:speedProfile()
		local rem = math.min(dt or .016, .06)
		local k = (stiffness or 320) * kMul
		local d = (damping or 28) * dMul
		while rem > 0 do
			local h = math.min(rem, 1 / 120)
			local force = (target - sp.val) * k
			local drag = sp.vel * d
			sp.vel = sp.vel + (force - drag) * h
			sp.val = sp.val + sp.vel * h
			rem = rem - h
		end
		if math.abs(target - sp.val) < .0015 and math.abs(sp.vel) < .0015 then
			sp.val = target
			sp.vel = 0
		end
		return sp.val, sp.vel
	end

	function VelvetAnim:namedSpring(key, target, stiffness, damping, initial)
		local sp = self.springs[key]
		if not sp then
			sp = {val = initial ~= nil and initial or target, vel = 0}
			self.springs[key] = sp
		end
		return self:stepSpring(sp, target, stiffness, damping)
	end

	-- 3D Cursor Parallax & Magnetic Row Highlight Tracking
	function VelvetAnim:updateParallax(W, Htotal)
		if not CrystalFX.parallax or not U.settings.motion or not U.open then
			self:stepSpring(self.parallaxX, 0, 120, 18)
			self:stepSpring(self.parallaxY, 0, 120, 18)
			return self.parallaxX.val, self.parallaxY.val
		end
		local nx = vClamp((mx - W * 0.5) / math.max(1, W * 0.5), -1.2, 1.2)
		local ny = vClamp((my - Htotal * 0.5) / math.max(1, Htotal * 0.5), -1.2, 1.2)
		local px = self:stepSpring(self.parallaxX, nx, 140, 20)
		local py = self:stepSpring(self.parallaxY, ny, 140, 20)
		local targetMag = vClamp(mx, 20, W - 20)
		self:stepSpring(self.magneticX, targetMag, 220, 24)
		return px, py
	end

	-- Rolling FPS sampler for Crystal Watermark Sparkline
	function VelvetAnim:sampleFps()
		local inst = 1 / math.max(.001, dt or .016)
		self.fpsSmooth = self.fpsSmooth + (inst - self.fpsSmooth) * math.min(1, (dt or .016) * 8)
		if (now or 0) >= self.fpsTimer then
			self.fpsTimer = (now or 0) + 120
			self.fpsHistory[#self.fpsHistory + 1] = vClamp(self.fpsSmooth, 10, 240)
			if #self.fpsHistory > 28 then
				table.remove(self.fpsHistory, 1)
			end
		end
	end

	-- Initialize crystal dust motes for Banner and Body lattice
	function VelvetAnim:initParticles()
		if #self.particles > 0 then return end
		local maxW = (Panel.W or 340) - 20
		for i = 1, 28 do
			local seed = i * 79 + i * i * 23
			self.particles[i] = {
				x = 12 + (seed * 37) % maxW,
				y = (seed * 53) % 340,
				vx = ((seed % 13) - 6) * 0.65,
				vy = -(3.2 + (seed % 7) * 0.85),
				r = 0.65 + (seed % 4) * 0.28,
				phase = (seed % 628) * 0.01,
				speed = 1.3 + (seed % 5) * 0.35,
				layer = (i % 3) + 1, -- depth layer for 3D parallax
			}
		end
		for i = 1, 18 do
			local seed = i * 97 + i * i * 17
			self.bannerDust[i] = {
				x = 10 + (seed * 41) % maxW,
				y = 8 + (seed * 29) % 98,
				vx = 2.4 + (seed % 5) * 0.75,
				vy = -(1.6 + (seed % 4) * 0.55),
				r = 0.55 + (seed % 3) * 0.28,
				phase = (seed % 628) * 0.01,
				speed = 1.8 + (seed % 4) * 0.4,
				layer = (i % 2) + 1,
			}
		end
	end

	function VelvetAnim:updateParticles(card2H)
		if not U.settings.motion or not CrystalFX.particles then return end
		self:initParticles()
		local stepDt = math.min(dt or .016, .05)
		local maxW = (Panel.W or 340) - 8
		local maxH = math.max(150, card2H - 36)
		for _, p in ipairs(self.particles) do
			p.x = p.x + p.vx * stepDt + math.sin(now * .0008 + p.phase) * 1.8 * stepDt
			p.y = p.y + p.vy * stepDt
			if p.y < 0 then
				p.y = maxH
				p.x = 12 + (p.x * 1.37 + 43) % (maxW - 16)
			end
			if p.x < 8 then p.x = maxW elseif p.x > maxW then p.x = 8 end
		end
		for _, p in ipairs(self.bannerDust) do
			p.x = p.x + p.vx * stepDt
			p.y = p.y + p.vy * stepDt
			if p.y < 4 then p.y = (Panel.bannerH or 114) - 6 end
			if p.x > maxW then p.x = 6 end
		end
	end

	function VelvetAnim:spawnRipple(rx, ry, rowIndex, dir)
		if not U.settings.motion or not CrystalFX.ripples then return end
		if #self.ripples >= 8 then table.remove(self.ripples, 1) end
		local W = Panel.W or 340
		self.ripples[#self.ripples + 1] = {
			x = vClamp(rx or (W * .5), 18, W - 18),
			y = ry or 0,
			row = rowIndex or 1,
			dir = dir or 1,
			born = now,
			life = 520,
			maxR = W * 0.65,
		}
		if rowIndex then
			self.rowNudge[rowIndex] = {time = now, dir = dir or 1}
		end
	end

	function VelvetAnim:pruneRipples()
		for i = #self.ripples, 1, -1 do
			if now - self.ripples[i].born >= self.ripples[i].life then
				table.remove(self.ripples, i)
			end
		end
	end

	-- Staggered 4-card Bento open/close choreography
	function VelvetAnim:updateBentoOpen(isOpen, rawProgress)
		if isOpen and not self.wasOpen and (rawProgress or 0) < 0.25 then
			self.openTime = now
			for i = 1, 4 do
				self.cardSprings[i].y.val = 14 + i * 7
				self.cardSprings[i].y.vel = 0
				self.cardSprings[i].alpha.val = 0
				self.cardSprings[i].alpha.vel = 0
			end
		end
		self.wasOpen = isOpen
		local elapsed = math.max(0, (now - self.openTime) * .001)
		local out = {}
		for i = 1, 4 do
			local stagger = (i - 1) * 0.044
			local targetA = 0
			local targetY = 10 + i * 5
			if isOpen then
				if elapsed >= stagger or not U.settings.motion then
					targetA = 1
					targetY = 0
				end
			else
				targetA = rawProgress
				targetY = (1 - rawProgress) * (8 + i * 4)
			end
			local yVal = self:stepSpring(self.cardSprings[i].y, targetY, 320, 26)
			local aVal = self:stepSpring(self.cardSprings[i].alpha, targetA, 290, 28)
			out[i] = {
				y = U.settings.motion and yVal or 0,
				alpha = U.settings.motion and vClamp(aVal * rawProgress, 0, 1) or rawProgress,
			}
		end
		return out
	end

	-- Multi-toast Crystal Glass queue manager
	function VelvetAnim:syncToasts()
		local current = U.toast
		if current and current ~= self.lastToastRef then
			self.lastToastRef = current
			table.insert(self.toastStack, 1, {
				message = tostring(current[1]):gsub('[%z\1-\31\127]', ' '),
				expires = current[2],
				born = current[3] or now,
				duration = math.max(800, (current[2] or (now + 2600)) - (current[3] or now)),
				ySpring = {val = 28, vel = 0},
				aSpring = {val = 0, vel = 0},
			})
			while #self.toastStack > 3 do
				table.remove(self.toastStack)
			end
		end
		for i = #self.toastStack, 1, -1 do
			if self.toastStack[i].expires + 300 < now then
				table.remove(self.toastStack, i)
			end
		end
	end

	-- =========================================================================
	-- GLASSFX v2 — MULTI-LAYER CRYSTAL GLASS SHADER & AMBIENT FX SYSTEM
	-- =========================================================================
	local GlassFX = {}

	function GlassFX.gradient(px, py, x, y, w, ht, left, right, vertical, op)
		if w <= 0 or ht <= 0 then return end
		local aMul = op or U.opacity
		if aMul <= .003 then return end
		local function col(t)
			return color(t[1], t[2], t[3], (t[4] or 1) * aMul)
		end
		if H.drawRectGradient then
			H.drawRectGradient({px + x * U.scale, py + y * U.scale, w * U.scale, ht * U.scale},
				col(left), col(right), vertical == true)
		else
			fill(x, y, w, ht, left, (left[4] or 1) * (aMul / math.max(.001, U.opacity)))
		end
	end

	function GlassFX.drawShadow(x, y, w, ht, r, op)
		if not U.settings.glow then return end
		local s = op or 1
		fill(x - 7, y + 4, w + 14, ht + 10, {.006, .003, .016}, .055 * s, r + 7)
		fill(x - 5, y + 3, w + 10, ht + 7,  {.008, .004, .022}, .085 * s, r + 5)
		fill(x - 3, y + 2, w + 6,  ht + 4,  {.010, .005, .028}, .135 * s, r + 3)
		fill(x - 1, y + 1, w + 2,  ht + 2,  {.012, .006, .032}, .190 * s, r + 1)
	end

	-- 3-layer harmonic Aurora / Crystal Caustics with 3D mouse parallax
	function GlassFX.drawAurora(px, py, x, y, w, ht, phaseOffset, intensity)
		if not U.settings.glow or not CrystalFX.aurora or not H.drawRectGradient then return end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local t = U.settings.motion and (now * .00062 + (phaseOffset or 0)) or (phaseOffset or 0)
		local k = intensity or 1
		local parX = (VelvetAnim.parallaxX.val or 0) * 18
		local parY = (VelvetAnim.parallaxY.val or 0) * 14

		-- Primary Aurora Ribbon (Theme Glow A)
		local cx1 = x + w * (0.28 + 0.22 * math.sin(t * 0.88)) - parX * 0.65
		local cy1 = y + ht * (0.20 + 0.14 * math.cos(t * 0.68)) - parY * 0.55
		local rw1 = math.min(w * 0.78, 225)
		local rh1 = math.min(ht * 0.52, 98)
		local gA = pal.glowA
		GlassFX.gradient(px, py, cx1 - rw1 * .5, cy1 - rh1 * .5, rw1, rh1 * .5,
			{gA[1], gA[2], gA[3], 0}, {gA[1], gA[2], gA[3], .068 * k}, true)
		GlassFX.gradient(px, py, cx1 - rw1 * .5, cy1, rw1, rh1 * .5,
			{gA[1], gA[2], gA[3], .068 * k}, {gA[1], gA[2], gA[3], 0}, true)

		-- Secondary Counter-Harmonic Ribbon (Theme Glow B)
		local cx2 = x + w * (0.76 + 0.18 * math.cos(t * 0.62 + 1.4)) + parX * 0.50
		local cy2 = y + ht * (0.74 + 0.14 * math.sin(t * 0.78 + 0.9)) + parY * 0.45
		local rw2 = math.min(w * 0.70, 200)
		local rh2 = math.min(ht * 0.46, 84)
		local gB = pal.glowB
		GlassFX.gradient(px, py, cx2 - rw2 * .5, cy2 - rh2 * .5, rw2, rh2 * .5,
			{gB[1], gB[2], gB[3], 0}, {gB[1], gB[2], gB[3], .048 * k}, true)
		GlassFX.gradient(px, py, cx2 - rw2 * .5, cy2, rw2, rh2 * .5,
			{gB[1], gB[2], gB[3], .048 * k}, {gB[1], gB[2], gB[3], 0}, true)

		-- Tertiary Caustic Shimmer (Theme Glow C)
		local cx3 = x + w * (0.52 + 0.26 * math.sin(t * 0.45 + 2.6)) - parX * 0.35
		local cy3 = y + ht * (0.48 + 0.22 * math.cos(t * 0.54 + 1.1)) - parY * 0.30
		local rw3 = math.min(w * 0.56, 165)
		local rh3 = math.min(ht * 0.34, 62)
		local gC = pal.glowC
		GlassFX.gradient(px, py, cx3 - rw3 * .5, cy3 - rh3 * .5, rw3, rh3 * .5,
			{gC[1], gC[2], gC[3], 0}, {gC[1], gC[2], gC[3], .032 * k}, true)
		GlassFX.gradient(px, py, cx3 - rw3 * .5, cy3, rw3, rh3 * .5,
			{gC[1], gC[2], gC[3], .032 * k}, {gC[1], gC[2], gC[3], 0}, true)
	end

	-- Living Crystal Lattice: floating motes + subtle constellation edges
	function GlassFX.drawLattice(x, y, w, ht, particles, baseOffsetY)
		if not U.settings.glow or not CrystalFX.particles or not particles then return end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local parX = (VelvetAnim.parallaxX.val or 0) * 6
		local parY = (VelvetAnim.parallaxY.val or 0) * 5
		local vis = {}
		local vn = 0
		for _, p in ipairs(particles) do
			local depth = (p.layer or 1) * 0.5
			local pxPos = x + p.x - parX * depth
			local pyPos = y + (baseOffsetY or 26) + p.y - parY * depth
			if pxPos > x + 6 and pxPos < x + w - 6 and pyPos > y + 8 and pyPos < y + ht - 8 then
				local tw = .16 + .18 * math.sin(now * .0016 * p.speed + p.phase)
				local tint = (p.layer == 1) and pal.soft or ((p.layer == 2) and pal.accent or pal.rim)
				circle(pxPos, pyPos, p.r, tint, tw, true)
				vn = vn + 1
				vis[vn] = {pxPos, pyPos, tw}
			end
		end
		-- Connect nearby crystal nodes with whisper-thin translucent facets
		if CrystalFX.lattice and vn >= 2 then
			local maxDist2 = 46 * 46
			for i = 1, vn - 1 do
				local a = vis[i]
				for j = i + 1, vn do
					local b = vis[j]
					local dx, dy = a[1] - b[1], a[2] - b[2]
					local d2 = dx * dx + dy * dy
					if d2 < maxDist2 then
						local falloff = 1 - math.sqrt(d2) / 46
						line(a[1], a[2], b[1], b[2], pal.soft, falloff * .085, 1)
					end
				end
			end
		end
	end

	-- Dual-edge travelling specular crystal glint (top + counter-phase bottom)
	function GlassFX.drawRimGlint(px, py, x, y, w, ht, r, speedMul, phaseOffset)
		local pal = CrystalThemes.live or CrystalThemes:update()
		local usableW = w - r * 2
		if usableW < 30 then return end
		-- Static frosted glass top & bottom bevel highlights
		line(x + r, y + 1, x + w - r, y + 1, pal.rim, .26, 1)
		if ht and ht > 24 then
			line(x + r, y + ht - 1, x + w - r, y + ht - 1, pal.border, .12, 1)
		end
		if not U.settings.glow or not CrystalFX.glint or not H.drawRectGradient then return end

		local parShift = (VelvetAnim.parallaxX.val or 0) * 0.08
		local cycle = U.settings.motion and ((now * .00022 * (speedMul or 1) + (phaseOffset or 0) + parShift) % 1) or .35
		if cycle < .60 then
			local u = cycle / .60
			local gx = x + r + usableW * u
			local span = math.min(54, usableW * .34)
			local leftX = math.max(x + r, gx - span)
			local rightX = math.min(x + w - r, gx + span)
			local env = math.sin(u * math.pi)
			local rm = pal.rim
			if gx > leftX then
				GlassFX.gradient(px, py, leftX, y + .6, gx - leftX, 1.4,
					{rm[1], rm[2], rm[3], 0}, {rm[1], rm[2], rm[3], .74 * env}, false)
			end
			if rightX > gx then
				GlassFX.gradient(px, py, gx, y + .6, rightX - gx, 1.4,
					{rm[1], rm[2], rm[3], .74 * env}, {rm[1], rm[2], rm[3], 0}, false)
			end
		end
		-- Subtle counter-phase bottom rim reflection
		if ht and ht > 28 then
			local bCycle = U.settings.motion and ((now * .00018 * (speedMul or 1) + (phaseOffset or 0) + 0.52) % 1) or .65
			if bCycle < .55 then
				local u = bCycle / .55
				local gx = x + w - r - usableW * u
				local span = math.min(44, usableW * .28)
				local leftX = math.max(x + r, gx - span)
				local rightX = math.min(x + w - r, gx + span)
				local env = math.sin(u * math.pi)
				local sf = pal.soft
				if gx > leftX then
					GlassFX.gradient(px, py, leftX, y + ht - 1.6, gx - leftX, 1.2,
						{sf[1], sf[2], sf[3], 0}, {sf[1], sf[2], sf[3], .36 * env}, false)
				end
				if rightX > gx then
					GlassFX.gradient(px, py, gx, y + ht - 1.6, rightX - gx, 1.2,
						{sf[1], sf[2], sf[3], .36 * env}, {sf[1], sf[2], sf[3], 0}, false)
				end
			end
		end
	end

	-- Complete multi-layer Crystal Glass Bento Card Renderer v2
	function GlassFX.drawCard(px, py, x, y, w, ht, r, opts)
		opts = opts or {}
		local pal = CrystalThemes.live or CrystalThemes:update()
		local op = (U.settings.panelOpacity or 86) / 100
		local skipBody = opts.skipBody == true
		GlassFX.drawShadow(x, y, w, ht, r, opts.shadowMul or 1)
		if not skipBody then
			local base = U.settings.blur and pal.glassDark or pal.glassLight
			fill(x, y, w, ht, base, op * (opts.alphaMul or .91), r)
			if w > 4 and ht > 6 then
				fill(x + 1, y + 1, w - 2, math.min(ht * .42, 34), pal.rim, .032, math.max(1, r - 1))
			end
			if opts.particles and w > r * 2 and ht > r * 2 then
				B.PushClipRect(px + (x + r * .5) * U.scale, py + (y + r * .5) * U.scale,
					math.max(1, (w - r) * U.scale), math.max(1, (ht - r) * U.scale))
				GlassFX.drawLattice(x, y, w, ht, opts.particles, opts.particleOffsetY or 26)
				B.PopClipRect()
			end
		end
		GlassFX.drawRimGlint(px, py, x, y, w, ht, r, opts.glintSpeed or 1, opts.glintPhase or 0)
		outline(x, y, w, ht, opts.borderColor or pal.border, opts.borderAlpha or .27, r, 1)
	end

	-- =========================================================================
	-- CRYSTAL VELVET BENTO VISUAL ENGINE v2.0 — PART 3: TOOLTIPS & ICONS
	-- Floating 4th Bento Context Card with word-wrapping, live badges,
	-- key hints, and 26 Material Outlined glyphs (Google Fonts + vector).
	-- =========================================================================
	local VelvetTooltips = {
		info = {
			['Player'] = {'PLAYER', 'Controles del personaje local, salud, armadura, movimiento y Click Warp.'},
			['Vehicle'] = {'VEHICLE', 'Control de motor, reparación, mejoras, velocidad instantánea y físicas de vehículo.'},
			['Combat'] = {'COMBAT', 'Mira personalizada, vector aimbot, lista de amigos y protecciones de combate.'},
			['Online'] = {'ONLINE', 'Utilidades de sesión, copia de servidor, amigos y clonación de outfits.'},
			['Chaos'] = {'CHAOS', 'Acciones rápidas de físicas, entidades locales y herramientas de prueba.'},
			['Visuals'] = {'VISUALS', 'ESP de jugadores, indicadores en pantalla, estilos visuales y lista de staff.'},
			['FUN'] = {'FUN', 'Nombre animado, modo spectate, Click Warp, mundo y herramientas creativas.'},
			['Scripting'] = {'SCRIPTING', 'Monitor de entrada en tiempo real, diagnóstico de FPS y registro de actividad.'},
			['Bypasses'] = {'BYPASSES', 'Opciones de bypass de combate, PvP forzado, anti-ragdoll y cinturón.'},
			['Settings'] = {'SETTINGS', 'Escala, opacidad Crystal Glass, temas visuales, perfiles, atajos y descarga.'},
			['Appearance'] = {'APPEARANCE', 'Personaliza temas Crystal Glass, velocidad de animaciones, auroras y banner PNG.'},
			['Profiles'] = {'PROFILES', 'Guarda, carga, exporta o importa configuraciones completas en 3 ranuras.'},
			['Friends'] = {'FRIENDS', 'Gestiona hasta 32 nombres locales para pausar el auto-aim cuando estén presentes.'},
			['Click Warp'] = {'TELEPORT', 'Mantén la tecla asignada a pie y haz clic izquierdo sobre el cubo blanco.'},
			['Instant Speed'] = {'BOOST', 'Aplica un impulso instantáneo en km/h al vehículo que estás conduciendo.'},
			['Nombre animado'] = {'COSMETIC', 'Configura texto, efectos animados y temporizador para el visor compartido.'},
			['Spectate'] = {'CAMERA', 'Sigue la posición de un jugador activo y restaura tu posición al salir.'},
			['Waypoints'] = {'NAVIGATION', 'Guarda y gestiona coordenadas de ruta personalizadas en el mapa.'},
			['Outfit Clone'] = {'OUTFIT', 'Inspecciona y clona la apariencia de jugadores cercanos en sesión.'},
			['No Collision'] = {'PHYSICS', 'Desactiva colisiones seleccionadas para evitar choques indeseados.'},
			['Glitch Aimbot'] = {'COMBAT', 'Configuración avanzada de asistencia y seguimiento de objetivos.'},
			['Staff Swarm'] = {'SWARM', 'Administra ranuras personalizadas de etiquetas y monitoreo.'},
			['More settings'] = {'AIMBOT', 'Ajusta radio FOV, suavizado, hueso objetivo, visibilidad y tecla de activación.'},
			['Player settings'] = {'PLAYER', 'Ajuste directo de vida, armadura, godmode, súper salto y regeneración.'},
			['Vehicle settings'] = {'VEHICLE', 'Godmode de vehículo, speedhack, piloto automático, vuelo y entrada rápida.'},
			['Vehicle tools'] = {'VEHICLE', 'Genera vehículos locales y ajusta multiplicador de par y velocidad de vuelo.'},
			['Visual settings'] = {'VISUALS', 'Submenús de jugadores, indicadores, estilo de cajas ESP y espectadores.'},
			['Players'] = {'ESP', 'Activa cajas, barras de vida/armadura, nombres, ID, distancia y asiento.'},
			['Indicators'] = {'HUD', 'Controla indicadores de voz, punto de cabeza, snaplines, mira y coordenadas.'},
			['Style'] = {'STYLE', 'Ajusta escala de cajas, longitud de esquinas, grosor de línea y paleta ESP.'},
			['Spectators'] = {'STAFF', 'Muestra nombres coincidentes cercanos en un rango de 500 m y su posición.'},
			['World'] = {'WORLD', 'Control de No Clip, cámara libre, velocidades y guardado de posiciones.'},
			['Input monitor'] = {'DEBUG', 'Muestra resolución, posición del cursor, escala, tiempo de frame y draw calls.'},
			['Activity'] = {'LOGS', 'Historial de eventos y acciones recientes con copia al portapapeles.'},
			['Color theme'] = {'THEME', 'Cambia la paleta Crystal Glass en tiempo real con transición suave por muelles.'},
			['Animation speed'] = {'MOTION', 'Ajusta la respuesta física de muelles: Snappy (rápida), Smooth o Cinematic.'},
			['Aurora FX'] = {'SHADER', 'Activa o desactiva las ondas de aurora armónicas dentro del cristal esmerilado.'},
			['Crystal particles'] = {'FX', 'Muestra partículas luminosas flotando con paralaje 3D detrás del menú.'},
			['Crystal lattice'] = {'FX', 'Conecta las partículas cercanas con finas aristas cristalinas translúcidas.'},
			['Click ripples'] = {'FX', 'Genera ondas expansivas dobles dentro de la píldora al hacer clic o Enter.'},
			['Rim glint'] = {'SHADER', 'Destello especular viajero a lo largo de los bordes superior e inferior.'},
			['3D parallax'] = {'MOTION', 'Desplazamiento sutil en profundidad según la posición del ratón sobre el menú.'},
			['Context card'] = {'UI', 'Muestra esta tarjeta flotante Velvet Bento con detalles de la opción actual.'},
			['Watermark'] = {'HUD', 'Muestra la píldora Crystal Glass con usuario, FPS y gráfica en tiempo real.'},
			['Glass HUD'] = {'HUD', 'Aplica el estilo Velvet Bento Crystal Glass a la barra activa y lista de staff.'},
			['Google typography'] = {'FONT', 'Usa Plus Jakarta Sans / Outfit de Google Fonts en vez de fuentes del sistema.'},
			['Paste banner URL'] = {'BANNER', 'Lee una URL directa de PNG del portapapeles y la carga en vivo con Ham.'},
			['Reset banner PNG'] = {'BANNER', 'Restaura el banner PNG 4K predeterminado de Crystal.'},
			['Anti-Aim'] = {'DEFENSE', 'Desactiva la fijación de objetivo sobre tu ped local y la restaura al apagar.'},
			['Bypass AntiAim'] = {'OFFENSE', 'Restaura la targetabilidad local sobre peds remotos y fuerza PvP en cliente.'},
			['Force PvP / Friendly Fire'] = {'COMBAT', 'Habilita fuego amigo y ataque a objetivos aliados en tu cliente local.'},
			['Animations'] = {'MOTION', 'Activa o desactiva todas las transiciones suaves y física de muelles.'},
			['Surface contrast'] = {'GLASS', 'Alterna entre cristal obsidiana profundo y cristal translúcido claro.'},
			['Edge lighting'] = {'GLOW', 'Controla sombras ambientales, halos de foco y brillos de borde.'},
			['Menu scale'] = {'LAYOUT', 'Escala global del menú entre 65% y 160% manteniendo nitidez vectorial.'},
			['Panel opacity'] = {'GLASS', 'Controla la transparencia del cristal esmerilado (20% a 99%).'},
			['Banner quality'] = {'BANNER', 'Calidad del banner de respaldo por software (x10, x5 o x3) si no hay PNG.'},
			['Banner reflection'] = {'SHADER', 'Barrido especular diagonal animado sobre la tarjeta del banner.'},
			['Menu icons'] = {'ICONS', 'Muestra u oculta los iconos Material Outlined en cada fila del menú.'},
			['Dock'] = {'LAYOUT', 'Ancla el conjunto Bento en el borde izquierdo o derecho de la pantalla.'},
		},
	}

	function VelvetTooltips:wrapText(str, maxW, size)
		local lines = {}
		local current = ''
		for word in tostring(str):gmatch('%S+') do
			local cand = (current == '') and word or (current .. ' ' .. word)
			if width(cand, size, 'menu') <= maxW or current == '' then
				current = cand
			else
				lines[#lines + 1] = current
				current = word
			end
		end
		if current ~= '' then lines[#lines + 1] = current end
		return lines
	end

	function VelvetTooltips:hintFor(kind)
		if kind == 'toggle' then return 'Enter / Clic  •  Alternar'
		elseif kind == 'adjust' then return '← / →  o  Arrastrar barra'
		elseif kind == 'choice' then return '← / →  o  Clic  •  Cambiar'
		elseif kind == 'bind' then return 'Enter / Clic  •  Asignar tecla'
		elseif kind == 'link' then return 'Enter / Clic  •  Abrir submenú'
		elseif kind == 'action' then return 'Enter / Clic  •  Ejecutar'
		elseif kind == 'off' then return 'Requiere entorno FiveM activo'
		else return 'Información en vivo' end
	end

	function VelvetTooltips:draw(px, py, W, card2Y, item, cardAlpha, cardOffY)
		if not CrystalFX.tooltip or not item or cardAlpha <= .02 then return end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local tipW = 228
		local gapX = 10
		local placeLeft = (Panel.side == 2) or (px + (W + gapX + tipW) * U.scale > sw - 12)
		local targetX = placeLeft and -(tipW + gapX) or (W + gapX)
		local slideX = VelvetAnim:stepSpring(VelvetAnim.tooltipX, targetX, 340, 28)

		local meta = self.info[item.label]
		local badge = meta and meta[1] or (Panel.name == 'Main Menu' and 'MODULE' or Panel.name:upper())
		local desc = meta and meta[2] or (
			item.kind == 'toggle' and ('Activa o desactiva la opción ' .. item.label .. ' en tiempo real.')
			or item.kind == 'adjust' and ('Ajusta con precisión el valor numérico de ' .. item.label .. '.')
			or item.kind == 'choice' and ('Selecciona el modo activo para ' .. item.label .. '.')
			or item.kind == 'action' and ('Ejecuta la acción ' .. item.label .. ' de forma inmediata.')
			or item.kind == 'link' and ('Abre las opciones y controles de ' .. item.label .. '.')
			or ('Estado actual de ' .. item.label .. '.')
		)

		local wrapped = self:wrapText(desc, tipW - 28, 10.6)
		local maxLines = math.min(#wrapped, 4)
		local tipH = 66 + maxLines * 14.5 + 22
		local tipY = card2Y + cardOffY

		local prevOp = U.opacity
		U.opacity = cardAlpha
		GlassFX.drawCard(px, py, slideX, tipY, tipW, tipH, 11, {
			phase = 2.1,
			auroraIntensity = 0.85,
			glintSpeed = 0.72,
			glintPhase = 0.48,
		})

		-- Category pill badge
		local bw = math.max(44, width(badge, 8.8, 'menu') + 14)
		fill(slideX + 14, tipY + 12, bw, 16, pal.accent, .22, 5)
		outline(slideX + 14, tipY + 12, bw, 16, pal.soft, .34, 5, 1)
		text(slideX + 14 + bw * .5 - width(badge, 8.8, 'menu') * .5, tipY + 13.6, badge, 8.8, pal.soft, 1, 'menu')

		-- Live status pill on right side of tooltip header
		local statusTxt, statusCol
		if item.kind == 'toggle' then
			statusTxt = item.value and 'ON' or 'OFF'
			statusCol = item.value and {.30, .92, .54} or pal.dim
		elseif item.value ~= nil and type(item.value) ~= 'boolean' then
			statusTxt = tostring(item.value):sub(1, 14)
			statusCol = pal.soft
		end
		if statusTxt then
			local swTxt = width(statusTxt, 9.2, 'menu')
			text(slideX + tipW - 14 - swTxt, tipY + 14, statusTxt, 9.2, statusCol, 1, 'menu')
		end

		-- Active item title
		local titleTxt = tostring(item.label or ''):sub(1, 26)
		text(slideX + 14, tipY + 34, titleTxt, 12.6, {.98, .97, 1}, 1, 'menu')

		-- Subtle glass divider
		line(slideX + 14, tipY + 53, slideX + tipW - 14, tipY + 53, pal.border, .16, 1)

		-- Wrapped description body
		for li = 1, maxLines do
			text(slideX + 14, tipY + 59 + (li - 1) * 14.5, wrapped[li], 10.6, {.76, .74, .84}, 1, 'menu')
		end

		-- Bottom control hint footer
		local hint = self:hintFor(item.kind)
		local hintY = tipY + tipH - 22
		fill(slideX + 10, hintY - 3, tipW - 20, 18, pal.pillBase, .16, 5)
		text(slideX + 16, hintY, hint, 9.4, pal.soft, .92, 'menu')
		U.opacity = prevOp
	end

	-- High-precision Material Outlined Icon Set (Google Fonts primary + crisp vector fallback)
	Panel.symbols = {
		['Player settings'] = 1, ['Vehicle tools'] = 2, ['Vehicle settings'] = 2,
		['Visual settings'] = 6, Players = 4, Friends = 21, World = 7, ['Input monitor'] = 8,
		['More settings'] = 10, Profiles = 13, Appearance = 14, ['Click Warp'] = 15,
		Indicators = 16, Style = 14, Activity = 16, ['Instant Speed'] = 17, ['Nombre animado'] = 18,
		['Anti-Aim'] = 19, ['Bypass AntiAim'] = 20, ['Force PvP / Friendly Fire'] = 20,
		Session = 4, Spectate = 6, Spectators = 6, ['Outfit Clone'] = 22, ['Outfit Players'] = 22,
		['No Collision'] = 23, Waypoints = 24, ['Waypoint Detail'] = 24,
		['Glitch Aimbot'] = 3, ['Staff Swarm'] = 25, ['Staff Swarm Slots'] = 25,
	}

	function Panel:icon(id, x, y, c, focusAmt)
		local f = focusAmt or 0
		if id ~= 11 and GoogleIcons:draw(id, x, y, c, (id == 12 and 16.5 or 18.0) + f * 0.9) then
			return
		end
		local wBase = 1.38 + 0.16 * f
		local function l(x1, y1, x2, y2, w)
			line(x + x1, y + y1, x + x2, y + y2, c, 1, w or wBase)
		end
		local function ring(a, b, r, solid, w)
			circle(x + a, y + b, r, c, 1, solid, w or wBase)
		end
		local function path(p, w)
			for i = 1, #p - 2, 2 do
				l(p[i], p[i + 1], p[i + 2], p[i + 3], w)
			end
		end
		if id == 1 then
			ring(0, -3.3, 2.35)
			path({-4.8, 5.2, -4.8, 3.3, -3.3, 1.8, 0, 1.3, 3.3, 1.8, 4.8, 3.3, 4.8, 5.2, -4.8, 5.2})
		elseif id == 2 then
			path({-4.3, -.7, -3.1, -4.1, 3.1, -4.1, 4.3, -.7})
			path({-5.4, -.7, 5.4, -.7, 5.4, 3.1, -5.4, 3.1, -5.4, -.7})
			l(-4.2, 3.1, -4.2, 5.0, 2.1); l(4.2, 3.1, 4.2, 5.0, 2.1)
			ring(-3.1, 1.1, .86, true); ring(3.1, 1.1, .86, true)
		elseif id == 3 then
			ring(0, 0, 4.5); ring(0, 0, 1.6, true)
			for _, k in ipairs({-1, 1}) do
				l(k * 4.5, 0, k * 6.6, 0); l(0, k * 4.5, 0, k * 6.6)
			end
		elseif id == 4 then
			ring(0, 0, 5.4); l(-5.2, 0, 5.2, 0); l(0, -5.2, 0, 5.2)
			path({0, -5.2, -2.3, -2.3, -2.3, 2.3, 0, 5.2, 2.3, 2.3, 2.3, -2.3, 0, -5.2})
		elseif id == 5 then
			path({1.3, -5.8, -4.0, .5, .2, .5, -1.3, 5.8, 4.0, -.5, -.2, -.5, 1.3, -5.8})
		elseif id == 6 then
			path({-6.0, 0, -3.4, -3.1, 0, -3.8, 3.4, -3.1, 6.0, 0, 3.4, 3.1, 0, 3.8, -3.4, 3.1, -6.0, 0})
			ring(0, 0, 1.85)
		elseif id == 7 then
			local sp = U.settings.motion and (1 + 0.08 * math.sin(now * .006) * f) or 1
			path({-1.0 * sp, -5.3 * sp, .1, -1.5, 3.9 * sp, -.4, .1, .7, -1.0 * sp, 4.5 * sp, -2.2, .7, -5.9 * sp, -.4, -2.2, -1.5, -1.0 * sp, -5.3 * sp})
			l(4.0, -4.7, 4.0, -2.0, 1.25); l(2.6, -3.35, 5.4, -3.35, 1.25)
		elseif id == 8 then
			path({-2.3, -3.3, -5.5, 0, -2.3, 3.3})
			path({2.3, -3.3, 5.5, 0, 2.3, 3.3})
			l(-1.0, 4.7, 1.0, -4.7)
		elseif id == 9 then
			path({0, -5.4, 4.7, -3.5, 4.7, .4, 2.9, 3.6, 0, 5.3, -2.9, 3.6, -4.7, .4, -4.7, -3.5, 0, -5.4})
		elseif id == 10 then
			local rot = U.settings.motion and (f * 0.55) or 0
			ring(0, 0, 3.9, false, 1.45); ring(0, 0, 1.8)
			for j = 0, 7 do
				local a = j * math.pi / 4 + rot
				l(3.9 * math.cos(a), 3.9 * math.sin(a), 5.8 * math.cos(a), 5.8 * math.sin(a), 2.05)
			end
		elseif id == 11 then
			path({3.4, -3.6, 0, -5.6, -4.6, -2.4, -4.6, 2.4, 0, 5.6, 3.4, 3.6}, 1.55)
			path({3.4, -3.6, 0, -2.0, -2.2, 0, 0, 2.0, 3.4, 3.6}, 1.3)
			l(-4.6, -2.4, -2.2, 0, 1.05); l(-4.6, 2.4, -2.2, 0, 1.05)
		elseif id == 12 then
			l(-1.5, -3.4, 2.0, 0, 1.35); l(2.0, 0, -1.5, 3.4, 1.35)
		elseif id == 13 then
			path({-5.4, -4.3, -1.2, -4.3, .6, -2.4, 5.4, -2.4, 5.4, 4.3, -5.4, 4.3, -5.4, -4.3})
			l(-5.4, -.7, 5.4, -.7)
		elseif id == 14 then
			path({-5.3, -1.0, -2.5, -4.9, 2.5, -4.9, 5.3, -1.0, 0, 4.9, -5.3, -1.0, 5.3, -1.0})
			path({-2.3, -4.9, 0, 4.9, 2.3, -4.9})
		elseif id == 15 then
			path({-5.0, -5.0, 5.2, -1.0, 1.0, .8, -.8, 5.0, -5.0, -5.0})
		elseif id == 16 then
			path({-5.8, 0, -2.8, 0, -1.1, -4.7, 1.1, 4.7, 2.8, 0, 5.8, 0})
		elseif id == 17 then
			path({1.7, -5.8, -4.0, .8, 0, .8, -1.7, 5.8, 4.0, -.8, 0, -.8, 1.7, -5.8})
		elseif id == 18 then
			path({-5.0, -2.2, -5.0, -4.2, 3.0, -4.2, 3.0, -2.2})
			l(-1.0, -4.2, -1.0, 5.0); l(-3.0, 5.0, .8, 5.0)
			l(2.2, 1.2, 6.0, 1.2); l(4.1, -.7, 4.1, 3.1)
		elseif id == 19 then
			path({0, -5.4, 4.7, -3.5, 4.7, .4, 2.9, 3.6, 0, 5.3, -2.9, 3.6, -4.7, .4, -4.7, -3.5, 0, -5.4})
			l(0, -2.5, 0, 2.3); l(-2.2, -.1, 2.2, -.1)
		elseif id == 20 then
			path({0, -5.4, 4.7, -3.5, 4.7, .4, 2.9, 3.6, 0, 5.3, -2.9, 3.6, -4.7, .4, -4.7, -3.5, 0, -5.4})
			path({-2.1, .2, -.4, 1.9, 2.5, -1.7})
		elseif id == 21 then
			ring(0, -3.1, 1.9); path({-2.8, 5.0, -2.8, 2.4, -1.2, 1.1, 1.2, 1.1, 2.8, 2.4, 2.8, 5.0})
			for _, k in ipairs({-1, 1}) do
				ring(4.4 * k, -1.9, 1.25); path({3.2 * k, 1.3, 5.4 * k, 2.3, 5.6 * k, 4.8})
			end
		elseif id == 22 then
			path({0, -4.8, 5.2, -.4, 5.2, 1.2, -5.2, 1.2, -5.2, -.4, 0, -4.8})
			ring(0, -5.4, .95); l(-3.3, 1.2, -3.3, 4.8); l(3.3, 1.2, 3.3, 4.8); l(-3.3, 4.8, 3.3, 4.8)
		elseif id == 23 then
			path({0, -4.8, 5.0, -1.9, 0, 1.0, -5.0, -1.9, 0, -4.8})
			path({-5.0, 1.5, 0, 4.4, 5.0, 1.5})
		elseif id == 24 then
			ring(0, -1.9, 3.1); ring(0, -1.9, 1.15, true)
			path({-2.8, -.2, 0, 5.4, 2.8, -.2})
		elseif id == 25 then
			ring(0, 0, 1.7, true)
			for j = 0, 4 do
				local a = j * math.pi * 2 / 5 - math.pi / 2
				local ca, sa = math.cos(a), math.sin(a)
				l(1.7 * ca, 1.7 * sa, 4.2 * ca, 4.2 * sa, 1.15)
				ring(5.0 * ca, 5.0 * sa, 1.15)
			end
		else
			l(-1.5, -3.4, 2.0, 0, 1.35); l(2.0, 0, -1.5, 3.4, 1.35)
		end
	end

	-- =========================================================================
	-- CRYSTAL VELVET BENTO VISUAL ENGINE v2.0 — PART 4: HUD, PANEL & MODALS
	-- Watermark with FPS sparkline, Crystal Glass Active Strip, Spectator HUD,
	-- Velvet Bento 4-Card Panel, Crystal Key Picker, Dashboard & Toast Stack.
	-- =========================================================================
	local VelvetHUD = {userCache = nil}
	U.velvetHUD = VelvetHUD

	function VelvetHUD:getUser()
		if self.userCache then return self.userCache end
		local ok, name = pcall(H.getName)
		local s = ok and type(name) == 'string' and name:gsub('[%z\1-\31\127]', '') or ''
		if s == '' or #s > 24 then s = 'Crystal' end
		self.userCache = s
		return s
	end

	-- Floating Crystal Glass Watermark with rolling 28-frame FPS Sparkline
	function VelvetHUD:drawWatermark()
		if not U.settings.watermark then return end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local fps = math.floor(VelvetAnim.fpsSmooth + .5)
		local user = self:getUser()
		local title = 'Chrystal'
		local fpsStr = tostring(fps) .. ' FPS'
		local titleW = B.textWidth(title, 12, 'menu')
		local userW = B.textWidth(user, 11.2, 'menu')
		local fpsW = B.textWidth(fpsStr, 11.2, 'menu')
		local sparkW = 54
		local totalW = 36 + titleW + 18 + userW + 18 + fpsW + 14 + sparkW + 14
		local h = 34
		local x = (CrystalFX.watermarkDock == 2) and 18 or (sw - totalW - 18)
		local y = 16
		local r = 10
		local op = (U.settings.panelOpacity or 86) / 100

		if U.settings.glow then
			B.DrawRectFilled(x - 3, y + 2, totalW + 6, h + 4, .008, .004, .022, .16, r + 3)
		end
		local base = U.settings.blur and pal.glassDark or pal.glassLight
		B.DrawRectFilled(x, y, totalW, h, base[1], base[2], base[3], op * .90, r)
		if H.drawRectGradient then
			H.drawRectGradient({x + 1, y + 1, totalW - 2, h * .48},
				color(pal.rim[1], pal.rim[2], pal.rim[3], .095),
				color(pal.glowA[1], pal.glowA[2], pal.glowA[3], .012), true)
			H.drawRectGradient({x + 1, y + 1, totalW * .42, h - 2},
				color(pal.glowA[1], pal.glowA[2], pal.glowA[3], .10),
				color(pal.glowA[1], pal.glowA[2], pal.glowA[3], 0), false)
		end
		B.DrawLine(x + r, y + 1, x + totalW - r, y + 1, pal.rim[1], pal.rim[2], pal.rim[3], .26, 1)
		B.DrawRect(x, y, totalW, h, pal.border[1], pal.border[2], pal.border[3], .28, 1, r)

		local cy = y + h * .5
		local pulse = U.settings.motion and (.65 + .35 * math.sin(now * .004)) or 1
		if U.settings.glow then
			B.DrawCircle(x + 18, cy, 6.5, true, pal.accent[1], pal.accent[2], pal.accent[3], .22 * pulse, 1, 16)
		end
		B.DrawCircle(x + 18, cy, 3.1, true, pal.soft[1], pal.soft[2], pal.soft[3], 1, 1, 16)

		local cx = x + 32
		B.DrawText(cx, y + 9.5, title, 12, .98, .97, 1, 1, 'menu')
		cx = cx + titleW + 9
		B.DrawRectFilled(cx, y + 10, 1, 14, pal.border[1], pal.border[2], pal.border[3], .24, 0)
		cx = cx + 9
		B.DrawText(cx, y + 10, user, 11.2, pal.soft[1], pal.soft[2], pal.soft[3], .95, 'menu')
		cx = cx + userW + 9
		B.DrawRectFilled(cx, y + 10, 1, 14, pal.border[1], pal.border[2], pal.border[3], .24, 0)
		cx = cx + 9
		local fpsCol = fps >= 55 and pal.soft or (fps >= 35 and {1, .84, .42} or {1, .42, .48})
		B.DrawText(cx, y + 10, fpsStr, 11.2, fpsCol[1], fpsCol[2], fpsCol[3], 1, 'menu')
		cx = cx + fpsW + 12

		-- Live rolling FPS micro-sparkline
		local hist = VelvetAnim.fpsHistory
		local count = #hist
		local sx, sy, shBox = cx, y + 8, 18
		B.DrawRectFilled(sx, sy, sparkW, shBox, .02, .015, .04, .45, 4)
		if count >= 2 then
			local minF, maxF = 240, 30
			for i = 1, count do
				if hist[i] < minF then minF = hist[i] end
				if hist[i] > maxF then maxF = hist[i] end
			end
			minF = math.max(0, minF - 10)
			local span = math.max(20, maxF - minF)
			local stepX = (sparkW - 6) / math.max(1, count - 1)
			for i = 1, count - 1 do
				local x1 = sx + 3 + (i - 1) * stepX
				local x2 = sx + 3 + i * stepX
				local y1 = sy + shBox - 3 - ((hist[i] - minF) / span) * (shBox - 6)
				local y2 = sy + shBox - 3 - ((hist[i + 1] - minF) / span) * (shBox - 6)
				B.DrawLine(x1, y1, x2, y2, pal.soft[1], pal.soft[2], pal.soft[3], .90, 1.3)
			end
		end
	end

	-- Crystal Glass upgrade for Active Feature Strip (wrapping existing entries)
	function VelvetHUD:drawActivePills(entries)
		if not CrystalFX.hudGlass then return false end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local op = (U.settings.panelOpacity or 86) / 100
		local base = U.settings.blur and pal.glassDark or pal.glassLight
		local x, y = 14, (U.settings.watermark and CrystalFX.watermarkDock == 2) and 58 or 14
		local pulse = U.settings.motion and (.65 + .35 * math.sin(now * .0045)) or 1
		for _, entry in ipairs(entries) do
			local alpha = clamp(VelvetAnim:namedSpring('hud:' .. entry[1], entry[2] and 1 or 0, 300, 26, 0), 0, 1)
			if alpha > .02 then
				local w = B.textWidth(entry[1], 10.2, 'menu') + 24
				if x + w > sw - 14 then x = 14; y = y + 26 end
				local yy = y + (1 - alpha) * 6
				if U.settings.glow then
					B.DrawRectFilled(x - 2, yy + 1, w + 4, 22, .008, .004, .022, .16 * alpha, 8)
				end
				B.DrawRectFilled(x, yy, w, 21, base[1], base[2], base[3], op * .88 * alpha, 7)
				if H.drawRectGradient then
					H.drawRectGradient({x + 1, yy + 1, w - 2, 10},
						color(pal.rim[1], pal.rim[2], pal.rim[3], .08 * alpha),
						color(pal.glowA[1], pal.glowA[2], pal.glowA[3], .01 * alpha), true)
				end
				B.DrawRect(x, yy, w, 21, pal.border[1], pal.border[2], pal.border[3], .26 * alpha, 1, 7)
				if U.settings.glow then
					B.DrawCircle(x + 9, yy + 10.5, 4.2, true, pal.accent[1], pal.accent[2], pal.accent[3], .24 * pulse * alpha, 1, 12)
				end
				B.DrawCircle(x + 9, yy + 10.5, 2.0, true, pal.soft[1], pal.soft[2], pal.soft[3], alpha, 1, 12)
				B.DrawText(x + 17, yy + 4.5, entry[1], 10.2, .96, .95, 1, alpha, 'menu')
				x = x + (w + 6) * alpha
			end
		end
		return true
	end

	-- Upgrade ESP:drawStaff with Velvet Bento Crystal Glass card when CrystalFX.hudGlass is on
	local originalDrawStaff = ESP.drawStaff
	function ESP:drawStaff()
		if not U.spectators.enabled then return end
		if not CrystalFX.hudGlass then return originalDrawStaff(self) end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local scale = bound(math.min(sw / 1280, sh / 800), .78, 1.35)
		local w = 272 * scale
		local rows = math.max(1, math.min(10, math.floor((sh - 170) / (28 * scale))))
		local pages = math.max(1, math.ceil(#self.staff / rows))
		U.spectators.page = bound(U.spectators.page, 1, pages)
		local first = (U.spectators.page - 1) * rows + 1
		local last = math.min(#self.staff, first + rows - 1)
		local shown = math.max(0, last - first + 1)
		local h = (74 + math.max(1, shown) * 28 + 24) * scale
		local topOffset = (U.settings.watermark and CrystalFX.watermarkDock == 1 and U.spectators.dock == 1) and 60 or 22
		local x = U.spectators.dock == 2 and 20 or (sw - w - 20)
		local y = U.spectators.dock == 3 and (sh - h - 22) or topOffset
		local r = 11 * scale
		local op = (U.settings.panelOpacity or 86) / 100
		local base = U.settings.blur and pal.glassDark or pal.glassLight
		local pulse = U.settings.motion and (.65 + .35 * math.sin(now * .004)) or 1

		if U.settings.glow then
			B.DrawRectFilled(x - 4, y + 3, w + 8, h + 6, .008, .004, .022, .16, r + 4)
		end
		B.DrawRectFilled(x, y, w, h, base[1], base[2], base[3], op * .90, r)
		if H.drawRectGradient then
			H.drawRectGradient({x + 1, y + 1, w - 2, math.min(h * .45, 58 * scale)},
				color(pal.rim[1], pal.rim[2], pal.rim[3], .09),
				color(pal.glowA[1], pal.glowA[2], pal.glowA[3], .012), true)
			H.drawRectGradient({x + 1, y + 1, w * .55, 42 * scale},
				color(pal.glowA[1], pal.glowA[2], pal.glowA[3], .09),
				color(pal.glowA[1], pal.glowA[2], pal.glowA[3], 0), false)
		end
		B.DrawLine(x + r, y + 1, x + w - r, y + 1, pal.rim[1], pal.rim[2], pal.rim[3], .26, 1)
		B.DrawRect(x, y, w, h, pal.border[1], pal.border[2], pal.border[3], .28, 1, r)

		B.DrawRectFilled(x + 14 * scale, y + 16 * scale, 3 * scale, 18 * scale, pal.accent[1], pal.accent[2], pal.accent[3], 1, 1.5 * scale)
		B.DrawText(x + 25 * scale, y + 16 * scale, 'Spectator List', 13.5 * scale, .97, .96, 1, 1, 'menu')
		local count = self.available and not self.scanError and tostring(#self.staff) or '--'
		local cw = math.max(24 * scale, B.textWidth(count, 11.5 * scale, 'menu') + 12 * scale)
		B.DrawRectFilled(x + w - 14 * scale - cw, y + 15 * scale, cw, 19 * scale, pal.accent[1], pal.accent[2], pal.accent[3], .22, 5 * scale)
		B.DrawText(x + w - 14 * scale - cw * .5 - B.textWidth(count, 11.5 * scale, 'menu') * .5,
			y + 17 * scale, count, 11.5 * scale, pal.soft[1], pal.soft[2], pal.soft[3], 1, 'menu')
		B.DrawText(x + 15 * scale, y + 42 * scale, 'Staff nearby  /  500 m', 10.6 * scale, pal.dim[1], pal.dim[2], pal.dim[3], 1, 'menu')
		B.DrawLine(x + 14 * scale, y + 60 * scale, x + w - 14 * scale, y + 60 * scale, pal.border[1], pal.border[2], pal.border[3], .14, 1)

		if not self.available then
			B.DrawText(x + 15 * scale, y + 74 * scale, 'Resource context required', 11 * scale, .92, .66, .38, 1, 'menu')
		elseif self.scanError then
			B.DrawText(x + 15 * scale, y + 74 * scale, 'Scan unavailable', 11 * scale, .96, .48, .52, 1, 'menu')
		elseif shown == 0 then
			B.DrawText(x + 15 * scale, y + 74 * scale, 'No matching names nearby', 11 * scale, pal.dim[1], pal.dim[2], pal.dim[3], 1, 'menu')
		else
			for index = first, last do
				local item = self.staff[index]
				local yy = y + (68 + (index - first) * 28) * scale
				if U.settings.glow then
					B.DrawCircle(x + 19 * scale, yy + 8 * scale, 4.4 * scale, true, pal.accent[1], pal.accent[2], pal.accent[3], .22 * pulse, 1, 12)
				end
				B.DrawCircle(x + 19 * scale, yy + 8 * scale, 2.3 * scale, true, pal.soft[1], pal.soft[2], pal.soft[3], 1, 1, 12)
				local lbl = shortLabel(item.matchedName, 23)
				B.PushClipRect(x + 30 * scale, yy, w - 96 * scale, 22 * scale)
				B.DrawText(x + 30 * scale, yy + 1 * scale, lbl, 11.8 * scale, .94, .95, 1, 1, 'menu')
				B.PopClipRect()
				local distStr = ('%dm'):format(math.floor(item.distance + .5))
				local tw = B.textWidth(distStr, 10.8 * scale, 'menu')
				B.DrawText(x + w - 15 * scale - tw, yy + 2 * scale, distStr, 10.8 * scale, pal.soft[1], pal.soft[2], pal.soft[3], 1, 'menu')
			end
		end
		B.DrawText(x + 15 * scale, y + h - 20 * scale, 'Name match / not confirmed spectating', 9 * scale, pal.dim[1], pal.dim[2], pal.dim[3], .78, 'menu')
		if pages > 1 then
			B.DrawText(x + 15 * scale, y + h - 36 * scale, ('Page %d/%d / Visuals'):format(U.spectators.page, pages), 9.2 * scale, pal.soft[1], pal.soft[2], pal.soft[3], .9, 'menu')
		end
	end

	function Panel:layout(progress)
		self.limit = self.name == 'Friends' and 8 or 10
		local W = self.W or 340
		local baseScale = math.min(U.settings.scale * .0118, (sw - 16) / W, (sh - 16) / 520)
		local pop = U.settings.motion and (0.955 + 0.045 * easeOutBack(progress, 1.15)) or 1
		local scale = baseScale * pop
		U.scale = scale
		local height = self.height or 512
		if self.docked then
			self.posX = clamp(sw * .020, 16, 42)
			if self.side == 2 then self.posX = sw - self.posX - W * baseScale end
			self.posY = (sh - height * baseScale) / 2
		end
		self.posX = clamp(self.posX, 4, math.max(4, sw - W * baseScale - 4))
		self.posY = clamp(self.posY, 4, math.max(4, sh - height * baseScale - 4))
		local slideX = (self.side == 2 and 1 or -1) * (1 - progress) * 34
		local popShiftX = W * (baseScale - scale) * .5
		local popShiftY = height * (baseScale - scale) * .5
		U.renderX = math.floor(self.posX + slideX + popShiftX + .5)
		U.renderY = math.floor(self.posY + (1 - progress) * 14 + popShiftY + .5)
		U.opacity = progress
		mx, my = (Input.x - U.renderX) / scale, (Input.y - U.renderY) / scale
	end

	function Panel:release()
		self.drag, self.rangeDrag, self.capture, InstantSpeed.capture = nil, nil, nil, nil
		self.editing = nil
		self.lastX, self.lastY = nil, nil
		self.right, self.bs = readInstantKey(2), readInstantKey(8)
		if next(self.repeatAt) then self.repeatAt = {} end
		self.outgoing = nil
		self.transition = 1
		VelvetAnim.ripples = {}
	end

	function Panel:sync(n)
		self.pos = clamp(self.pos, 1, n)
		self.scroll = clamp(self.scroll, math.max(0, self.pos - self.limit), math.min(self.pos - 1, math.max(0, n - self.limit)))
	end

	function Panel:repeatKey(code)
		if not Input:held(code) then self.repeatAt[code] = nil; return Input:pressed(code) end
		local stamp = self.repeatAt[code]
		if not stamp and not Input:pressed(code) then return false end
		if stamp and now < stamp and not Input:pressed(code) then return false end
		self.repeatAt[code] = now + (stamp and 76 or 335)
		return true
	end

	function Panel:input()
		if self.editing then
			if self.editing.alias then Alias:edit(self)
			elseif self.editing.waypoint then Waypoints:editName(self)
			elseif self.editing.swarm then StaffSwarm:editSlot(self)
			else self:editFriend() end
			self.right, self.bs = readInstantKey(2), readInstantKey(8)
			return
		end
		if self.capture then
			self:readBind()
			self.right, self.bs = readInstantKey(2), readInstantKey(8)
			return
		end
		local moved = self.lastX ~= nil and (self.lastX ~= Input.x or self.lastY ~= Input.y)
		self.lastX, self.lastY = Input.x, Input.y
		local rightKey = U.mouseCursorActive and readInstantKey(2) or false
		local backKey = readInstantKey(8)
		local back = (rightKey and not self.right) or (backKey and not self.bs) or Input:pressed(200)
		self.right, self.bs = rightKey, backKey
		if back then self:back(); return end
		local W = self.W or 340
		if click and inside(0, 0, W, self.bannerH) then self.drag = {Input.x - self.posX, Input.y - self.posY} end
		if self.drag and held then
			if moved then self.docked = false end
			self.posX, self.posY = Input.x - self.drag[1], Input.y - self.drag[2]
			self:layout(U.opacity)
			return
		end
		self.drag = nil
		if click and self.name == 'Main Menu' then
			if inside(W - 14 - math.max(26, width(self:keyLabel(), 9.8, 'menu') + 14), self.card2Y, 110, self.headerH) and mx <= W then
				self:chooseKey(); return
			end
		end
		if click and inside(0, self.card2Y, W, self.headerH) and self.name ~= 'Main Menu' then self:back(); return end
		local rows = self:rows()
		local n = #rows
		self:sync(n)
		if self.rangeDrag and held then
			local active = rows[self.rangeDrag]
			if active and active.ratio then
				active.run(0, clamp((Input.x - self.trackX) / self.trackWidth, 0, 1))
			end
			return
		end
		self.rangeDrag = nil
		local offset = self.scrollPaint or self.scroll
		local index = math.floor((my - self.listTop) / self.rowH + offset) + 1
		local mouseRow = U.mouseCursorActive and inside(0, self.listTop, W, math.min(n, self.limit) * self.rowH - .01) and index >= 1 and index <= n
		if mouseRow and (moved or click) then self.pos = index end
		local up, down = false, false
		if mouseRow then
			local _, wheelUp = readInstantKey(256)
			local _, wheelDown = readInstantKey(257)
			up, down = wheelUp, wheelDown
		end
		if self:repeatKey(172) or up then self.pos = (self.pos - 2) % n + 1 end
		if self:repeatKey(173) or down then self.pos = self.pos % n + 1 end
		self:sync(n)
		U.focus = self.pos
		local item = rows[self.pos]
		local direction = 0
		local adjust = item.kind == 'adjust' or item.kind == 'choice'
		if click and mouseRow and item.ratio and mx >= 184 and mx <= 266 then
			self.rangeDrag = self.pos
			self.trackX, self.trackWidth = U.renderX + 184 * U.scale, 82 * U.scale
			item.run(0, clamp((mx - 184) / 82, 0, 1))
			VelvetAnim:spawnRipple(mx, self.listTop + (self.pos - .5 - offset) * self.rowH, self.pos, 1)
			return
		elseif Input:pressed(191) or (click and mouseRow) then
			direction = adjust and click and mx < 262 and (item.kind == 'adjust' or mx > 188) and -1 or 1
		elseif (adjust and self:repeatKey(174)) or Input:pressed(174) then
			if adjust then direction = -1 else self:back(); return end
		elseif (adjust and self:repeatKey(175)) or Input:pressed(175) then direction = 1 end
		if direction ~= 0 and item.run then
			self.press = {time = now, index = self.pos, dir = direction}
			local rx = (click and mouseRow) and mx or (W * .5)
			VelvetAnim:spawnRipple(rx, self.listTop + (self.pos - .5 - offset) * self.rowH, self.pos, direction)
			local ok, err = pcall(item.run, direction)
			if not ok then notify(tostring(err):match('^[^\n]+')) end
		end
	end

	-- Device preference, independent of exported profiles.
	function Panel:keyLabel()
		local key = controlKeys[166]
		return ({[2]='M2',[4]='M3',[5]='M4',[6]='M5',[36]='HOME',[35]='END',
			[33]='PGUP',[34]='PGDN',[45]='INS',[46]='DEL',[8]='BACK',
			[37]='LEFT',[38]='UP',[39]='RIGHT',[40]='DOWN',[32]='SPACE'})[key] or instantKeyName(key)
	end

	function Panel:chooseKey()
		self.picker = {age = 0, prior = {}}
		self:release()
	end

	function Panel:assignMenuKey(k)
		controlKeys[166] = k
		Input.previous[k] = B.GetAsyncKeyState(k)
		self:rememberKey(k)
		self.picker = nil
		self.transition = 0
		self.outgoing = nil
		self.skipUntilUp = k
		if Warp.key == k then
			Warp.key = k == 88 and 90 or 88
			notify('Click Warp  /  ' .. instantKeyName(Warp.key))
		elseif Native.tuning.instantKey == k then
			Native.tuning.instantKey = 0
			notify('Instant Speed  /  Choose another shortcut')
		end
	end

	function Panel:pickKey()
		local modal = self.picker
		if U.inputSuppressed then modal.ready = false; return end
		local pal = CrystalThemes:update()
		local chosen
		for _, k in ipairs(captureKeys) do
			if k > 1 and k < 255 and k ~= 3 then
				local down, edge = B.GetAsyncKeyState(k)
				if modal.ready and not chosen and (down or edge) and not modal.prior[k] then
					chosen = k == 27 and controlKeys[166] or k
				end
				modal.prior[k] = down
			end
		end
		local ready = modal.ready
		modal.ready = true
		modal.age = modal.age + dt
		local s = math.min(1.22, (sw - 36) / 356, (sh - 36) / 276)
		local rawT = vClamp(modal.age / .25, 0, 1)
		local visibility = U.settings.motion and easeOutQuint(rawT) or 1
		local popScale = U.settings.motion and (0.94 + 0.06 * easeOutBack(rawT, 1.15)) or 1
		U.scale, U.opacity = s * popScale, visibility
		U.renderX = math.floor((sw - 356 * U.scale) / 2)
		U.renderY = math.floor((sh - 276 * U.scale) / 2 + 16 * (1 - visibility))
		local px, py = U.renderX, U.renderY
		local x, y = (Input.x - px) / U.scale, (Input.y - py) / U.scale
		local white, muted = {.99, .98, 1}, pal.dim
		local function center(labelStr, lx, ly, size, c)
			text(lx - width(labelStr, size, 'menu') / 2, ly, labelStr, size, c, 1, 'menu')
		end
		B.DrawRectFilled(0, 0, sw, sh, .012, .008, .028, .48 * visibility, 0)
		GlassFX.drawCard(px, py, 0, 0, 356, 98, 12, {skipBody = true, glintSpeed = 1.1})
		fill(0, 0, 356, 98, pal.glassDark, .96, 12)
		Banner:paint(H, px, py, 356 * U.scale, 98 * U.scale, visibility, 12 * U.scale)
		if H.drawRectGradient then
			GlassFX.gradient(px, py, 2, 1, 352, 24, {pal.rim[1], pal.rim[2], pal.rim[3], .11}, {pal.rim[1], pal.rim[2], pal.rim[3], 0}, true)
			GlassFX.gradient(px, py, 2, 76, 352, 21, {.028, .018, .050, 0}, {.028, .018, .050, .52}, true)
		end
		GlassFX.drawRimGlint(px, py, 0, 0, 356, 98, 12, 1.1, 0)
		outline(0, 0, 356, 98, pal.border, .30, 12, 1)

		local bodyY = 106
		local bodyH = 170
		GlassFX.drawCard(px, py, 0, bodyY, 356, bodyH, 12, {phase = 1.2, auroraIntensity = 1.15, glintPhase = .35})
		local pulse = U.settings.motion and (.68 + .32 * math.cos(modal.age * 4.2)) or 1
		if U.settings.glow then circle(120, bodyY + 19, 6, pal.accent, .26 * pulse, true) end
		circle(120, bodyY + 19, 2.4, pal.soft, pulse, true)
		center('TECLA DEL MENÚ', 184, bodyY + 11.5, 10.6, pal.soft)
		center('Elige una tecla', 178, bodyY + 30, 20.5, white)
		center('Púlsala para abrir y cerrar el menú.', 178, bodyY + 59, 12, muted)
		local current = controlKeys[166]
		for i, k in ipairs({114, 36, (current == 114 or current == 36) and 45 or current}) do
			local bx = 20 + (i - 1) * 108
			local by = bodyY + 86
			local hot = x >= bx and x <= bx + 100 and y >= by and y <= by + 42
			local hv = follow(VelvetAnim.pickerHover[i], hot and 1 or 0, 18)
			VelvetAnim.pickerHover[i] = hv
			local isCur = (k == current)
			local title = i == 1 and 'F3' or i == 2 and 'HOME' or k == 45 and 'INS' or self:keyLabel()
			local fontSize = math.min(13, 13 * 84 / math.max(width(title, 13, 'menu'), 1))
			local btnFill = Paint.mix(isCur and pal.pillBase or pal.glassLight, pal.accent, hv * .85)
			if hv > .05 or isCur then
				fill(bx - 1, by - 1, 102, 44, pal.accent, (.15 + .22 * hv), 9)
			end
			fill(bx, by - hv * 1.6, 100, 42, btnFill, .92, 8)
			if H.drawRectGradient then
				GlassFX.gradient(px, py, bx + 1, by - hv * 1.6 + 1, 98, 17, {pal.rim[1], pal.rim[2], pal.rim[3], .10 + .09 * hv}, {pal.rim[1], pal.rim[2], pal.rim[3], 0}, true)
			end
			outline(bx, by - hv * 1.6, 100, 42, pal.rim, .22 + .52 * hv + (isCur and .24 or 0), 8, 1)
			center(title, bx + 50, by - hv * 1.6 + 21 - fontSize * .68, fontSize, white)
			if hot and ready and Input:pressed(237) then chosen = k end
		end
		center('Esc para conservar ' .. self:keyLabel(), 178, bodyY + 142, 10.8, muted)
		if chosen then self:assignMenuKey(chosen) end
	end

	-- Dashboard glyph contours from the supplied reference. Each run stores x, y, width and tone.
	local marks = {
		v='(0x\'DP\'g^*0p\'#)\'Ez\'hp(4*&6a&Yr)Ey)hz*yY%Jf)GI)jN#*A#MB$]y%ne&\\P(81([.)Hp)kr+$Q#Nn&;)\'na(9Z(\\Q)JN#P0#s6\'*I)(q)Kr*\\Q#t^%P0\'+h\'Na)*N#ux$A&(`q)+r*<P$BA$eB%uy(?H(bN$fn(@q(cr$h0%32&Ci\'wH(BJ)S)%4^&h0\'y&%5x%Y&\'WI\'zJ)3(%ZN\'5y\'Y&&&z&(1&K:(IY&Lb&Mx&pz()X&rI',
		word=',.$>flC.lEsEI*@\'DX)C,,/H,RA,u80OP2+03;i4)i6(06KA97H<#t>h1?3.?xqBe8C0:D@pEtPF?fINa#&)$6`\'#(\'F)(Vd)DU,0p,Sn-AX0Pp0sn1aX2,Q2OR3`04+^9[h;ZA<%:<H5=5x>iX?4Z@E8BfnF@qFd.#\'I#JJ\'$Q\'GN(59(X4)F&*3h,2@,UB-ex0R@0u>1c(2-y2Pz3aX4,r7^a8)X8LQ8oN9]9:(0;8p;[r<lQ?5y?Xv@FaBE9Bh:CxpH@qHcr#(p#Ki#nf$\\P&[(\'&*(6a(YX)$Q)GN*59,3h,Vn.2A0Si0vf1dP2/I2RJ3c(4.:6rE7`08pq9;n:)Y:oH;:A;]><K)?7H?ZA@%>@k(BFaBi^CWIHBAHeB#M9#p:&\\Q\'\'N\'m9(84)&.*YX,58,XB.Va0U80x61ex20q2Sr5@15c.6Pq8r@9=99`6:N%;;n<)Y<LP?[i@&jB%9BH:CXpGxpHCiHffITQ#N`#qY$<V%*A&;(&^*\'na(9X(\\f,6`,Yn/#)0V`0y^1gH22A2UB5AY5dV6RA9>a9an<+(?]8@(1@K.A8tB&aBI^C7IGWHGzQ#s)$>*&<Z\'M9\'p4(^&)Km*9^+\'H,80,[2-ki.6j/GI0X01#.1hp23m2y^5C)5f&6Si9c):..;aY@)Y@LZA]9B(:C8pG65#tP$?I$bF%P1%s(&>*\'Na\'qX(<Q(_N)M<*;.+(q+Kh,9X,\\V-JA-m8.81.[2/ki0YX1$V1j@2592X:5DQ5gN6U9:/I:RF;@1@+(@N6BoIFlQG7VHk)$@q$cr%tQ&?N\'-9\'s((>&)+i*<Q*_N+M8,;(,^&-Ki.\\Q/\'R0851&&1kh26a2Yb5Ey5hv6Va:0q:Sn;AY@OI@rRF(0FK)Fn.HIX$B@$eN\'.d\'tZ)-8*=x*`z,<P,_R/(q/L&1m82812[25GI5jF6X1:2A:U>;C)@Pp@svBOIE^`F)YFLZG]9H(0$fa%1f&e9\'S(\'v&(ci).`*?H*bJ+s,,`z/M9/pB1n`29Y2\\Z5Hq5kn6YY:3i:Vf;DQ@u9A@:E`1F+6G^`$h0%36&fd\'TZ(e<)SB,?I,bJ/qY0<^1p02;)2^*5JA5m>6[):59:X6;Ey@v`AA^B/HEaYF,rI^a%4Q%WN&E9\'3)\'V&(Ci)1X)Tj,@q,cn-QY0=y0`z1qX2<Q2_R5Ki5nf6\\Q:6a:Y^;GIAC-EcR%5x%Xv&iX\'4Y(E8)3()VI0b@1-91P21s,2`y5MA6]x:81:[.;HqADTEdy%ZA&%81.`1QY1tP:9X:\\Q;\'J;JA',
		web='$yX%De$58$XU#kh$6i&XE#J@#m=$[(&7%#Kq&8M)GH#*@#M=&9X&\\m#+m#qX%MU)\'M#-A$=x%O%)(u#.u%s(&>5)*E)p0#0E%QX\'PE#1q\'QX\'ta#3(#V5\'S=#Wa\'1m)S(#Xp$$%&h0\'3=$%8$HA&F`&im$IX$lu%91(%8',
		chat='$V`$y]%gH\'f)(v`#j@$5m#lI)gH#J@#mu#LQ*58#N%#,Y*[(#-I&<](^1*\\P#.q&>-(_H)*M*]x#0A%.`%tP&?U(a-#2M#3u#5E#Y)&h4(Ch(fm*B@$H9(h5)Ux',
		user='$yY%DR%gI&2@$XB&Va$6j%GM&5>\'#($86&6a&Y^$9^&[.$;.%(p&9^\'\'I$<Q$_^$`q%+v&_H%P0$ch%.m&b@#wI$B^\'QX#V*$fa%1`&BA&e>\'S(#4Q#WN(BD#6&$#h\'xx#7n\'zH#9>(#p',
	}

	Panel.welcome = {age = 0, hover = 0}
	local links = {website = '', discord = ''}
	function Panel:dashboard()
		local d = self.welcome
		if U.inputSuppressed then d.ready = false; return end
		local pal = CrystalThemes:update()
		local ready = d.ready
		d.ready = true
		local access = B.GetAsyncKeyState(36) or B.GetAsyncKeyState(114)
		local reopen = access and not d.held
		d.held = access
		if not U.open then
			if ready and (Input:pressed(166) or reopen) then
				U.open = true; d.age = 0; d.ready = false
				Input:setOverlay(true)
			end
			return
		end
		if not d.user then
			local ok, user = pcall(H.getName)
			d.user = ok and type(user) == 'string' and user:gsub('[%z\1-\31\127]', '') or ''
			if d.user == '' or #d.user > 128 or (utf8 and utf8.len and not utf8.len(d.user)) then d.user = 'User' end
		end
		local motion = U.settings.motion
		d.age = d.age + dt
		local t = motion and d.age or 0
		local shown = motion and easeOutQuint(t / .28) or 1
		local s = math.min(1.06, (sw - 16) / 546, (sh - 16) / 330)
		U.scale, U.opacity = s, shown
		U.renderX = math.floor((sw - 546 * s) / 2 + .5)
		U.renderY = math.floor((sh - 330 * s) / 2 + 14 * (1 - shown) + .5)
		local px, py = U.renderX, U.renderY
		local x, y = (Input.x - px) / s, (Input.y - py) / s
		local function over(a, b, w, h) return x >= a and y >= b and x < a + w and y < b + h end
		local clicked = ready and Input:pressed(237)
		local hit = over(208, 81, 320, 61)
		if ready and Input:pressed(200) then
			U.open = false; Input:setOverlay(false); return
		end
		if ready and (Input:pressed(191) or clicked and hit) then
			self.welcome = nil; self:chooseKey(); return self:pickKey()
		end
		local web, chat = over(21, 89, 150, 34), over(21, 130, 150, 34)
		if clicked and (web or chat) then
			local url = web and links.website or links.discord
			if url:match('^https://') and type(H.openUrl) == 'function' then pcall(H.openUrl, url)
			else d.notice = d.age + 2 end
		end
		d.hover = follow(d.hover, hit and 1 or 0, 20)
		VelvetAnim.dashHover.web = follow(VelvetAnim.dashHover.web, web and 1 or 0, 18)
		VelvetAnim.dashHover.chat = follow(VelvetAnim.dashHover.chat, chat and 1 or 0, 18)
		local white, dim, grey = {1, 1, 1}, pal.dim, {.56, .54, .66}
		local function txt(v, a, b, size, c, style) text(a, b, v, size, c, 1, style or 'menu') end
		GlassFX.drawCard(px, py, 0, 0, 546, 330, 16, {phase = 0.5, auroraIntensity = 1.3, glintSpeed = 0.85})
		if type(H.drawRectGradient) == 'function' then
			local function ribbon(y0, amplitude, phase, spread, tone)
				local left = px
				local clear = {tone[1], tone[2], tone[3], 0}
				local tint = {tone[1], tone[2], tone[3], math.floor(shown * tone[4])}
				for j = 1, 120 do
					local right = px + math.floor(j * 546 * s / 120 + .5)
					local u = (j - .5) / 120
					local cy = py + math.floor((y0 + amplitude * math.cos(4 * u + phase) + 6 * math.sin(9 * u + phase)) * s + .5)
					local r = math.floor(spread * s)
					local hh = math.min(r, py + math.floor(317 * s) - cy)
					H.drawRectGradient({left, cy - r, right - left, r}, clear, tint, true)
					H.drawRectGradient({left, cy, right - left, hh}, tint, clear, true)
					left = right
				end
			end
			ribbon(204, 28, .1 + math.sin(t * .27) * .34, 52, {math.floor(pal.glowA[1] * 255), math.floor(pal.glowA[2] * 255), math.floor(pal.glowA[3] * 255), 44})
			ribbon(268, 22, .35 + math.sin(t * .24) * .29, 34, {math.floor(pal.soft[1] * 255), math.floor(pal.soft[2] * 255), math.floor(pal.soft[3] * 255), 34})
			local function fade(fx, fy, fw, fh, vertical)
				local a, b = {218, 195, 255, 0}, {218, 195, 255, 30}
				local left, top = px + fx * s, py + fy * s
				b[4] = math.floor(b[4] * shown)
				H.drawRectGradient({left, top, fw * s, fh * s}, a, b, vertical)
				H.drawRectGradient({left + (vertical and 0 or fw * s), top + (vertical and fh * s or 0), fw * s, fh * s}, b, a, vertical)
			end
			fade(193, 14, 1, 150, true); fade(207, 150, 160, 1, false); fade(14, 274, 82, 1, false)
		end
		for i = 1, 24 do
			local a = 17 + (i * 137 + i * i * 31 + 12 * math.sin(t * .12 + i)) % 512
			local b = 19 + ((i * 97 + i * i * 19 + 3 * math.sin(i) * t) % 284)
			circle(a, b, i % 5 == 0 and .85 or .46, pal.soft, .24 + .18 * math.cos(i * 17 + t), true)
		end
		local function mark(glyph, left, top, k)
			for i = 1, #glyph, 3 do
				local a, b, c = glyph:byte(i, i + 2)
				local n = ((a - 35) * 88 + b - 35) * 88 + c - 35
				local w0 = math.floor(n / 4) % 32
				local pos = math.floor(n / 128)
				local gx, gy = math.floor(pos / 24), pos % 24
				local function pxR(v) return math.floor(v * k * s + .5) end
				local w, hh = pxR(gx + w0) - pxR(gx), pxR(gy + 1) - pxR(gy)
				if w > 0 and hh > 0 then
					B.DrawRectFilled(px + math.floor(left * s) + pxR(gx), py + math.floor(top * s) + pxR(gy),
						w, hh, 1, 1, 1, shown * (n % 4) / 3, 0)
				end
			end
		end
		mark(marks.v, 25, 24, 1.37); mark(marks.word, 55, 32, 1)
		txt('LINKS', 26, 74, 7.5, {.56, .52, .66}, 'regular')
		if VelvetAnim.dashHover.web > .02 then
			fill(18, 89, 158, 34, pal.accent, .15 * VelvetAnim.dashHover.web, 8)
			outline(18, 89, 158, 34, pal.rim, .24 * VelvetAnim.dashHover.web, 8, 1)
		end
		if VelvetAnim.dashHover.chat > .02 then
			fill(18, 130, 158, 34, pal.accent, .15 * VelvetAnim.dashHover.chat, 8)
			outline(18, 130, 158, 34, pal.rim, .24 * VelvetAnim.dashHover.chat, 8, 1)
		end
		mark(marks.web, 24, 98, 1); mark(marks.chat, 25, 139, 1)
		local light = {.84, .84, .88}
		txt('Website', 54, 100, 12.5, Paint.mix(light, white, VelvetAnim.dashHover.web))
		txt('Customer Discord', 58, 140, 12.5, Paint.mix(light, white, VelvetAnim.dashHover.chat))
		if d.notice and d.age < d.notice then txt('Link not configured', 26, 171, 10, dim) end
		mark(marks.user, 24, 290, 1)
		circle(39, 305, 4.7, {.04, .03, .07}, 1, true)
		circle(39, 305, 2.7, {.28, .82, .42}, 1, true)
		B.PushClipRect(px + 46 * s, py + 285 * s, 135 * s, 32 * s)
		txt(d.user, 46, 293, 12, white, 'regular')
		B.PopClipRect()
		txt('Dashboard', 209, 28, 16, white, 'title')
		txt('Available interfaces', 209, 57, 11.2, dim)
		local function device(dy, keyboard)
			local hv = keyboard and d.hover or 0
			fill(208, dy - 9, 320, 61, pal.glassLight, .58 + .20 * hv, 10)
			if keyboard and hv > .02 then
				GlassFX.gradient(px, py, 208, dy - 9, 320, 61, {pal.accent[1], pal.accent[2], pal.accent[3], .24 * hv}, {pal.pillGradR[1], pal.pillGradR[2], pal.pillGradR[3], .04 * hv}, false)
			end
			outline(208, dy - 9, 320, 61, keyboard and pal.soft or {.60, .56, .70}, .18 + .36 * hv, 10, 1)
			mark(marks.v, 216, dy + 1, 1)
			txt(keyboard and 'Keyboard UI' or 'Mouse UI', 248, dy, 12.2, white)
			txt(keyboard and 'Velvet Bento Crystal Glass v2' or 'controllable via mouse', 248, dy + 17, 9.1, grey, 'regular')
			txt('Status:', 248, dy + 30, 9, light, 'regular')
			txt(keyboard and 'Working' or 'In development', 278, dy + 30, 9, keyboard and {.24, .84, .42} or {.94, .68, .32}, 'regular')
			local tone = keyboard and Paint.mix(white, pal.soft, hv) or {.48, .46, .56}
			txt('Load', 484 + hv * 3.5, dy + 16, 13, tone)
		end
		device(90, true); device(169, false)
	end

	-- =========================================================================
	-- MAIN VELVET BENTO CRYSTAL GLASS v2 PANEL RENDERER (4 FLOATING CARDS)
	-- =========================================================================
	function Panel:paint()
		local pal = CrystalThemes:update()
		local rows = self:rows()
		self:sync(#rows)
		local motion = U.settings.motion
		local alpha = U.opacity
		local W = self.W or 340
		local rh = self.rowH
		local bannerH, gap, headerH, cardPadB, footerH, radius = self.bannerH, self.gap, self.headerH, 10, self.footerH, 12
		local card2YBase = self.card2Y
		local listTopBase = self.listTop
		local viewport = math.min(self.limit, #rows) * rh
		local help = self.name == 'Click Warp' or self.name == 'Friends' or self.name == 'Profiles'
		local names = self.name == 'Nombre animado'
		local extraH = names and 76 or help and 50 or 0
		local card2Goal = headerH + viewport + cardPadB + extraH
		local goal = card2YBase + card2Goal + gap + footerH

		local h = VelvetAnim:stepSpring(VelvetAnim.heightSpring, goal, 360, 30)
		self.height = h
		self:layout(alpha)
		VelvetAnim:updateParallax(W, h)

		local cards = VelvetAnim:updateBentoOpen(U.open and not U.renderHidden, alpha)
		VelvetAnim:pruneRipples()

		local card3YBase = h - footerH
		local card2H = math.max(headerH + rh, card3YBase - gap - card2YBase)
		VelvetAnim:updateParticles(card2H)

		local phase = motion and math.min(1, (self.transition or 1) + dt / .26) or 1
		self.transition = phase
		local direction = self.dir or 1

		local scrollVal = VelvetAnim:stepSpring(VelvetAnim.scrollSpring, self.scroll, 380, 32)
		self.scrollPaint = scrollVal
		local selTarget = (self.pos - 1 - scrollVal) * rh
		local selVal, selVel = VelvetAnim:stepSpring(VelvetAnim.selSpring, selTarget, 460, 30)
		local ghostVal = VelvetAnim:stepSpring(VelvetAnim.ghostSpring, selVal, 155, 21)
		self.y = clamp(selVal, 0, math.max(0, viewport - rh))
		local ghostY = clamp(ghostVal, 0, math.max(0, viewport - rh))

		local current = {name = self.name, rows = rows, pos = self.pos, scroll = self.scrollPaint, y = self.y, limit = self.limit}
		self.visible = current

		local accent, soft = pal.accent, pal.soft
		local ice = {.98, .97, 1}
		local dim = pal.dim
		local px, py = U.renderX, U.renderY
		local pulse = motion and (.5 + .5 * math.sin(now / 560)) or .5

		local function label(str, x, y, size, c, align)
			local w = align and width(str, size, 'menu') or 0
			local left = align == 'middle' and x - w / 2 or align == 'end' and x - w or x
			text(left, y + 1.6, str, size, c, 1, 'menu')
		end
		local function clip(x, y, w, height)
			B.PushClipRect(px + x * U.scale, py + y * U.scale, math.max(1, w * U.scale), math.max(1, height * U.scale))
		end

		-- CARD 1: LARGE 4K CRYSTAL GLASS BANNER (340 x 114)
		local c1OffY, c1Alpha = cards[1].y, cards[1].alpha
		if c1Alpha > .005 then
			U.opacity = c1Alpha
			local bY = c1OffY
			GlassFX.drawCard(px, py, 0, bY, W, bannerH, radius, {skipBody = true, glintSpeed = 1.05, glintPhase = 0})
			fill(0, bY, W, bannerH, pal.glassDark, (U.settings.panelOpacity / 100) * .96, radius)
			Banner:paint(H, px, py + bY * U.scale, W * U.scale, bannerH * U.scale, c1Alpha, radius * U.scale)
			if W > 4 and bannerH > 18 then
				fill(1, bY + 1, W - 2, 16, pal.rim, .032, math.max(1, radius - 1))
			end
			if U.settings.glow then
				clip(radius, bY + 2, math.max(1, W - radius * 2), math.max(1, bannerH - 4))
				if CrystalFX.particles then
					local parX = (VelvetAnim.parallaxX.val or 0) * 5
					local parY = (VelvetAnim.parallaxY.val or 0) * 4
					for _, p in ipairs(VelvetAnim.bannerDust) do
						local tw = .18 + .22 * math.sin(now * .002 * p.speed + p.phase)
						circle(p.x - parX * (p.layer or 1) * .4, bY + p.y - parY * .4, p.r, pal.soft, tw, true)
					end
				end
				if motion and self.shine then
					local u = (now / 4400) % 1
					if u < .50 then
						local cx = -56 + u * (W + 180) * 2
						GlassFX.gradient(px, py, cx - 54, bY + 1, 54, bannerH - 2, {pal.rim[1], pal.rim[2], pal.rim[3], 0}, {pal.rim[1], pal.rim[2], pal.rim[3], .095}, false)
						GlassFX.gradient(px, py, cx, bY + 1, 54, bannerH - 2, {pal.rim[1], pal.rim[2], pal.rim[3], .095}, {pal.rim[1], pal.rim[2], pal.rim[3], 0}, false)
					end
				end
				B.PopClipRect()
			end
			GlassFX.drawRimGlint(px, py, 0, bY, W, bannerH, radius, 1.05, 0)
			outline(0, bY, W, bannerH, pal.border, .30, radius, 1)
		end

		-- CARD 2: LARGE CRYSTAL GLASS MAIN MENU BODY
		local c2OffY, c2Alpha = cards[2].y, cards[2].alpha
		local card2Y = card2YBase + c2OffY
		local listTop = listTopBase + c2OffY
		if c2Alpha > .005 then
			U.opacity = c2Alpha
			GlassFX.drawCard(px, py, 0, card2Y, W, card2H, radius, {
				phase = 1.35,
				auroraIntensity = 1.12,
				glintSpeed = 0.85,
				glintPhase = 0.32,
				particles = VelvetAnim.particles,
			})

			local function titlePage(name, shift, opacity)
				U.opacity = c2Alpha * opacity
				local display = name == 'Main Menu' and 'MAIN MENU' or name:upper()
				if name ~= 'Main Menu' then
					local bx = 16 + shift * .18
					local hoverBack = inside(0, card2YBase, W, headerH) and 1 or 0
					local bCol = Paint.mix(soft, ice, hoverBack)
					line(bx + 4 - hoverBack * 1.4, card2Y + 12, bx - hoverBack * 1.4, card2Y + 16, bCol, .95, 1.35)
					line(bx - hoverBack * 1.4, card2Y + 16, bx + 4 - hoverBack * 1.4, card2Y + 20, bCol, .95, 1.35)
					label(display, 28 + shift, card2Y + 9.5, 10.5, Paint.mix(dim, ice, hoverBack * .55))
				else
					label(display, 16 + shift, card2Y + 9.5, 10.5, dim)
				end
			end

			local capture = self.capture
			local title = capture and (capture == 'shortcut' and 'F6 / F7 / F9 / F10 / F11'
				or capture == 'bypass' and 'Panic key / Esc'
				or 'Press a key / Esc') or self.name
			if self.editing then
				title = self.editing.alias and 'Editar nombre'
					or (self.editing.waypoint and 'Guardar ruta'
					or (self.editing.swarm and ('Editar Admin ' .. tostring(self.editing.slot)) or 'Add friend'))
			end
			if self.outgoing and phase < .34 then
				titlePage(self.outgoing.name, -direction * 26 * smooth(phase / .34), 1 - smooth(phase / .34))
			else
				local appear = easeOutExpo((phase - .24) / .76)
				titlePage(title, direction * 18 * (1 - appear), appear)
			end

			U.opacity = c2Alpha
			if self.name == 'Main Menu' then
				local keyName = self:keyLabel()
				local kw = math.max(26, width(keyName, 9.8, 'menu') + 12)
				local keyHot = inside(W - 14 - kw, card2YBase, kw + 12, headerH) and 1 or 0
				local khv = VelvetAnim:namedSpring('hdr:key', keyHot, 280, 26, 0)
				fill(W - 14 - kw, card2Y + 8.5, kw, 15, accent, .16 + .18 * khv, 5)
				outline(W - 14 - kw, card2Y + 8.5, kw, 15, soft, .26 + .34 * khv, 5, 1)
				label(keyName, W - 14 - kw / 2, card2Y + 7.8, 9.8, Paint.mix(soft, ice, khv), 'middle')
			elseif #self.stack > 0 and not capture then
				for i = 1, #self.stack do
					local isTop = (i == #self.stack)
					local dotX = W - 18 - (#self.stack - i) * 7.5
					if isTop and U.settings.glow then
						circle(dotX, card2Y + 16, 4.2, accent, .24 + .12 * pulse, true)
					end
					circle(dotX, card2Y + 16, isTop and 1.9 or 1.35, isTop and soft or dim, isTop and .95 or .55, true)
				end
			end

			local function paintRows(page, old)
				local n = #page.rows
				local visible = math.min(n, page.limit)
				local height = math.min(card2H - headerH - cardPadB, rh * visible)
				if height < 1 then return end
				clip(0, listTop, W, height)

				local base = c2Alpha * (old and (1 - smooth(phase / .34)) or easeOutQuart((phase - .18) / .82))
				U.opacity = base
				local y = listTop + page.y
				local pressure = not old and motion and self.press and (1 - smooth((now - self.press.time) / 250)) or 0
				local pillX, pillW = 8, W - 16
				local pillY, pillH = y + 1.5, rh - 3


				-- Velvet Bento floating glass selection pill + magnetic cursor specular
				fill(pillX, pillY, pillW, pillH, pal.pillBase, .28, 7)
				fill(pillX, pillY, pillW, pillH, pal.pillGradL, .24, 7)
				fill(pillX + 1, pillY + 1, pillW - 2, pillH * .44, pal.rim, .048, 6)
				if H.drawRectGradient and not old and CrystalFX.parallax and U.settings.glow then
					local magX = VelvetAnim.magneticX.val
					local mLeft = math.max(pillX + 7, magX - 42)
					local mRight = math.min(pillX + pillW - 7, magX + 42)
					if magX > mLeft then
						GlassFX.gradient(px, py, mLeft, pillY + 1, magX - mLeft, 1.4,
							{pal.rim[1], pal.rim[2], pal.rim[3], 0}, {pal.rim[1], pal.rim[2], pal.rim[3], .38}, false)
					end
					if mRight > magX then
						GlassFX.gradient(px, py, magX, pillY + 1, mRight - magX, 1.4,
							{pal.rim[1], pal.rim[2], pal.rim[3], .38}, {pal.rim[1], pal.rim[2], pal.rim[3], 0}, false)
					end
				end

				-- Dual-ring expanding click/enter crystal ripples
				if not old and #VelvetAnim.ripples > 0 then
					clip(pillX, pillY, pillW, pillH)
					for _, rp in ipairs(VelvetAnim.ripples) do
						local t = (now - rp.born) / rp.life
						if t >= 0 and t < 1 then
							local easeR = easeOutExpo(t)
							local rad = 8 + rp.maxR * easeR
							local fade = (1 - t) * (1 - t) * .28
							circle(rp.x, y + rh * .5, rad, pal.soft, fade, true)
							circle(rp.x, y + rh * .5, rad, pal.rim, fade * 1.35, false, 1.2)
							if t > .08 then
								local rad2 = 4 + rp.maxR * easeOutExpo((t - .08) / .92) * .65
								circle(rp.x, y + rh * .5, rad2, pal.accent, fade * .9, false, 1)
							end
						end
					end
					B.PopClipRect()
				end

				if pressure > 0 then
					fill(pillX, pillY, pillW, pillH, soft, .14 * pressure, 7)
				end
				outline(pillX, pillY, pillW, pillH, pal.rim, .28 + .14 * pressure, 7, 1)

				-- Velocity-stretching glowing left indicator bar
				local stretch = not old and motion and clamp(math.abs(selVel) * .014, 0, 8.5) or 0
				local velBias = not old and motion and clamp(selVel * .0045, -3, 3) or 0
				local barH = (rh - 8) + stretch
				local barY = y + 4 - stretch * .5 - velBias
				if U.settings.glow then
					fill(.5, barY - 2, 6, barH + 4, accent, .26 + .10 * pulse, 3)
				end
				fill(.5, barY, 3.0, barH, pal.bar, 1, 1.5)

				local first = math.floor(page.scroll) + 1
				local last = math.min(n, math.ceil(page.scroll) + visible)
				for i = first, last do
					local item = page.rows[i]
					local delay = .018 * (i - first)
					local enter = easeOutExpo((phase - .16 - delay) / .54)
					local slide = direction * (old and (-26 * smooth(phase / .34)) or (32 * (1 - enter)))
					U.opacity = old and base or (c2Alpha * enter)
					local cy = listTop + (i - .5 - page.scroll) * rh
					local selected = (i == page.pos)
					local key = page.name .. '/' .. i
					local focused = clamp(1 - math.abs(page.y + listTop + rh * .5 - cy) / rh, 0, 1)

					local isMouseOver = (not old and not selected and inside(pillX, cy - rh * .5, pillW, rh))
					local hov = VelvetAnim:namedSpring('hov:' .. key, isMouseOver and 1 or 0, 320, 26, 0)
					if hov > .01 and not selected then
						fill(pillX, cy - rh * .5 + 1.5, pillW, rh - 3, pal.rim, .08 * hov, 7)
						outline(pillX, cy - rh * .5 + 1.5, pillW, rh - 3, pal.rim, .10 * hov, 7, 1)
					end

					local nudgeX = 0
					local nd = VelvetAnim.rowNudge[i]
					if not old and nd and now - nd.time < 240 then
						local nt = (now - nd.time) / 240
						nudgeX = nd.dir * math.sin(nt * math.pi) * 3.6
					end

					local tone = Paint.mix({.88, .88, .92}, {1, 1, 1}, math.max(focused, hov * .65))
					local col = item.kind == 'off' and {.54, .51, .60} or tone
					local icon = self.showIcons and (item.ico or (item.kind == 'link' and self.symbols[item.label]))
					if icon then
						local iconTone = item.kind == 'off' and col or Paint.mix({.89, .89, .91}, {1, 1, 1}, math.max(focused, hov * .70))
						local ix = 24 + slide + 1.5 * focused
						if focused > .22 and U.settings.glow and item.kind ~= 'off' then
							circle(ix, cy, 8.4, accent, .14 * focused, true)
						end
						self:icon(icon, ix, cy, iconTone, focused)
					end
					local left = icon and 44 or 18
					local tx = left + slide + 2.0 * focused + 0.9 * hov
					local kind = item.kind
					if kind == 'log' then
						local endX = item.value and (W - 28 - width(item.value, 11.5, 'menu')) or (W - 18)
						clip(14, math.max(listTop, cy - 12), math.max(1, endX - 14),
							math.max(.1, math.min(listTop + height, cy + 12) - math.max(listTop, cy - 12)))
						label(item.label, tx, cy - 8, 12, col)
						B.PopClipRect()
						if item.value then label(item.value, W - 18, cy - 8, 11.5, soft, 'end') end
					elseif kind == 'alias' then
						label('Texto', tx, cy - 8.2, 13.2, col)
						fill(74, cy - 10.5, W - 88, 21, pal.glassDark, .88, 6)
						outline(74, cy - 10.5, W - 88, 21, pal.border, .24 + .32 * focused, 6)
						clip(82, cy - 10, W - 120, 20)
						label(item.value, 83, cy - 7.8, 12, ice)
						B.PopClipRect()
						line(W - 29, cy + 3, W - 23, cy - 3, soft, .95, 2)
						line(W - 23, cy - 4, W - 21, cy - 2, soft, 1, 1)
						line(W - 30, cy + 5, W - 21, cy + 5, soft, .62)
					elseif kind == 'field' then
						fill(12, cy - 10.5, W - 24, 21, pal.glassDark, .88, 6)
						outline(12, cy - 10.5, W - 24, 21, pal.border, .28, 6)
						local v = item.value
						local edit = page.name == 'Nombre animado' and self.editing
						local offset = width(edit and edit.before or v, 12, 'menu')
						local baseX = math.min(20, W - 22 - offset)
						clip(18, cy - 10, W - 36, 20)
						if edit and edit.all then fill(baseX, cy - 7.5, offset, 15, accent, .61, 2) end
						if #v > 0 then label(v, baseX, cy - 7.8, 12, ice)
						else label(edit and 'Escribe tu nombre' or 'Enter player name', 24, cy - 7.8, 12, dim) end
						fill(baseX + offset, cy - 6.5, 1.4, 13, soft, motion and (.55 + .45 * math.cos(now / 130)) or 1)
						B.PopClipRect()
					elseif page.name == 'Friends' and item.kind == 'link' then
						clip(14, cy - 11, W - 108, 22)
						label(item.label, tx, cy - 8.2, 13.2, col)
						B.PopClipRect()
					elseif page.name == 'Spectate' and kind == 'action' and item.value then
						local endX = W - 42 - width(item.value, 12, 'menu')
						clip(14, cy - 11, endX - 14, 22)
						label(item.label, tx, cy - 8.2, 13.2, col)
						B.PopClipRect()
					else
						label(item.label, tx, cy - 8.4, 13.4, col)
					end

					local rx = slide * .4
					if kind == 'toggle' then
						local p, pVel = VelvetAnim:namedSpring('tog:' .. key, item.value and 1 or 0, 400, 26, item.value and 1 or 0)
						p = clamp(p, 0, 1)
						local squish = clamp(math.abs(pVel) * .18, 0, 3.2)
						local track = Paint.mix({.19, .17, .26}, accent, p)
						local tx0 = W - 48 + rx
						if p > .15 and U.settings.glow then
							fill(tx0 - 2, cy - 8.5, 34, 17, accent, .22 * p, 8.5)
						end
						fill(tx0, cy - 7, 30, 14, track, .96, 7)
						outline(tx0, cy - 7, 30, 14, pal.rim, .18 + .26 * focused + .16 * p, 7, 1)
						fill(tx0 + 2 + 16 * p - squish * .5, cy - 5, 10 + squish, 10, ice, 1, 5)
					elseif kind == 'adjust' then
						local v, vVel = VelvetAnim:namedSpring('rng:' .. key, item.ratio, 380, 28, item.ratio)
						v = clamp(v, 0, 1)
						local sx0, swTrack = 184 + rx, 82
						fill(sx0, cy - 2.0, swTrack, 4.0, dim, .24, 2.0)
						if U.settings.glow and v > .02 then
							fill(sx0, cy - 3.0, swTrack * v, 6.0, accent, .22, 3.0)
						end
						fill(sx0, cy - 2.0, swTrack * v, 4.0, soft, .95, 2.0)
						local knob = sx0 + swTrack * v
						local velGlow = clamp(math.abs(vVel) * 2.2, 0, 1)
						if focused > .1 or velGlow > .05 then
							circle(knob, cy, 6.8 + velGlow * 2.4, soft, .22 * math.max(focused, velGlow), true)
						end
						circle(knob, cy, 2.9 + .8 * focused, ice, 1, true)
						label(item.value, W - 18 + rx, cy - 7.8 - (selected and pressure * 2 or 0), 12, ice, 'end')
					elseif kind == 'choice' then
						label('<  ' .. item.value .. '  >', W - 18 + rx + nudgeX, cy - 7.8, 12, selected and ice or soft, 'end')
					elseif kind == 'bind' then
						local active = selected and capture
						local v = active and '...' or item.value
						local bw = width(v, 11.8, 'menu') + 16
						fill(W - 18 - bw + rx, cy - 9, bw, 18, pal.pillBase, active and (.45 + .35 * pulse) or .34, 6)
						outline(W - 18 - bw + rx, cy - 9, bw, 18, pal.rim, active and (.55 + .35 * pulse) or (.24 + .28 * focused), 6, 1)
						label(v, W - 26 + rx, cy - 7.8, 11.8, ice, 'end')
					elseif kind == 'off' then
						label('Unavailable', W - 18 + rx, cy - 6.8, 10.8, dim, 'end')
					elseif kind ~= 'log' and kind ~= 'field' and kind ~= 'alias' then
						if item.value then label(item.value, W - 39 + rx, cy - 7.8, 11.8, soft, 'end') end
						local arm = W - 21 + rx + 2.2 * focused + 1.1 * hov + nudgeX * .4
						if kind == 'action' then line(arm - 7, cy, arm - 1, cy, {.82, .80, .88}, .82, 1.25) end
						self:icon(12, arm, cy, selected and {1, 1, 1} or Paint.mix({.58, .56, .68}, {.90, .88, .96}, hov), focused)
					end
				end

				U.opacity = base
				if n > visible then
					local extent = height - 10
					local thumbH = math.max(16, extent * visible / n)
					local thumbY = listTop + 5 + (extent - thumbH) * (page.scroll / math.max(1, n - visible))
					fill(W - 5, listTop + 5, 2.0, extent, dim, .16, 1)
					if U.settings.glow then
						fill(W - 6, thumbY - 1, 4.0, thumbH + 2, accent, .22, 2)
					end
					fill(W - 5, thumbY, 2.0, thumbH, soft, .90, 1)
				end
				B.PopClipRect()
			end

			if self.outgoing and phase < .34 then paintRows(self.outgoing, true) end
			if phase >= .16 then paintRows(current, false) end
			if phase >= 1 then self.outgoing = nil end

			U.opacity = c2Alpha
			if names and math.abs(h - goal) < 8 then
				U.opacity = c2Alpha * smooth((phase - .38) / .55)
				local edit = self.editing
				local raw = edit and edit.value or Alias.value
				local sample = Alias:sample(raw)
				local pyBox = card2Y + card2H - 72
				fill(12, pyBox, W - 24, 62, pal.glassDark, .86, 8)
				outline(12, pyBox, W - 24, 62, pal.border, .26, 8)
				label(edit and 'BORRADOR' or 'VISTA PREVIA', 24, pyBox + 7, 10, soft)
				local status = edit and (#raw .. ' / 96 bytes') or (Alias.enabled and 'ON' or 'OFF')
				label(status, W - 24, pyBox + 6, 10.5, Alias.enabled and ice or dim, 'end')
				clip(20, pyBox + 22, W - 40, 34)
				label(sample, W * .5, pyBox + 26, 17, ice, 'middle')
				B.PopClipRect()
				U.opacity = c2Alpha
			elseif help and math.abs(h - goal) < 8 then
				U.opacity = c2Alpha * smooth((phase - .38) / .55)
				local a, b
				if self.name == 'Profiles' then
					a = self:storage() == 'Local' and 'Profiles stay on this device' or 'Temporary storage only'
					b = 'Export copies settings to your clipboard.'
				elseif self.name == 'Friends' then
					a = 'Auto-aim pauses for all targets'
					b = 'When a friend is present or names are unavailable.'
				else
					a = 'A pie, mantén ' .. instantKeyName(Warp.key) .. ' y apunta.'
					b = 'LMB viaja  /  RMB cancela el salto.'
				end
				fill(14, card2Y + card2H - 50, W - 28, 1, pal.border, .15)
				label(a, W * .5, card2Y + card2H - 44, 11.6, soft, 'middle')
				label(b, W * .5, card2Y + card2H - 25, 10.8, dim, 'middle')
				U.opacity = c2Alpha
			end
		end

		-- CARD 3: LARGE FLOATING CRYSTAL GLASS FOOTER PILL (340 x 40)
		local c3OffY, c3Alpha = cards[3].y, cards[3].alpha
		local card3Y = card3YBase + c3OffY
		if c3Alpha > .005 then
			U.opacity = c3Alpha
			GlassFX.drawCard(px, py, 0, card3Y, W, footerH, radius, {
				phase = 2.7,
				auroraIntensity = 0.92,
				glintSpeed = 0.75,
				glintPhase = 0.68,
			})
			local fMid = card3Y + footerH * .5
			if U.settings.glow then
				circle(23, fMid, 9.5, accent, .20 + .07 * pulse, true)
			end
			if U.v4 and U.v4.CrystalLogo and rawget(_G, '__K0_CRYSTAL_LOGO_TEX') then
				U.v4.CrystalLogo:draw(13, fMid - 10, 20, pal, now, 1, 4)
			else
				self:icon(11, 23, fMid, soft, 1)
			end
			local hamUser = (VelvetHUD and VelvetHUD.getUser and VelvetHUD:getUser()) or 'User'
			circle(44, fMid, 2.5, {.28, .90, .50}, 1, true)
			B.PushClipRect(px + 50 * U.scale, py + (fMid - 10) * U.scale, math.max(10, (W - 148) * U.scale), 20 * U.scale)
			label(hamUser, 52, fMid - 8.0, 11.8, ice)
			B.PopClipRect()

			local at = VelvetAnim:stepSpring(VelvetAnim.progressSpring, self.pos / math.max(1, #rows), 340, 28)
			at = clamp(at, 0, 1)
			self.progress = at
			local barX, barW, barH = W - 88, 72, 4.6
			local fillW = math.max(12, barW * at)
			fill(barX, fMid - barH * .5, barW, barH, {.22, .19, .30}, .75, barH * .5)
			if U.settings.glow then
				fill(barX - 1, fMid - barH * .5 - 1, fillW + 2, barH + 2, accent, .28 + .08 * pulse, barH * .5 + 1)
			end
			fill(barX, fMid - barH * .5, fillW, barH, pal.prog, 1, barH * .5)
			if fillW >= 14 then
				local shU = motion and ((now / 1800) % 1) or .8
				local shX = barX + (fillW - 8) * shU
				fill(shX, fMid - barH * .5 + .5, 8, barH - 1, pal.rim, .75, 1.8)
			end
		end

		-- CARD 4: FLOATING CONTEXTUAL VELVET BENTO TOOLTIP CARD
		local c4OffY, c4Alpha = cards[4].y, cards[4].alpha
		if c4Alpha > .02 and not self.editing and not self.capture then
			if U.v4 and U.v4.drawSidePanel then
				U.v4.drawSidePanel(px, py, W, card2YBase, card2H, rows[self.pos], c4Alpha, c4OffY)
			end
		end

		U.opacity = alpha
	end

	function Panel:toast()
		VelvetAnim:syncToasts()
		if #VelvetAnim.toastStack == 0 then return end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local baseY = sh - 66
		for idx, item in ipairs(VelvetAnim.toastStack) do
			local left = item.expires - now
			local alive = left > 0
			local targetY = (idx - 1) * -46
			local targetA = alive and 1 or 0
			local yOff = VelvetAnim:stepSpring(item.ySpring, alive and targetY or (targetY + 18), 320, 28)
			local p = clamp(VelvetAnim:stepSpring(item.aSpring, targetA, 290, 26), 0, 1)
			if p > .01 then
				local str = item.message
				local w = math.min(sw - 24, B.textWidth(str, 12.8, 'menu') + 48)
				local x = math.floor((sw - w) * .5)
				local y = math.floor(baseY + yOff)
				local base = U.settings.blur and pal.glassDark or pal.glassLight
				if U.settings.glow then
					B.DrawRectFilled(x - 3, y + 2, w + 6, 38, .008, .004, .022, .18 * p, 13)
				end
				B.DrawRectFilled(x, y, w, 38, base[1], base[2], base[3], .90 * p, 11)
				B.DrawRectFilled(x + 1, y + 1, w - 2, 17, pal.rim[1], pal.rim[2], pal.rim[3], .042 * p, 10)
				B.DrawLine(x + 11, y + 1, x + w - 11, y + 1, pal.rim[1], pal.rim[2], pal.rim[3], .26 * p, 1)
				B.DrawRect(x, y, w, 38, pal.border[1], pal.border[2], pal.border[3], .28 * p, 1, 11)
				if U.settings.glow then
					B.DrawCircle(x + 16, y + 19, 5.2, true, pal.accent[1], pal.accent[2], pal.accent[3], .26 * p, 1, 16)
				end
				B.DrawCircle(x + 16, y + 19, 2.5, true, pal.soft[1], pal.soft[2], pal.soft[3], p, 1, 16)
				B.PushClipRect(x + 26, y, w - 38, 38)
				B.DrawText(x + 27, y + 10.5, str, 12.8, .97, .96, 1, p, 'menu')
				B.PopClipRect()
				local progress = U.settings.motion and clamp(left / item.duration, 0, 1) or 1
				if progress > .01 then
					B.DrawRectFilled(x + 12, y + 35, (w - 24) * progress, 2.2, pal.prog[1], pal.prog[2], pal.prog[3], p, 1.1)
				end
			end
		end
	end

	-- =========================================================================
	-- CRYSTAL VELVET BENTO VISUAL ENGINE v2.0 — PART 5: CINEMATIC FX & SWATCHES
	-- Cursor light trail, ambient open vignette, theme swatch preview card,
	-- keybind capture halo, and smooth PNG banner fade-in transitions.
	-- =========================================================================
	CrystalFX.cursorTrail = true
	CrystalFX.ambientVignette = true

	local VelvetFX = {
		trail = {},
		maxTrail = 14,
		lastCursorX = nil,
		lastCursorY = nil,
		vignetteAlpha = {val = 0, vel = 0},
		swatchAlpha = {val = 0, vel = 0},
		bannerFade = {val = 0, vel = 0},
	}

	-- Smooth ambient screen-edge vignette while menu is open
	function VelvetFX:drawAmbientBackdrop()
		if not CrystalFX.ambientVignette then return end
		local target = (U.open and not U.inputSuppressed) and 1 or 0
		local a = clamp(VelvetAnim:stepSpring(self.vignetteAlpha, target, 180, 24), 0, 1)
		if a <= .005 then return end
		local pal = CrystalThemes.live or CrystalThemes:update()
		if H.drawRectGradient then
			local edge = math.floor(math.min(sw, sh) * .16)
			local gA = pal.glowA
			local dark = color(.008, .005, .018, .28 * a)
			local clear = color(.008, .005, .018, 0)
			local tint = color(gA[1], gA[2], gA[3], .065 * a)
			local tClear = color(gA[1], gA[2], gA[3], 0)
			-- Top & bottom soft cinematic depth vignette
			H.drawRectGradient({0, 0, sw, edge}, dark, clear, true)
			H.drawRectGradient({0, sh - edge, sw, edge}, clear, dark, true)
			-- Subtle theme-tinted side aura on the docked edge
			local sideW = math.floor(sw * .18)
			if Panel.side == 2 then
				H.drawRectGradient({sw - sideW, 0, sideW, sh}, tClear, tint, false)
			else
				H.drawRectGradient({0, 0, sideW, sh}, tint, tClear, false)
			end
		end
	end

	-- Ultra-subtle translucent crystal light trail following cursor while menu is open
	function VelvetFX:updateAndDrawCursorTrail()
		if not CrystalFX.cursorTrail or not U.settings.motion or not U.open or U.inputSuppressed then
			if #self.trail > 0 then self.trail = {} end
			self.lastCursorX, self.lastCursorY = nil, nil
			return
		end
		local cx, cy = Input.x, Input.y
		if cx and cy and cx >= 0 and cy >= 0 then
			local dx = self.lastCursorX and (cx - self.lastCursorX) or 0
			local dy = self.lastCursorY and (cy - self.lastCursorY) or 0
			if dx * dx + dy * dy >= 9 then
				table.insert(self.trail, 1, {x = cx, y = cy, born = now})
				while #self.trail > self.maxTrail do
					table.remove(self.trail)
				end
				self.lastCursorX, self.lastCursorY = cx, cy
			end
		end
		local pal = CrystalThemes.live or CrystalThemes:update()
		for i = #self.trail, 1, -1 do
			local pt = self.trail[i]
			local age = (now - pt.born) / 220
			if age >= 1 then
				table.remove(self.trail, i)
			else
				local fade = (1 - age) * (1 - age)
				local rad = (3.4 * U.scale) * (1 - age * .65)
				if rad >= .6 then
					if U.settings.glow then
						B.DrawCircle(pt.x, pt.y, rad * 1.9, true, pal.accent[1], pal.accent[2], pal.accent[3], .09 * fade, 1, 12)
					end
					B.DrawCircle(pt.x, pt.y, rad, true, pal.soft[1], pal.soft[2], pal.soft[3], .26 * fade, 1, 12)
				end
			end
		end
	end

	-- Live animated Theme Swatch Palette Preview when hovering 'Color theme' in Appearance
	function VelvetFX:drawThemeSwatches(px, py, W, card2Y, activeItem, cardAlpha)
		local show = (Panel.name == 'Appearance' and activeItem and activeItem.label == 'Color theme' and not Panel.editing and not Panel.capture)
		local sa = clamp(VelvetAnim:stepSpring(self.swatchAlpha, show and 1 or 0, 260, 26), 0, 1) * cardAlpha
		if sa <= .02 then return end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local swW, swH = 228, 76
		local gapX = 10
		local placeLeft = (Panel.side == 2) or (px + (W + gapX + swW) * U.scale > sw - 12)
		local sx = placeLeft and -(swW + gapX) or (W + gapX)
		local sy = card2Y + 136 + (1 - sa) * 10
		local prevOp = U.opacity
		U.opacity = sa
		GlassFX.drawCard(px, py, sx, sy, swW, swH, 11, {
			phase = 3.2,
			auroraIntensity = 0.75,
			glintSpeed = 0.68,
		})
		text(sx + 14, sy + 11, 'CRYSTAL PALETTES', 9.2, pal.soft, 1, 'menu')
		local curName = CrystalThemes.names[CrystalFX.theme] or 'Crystal Violet'
		text(sx + swW - 14 - width(curName, 9.2, 'menu'), sy + 11, curName, 9.2, {.96, .95, 1}, 1, 'menu')
		local startX = sx + 22
		local stepX = (swW - 44) / 7
		local cy = sy + 46
		for i = 1, #CrystalThemes.presets do
			local pr = CrystalThemes.presets[i]
			local col = pr.dynamic and ColorMath.hslToRgb(((now * .00025) + i * .1) % 1, .88, .60) or pr.accent
			local bx = startX + (i - 1) * stepX
			local isCur = (i == CrystalFX.theme)
			if isCur then
				circle(bx, cy, 10.5, col, .28, true)
				circle(bx, cy, 9.2, {.98, .97, 1}, .95, false, 1.4)
			end
			circle(bx, cy, isCur and 6.6 or 5.4, col, 1, true)
			if isCur then
				circle(bx - 1.8, cy - 1.8, 1.8, {1, 1, 1}, .65, true)
			end
		end
		U.opacity = prevOp
	end

	-- Orbiting capture indicator ring while awaiting a keybind
	function VelvetFX:drawCaptureHalo(W, card2Y)
		if not Panel.capture or not U.settings.glow then return end
		local pal = CrystalThemes.live or CrystalThemes:update()
		local cx, cy = W - 22, card2Y + 16
		local r = 6.2
		local a0 = (now * .0055) % (math.pi * 2)
		for seg = 0, 5 do
			local a1 = a0 + seg * .42
			local a2 = a1 + .38
			local op = (seg + 1) / 6
			line(cx + math.cos(a1) * r, cy + math.sin(a1) * r,
				cx + math.cos(a2) * r, cy + math.sin(a2) * r,
				pal.soft, op, 1.5)
		end
	end

	-- Hook VelvetFX swatches and capture halo cleanly into Panel:paint
	local basePanelPaint = Panel.paint
	function Panel:paint()
		basePanelPaint(self)
		if U.opacity > .02 then
			local rows = self:rows()
			local activeItem = rows[self.pos]
			-- Theme gallery side-card disabled in v4 (right side reserved for Visuals ESP & Online 3D Ped)
			VelvetFX:drawCaptureHalo(self.W or 340, (self.card2Y or 122) + (VelvetAnim.cardSprings[2].y.val or 0))
		end
	end

	-- =====================================================================
	-- CRYSTAL VELVET BENTO v4.0 — REAL 3D PED, PRO FEATURES & ZERO FILLER
	-- 18 isolated closure modules / 8733 lines
	-- =====================================================================
	do
		local V4 = {}
		U.v4 = V4
		V4.ctx = {
			U = U, H = H, B = B, S = S, Panel = Panel, ESP = ESP,
			Native = Native, Bypass = Bypass, Warp = Warp, Alias = Alias,
			StaffSwarm = StaffSwarm, Follow = Follow, Outfit = Outfit,
			Waypoints = Waypoints, FreezeTime = FreezeTime, NoCollision = NoCollision,
			GlitchAim = GlitchAim, InstantSpeed = InstantSpeed, Services = Services,
			Banner = Banner, GoogleIcons = GoogleIcons, Input = Input,
			CrystalFX = CrystalFX, CrystalThemes = CrystalThemes, ColorMath = ColorMath,
			GlassFX = GlassFX, VelvetAnim = VelvetAnim, VelvetHUD = VelvetHUD,
			VelvetFX = VelvetFX, Paint = Paint, colors = colors,
			vehicleModels = vehicleModels, captureKeys = captureKeys,
			instantKeyName = instantKeyName, readInstantKey = readInstantKey,
			optionalNative = optionalNative, cleanLabel = cleanLabel, shortLabel = shortLabel,
			position = position, stateName = stateName, seatFor = seatFor,
			clamp = clamp, bound = bound, vClamp = vClamp, vLerp = vLerp,
			follow = follow, smooth = smooth, easeOutBack = easeOutBack,
			fill = fill, outline = outline, line = line, circle = circle,
			text = text, width = width, notify = notify, emit = emit,
			set = set, copyTable = copyTable, controlKeys = controlKeys,
			V4 = V4,
			frame = function() return dt, now, sw, sh, mx, my, click, held end,
		}
		U.v4ctx = V4.ctx

		-- >>> v4_01_real_3d_ped_preview.lua (1193L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 1: REAL 3D GTA V PED PREVIEW
		-- Shown STRICTLY in:
		--   1. Visuals -> Player ESP / ESP Style & Colors  (local ped + live ESP)
		--   2. Online  -> Online / Online Players / Spectate / Outfit Players
		--                 (exact hovered player cloned in 3D + vitals + actions)
		--
		-- Two real 3D engines:
		--   Mode 1 ('clone'): Real client-local GTA V ClonePed placed directly in
		--     the camera frustum behind a TRANSPARENT Crystal Glass viewport window.
		--   Mode 2 ('rig'):   True 3D rotated & perspective-projected 19-bone GTA V
		--     anatomical skeleton/mannequin (AC-safe zero-spawn fallback / toggle).
		-- Zero filler, guaranteed clone cleanup on close/page-change/unload.
		-- =========================================================================

		local U, H, B, Panel, ESP = C.U, C.H, C.B, C.Panel, C.ESP
		local CrystalFX, CrystalThemes, GlassFX, VelvetAnim = C.CrystalFX, C.CrystalThemes, C.GlassFX, C.VelvetAnim
		local fill, outline, line, circle, text, width = C.fill, C.outline, C.line, C.circle, C.text, C.width
		local vClamp, optionalNative, notify = C.vClamp, C.optionalNative, C.notify
		local cleanLabel, shortLabel, stateName, seatFor = C.cleanLabel, C.shortLabel, C.stateName, C.seatFor
		local V4 = C.V4

		if CrystalFX.ped3dMode == nil then CrystalFX.ped3dMode = 1 end -- 1 = Real 3D GTA Ped, 2 = 3D Bone Rig
		if CrystalFX.ped3dSpin == nil then CrystalFX.ped3dSpin = true end
		if CrystalFX.ped3dPose == nil then CrystalFX.ped3dPose = 1 end -- 1=Idle, 2=Combat, 3=Crossed, 4=Salute

		local Ped3D = {
			clone = nil,
			cloneSource = nil,
			cloneMode = nil,
			cloneModel = nil,
			cloneCreatedAt = 0,
			lastValidAt = 0,
			lastMode = nil,
			yawOffset = 14,
			pitchOffset = -4,
			dragging = false,
			dragStartX = 0,
			dragStartY = 0,
			dragStartYaw = 0,
			dragStartPitch = 0,
			panelX = {val = 360, vel = 0},
			panelA = {val = 0, vel = 0},
			poseList = {'Idle', 'Combat', 'Crossed', 'Salute'},
			poseAnims = {
				{dict = nil, anim = nil},
				{dict = 'combat@aim_variations@1h@gang', anim = 'aim_variation_a'},
				{dict = 'amb@world_human_cop_idles@male@idle_b', anim = 'idle_e'},
				{dict = 'mp_player_int_uppersalute', anim = 'mp_player_int_salute'},
			},
			lastPoseApplied = 0,
			activeAnimDict = nil,
		}
		V4.Ped3D = Ped3D

		-- Complete 19-bone GTA V skeleton topology for real BoneCoords & 3D Rig fallback
		local BONE_IDS = {
			head     = 31086,
			neck     = 39317,
			spine3   = 24818,
			spine1   = 24816,
			pelvis   = 11816,
			clavL    = 64729,
			clavR    = 10706,
			uArmL    = 45509,
			uArmR    = 40269,
			fArmL    = 61163,
			fArmR    = 28252,
			handL    = 18905,
			handR    = 57005,
			thighL   = 58271,
			thighR   = 51826,
			calfL    = 63931,
			calfR    = 36867,
			footL    = 14201,
			footR    = 52301,
		}

		local SKELETON_LINKS = {
			{'head', 'neck'},
			{'neck', 'spine3'},
			{'spine3', 'spine1'},
			{'spine1', 'pelvis'},
			{'spine3', 'clavL'}, {'clavL', 'uArmL'}, {'uArmL', 'fArmL'}, {'fArmL', 'handL'},
			{'spine3', 'clavR'}, {'clavR', 'uArmR'}, {'uArmR', 'fArmR'}, {'fArmR', 'handR'},
			{'pelvis', 'thighL'}, {'thighL', 'calfL'}, {'calfL', 'footL'},
			{'pelvis', 'thighR'}, {'thighR', 'calfR'}, {'calfR', 'footR'},
		}

		local ESP_PALETTE = {
			{name = 'Azure',   r = 55,  g = 175, b = 255},
			{name = 'Gold',    r = 255, g = 220, b = 45},
			{name = 'Cyan',    r = 0,   g = 240, b = 255},
			{name = 'Emerald', r = 40,  g = 245, b = 130},
			{name = 'Crimson', r = 255, g = 55,  b = 75},
			{name = 'Purple',  r = 195, g = 85,  b = 255},
			{name = 'White',   r = 255, g = 255, b = 255},
		}

		local SEAT_LABELS = {[-1] = 'COND', [0] = 'COPI', [1] = 'TRAS-I', [2] = 'TRAS-D'}

		function Ped3D:canUseClone()
			return type(ClonePed) == 'function'
				and type(DoesEntityExist) == 'function'
				and type(SetEntityCoordsNoOffset) == 'function'
				and type(GetGameplayCamCoord) == 'function'
				and type(GetGameplayCamRot) == 'function'
				and type(GetGameplayCamFov) == 'function'
				and type(DeleteEntity) == 'function'
		end

		function Ped3D:getEspColor(now, talking)
			if talking then return {0.31, 0.84, 1.00} end
			local cfg = U.espConfig or {}
			if cfg.rainbow then
				local t = now / 1000
				return {
					(127.5 + 127.5 * math.sin(t * 1.3)) / 255,
					(127.5 + 127.5 * math.sin(t * 1.3 + 2.094)) / 255,
					(127.5 + 127.5 * math.sin(t * 1.3 + 4.188)) / 255,
				}
			end
			local c = ESP_PALETTE[cfg.colorIdx or 1] or ESP_PALETTE[1]
			return {c.r / 255, c.g / 255, c.b / 255}
		end

		function Ped3D:destroyClone()
			self.dragging = false
			if self.clone then
				local ent = self.clone
				self.clone = nil
				self.cloneSource = nil
				self.cloneModel = nil
				self.lastPoseApplied = 0
				if type(DoesEntityExist) == 'function' then
					local ok, exists = pcall(DoesEntityExist, ent)
					if ok and exists then
						if type(SetEntityAsMissionEntity) == 'function' then
							pcall(SetEntityAsMissionEntity, ent, true, true)
						end
						if type(DeletePed) == 'function' then
							pcall(DeletePed, ent)
						elseif type(DeleteEntity) == 'function' then
							pcall(DeleteEntity, ent)
						end
					end
				end
			end
			if self.activeAnimDict and type(RemoveAnimDict) == 'function' then
				pcall(RemoveAnimDict, self.activeAnimDict)
				self.activeAnimDict = nil
			end
		end

		function Ped3D:ensureClone(srcPed, modeKey, now)
			if not self:canUseClone() then return nil end
			if not srcPed or srcPed == 0 then
				self:destroyClone()
				return nil
			end
			local okE, exists = pcall(DoesEntityExist, srcPed)
			if not okE or not exists then
				self:destroyClone()
				return nil
			end
			local srcModel = 0
			if type(GetEntityModel) == 'function' then
				local okM, m = pcall(GetEntityModel, srcPed)
				if okM and type(m) == 'number' then srcModel = m end
			end

			-- Reuse existing clone when source ped & model still match
			if self.clone and self.cloneSource == srcPed and self.cloneModel == srcModel and self.cloneMode == modeKey then
				local okC, cExists = pcall(DoesEntityExist, self.clone)
				if okC and cExists then
					return self.clone
				end
			end

			self:destroyClone()

			local ok, clone = pcall(ClonePed, srcPed, 0.0, false, true)
			if not ok or not clone or clone == 0 then return nil end

			-- Strictly local, non-colliding, invincible, invisible to network
			if type(NetworkSetEntityInvisibleToNetwork) == 'function' then
				pcall(NetworkSetEntityInvisibleToNetwork, clone, true)
			end
			if type(SetEntityCollision) == 'function' then
				pcall(SetEntityCollision, clone, false, false)
			end
			if type(FreezeEntityPosition) == 'function' then
				pcall(FreezeEntityPosition, clone, true)
			end
			if type(SetEntityInvincible) == 'function' then
				pcall(SetEntityInvincible, clone, true)
			end
			if type(SetBlockingOfNonTemporaryEvents) == 'function' then
				pcall(SetBlockingOfNonTemporaryEvents, clone, true)
			end
			if type(SetPedCanRagdoll) == 'function' then
				pcall(SetPedCanRagdoll, clone, false)
			end
			if type(SetEntityCanBeDamaged) == 'function' then
				pcall(SetEntityCanBeDamaged, clone, false)
			end
			if type(SetEntityAlpha) == 'function' then
				pcall(SetEntityAlpha, clone, 255, false)
			end
			if type(SetEntityVisible) == 'function' then
				pcall(SetEntityVisible, clone, true, false)
			end
			if type(SetEntityLocallyVisible) == 'function' then
				pcall(SetEntityLocallyVisible, clone)
			end
			if type(SetEntityDynamic) == 'function' then
				pcall(SetEntityDynamic, clone, false)
			end
			if type(SetPedDiesWhenInjured) == 'function' then
				pcall(SetPedDiesWhenInjured, clone, false)
			end

			-- Mirror source ped weapon visually if possible
			if type(GetSelectedPedWeapon) == 'function' and type(GiveWeaponToPed) == 'function' and type(SetCurrentPedWeapon) == 'function' then
				local okW, wHash = pcall(GetSelectedPedWeapon, srcPed)
				if okW and type(wHash) == 'number' and wHash ~= 0 and wHash ~= -1569615261 then
					pcall(GiveWeaponToPed, clone, wHash, 1, false, true)
					pcall(SetCurrentPedWeapon, clone, wHash, true)
				end
			end

			self.clone = clone
			self.cloneSource = srcPed
			self.cloneModel = srcModel
			self.cloneMode = modeKey
			self.cloneCreatedAt = now
			self.lastPoseApplied = 0
			return clone
		end

		function Ped3D:applyPose(clone)
			local poseIdx = vClamp(CrystalFX.ped3dPose or 1, 1, #self.poseAnims)
			if self.lastPoseApplied == poseIdx then return end
			local spec = self.poseAnims[poseIdx]
			if not spec or not spec.dict then
				if type(ClearPedTasksImmediately) == 'function' then
					pcall(ClearPedTasksImmediately, clone)
				end
				if self.activeAnimDict and type(RemoveAnimDict) == 'function' then
					pcall(RemoveAnimDict, self.activeAnimDict)
					self.activeAnimDict = nil
				end
				self.lastPoseApplied = poseIdx
				return
			end
			if type(RequestAnimDict) ~= 'function' or type(HasAnimDictLoaded) ~= 'function' or type(TaskPlayAnim) ~= 'function' then
				return
			end
			pcall(RequestAnimDict, spec.dict)
			local okL, loaded = pcall(HasAnimDictLoaded, spec.dict)
			if okL and loaded then
				if self.activeAnimDict and self.activeAnimDict ~= spec.dict and type(RemoveAnimDict) == 'function' then
					pcall(RemoveAnimDict, self.activeAnimDict)
				end
				self.activeAnimDict = spec.dict
				pcall(TaskPlayAnim, clone, spec.dict, spec.anim, 8.0, -8.0, -1, 1, 0.0, false, false, false)
				self.lastPoseApplied = poseIdx
			end
		end

		-- Exact GTA V camera-frustum basis & placement into the transparent viewport rectangle
		function Ped3D:placeCloneInViewport(clone, stageScreenX, stageScreenY, stageScreenW, stageScreenH, sw, sh)
			local okC, camPos = pcall(GetGameplayCamCoord)
			local okR, camRot = pcall(GetGameplayCamRot, 2)
			local okF, fovDeg = pcall(GetGameplayCamFov)
			if not (okC and okR and okF and camPos and camRot and type(fovDeg) == 'number') then
				return false
			end

			local pitch = math.rad(tonumber(camRot.x) or 0)
			local yaw = math.rad(tonumber(camRot.z) or 0)
			local cp, sp = math.cos(pitch), math.sin(pitch)
			local cy, sy = math.cos(yaw), math.sin(yaw)

			-- GTA V ZXY Euler camera forward vector
			local fx = -sy * cp
			local fy = cy * cp
			local fz = sp

			-- Camera right vector (horizontal cross forward x worldUp(0,0,1))
			local rx = cy
			local ry = sy
			local rz = 0
			local rLen = math.sqrt(rx * rx + ry * ry)
			if rLen > 1e-5 then rx = rx / rLen; ry = ry / rLen end

			-- Camera up vector (right x forward)
			local ux = ry * fz - rz * fy
			local uy = rz * fx - rx * fz
			local uz = rx * fy - ry * fx

			-- Solve distance so a 1.92m tall ped fills ~78% of the viewport height
			local fovV = math.rad(vClamp(fovDeg, 25, 110))
			local tanHalfV = math.tan(fovV * 0.5)
			local aspect = math.max(0.5, sw / math.max(1, sh))
			local tanHalfH = tanHalfV * aspect
			local targetFracH = vClamp((stageScreenH * 0.78) / math.max(1, sh), 0.14, 0.70)
			local dist = 1.92 / (2.0 * tanHalfV * targetFracH)
			dist = vClamp(dist, 1.55, 5.20)

			-- Viewport center mapped to NDC (-1..+1)
			local centerX = stageScreenX + stageScreenW * 0.5
			local centerY = stageScreenY + stageScreenH * 0.52
			local ndcX = (centerX / math.max(1, sw)) * 2.0 - 1.0
			local ndcY = 1.0 - (centerY / math.max(1, sh)) * 2.0

			local offRight = ndcX * dist * tanHalfH
			local offUp = ndcY * dist * tanHalfV

			local wx = camPos.x + fx * dist + rx * offRight + ux * offUp
			local wy = camPos.y + fy * dist + ry * offRight + uy * offUp
			local wz = camPos.z + fz * dist + rz * offRight + uz * offUp

			-- Throttled wall/obstacle LOS check: if a wall sits between camera and clone, fall back to 3D Bone Rig
			local _, nowMs = C.frame()
			if nowMs and (not self.lastLosAt or (nowMs - self.lastLosAt >= 120)) then
				self.lastLosAt = nowMs
				self.losBlocked = false
				local probeFn = type(StartExpensiveSynchronousShapeTestLosProbe) == 'function'
					and StartExpensiveSynchronousShapeTestLosProbe
					or (type(StartShapeTestRay) == 'function' and StartShapeTestRay or nil)
				if probeFn and type(GetShapeTestResult) == 'function' then
					local okH, handle = pcall(probeFn, camPos.x, camPos.y, camPos.z, wx, wy, wz, 1, clone, 0)
					if okH and type(handle) == 'number' and handle ~= 0 then
						local okR, _, hit, endCoords = pcall(GetShapeTestResult, handle)
						if okR and (hit == true or hit == 1) and endCoords and endCoords.x then
							local hdx, hdy, hdz = endCoords.x - camPos.x, endCoords.y - camPos.y, endCoords.z - camPos.z
							local hitDist = math.sqrt(hdx * hdx + hdy * hdy + hdz * hdz)
							if hitDist < dist - 0.25 then
								self.losBlocked = true
							end
						end
					end
				end
			end
			if self.losBlocked then
				return false
			end

			-- Compensate for GTA ped center origin (~0.98m above feet -> center aligns nicely)
			pcall(SetEntityCoordsNoOffset, clone, wx, wy, wz, false, false, false)

			local heading = ((tonumber(camRot.z) or 0) + 180.0 + self.yawOffset) % 360.0
			if type(SetEntityHeading) == 'function' then
				pcall(SetEntityHeading, clone, heading)
			end
			if type(SetEntityLocallyVisible) == 'function' then
				pcall(SetEntityLocallyVisible, clone)
			end
			if type(FreezeEntityPosition) == 'function' then
				pcall(FreezeEntityPosition, clone, true)
			end
			return true
		end

		-- Build anatomical 3D GTA V ped rig coordinates for AC-safe Bone Rig mode
		function Ped3D:buildRig3D(now, poseIdx)
			local t = now * 0.0022
			local breath = math.sin(t) * 0.018
			local sway = math.sin(t * 0.5) * 0.012

			-- Local coordinates: x = left/right, y = up (feet=0, head=1.82), z = forward(+)/back(-)
			local p = {
				head   = {sway * 0.6, 1.66 + breath, 0.02},
				neck   = {sway * 0.4, 1.49 + breath, 0.00},
				spine3 = {0.00, 1.35 + breath * 0.8, 0.00},
				spine1 = {0.00, 1.12 + breath * 0.4, -0.01},
				pelvis = {0.00, 0.94, 0.00},
				clavL  = {-0.12, 1.43 + breath * 0.8, 0.00},
				clavR  = {0.12,  1.43 + breath * 0.8, 0.00},
				uArmL  = {-0.23, 1.39 + breath * 0.7, -0.01},
				uArmR  = {0.23,  1.39 + breath * 0.7, -0.01},
				fArmL  = {-0.27, 1.12 + breath * 0.4, 0.04},
				fArmR  = {0.27,  1.12 + breath * 0.4, 0.04},
				handL  = {-0.24, 0.89 + breath * 0.2, 0.09},
				handR  = {0.24,  0.89 + breath * 0.2, 0.09},
				thighL = {-0.105, 0.91, 0.00},
				thighR = {0.105,  0.91, 0.00},
				calfL  = {-0.12, 0.49, 0.02},
				calfR  = {0.12,  0.49, -0.02},
				footL  = {-0.125, 0.06, 0.05},
				footR  = {0.125,  0.06, -0.03},
			}

			if poseIdx == 2 then -- Combat aim stance
				p.clavR = {0.13, 1.44 + breath, 0.03}
				p.uArmR = {0.22, 1.41 + breath, 0.09}
				p.fArmR = {0.14, 1.42 + breath, 0.30}
				p.handR = {0.06, 1.42 + breath, 0.48}
				p.uArmL = {-0.21, 1.39 + breath, 0.08}
				p.fArmL = {-0.08, 1.39 + breath, 0.29}
				p.handL = {0.03, 1.41 + breath, 0.42}
				p.thighL = {-0.13, 0.90, 0.05}
				p.calfL  = {-0.16, 0.48, 0.14}
				p.footL  = {-0.17, 0.06, 0.16}
				p.thighR = {0.12, 0.90, -0.04}
				p.calfR  = {0.14, 0.48, -0.14}
				p.footR  = {0.15, 0.06, -0.20}
			elseif poseIdx == 3 then -- Arms crossed
				p.fArmL = {-0.19, 1.24 + breath * 0.5, 0.17}
				p.handL = {0.11, 1.27 + breath * 0.5, 0.18}
				p.fArmR = {0.19, 1.22 + breath * 0.5, 0.19}
				p.handR = {-0.12, 1.25 + breath * 0.5, 0.16}
			elseif poseIdx == 4 then -- Salute
				p.uArmR = {0.24, 1.43 + breath, 0.06}
				p.fArmR = {0.30, 1.62 + breath, 0.15}
				p.handR = {0.10, 1.69 + breath, 0.16}
			end
			return p
		end

		function Ped3D:projectRigPoint(pt, yawRad, pitchRad, cx, cy, scalePx)
			local x, y, z = pt[1], pt[2] - 0.92, pt[3]
			-- Rotate around Y (yaw)
			local cyw, syw = math.cos(yawRad), math.sin(yawRad)
			local rx = x * cyw + z * syw
			local rz = -x * syw + z * cyw
			-- Rotate around X (pitch)
			local cpt, spt = math.cos(pitchRad), math.sin(pitchRad)
			local ry = y * cpt - rz * spt
			local fz = y * spt + rz * cpt
			local camDist = 3.2
			local denom = math.max(0.4, camDist - fz)
			local persp = camDist / denom
			return cx + rx * scalePx * persp, cy - ry * scalePx * persp, fz, persp
		end

		function Ped3D:drawBoneRig3D(stageX, stageY, stageW, stageH, pal, now, drawFillBody, espCol)
			local cx = stageX + stageW * 0.5
			local cy = stageY + stageH * 0.52
			local scalePx = stageH * 0.415
			local yawRad = math.rad(self.yawOffset)
			local pitchRad = math.rad(vClamp(self.pitchOffset, -28, 28))

			-- Perspective 3D studio turntable floor ellipses
			local floorY = stageY + stageH * 0.89
			for ring = 1, 3 do
				local rw = stageW * (0.14 + ring * 0.11)
				local rh = rw * 0.16
				outline(cx - rw, floorY - rh, rw * 2, rh * 2, pal.accent, 0.24 / ring, rh, 1)
			end
			-- Radial turntable degree ticks
			for deg = 0, 330, 30 do
				local a = math.rad(deg + self.yawOffset)
				local ix = cx + math.cos(a) * stageW * 0.30
				local iy = floorY + math.sin(a) * stageW * 0.048
				local ox = cx + math.cos(a) * stageW * 0.36
				local oy = floorY + math.sin(a) * stageW * 0.058
				line(ix, iy, ox, oy, pal.soft, deg == 0 and 0.65 or 0.16, deg == 0 and 1.6 or 1)
			end

			local rig = self:buildRig3D(now, CrystalFX.ped3dPose or 1)
			local proj = {}
			local minX, maxX, minY, maxY = 1e9, -1e9, 1e9, -1e9
			for k, pt in pairs(rig) do
				local sx, sy, fz, ps = self:projectRigPoint(pt, yawRad, pitchRad, cx, cy, scalePx)
				proj[k] = {x = sx, y = sy, z = fz, s = ps}
				if sx < minX then minX = sx end
				if sx > maxX then maxX = sx end
				if sy < minY then minY = sy end
				if sy > maxY then maxY = sy end
			end

			-- Depth-sorted volumetric 3D limb capsules (torso + legs + arms + head)
			if drawFillBody then
				local segs = {}
				local function addSeg(aKey, bKey, thick, col)
					local a, b = proj[aKey], proj[bKey]
					if not (a and b) then return end
					segs[#segs + 1] = {
						ax = a.x, ay = a.y, bx = b.x, by = b.y,
						z = (a.z + b.z) * 0.5,
						w = thick * ((a.s + b.s) * 0.5),
						col = col,
					}
				end
				local shadeCol = {.16, .15, .24}
				local hiCol = {.26, .24, .38}
				addSeg('thighL', 'calfL', 14.5, shadeCol)
				addSeg('calfL',  'footL', 11.5, {.13, .12, .20})
				addSeg('thighR', 'calfR', 14.5, shadeCol)
				addSeg('calfR',  'footR', 11.5, {.13, .12, .20})
				addSeg('uArmL',  'fArmL', 10.5, hiCol)
				addSeg('fArmL',  'handL', 8.5,  {.44, .36, .34})
				addSeg('uArmR',  'fArmR', 10.5, hiCol)
				addSeg('fArmR',  'handR', 8.5,  {.44, .36, .34})
				addSeg('spine1', 'spine3', 28.0, {.19, .18, .30})
				addSeg('pelvis', 'spine1', 24.0, {.16, .15, .25})
				table.sort(segs, function(a, b) return a.z < b.z end)

				for _, s in ipairs(segs) do
					local light = vClamp(0.68 + s.z * 0.55, 0.42, 1.15)
					local c = {
						vClamp(s.col[1] * light, 0, 1),
						vClamp(s.col[2] * light, 0, 1),
						vClamp(s.col[3] * light, 0, 1),
					}
					line(s.ax, s.ay, s.bx, s.by, pal.rim, 0.14, s.w + 2.2)
					line(s.ax, s.ay, s.bx, s.by, c, 0.96, s.w)
				end

				-- Head sphere with directional rim highlight
				local hd = proj.head
				if hd then
					local hr = 11.2 * hd.s
					circle(hd.x, hd.y, hr + 1.4, pal.soft, 0.20, true)
					circle(hd.x, hd.y, hr, {.30, .27, .36}, 0.96, true)
					circle(hd.x - hr * 0.28, hd.y - hr * 0.28, hr * 0.42, pal.rim, 0.22, true)
					-- Subtle visor / eyes orientation marker so user sees 3D facing direction clearly
					local nosePt = self:projectRigPoint({rig.head[1], rig.head[2] - 0.01, rig.head[3] + 0.11}, yawRad, pitchRad, cx, cy, scalePx)
					local eyeX, eyeY = nosePt, hd.y
					local facingFront = math.cos(yawRad) > -0.15
					if facingFront then
						circle(eyeX, eyeY, 2.2 * hd.s, pal.accent, 0.92, true)
					end
				end
			end

			-- 3D box corners in rig space
			local corners3D = {
				{-0.33, 0.00, -0.22}, {0.33, 0.00, -0.22}, {0.33, 0.00, 0.22}, {-0.33, 0.00, 0.22},
				{-0.33, 1.80, -0.22}, {0.33, 1.80, -0.22}, {0.33, 1.80, 0.22}, {-0.33, 1.80, 0.22},
			}
			local corners2D = {}
			for i, c3 in ipairs(corners3D) do
				local sx, sy = self:projectRigPoint(c3, yawRad, pitchRad, cx, cy, scalePx)
				corners2D[i] = {x = sx, y = sy}
			end

			local padX = 14
			local padY = 16
			return proj, corners2D, minX - padX, minY - padY, (maxX - minX) + padX * 2, (maxY - minY) + padY * 2
		end

		-- Gather real screen-space bones & 3D box corners from a live cloned GTA V ped
		function Ped3D:sampleCloneGeometry(clone, px, py, sc)
			if type(GetPedBoneCoords) ~= 'function' or type(H.worldToScreen) ~= 'function' then
				return nil, nil, nil
			end
			local proj = {}
			local minX, maxX, minY, maxY = 1e9, -1e9, 1e9, -1e9
			local okAny = false
			for k, boneId in pairs(BONE_IDS) do
				local okB, bPos = pcall(GetPedBoneCoords, clone, boneId, 0.0, 0.0, 0.0)
				if okB and bPos and bPos.x then
					local okS, onS, sx, sy = pcall(H.worldToScreen, bPos.x, bPos.y, bPos.z)
					if okS and onS and type(sx) == 'number' and type(sy) == 'number' then
						local lx = (sx - px) / sc
						local ly = (sy - py) / sc
						proj[k] = {x = lx, y = ly, s = 1}
						if lx < minX then minX = lx end
						if lx > maxX then maxX = lx end
						if ly < minY then minY = ly end
						if ly > maxY then maxY = ly end
						okAny = true
					end
				end
			end
			if not okAny then return nil, nil, nil end

			local corners2D = nil
			if type(GetEntityModel) == 'function' and type(GetModelDimensions) == 'function' and type(GetOffsetFromEntityInWorldCoords) == 'function' then
				local okM, model = pcall(GetEntityModel, clone)
				if okM and model then
					local okD, mn, mx = pcall(GetModelDimensions, model)
					if okD and mn and mx then
						local cOffsets = {
							{mn.x, mn.y, mn.z}, {mx.x, mn.y, mn.z}, {mx.x, mx.y, mn.z}, {mn.x, mx.y, mn.z},
							{mn.x, mn.y, mx.z}, {mx.x, mn.y, mx.z}, {mx.x, mx.y, mx.z}, {mn.x, mx.y, mx.z},
						}
						corners2D = {}
						for i, o in ipairs(cOffsets) do
							local okO, wp = pcall(GetOffsetFromEntityInWorldCoords, clone, o[1], o[2], o[3])
							if okO and wp and wp.x then
								local okS, onS, sx, sy = pcall(H.worldToScreen, wp.x, wp.y, wp.z)
								if okS and onS and type(sx) == 'number' and type(sy) == 'number' then
									corners2D[i] = {x = (sx - px) / sc, y = (sy - py) / sc}
								end
							end
						end
					end
				end
			end

			local padX = math.max(10, (maxX - minX) * 0.18)
			local padY = math.max(12, (maxY - minY) * 0.08)
			return proj, corners2D, {x = minX - padX, y = minY - padY, w = (maxX - minX) + padX * 2, h = (maxY - minY) + padY * 2}
		end

		-- Draw true 1:1 live ESP overlay on top of either Real 3D Clone OR 3D Bone Rig
		function Ped3D:drawLiveEspOverlay(proj, corners2D, bx, by, bw, bh, stageBottomY, stageCenterX, info, col, now, isEnemyMode)
			local cfg = (isEnemyMode and V4.Enemies and V4.Enemies.cfg) or (U.espConfig or {})
			local pro = U.espPro or {}
			local thick = vClamp((cfg.thickness or (isEnemyMode and 18 or 13)) / 10, 1, 3.0)
			local cx = bx + bw * 0.5
			local cy = by + bh * 0.5

			-- Box fill
			if cfg.showFill then
				if isEnemyMode then
					fill(bx, by, bw, bh, col, 0.16, 0)
				else
					fill(bx, by, bw, bh, {.047, .063, .094}, 0.28, 0)
				end
			end

			-- 3D Bounding Box (if enabled in ESP Pro or Enemy boxStyle == 4)
			if ((not isEnemyMode and pro.show3DBox) or (isEnemyMode and cfg.boxStyle == 4)) and corners2D and #corners2D >= 8 then
				local edges = {
					{1,2},{2,3},{3,4},{4,1},
					{5,6},{6,7},{7,8},{8,5},
					{1,5},{2,6},{3,7},{4,8},
				}
				for _, e in ipairs(edges) do
					local a, b = corners2D[e[1]], corners2D[e[2]]
					if a and b then
						line(a.x, a.y, b.x, b.y, col, 0.88, math.max(1, thick * 0.9))
					end
				end
			end

			-- 2D Box (Curved / Corners / Full)
			if cfg.showBox and not (isEnemyMode and cfg.boxStyle == 4) then
				if cfg.boxStyle == 3 then
					outline(bx, by, bw, bh, col, 0.96, 0, thick)
				elseif cfg.boxStyle == 2 then
					local lx = bw * (cfg.cornerLen or 28) / 100
					local ly = bh * (cfg.cornerLen or 28) / 100
					for _, s in ipairs({-1, 1}) do
						local xx = cx + s * bw * 0.5
						line(xx, by, xx - s * lx, by, col, 0.96, thick)
						line(xx, by, xx, by + ly, col, 0.96, thick)
						line(xx, by + bh, xx - s * lx, by + bh, col, 0.96, thick)
						line(xx, by + bh, xx, by + bh - ly, col, 0.96, thick)
					end
				else
					local lx = bw * (cfg.cornerLen or 28) / 100
					local ly = bh * (cfg.cornerLen or 28) / 100
					local r = math.min(5, lx * 0.45, ly * 0.45)
					for _, sx in ipairs({-1, 1}) do
						for _, sy in ipairs({-1, 1}) do
							local xx, yy = cx + sx * bw * 0.5, cy + sy * bh * 0.5
							line(xx - sx * r, yy, xx - sx * lx, yy, col, 0.96, thick)
							line(xx, yy - sy * r, xx, yy - sy * ly, col, 0.96, thick)
							local ccx, ccy = xx - sx * r, yy - sy * r
							for step = 0, 3 do
								local a1 = step / 4 * math.pi * 0.5
								local a2 = (step + 1) / 4 * math.pi * 0.5
								line(ccx + sx * r * math.cos(a1), ccy + sy * r * math.sin(a1),
									ccx + sx * r * math.cos(a2), ccy + sy * r * math.sin(a2), col, 0.96, thick)
							end
						end
					end
				end
			end

			-- 3D Skeleton overlay
			local wantSkel = (isEnemyMode and cfg.showSkeleton) or (not isEnemyMode and pro.showSkeleton)
			if wantSkel and proj then
				for _, lk in ipairs(SKELETON_LINKS) do
					local a, b = proj[lk[1]], proj[lk[2]]
					if a and b then
						line(a.x, a.y, b.x, b.y, {0, 0, 0}, 0.55, thick + 1.0)
						line(a.x, a.y, b.x, b.y, col, 0.94, math.max(1, thick * 0.85))
					end
				end
			end

			-- Health & Armor vertical bars
			local hpPct = vClamp(info.hpPct or 1, 0, 1)
			local armorPct = vClamp(info.armorPct or 0.5, 0, 1)
			local barW = 3.0
			if cfg.showHp then
				fill(bx - 7, by, barW, bh, {0, 0, 0}, 0.70, 1.5)
				local fh = bh * hpPct
				fill(bx - 7, by + bh - fh, barW, fh, {1 - hpPct, hpPct, 0.24}, 1, 1.5)
			end
			if cfg.showArmor then
				fill(bx + bw + 4, by, barW, bh, {0, 0, 0}, 0.70, 1.5)
				local fa = bh * armorPct
				fill(bx + bw + 4, by + bh - fa, barW, fa, {0.22, 0.71, 1}, 1, 1.5)
			end

			-- Head dot marker
			if cfg.showHead then
				local hd = proj and proj.head
				if hd then
					circle(hd.x, hd.y, 3.2, col, 0.96, true)
					circle(hd.x, hd.y, 5.2, col, 0.28, true)
				else
					circle(cx, by + bh * 0.12, 3.0, col, 0.96, true)
				end
			end

			-- Snapline (supports Enemy snapOrigin Bottom/Center/Top)
			if cfg.showSnap then
				local oy = stageBottomY - 4
				if isEnemyMode then
					local so = cfg.snapOrigin or 1
					if so == 2 then oy = stageBottomY - 124
					elseif so == 3 then oy = stageBottomY - 242 end
				end
				line(stageCenterX, oy, cx, by + bh, col, isEnemyMode and 0.86 or 0.76, math.max(1, thick * 0.85))
			end

			-- Enemy badge above box
			if isEnemyMode and cfg.showTag then
				local tg = 'ENEMY'
				local tw = width(tg, 7.6, 'bold') + 8
				fill(cx - tw * 0.5, by - 14, tw, 11, {col[1] * 0.45, col[2] * 0.15, col[3] * 0.15}, 0.88, 3)
				text(cx - tw * 0.5 + 4, by - 12.6, tg, 7.6, col, 1, 'bold')
			end

			-- Name / ID / Distance / Seat tag (NO duplicated distance!)
			local parts = {}
			if cfg.showId and info.serverId then parts[#parts + 1] = '#' .. tostring(info.serverId) end
			if cfg.showName and info.name then parts[#parts + 1] = shortLabel(tostring(info.name), 22) end
			if cfg.showDist and info.distance then parts[#parts + 1] = string.format('[%.0fm]', info.distance) end
			if cfg.showSeat and info.seat ~= nil then
				parts[#parts + 1] = '(' .. (SEAT_LABELS[info.seat] or ('A' .. info.seat)) .. ')'
			end
			local tag = table.concat(parts, ' ')
			local fontSize = vClamp(10.2 * (cfg.textScale or 100) / 100, 7.6, 13.5)
			local tagY = by + bh + 5
			if tag ~= '' then
				local tw = width(tag, fontSize, 'menu')
				local tx = cx - tw * 0.5
				text(tx + 1, tagY + 1, tag, fontSize, {0, 0, 0}, 0.85, 'menu')
				text(tx, tagY, tag, fontSize, col, 1, 'menu')
				tagY = tagY + fontSize + 2
			end
			if pro.showWeapon and info.weaponName and info.weaponName ~= '' then
				local wt = info.weaponName:sub(1, 20)
				local ww = width(wt, fontSize * 0.84, 'menu')
				text(cx - ww * 0.5 + 1, tagY + 1, wt, fontSize * 0.84, {0, 0, 0}, 0.82, 'menu')
				text(cx - ww * 0.5, tagY, wt, fontSize * 0.84, {.92, .93, .98}, 0.92, 'menu')
			end
		end

		-- Helper to gather target player metadata cleanly from OnlineMgr or natives
		function Ped3D:resolveOnlineTarget(item, pageName)
			local online = V4.Online
			local pid = nil
			local entry = nil

			if item and item._playerId ~= nil then
				pid = item._playerId
			elseif item and item._serverId and online and online.byServerId then
				entry = online.byServerId[item._serverId]
				if entry then pid = entry.pid end
			end

			-- Match Follow.players on Spectate / Outfit Players pages
			if pid == nil and (pageName == 'Spectate' or pageName == 'Outfit Players') and C.Follow and C.Follow.players then
				for _, pl in ipairs(C.Follow.players) do
					if item and (item.label == pl.label or item.label == pl.name) then
						pid = pl.id
						break
					end
				end
			end

			if pid == nil and online and online.list and #online.list > 0 then
				if pageName == 'Online' then
					entry = online.list[1]
					pid = entry.pid
				end
			end

			if pid ~= nil and online and online.byPid then
				entry = online.byPid[pid] or entry
			end

			if entry then
				return entry
			end

			if pid ~= nil and type(GetPlayerPed) == 'function' then
				local ped = optionalNative('GetPlayerPed', 0, pid)
				local name = cleanLabel(optionalNative('GetPlayerName', '', pid))
				if name == '' then name = 'Player ' .. tostring(pid) end
				local sid = optionalNative('GetPlayerServerId', nil, pid)
				local hp = tonumber(optionalNative('GetEntityHealth', 200, ped)) or 0
				local maxHp = tonumber(optionalNative('GetEntityMaxHealth', 200, ped)) or 200
				local base = maxHp > 100 and 100 or 0
				local armor = tonumber(optionalNative('GetPedArmour', 0, ped)) or 0
				local wName = ''
				if type(GetSelectedPedWeapon) == 'function' and V4.getWeaponName then
					wName = V4.getWeaponName(optionalNative('GetSelectedPedWeapon', 0, ped))
				end
				return {
					pid = pid,
					ped = ped,
					serverId = sid,
					name = name,
					hp = hp,
					maxHp = maxHp,
					hpPct = vClamp((hp - base) / math.max(1, maxHp - base), 0, 1),
					armor = armor,
					armorPct = vClamp(armor / 100, 0, 1),
					distance = nil,
					weaponName = wName,
					seat = ped ~= 0 and seatFor(ped) or nil,
					talking = optionalNative('NetworkIsPlayerTalking', false, pid) == true,
					isStaff = name:lower():find('staff', 1, true) ~= nil,
					isFriend = false,
				}
			end
			return nil
		end

		function Ped3D:resolveLocalPreviewInfo()
			local ped = type(PlayerPedId) == 'function' and optionalNative('PlayerPedId', 0) or 0
			local hp, maxHp, armor = 200, 200, 50
			local name = 'Tu Personaje'
			local sid = 1
			local wName = 'Carbine Rifle'
			if ped and ped ~= 0 then
				hp = tonumber(optionalNative('GetEntityHealth', 200, ped)) or 200
				maxHp = tonumber(optionalNative('GetEntityMaxHealth', 200, ped)) or 200
				armor = tonumber(optionalNative('GetPedArmour', 0, ped)) or 0
				if type(PlayerId) == 'function' then
					local me = optionalNative('PlayerId', 0)
					sid = optionalNative('GetPlayerServerId', 1, me) or 1
					local n = cleanLabel(optionalNative('GetPlayerName', '', me))
					if n ~= '' then name = n end
				end
				if type(GetSelectedPedWeapon) == 'function' and V4.getWeaponName then
					local wh = optionalNative('GetSelectedPedWeapon', 0, ped)
					local wn = V4.getWeaponName(wh)
					if wn ~= '' then wName = wn end
				end
			end
			local base = maxHp > 100 and 100 or 0
			return {
				ped = ped,
				name = name,
				serverId = sid,
				distance = 18,
				hp = hp,
				maxHp = maxHp,
				hpPct = vClamp((hp - base) / math.max(1, maxHp - base), 0, 1),
				armor = armor,
				armorPct = vClamp(armor / 100, 0, 1),
				weaponName = wName,
				seat = nil,
				talking = false,
			}
		end

		-- Draw frosted Crystal Glass frame around a TRANSPARENT center stage (so real 3D ped shines through!)
		function Ped3D:drawHollowFrame(px, py, sx, sy, cW, cH, stX, stY, stW, stH, pal, rad, useTransparentCenter)
			local base = U.settings.blur and pal.glassDark or pal.glassLight
			local op = vClamp((U.settings.panelOpacity or 90) / 100, 0.35, 0.96)

			if not useTransparentCenter then
				GlassFX.drawCard(px, py, sx, sy, cW, cH, rad, {phase = 1.6, auroraIntensity = 0.85, glintSpeed = 0.72})
				fill(stX, stY, stW, stH, {.03, .026, .05}, 0.76, 8)
				outline(stX, stY, stW, stH, pal.border, 0.24, 8, 1)
				return
			end

			-- 4 solid frosted rails surrounding the clear 3D GTA viewport hole
			local topH = stY - sy
			local botY = stY + stH
			local botH = (sy + cH) - botY
			local leftW = stX - sx
			local rightX = stX + stW
			local rightW = (sx + cW) - rightX

			-- Top header bar
			fill(sx, sy, cW, topH, base, op * 0.94, rad)
			-- Bottom panel tray
			fill(sx, botY, cW, botH, base, op * 0.95, rad)
			-- Left & right vertical rails
			fill(sx, stY, leftW, stH, base, op * 0.94, 0)
			fill(rightX, stY, rightW, stH, base, op * 0.94, 0)

			-- Ultra-light subtle corner tint over transparent hole (keeps real 3D GTA ped 95% clear!)
			outline(stX, stY, stW, stH, pal.accent, 0.44, 6, 1.2)
			outline(sx, sy, cW, cH, pal.border, 0.30, rad, 1)
			line(sx + rad, sy + 1, sx + cW - rad, sy + 1, pal.rim, 0.32, 1)
			-- Corner reticle brackets on viewport
			local bl = 10
			line(stX + 2, stY + 2, stX + 2 + bl, stY + 2, pal.rim, 0.72, 1.3)
			line(stX + 2, stY + 2, stX + 2, stY + 2 + bl, pal.rim, 0.72, 1.3)
			line(stX + stW - 2, stY + 2, stX + stW - 2 - bl, stY + 2, pal.rim, 0.72, 1.3)
			line(stX + stW - 2, stY + 2, stX + stW - 2, stY + 2 + bl, pal.rim, 0.72, 1.3)
			line(stX + 2, stY + stH - 2, stX + 2 + bl, stY + stH - 2, pal.rim, 0.72, 1.3)
			line(stX + 2, stY + stH - 2, stX + 2, stY + stH - 2 - bl, pal.rim, 0.72, 1.3)
			line(stX + stW - 2, stY + stH - 2, stX + stW - 2 - bl, stY + stH - 2, pal.rim, 0.72, 1.3)
			line(stX + stW - 2, stY + stH - 2, stX + stW - 2, stY + stH - 2 - bl, pal.rim, 0.72, 1.3)
		end

		function Ped3D:handleDrag(stX, stY, stW, stH, mx, my, click, held, dt)
			local overStage = mx >= stX and mx <= stX + stW and my >= stY and my <= stY + stH
			if click and overStage then
				self.dragging = true
				self.dragStartX = mx
				self.dragStartY = my
				self.dragStartYaw = self.yawOffset
				self.dragStartPitch = self.pitchOffset
			end
			if self.dragging then
				if held then
					self.yawOffset = (self.dragStartYaw + (mx - self.dragStartX) * 0.85) % 360
					self.pitchOffset = vClamp(self.dragStartPitch - (my - self.dragStartY) * 0.35, -24, 24)
				else
					self.dragging = false
				end
			elseif CrystalFX.ped3dSpin and U.settings.motion then
				self.yawOffset = (self.yawOffset + dt * 26.0) % 360
			end
		end

		function Ped3D:drawOnlineButtons(sx, by, cW, target, pal, mx, my, click)
			local btns = {
				{'SPEC', function()
					if C.Follow and target.pid ~= nil then
						C.Follow:start(target.pid)
						U.open = false
					end
				end},
				{'TP', function()
					if V4.Online and target.pid ~= nil then
						V4.Online:teleportToPlayer(target)
					end
				end},
				{'OUTFIT', function()
					if C.Outfit and target.pid ~= nil then
						C.Outfit:beginScan(target.pid, target.name)
						U.open = false
					end
				end},
				{'TRACK', function()
					if V4.Online and target.serverId then
						if V4.Online.trackedServerId == target.serverId then
							V4.Online.trackedServerId = nil
							notify('Tracking desactivado')
						else
							V4.Online.trackedServerId = target.serverId
							notify('Rastreando: ' .. tostring(target.name))
						end
					end
				end},
				{'AMIGO', function()
					if V4.Online then
						V4.Online:toggleFriend(target.name)
					end
				end},
			}
			local gap = 4
			local bw = (cW - 20 - gap * (#btns - 1)) / #btns
			local bh = 22
			for i, b in ipairs(btns) do
				local bx = sx + 10 + (i - 1) * (bw + gap)
				local isTracked = (i == 4 and V4.Online and target.serverId and V4.Online.trackedServerId == target.serverId)
				local isFriend = (i == 5 and target.isFriend)
				local active = isTracked or isFriend
				local hov = mx >= bx and mx <= bx + bw and my >= by and my <= by + bh
				fill(bx, by, bw, bh, active and pal.accent or (hov and pal.pillBase or pal.glassLight), active and 0.36 or (hov and 0.42 or 0.24), 5)
				outline(bx, by, bw, bh, active and pal.rim or (hov and pal.soft or pal.border), active and 0.80 or (hov and 0.48 or 0.20), 5, 1)
				local tw = width(b[1], 7.4, 'bold')
				text(bx + bw * 0.5 - tw * 0.5, by + 6.4, b[1], 7.4, active and pal.rim or {.92, .93, .98}, 1, 'bold')
				if hov and click then
					pcall(b[2])
				end
			end
		end

		function Ped3D:draw(px, py, W, card2Y, card2H, item, cardAlpha, cardOffY, mode)
			local dt, now, sw, sh, mx, my, click, held = C.frame()
			if not U.open or U.renderHidden or cardAlpha <= 0.02 then
				self:destroyClone()
				return
			end

			self.lastValidAt = now
			self.lastMode = mode
			local pal = CrystalThemes.live or CrystalThemes:update()
			local rad = vClamp(CrystalFX.cornerRadius or 12, 4, 18)

			local cW = 286
			local stW = cW - 18
			local stH = (mode == 'online') and 228 or 248
			local headH = 34
			local footH = (mode == 'online') and 112 or 66
			local cH = headH + stH + footH
			local gapX = 12
			local placeLeft = (Panel.side == 2) or (px + (W + gapX + cW) * U.scale > sw - 12)
			local targetX = placeLeft and -(cW + gapX) or (W + gapX)
			local sx = VelvetAnim:stepSpring(self.panelX, targetX, 340, 28)
			local sy = card2Y + cardOffY
			local stX = sx + 9
			local stY = sy + headH

			-- Resolve target entity & info
			local info
			if mode == 'online' then
				info = self:resolveOnlineTarget(item, Panel.name)
				if not info then
					self:destroyClone()
					return
				end
			else
				info = self:resolveLocalPreviewInfo()
			end

			-- Determine engine: Real 3D GTA Ped Clone vs 3D Bone Rig
			local wantClone = (CrystalFX.ped3dMode ~= 2) and self:canUseClone()
			local clone = nil
			local placedOk = false
			if wantClone and info.ped and info.ped ~= 0 then
				clone = self:ensureClone(info.ped, mode, now)
				if clone then
					self:applyPose(clone)
					placedOk = self:placeCloneInViewport(
						clone,
						px + stX * U.scale,
						py + stY * U.scale,
						stW * U.scale,
						stH * U.scale,
						sw, sh
					)
				end
			else
				self:destroyClone()
			end

			-- Handle drag-to-rotate and auto-spin
			self:handleDrag(stX, stY, stW, stH, mx, my, click, held, dt)

			local prevOp = U.opacity
			U.opacity = cardAlpha

			-- Frame the viewport: TRANSPARENT center when real 3D GTA clone is live!
			self:drawHollowFrame(px, py, sx, sy, cW, cH, stX, stY, stW, stH, pal, rad, placedOk)

			-- Header title + engine mode switch pill
			local title = (mode == 'online') and '3D PLAYER PREVIEW' or (mode == 'enemy' and '3D ENEMY PREVIEW' or '3D GTA PED ESP')
			text(sx + 12, sy + 11, title, 9.2, pal.soft, 1, 'menu')

			local modeLbl = placedOk and '3D PED' or '3D RIG'
			local mw = 52
			local mbx = sx + cW - 10 - mw
			local mby = sy + 8
			local mHov = mx >= mbx and mx <= mbx + mw and my >= mby and my <= mby + 18
			fill(mbx, mby, mw, 18, placedOk and pal.accent or pal.pillBase, mHov and 0.44 or 0.28, 5)
			outline(mbx, mby, mw, 18, placedOk and pal.rim or pal.soft, 0.45, 5, 1)
			text(mbx + mw * 0.5 - width(modeLbl, 7.6, 'bold') * 0.5, mby + 4.4, modeLbl, 7.6, pal.rim, 1, 'bold')
			if mHov and click then
				CrystalFX.ped3dMode = (CrystalFX.ped3dMode == 2) and 1 or 2
				if CrystalFX.ped3dMode == 2 then self:destroyClone() end
			end

			-- Render stage content (Real clone is ALREADY drawn by GTA behind transparent hole!)
			local isEnemyMode = (mode == 'enemy')
			local isEspAny = (mode == 'esp' or isEnemyMode)
			local espCol = self:getEspColor(now, info.talking)
			if isEnemyMode and V4.Enemies and V4.Enemies.getColor then
				local er, eg, eb = V4.Enemies:getColor(now)
				espCol = {er, eg, eb}
			end
			local sc = U.scale
			B.PushClipRect(px + stX * sc, py + stY * sc, math.max(1, stW * sc), math.max(1, stH * sc))
			if placedOk then
				if isEspAny then
					local proj, corners2D, bounds = self:sampleCloneGeometry(clone, px, py, sc)
					if bounds then
						self:drawLiveEspOverlay(proj, corners2D, bounds.x, bounds.y, bounds.w, bounds.h, stY + stH, stX + stW * 0.5, info, espCol, now, isEnemyMode)
					else
						self:drawLiveEspOverlay(nil, nil, stX + stW * 0.30, stY + 28, stW * 0.40, stH - 58, stY + stH, stX + stW * 0.5, info, espCol, now, isEnemyMode)
					end
				end
			else
				-- True 3D Bone Rig fallback (works cleanly outside GTA, behind walls, or with AC-Safe toggle)
				local proj, corners2D, bx, by, bw, bh = self:drawBoneRig3D(stX, stY, stW, stH, pal, now, true, espCol)
				if isEspAny then
					self:drawLiveEspOverlay(proj, corners2D, bx, by, bw, bh, stY + stH, stX + stW * 0.5, info, espCol, now, isEnemyMode)
				end
			end
			B.PopClipRect()

			-- Tiny drag/rotate hint on bottom-left inside viewport
			local hint = self.dragging and 'ROTANDO...' or 'Arrastra 360°'
			text(stX + 6, stY + stH - 13, hint, 7.2, pal.dim, 0.72, 'menu')

			-- Footer controls / Online player vitals
			local footY = stY + stH + 6
			if isEspAny then
				-- Pose pills + Spin toggle
				local poses = self.poseList
				local pGap = 4
				local pw = (cW - 20 - pGap * 4) / 5
				for i, nm in ipairs(poses) do
					local bx = sx + 10 + (i - 1) * (pw + pGap)
					local cur = (CrystalFX.ped3dPose == i)
					local hov = mx >= bx and mx <= bx + pw and my >= footY + 2 and my <= footY + 22
					fill(bx, footY + 2, pw, 20, cur and pal.accent or pal.glassDark, cur and 0.32 or (hov and 0.78 or 0.52), 5)
					outline(bx, footY + 2, pw, 20, cur and pal.rim or pal.border, cur and 0.65 or 0.18, 5, 1)
					text(bx + pw * 0.5 - width(nm, 7.2, 'bold') * 0.5, footY + 7.2, nm, 7.2, cur and pal.rim or pal.dim, 1, 'bold')
					if hov and click then CrystalFX.ped3dPose = i end
				end
				-- Auto-spin button
				local sbx = sx + 10 + 4 * (pw + pGap)
				local sHov = mx >= sbx and mx <= sbx + pw and my >= footY + 2 and my <= footY + 22
				fill(sbx, footY + 2, pw, 20, CrystalFX.ped3dSpin and pal.accent or pal.glassDark, CrystalFX.ped3dSpin and 0.28 or 0.52, 5)
				outline(sbx, footY + 2, pw, 20, CrystalFX.ped3dSpin and pal.soft or pal.border, 0.35, 5, 1)
				local spTxt = CrystalFX.ped3dSpin and 'SPIN' or 'LOCK'
				text(sbx + pw * 0.5 - width(spTxt, 7.2, 'bold') * 0.5, footY + 7.2, spTxt, 7.2, pal.rim, 1, 'bold')
				if sHov and click then CrystalFX.ped3dSpin = not CrystalFX.ped3dSpin end

				-- Compact live ESP summary
				if isEnemyMode and V4.Enemies then
					local ec = V4.Enemies.cfg
					local stName = ({'Curved', 'Corners', 'Full', '3D Box'})[ec.boxStyle or 3] or 'Full'
					local infoLine = string.format('Enemy: %s  •  Dist: %dm  •  List: %d', stName, ec.maxDist or 350, #V4.Enemies.list)
					text(sx + cW * 0.5 - width(infoLine, 8.2, 'menu') * 0.5, footY + 34, infoLine, 8.2, espCol, 0.94, 'menu')
				else
					local cfg = U.espConfig or {}
					local stName = ({'Curved', 'Corners', 'Full'})[cfg.boxStyle or 1] or 'Curved'
					local infoLine = string.format('Box: %s  •  Dist: %dm  •  Scale: %d%%', stName, cfg.maxDist or 250, cfg.boxScale or 100)
					text(sx + cW * 0.5 - width(infoLine, 8.2, 'menu') * 0.5, footY + 34, infoLine, 8.2, pal.soft, 0.90, 'menu')
				end
			else
				-- Online player live info card (clean single-source values, ZERO duplicate meters!)
				local nameLine = shortLabel(tostring(info.name or 'Player'), 20)
				text(sx + 12, footY + 2, nameLine, 11.2, {.98, .97, 1}, 1, 'menu')
				local idDist = ''
				if info.serverId then idDist = '#' .. tostring(info.serverId) end
				if info.distance then idDist = idDist .. (idDist ~= '' and '  •  ' or '') .. string.format('%.0fm', info.distance) end
				text(sx + cW - 12 - width(idDist, 8.8, 'bold'), footY + 4, idDist, 8.8, pal.soft, 1, 'bold')

				-- Badges (Staff / Friend / Voice)
				local bxBadge = sx + 12
				if info.isStaff then
					fill(bxBadge, footY + 20, 38, 12, {1, .26, .42}, 0.28, 3)
					text(bxBadge + 5, footY + 21.4, 'STAFF', 6.8, {1, .68, .76}, 1, 'bold')
					bxBadge = bxBadge + 42
				end
				if info.isFriend then
					fill(bxBadge, footY + 20, 42, 12, {.22, .92, .52}, 0.26, 3)
					text(bxBadge + 5, footY + 21.4, 'FRIEND', 6.8, {.66, 1, .80}, 1, 'bold')
					bxBadge = bxBadge + 46
				end
				if info.talking then
					fill(bxBadge, footY + 20, 38, 12, {.28, .86, 1}, 0.28, 3)
					text(bxBadge + 5, footY + 21.4, 'VOICE', 6.8, {.72, .96, 1}, 1, 'bold')
					bxBadge = bxBadge + 42
				end
				local wInfo = (info.weaponName and info.weaponName ~= '') and info.weaponName or 'Unarmed'
				if info.vehName and info.vehName ~= '' then
					wInfo = info.vehName .. (info.seat ~= nil and (' (' .. (SEAT_LABELS[info.seat] or ('A' .. info.seat)) .. ')') or '')
				end
				text(sx + cW - 12 - width(shortLabel(wInfo, 22), 7.8, 'menu'), footY + 21.4, shortLabel(wInfo, 22), 7.8, pal.dim, 0.94, 'menu')

				-- HP & Armor bars
				local barW = (cW - 30) * 0.5
				local barY = footY + 40
				local hpP = vClamp(info.hpPct or 0, 0, 1)
				local arP = vClamp(info.armorPct or 0, 0, 1)
				fill(sx + 12, barY, barW, 5, {0, 0, 0}, 0.55, 2.5)
				fill(sx + 12, barY, barW * hpP, 5, {1 - hpP, hpP, 0.26}, 1, 2.5)
				text(sx + 12, barY + 7, string.format('HP %d%%', math.floor(hpP * 100 + 0.5)), 7.6, {.88, .92, .96}, 0.92, 'bold')

				local ax = sx + 12 + barW + 6
				fill(ax, barY, barW, 5, {0, 0, 0}, 0.55, 2.5)
				fill(ax, barY, barW * arP, 5, {0.22, 0.72, 1}, 1, 2.5)
				text(ax, barY + 7, string.format('ARMOR %d%%', math.floor(arP * 100 + 0.5)), 7.6, {.82, .92, 1}, 0.92, 'bold')

				-- Action buttons row
				self:drawOnlineButtons(sx, footY + 72, cW, info, pal, mx, my, click)
			end

			U.opacity = prevOp
		end

		-- Auto-cleanup tick called every frame when panel isn't actively displaying Ped3D
		function Ped3D:tickCleanup(now)
			if self.clone and (not U.open or U.inputSuppressed or (now - self.lastValidAt > 120)) then
				self:destroyClone()
			end
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_02_esp_pro_engine.lua (531L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 2: PRO ESP ENGINE
		--   - Complete GTA V weapon hash -> clean name dictionary (shared globally)
		--   - Player ESP Pro: 15-bone 3D Skeleton, 8-corner 3D Bounding Box,
		--     Weapon Name, Visible/Occluded Color, Friend Emerald Highlight,
		--     Tracked Player Golden Beacon, Offscreen FOV Arrows
		--   - Vehicle ESP: throttled CVehicle pool scanner, model/plate/HP/lock/seat
		--   - World / NPC ESP: throttled CPed scanner (non-players, range capped)
		-- =========================================================================

		local U, H, B, ESP, Panel = C.U, C.H, C.B, C.ESP, C.Panel
		local optionalNative, vClamp, position, shortLabel = C.optionalNative, C.vClamp, C.position, C.shortLabel
		local V4 = C.V4

		-- Comprehensive GTA V Weapon Hash -> Display Name dictionary (100+ weapons)
		local WEAPON_MAP = {
			-- Unarmed & Melee
			[-1569615261] = 'Unarmed',       [-1716189206] = 'Knife',         [1737195953]  = 'Nightstick',
			[1317494643]  = 'Hammer',        [-1786099057] = 'Bat',           [-2067956739] = 'Crowbar',
			[1141786504]  = 'Golf Club',     [-102323637]  = 'Bottle',        [-1834847097] = 'Dagger',
			[-102973651]  = 'Hatchet',       [-656458692]  = 'Knuckles',      [-581044007]  = 'Machete',
			[-1951375401] = 'Flashlight',    [-538741184]  = 'Switchblade',   [-853065399]  = 'Battle Axe',
			[-1810795771] = 'Pool Cue',      [419712736]   = 'Wrench',        [940833800]   = 'Stone Hatchet',
			-- Pistols
			[453432689]   = 'Pistol',        [-1075685676] = 'Pistol Mk II',  [1593441988]  = 'Combat Pistol',
			[584646201]   = 'AP Pistol',     [911657153]   = 'Stun Gun',      [-1716589765] = 'Pistol .50',
			[-1076751822] = 'SNS Pistol',    [-2009644972] = 'SNS Mk II',     [-771403250]  = 'Heavy Pistol',
			[137902532]   = 'Vintage Pistol',[1198879012]  = 'Flare Gun',     [-598887786]  = 'Marksman Pistol',
			[-1045183535] = 'Revolver',      [-879347409]  = 'Revolver Mk II',[-1746263880] = 'Double-Action',
			[-1355376991] = 'Up-n-Atomizer', [727643628]   = 'Ceramic Pistol',[1470379660]  = 'Perico Pistol',
			[-1853920116] = 'Navy Revolver', [465894841]   = 'WM 29 Pistol',
			-- SMGs
			[324215364]   = 'Micro SMG',     [736523883]   = 'SMG',           [2024373456]  = 'SMG Mk II',
			[-270015777]  = 'Assault SMG',   [171789620]   = 'Combat PDW',    [-619010992]  = 'Machine Pistol',
			[-1121678507] = 'Mini SMG',      [1198256469]  = 'Unholy Hellbringer',
			-- Shotguns
			[487013001]   = 'Pump Shotgun',  [1432025498]  = 'Pump Mk II',    [2017895192]  = 'Sawed-Off',
			[-494615257]  = 'Assault Shotgun',[-1654528753]= 'Bullpup Shotgun',[984333226]  = 'Heavy Shotgun',
			[-275439685]  = 'DB Shotgun',    [317205821]   = 'Sweeper',       [94989220]    = 'Combat Shotgun',
			-- Assault Rifles
			[-1074790547] = 'Assault Rifle', [961495388]   = 'AK Mk II',      [-2084633992] = 'Carbine Rifle',
			[-86904375]   = 'Carbine Mk II', [-1357824103] = 'Advanced Rifle',[-1063057011] = 'Special Carbine',
			[-1768145561] = 'Spec. Carb Mk II',[2132975508]= 'Bullpup Rifle', [-2066285827] = 'Bullpup Mk II',
			[1649403952]  = 'Compact Rifle', [-1658906650] = 'Military Rifle',[-947031628]  = 'Heavy Rifle',
			[-774507221]  = 'Tactical Rifle',
			-- MGs
			[-1660422300] = 'MG',            [2144741730]  = 'Combat MG',     [-608341376]  = 'Combat MG Mk II',
			[1627465347]  = 'Gusenberg',
			-- Snipers
			[100416529]   = 'Sniper Rifle',  [205991906]   = 'Heavy Sniper',  [177293209]   = 'Heavy Sniper Mk II',
			[-952879014]  = 'Marksman Rifle',[1785463520]  = 'Marksman Mk II',[1853742572]  = 'Precision Rifle',
			-- Heavy
			[-1312131151] = 'RPG',           [-1568386805] = 'Grenade Launcher',[1119849093]= 'Minigun',
			[2138347493]  = 'Firework',      [1834241177]  = 'Railgun',       [1672152130]  = 'Homing Launcher',
			[125959754]   = 'Compact GL',    [-1238556825] = 'Widowmaker',    [-1090665087] = 'EMP Launcher',
			-- Throwables & Utility
			[-1813897027] = 'Grenade',       [-1600701090] = 'BZ Gas',        [615608432]   = 'Molotov',
			[741814745]   = 'Sticky Bomb',   [-1420407917] = 'Prox Mine',     [126349499]   = 'Snowball',
			[-1169823560] = 'Pipe Bomb',     [600439132]   = 'Ball',          [1233104067]  = 'Flare',
			[-37975472]   = 'Smoke Grenade', [883325847]   = 'Jerry Can',     [101631238]   = 'Extinguisher',
			[-72657034]   = 'Parachute',
		}

		local function normalizeHash(h)
			if type(h) ~= 'number' then return 0 end
			if h > 2147483647 then h = h - 4294967296 end
			return h
		end

		function V4.getWeaponName(hash)
			local nh = normalizeHash(hash)
			if nh == 0 then return 'Unarmed' end
			local nm = WEAPON_MAP[nh]
			if nm then return nm end
			if type(GetHashKey) == 'function' and nh == -1569615261 then return 'Unarmed' end
			return ''
		end
		V4.WeaponNames = WEAPON_MAP

		-- Persistent ESP Pro state (user toggles)
		U.espPro = U.espPro or {
			showSkeleton = false,
			show3DBox = false,
			showWeapon = true,
			showVisibleColor = false,
			friendHighlight = true,
			trackedHighlight = true,
			offscreenArrows = false,
			arrowRadius = 155,
			arrowSize = 8,
		}

		local EspPro = {
			visCache = {},
			nextVisScan = 0,
			skelBones = {
				{31086, 39317}, {39317, 24818}, {24818, 24816}, {24816, 11816},
				{24818, 45509}, {45509, 61163}, {61163, 18905},
				{24818, 40269}, {40269, 28252}, {28252, 57005},
				{11816, 58271}, {58271, 63931}, {63931, 14201},
				{11816, 51826}, {51826, 36867}, {36867, 52301},
			},
		}
		V4.EspPro = EspPro

		function EspPro:isFriendName(name)
			if not name or not Panel or not Panel.friends then return false end
			local low = tostring(name):lower()
			for _, fr in ipairs(Panel.friends) do
				local fl = tostring(fr):lower()
				if fl ~= '' and low:find(fl, 1, true) then
					return true
				end
			end
			return false
		end

		function EspPro:checkVisible(myPed, targetPed, pid, now)
			local cached = self.visCache[pid]
			if cached and now < cached.exp then return cached.vis end
			local vis = true
			if type(HasEntityClearLosToEntity) == 'function' then
				local ok, r = pcall(HasEntityClearLosToEntity, myPed, targetPed, 17)
				if ok then vis = r == true end
			end
			self.visCache[pid] = {vis = vis, exp = now + 220}
			return vis
		end

		function EspPro:draw3DBox(entity, r, g, b, a, thick)
			if type(GetEntityModel) ~= 'function' or type(GetModelDimensions) ~= 'function' or type(GetOffsetFromEntityInWorldCoords) ~= 'function' then
				return
			end
			local okM, model = pcall(GetEntityModel, entity)
			if not okM or not model then return end
			local okD, mn, mx = pcall(GetModelDimensions, model)
			if not okD or not mn or not mx then return end
			local offsets = {
				{mn.x, mn.y, mn.z}, {mx.x, mn.y, mn.z}, {mx.x, mx.y, mn.z}, {mn.x, mx.y, mn.z},
				{mn.x, mn.y, mx.z}, {mx.x, mn.y, mx.z}, {mx.x, mx.y, mx.z}, {mn.x, mx.y, mx.z},
			}
			local pts = {}
			for i, o in ipairs(offsets) do
				local okO, wp = pcall(GetOffsetFromEntityInWorldCoords, entity, o[1], o[2], o[3])
				if not okO or not wp then return end
				local okP, sx, sy = ESP:project(wp.x, wp.y, wp.z)
				if not okP then return end
				pts[i] = {sx, sy}
			end
			local edges = {
				{1,2},{2,3},{3,4},{4,1},
				{5,6},{6,7},{7,8},{8,5},
				{1,5},{2,6},{3,7},{4,8},
			}
			for _, e in ipairs(edges) do
				local p1, p2 = pts[e[1]], pts[e[2]]
				B.DrawLine(p1[1], p1[2], p2[1], p2[2], r, g, b, a, thick)
			end
		end

		function EspPro:drawSkeleton(ped, r, g, b, a, thick)
			if type(GetPedBoneCoords) ~= 'function' then return end
			local cache = {}
			local function getBonePt(id)
				local c = cache[id]
				if c ~= nil then return c ~= false and c or nil end
				local okB, bp = pcall(GetPedBoneCoords, ped, id, 0.0, 0.0, 0.0)
				if okB and bp and bp.x then
					local okP, sx, sy = ESP:project(bp.x, bp.y, bp.z)
					if okP then
						cache[id] = {sx, sy}
						return cache[id]
					end
				end
				cache[id] = false
				return nil
			end
			for _, pair in ipairs(self.skelBones) do
				local p1 = getBonePt(pair[1])
				local p2 = getBonePt(pair[2])
				if p1 and p2 then
					B.DrawLine(p1[1], p1[2], p2[1], p2[2], 0, 0, 0, 0.50 * a, thick + 1.0)
					B.DrawLine(p1[1], p1[2], p2[1], p2[2], r, g, b, a, thick)
				end
			end
		end

		function EspPro:drawOffscreenArrow(dx, dy, r, g, b, a, dist, sw, sh, radius, size)
			local len = math.sqrt(dx * dx + dy * dy)
			if len < 1e-4 then return end
			local nx, ny = dx / len, dy / len
			local cx, cy = sw * 0.5 + nx * radius, sh * 0.5 + ny * radius
			local px, py = -ny, nx
			local tipX, tipY = cx + nx * size, cy + ny * size
			local lX, lY = cx - nx * size * 0.7 + px * size * 0.65, cy - ny * size * 0.7 + py * size * 0.65
			local rX, rY = cx - nx * size * 0.7 - px * size * 0.65, cy - ny * size * 0.7 - py * size * 0.65
			B.DrawLine(tipX, tipY, lX, lY, r, g, b, a, 1.8)
			B.DrawLine(tipX, tipY, rX, rY, r, g, b, a, 1.8)
			B.DrawLine(lX, lY, rX, rY, r, g, b, a * 0.75, 1.4)
			if dist then
				local ds = string.format('%.0fm', dist)
				local tw = B.textWidth(ds, 8.8, 'bold')
				B.DrawText(cx - tw * 0.5, cy + size + 2, ds, 8.8, r, g, b, a, 'bold')
			end
		end

		function EspPro:drawPlayerExtras(espObj)
			local _, now, sw, sh = C.frame()
			local pro = U.espPro
			if not pro then return end
			if not (pro.showSkeleton or pro.show3DBox or pro.showWeapon or pro.showVisibleColor or pro.friendHighlight or pro.trackedHighlight or pro.offscreenArrows) then
				return
			end
			if not U.espConfig or not U.espConfig.enabled then return end
			local targets = espObj and espObj.targets
			if not targets or #targets == 0 then return end

			local myPed = type(PlayerPedId) == 'function' and optionalNative('PlayerPedId', 0) or 0
			local trackedSid = V4.Online and V4.Online.trackedServerId or nil
			local camOrigin = nil
			local camFwdX, camFwdY, camRightX, camRightY = 0, 1, 1, 0
			if pro.offscreenArrows and type(GetGameplayCamCoord) == 'function' and type(GetGameplayCamRot) == 'function' then
				local okC, cc = pcall(GetGameplayCamCoord)
				local okR, cr = pcall(GetGameplayCamRot, 2)
				if okC and okR and cc and cr then
					camOrigin = cc
					local yaw = math.rad(tonumber(cr.z) or 0)
					camFwdX, camFwdY = -math.sin(yaw), math.cos(yaw)
					camRightX, camRightY = math.cos(yaw), math.sin(yaw)
				end
			end

			for _, tg in ipairs(targets) do
				local ent = tg.ped
				if ent and ent ~= 0 and optionalNative('DoesEntityExist', false, ent) then
					local sid = optionalNative('GetPlayerServerId', nil, tg.pid)
					local pName = cleanLabel and optionalNative('GetPlayerName', '', tg.pid) or ''
					local isTracked = pro.trackedHighlight and trackedSid and sid == trackedSid
					local isFriend = pro.friendHighlight and self:isFriendName(pName ~= '' and pName or tg.label)
					local isVis = true
					if pro.showVisibleColor and myPed and myPed ~= 0 then
						isVis = self:checkVisible(myPed, ent, tg.pid, now)
					end

					local r, g, b = 0.85, 0.88, 1.0
					if isTracked then r, g, b = 1.0, 0.84, 0.22
					elseif isFriend then r, g, b = 0.22, 0.94, 0.56
					elseif pro.showVisibleColor then
						if isVis then r, g, b = 0.24, 0.95, 0.54 else r, g, b = 0.98, 0.30, 0.42 end
					elseif tg.talking then r, g, b = 0.31, 0.84, 1.0 end

					local fade = math.max(0.25, 1 - (tg.distance or 0) / math.max(1, U.espConfig.maxDist or 250))
					local thick = math.max(1, ((U.espConfig.thickness or 13) / 10) * (0.65 + 0.35 * fade))
					local pos = position(ent)

					if pos then
						local onScreen, sx, sy = espObj:project(pos.x, pos.y, pos.z)
						if onScreen then
							if pro.showSkeleton and (tg.distance or 0) <= 180 then
								self:drawSkeleton(ent, r, g, b, fade, thick)
							end
							if pro.show3DBox and (tg.distance or 0) <= 140 then
								self:draw3DBox(ent, r, g, b, fade * 0.92, thick)
							end
							if isTracked then
								local pulse = 0.5 + 0.5 * math.sin(now * 0.008)
								B.DrawCircle(sx, sy - 38, 8 + pulse * 4, false, 1.0, 0.84, 0.22, 0.85, 1.6, 20)
								B.DrawLine(sw * 0.5, 16, sx, sy, 1.0, 0.84, 0.22, 0.45, 1.2)
							end
							if pro.showWeapon and type(GetSelectedPedWeapon) == 'function' then
								local wh = optionalNative('GetSelectedPedWeapon', 0, ent)
								local wn = V4.getWeaponName(wh)
								if wn ~= '' and wn ~= 'Unarmed' then
									local okB, _, by = espObj:project(pos.x, pos.y, pos.z - 0.98)
									local wy = (okB and by or (sy + 26)) + 16
									local tw = B.textWidth(wn, 9.6, 'menu')
									B.DrawText(sx - tw * 0.5 + 1, wy + 1, wn, 9.6, 0, 0, 0, 0.82 * fade, 'menu')
									B.DrawText(sx - tw * 0.5, wy, wn, 9.6, r, g, b, 0.95 * fade, 'menu')
								end
							end
						elseif pro.offscreenArrows and camOrigin then
							local wx, wy = pos.x - camOrigin.x, pos.y - camOrigin.y
							local screenX = wx * camRightX + wy * camRightY
							local screenZ = wx * camFwdX + wy * camFwdY
							local dx = screenX
							local dy = -screenZ
							self:drawOffscreenArrow(dx, dy, r, g, b, math.max(0.5, fade), tg.distance, sw, sh, pro.arrowRadius or 155, pro.arrowSize or 8)
						end
					end
				end
			end
		end

		-- =========================================================================
		-- VEHICLE ESP (Throttled CVehicle Pool Scanner)
		-- =========================================================================
		local VehESP = {
			list = {},
			nextScan = 0,
			cfg = {
				enabled = false,
				maxDist = 180,
				filter = 1, -- 1=All, 2=Occupied Only, 3=Empty Only
				showBox = true,
				show3DBox = false,
				showName = true,
				showPlate = true,
				showDist = true,
				showHp = true,
				showLock = true,
				showOccupants = true,
				showSnap = false,
				colorIdx = 1,
			},
		}
		V4.VehESP = VehESP

		function VehESP:scan(now)
			if not self.cfg.enabled then self.list = {}; return end
			if now < self.nextScan then return end
			self.nextScan = now + 260
			if type(GetGamePool) ~= 'function' or type(PlayerPedId) ~= 'function' then
				self.list = {}
				return
			end
			local myPed = optionalNative('PlayerPedId', 0)
			local origin = position(myPed)
			if not origin then self.list = {}; return end
			local myVeh = optionalNative('GetVehiclePedIsIn', 0, myPed, false)
			local ok, pool = pcall(GetGamePool, 'CVehicle')
			if not ok or type(pool) ~= 'table' then self.list = {}; return end

			local maxD2 = (self.cfg.maxDist or 180) ^ 2
			local out = {}
			for _, veh in ipairs(pool) do
				if veh ~= 0 and veh ~= myVeh and optionalNative('DoesEntityExist', false, veh) then
					local vp = position(veh)
					if vp then
						local dx, dy, dz = vp.x - origin.x, vp.y - origin.y, vp.z - origin.z
						local d2 = dx * dx + dy * dy + dz * dz
						if d2 <= maxD2 then
							local occ = 0
							if type(GetVehicleMaxNumberOfPassengers) == 'function' and type(IsVehicleSeatFree) == 'function' then
								local maxP = vClamp(optionalNative('GetVehicleMaxNumberOfPassengers', 0, veh), 0, 12)
								for s = -1, maxP - 1 do
									if not optionalNative('IsVehicleSeatFree', true, veh, s) then occ = occ + 1 end
								end
							end
							local flt = self.cfg.filter or 1
							if flt == 1 or (flt == 2 and occ > 0) or (flt == 3 and occ == 0) then
								local model = optionalNative('GetEntityModel', 0, veh)
								local rawName = type(GetDisplayNameFromVehicleModel) == 'function'
									and optionalNative('GetDisplayNameFromVehicleModel', 'VEH', model) or 'VEH'
								local plate = type(GetVehicleNumberPlateText) == 'function'
									and tostring(optionalNative('GetVehicleNumberPlateText', '', veh)):gsub('^%s+', ''):gsub('%s+$', '') or ''
								local engHp = tonumber(optionalNative('GetVehicleEngineHealth', 1000, veh)) or 1000
								local lock = optionalNative('GetVehicleDoorLockStatus', 1, veh)
								out[#out + 1] = {
									veh = veh,
									name = shortLabel(tostring(rawName), 18),
									plate = plate,
									dist = math.sqrt(d2),
									hpPct = vClamp(engHp / 1000, 0, 1),
									locked = (lock == 2 or lock == 3 or lock == 4),
									occ = occ,
								}
								if #out >= 28 then break end
							end
						end
					end
				end
			end
			table.sort(out, function(a, b) return a.dist < b.dist end)
			self.list = out
		end

		function VehESP:draw()
			local _, now, sw, sh = C.frame()
			if not self.cfg.enabled then return end
			self:scan(now)
			local palEntry = ESP_PALETTE[self.cfg.colorIdx or 1] or ESP_PALETTE[1]
			local r, g, b = palEntry.r / 255, palEntry.g / 255, palEntry.b / 255

			for _, item in ipairs(self.list) do
				if optionalNative('DoesEntityExist', false, item.veh) then
					local pos = position(item.veh)
					if pos then
						local okS, sx, sy = ESP:project(pos.x, pos.y, pos.z + 0.5)
						if okS then
							local fade = math.max(0.30, 1 - item.dist / math.max(1, self.cfg.maxDist or 180))
							if self.cfg.show3DBox then
								EspPro:draw3DBox(item.veh, r, g, b, fade * 0.85, 1.2)
							elseif self.cfg.showBox then
								local bw = vClamp(620 / math.max(6, item.dist), 26, 120)
								local bh = bw * 0.55
								B.DrawRect(sx - bw * 0.5, sy - bh * 0.5, bw, bh, r, g, b, fade * 0.85, 1.2, 2)
							end
							if self.cfg.showSnap then
								B.DrawLine(sw * 0.5, sh - 6, sx, sy, r, g, b, fade * 0.45, 1.0)
							end
							local parts = {}
							if self.cfg.showName then parts[#parts + 1] = item.name end
							if self.cfg.showPlate and item.plate ~= '' then parts[#parts + 1] = '[' .. item.plate .. ']' end
							if self.cfg.showDist then parts[#parts + 1] = string.format('%.0fm', item.dist) end
							if self.cfg.showOccupants and item.occ > 0 then parts[#parts + 1] = '(' .. item.occ .. ')' end
							if self.cfg.showLock then parts[#parts + 1] = item.locked and 'LOCK' or 'OPEN' end
							local lbl = table.concat(parts, ' ')
							if lbl ~= '' then
								local tw = B.textWidth(lbl, 9.4, 'menu')
								B.DrawText(sx - tw * 0.5 + 1, sy + 1, lbl, 9.4, 0, 0, 0, 0.80 * fade, 'menu')
								B.DrawText(sx - tw * 0.5, sy, lbl, 9.4, r, g, b, 0.96 * fade, 'menu')
							end
							if self.cfg.showHp then
								local barW = 46
								B.DrawRectFilled(sx - barW * 0.5, sy + 13, barW, 2.8, 0, 0, 0, 0.65 * fade, 1)
								B.DrawRectFilled(sx - barW * 0.5, sy + 13, barW * item.hpPct, 2.8, 1 - item.hpPct, item.hpPct, 0.25, 0.95 * fade, 1)
							end
						end
					end
				end
			end
		end

		-- =========================================================================
		-- WORLD / NPC PED ESP (Excludes Active Players, Range Capped)
		-- =========================================================================
		local WorldESP = {
			npcs = {},
			nextScan = 0,
			cfg = {
				enabled = false,
				maxDist = 110,
				maxCount = 20,
				showBox = true,
				showHp = true,
				showDist = true,
				showWeapon = false,
				ignoreDead = true,
			},
		}
		V4.WorldESP = WorldESP

		function WorldESP:scan(now)
			if not self.cfg.enabled then self.npcs = {}; return end
			if now < self.nextScan then return end
			self.nextScan = now + 350
			if type(GetGamePool) ~= 'function' or type(PlayerPedId) ~= 'function' then
				self.npcs = {}
				return
			end
			local myPed = optionalNative('PlayerPedId', 0)
			local origin = position(myPed)
			if not origin then self.npcs = {}; return end
			local ok, pool = pcall(GetGamePool, 'CPed')
			if not ok or type(pool) ~= 'table' then self.npcs = {}; return end

			local maxD2 = (self.cfg.maxDist or 110) ^ 2
			local cap = vClamp(self.cfg.maxCount or 20, 5, 35)
			local out = {}
			for _, ped in ipairs(pool) do
				if ped ~= 0 and ped ~= myPed and optionalNative('DoesEntityExist', false, ped) then
					local isPl = type(IsPedAPlayer) == 'function' and optionalNative('IsPedAPlayer', false, ped)
					if not isPl then
						local dead = self.cfg.ignoreDead and optionalNative('IsPedDeadOrDying', false, ped, true)
						if not dead then
							local pp = position(ped)
							if pp then
								local dx, dy, dz = pp.x - origin.x, pp.y - origin.y, pp.z - origin.z
								local d2 = dx * dx + dy * dy + dz * dz
								if d2 <= maxD2 then
									local hp = tonumber(optionalNative('GetEntityHealth', 200, ped)) or 0
									local maxHp = tonumber(optionalNative('GetEntityMaxHealth', 200, ped)) or 200
									local base = maxHp > 100 and 100 or 0
									local wn = ''
									if self.cfg.showWeapon and type(GetSelectedPedWeapon) == 'function' then
										wn = V4.getWeaponName(optionalNative('GetSelectedPedWeapon', 0, ped))
									end
									out[#out + 1] = {
										ped = ped,
										dist = math.sqrt(d2),
										hpPct = vClamp((hp - base) / math.max(1, maxHp - base), 0, 1),
										weapon = wn,
									}
									if #out >= cap then break end
								end
							end
						end
					end
				end
			end
			table.sort(out, function(a, b) return a.dist < b.dist end)
			self.npcs = out
		end

		function WorldESP:draw()
			local _, now = C.frame()
			if not self.cfg.enabled then return end
			self:scan(now)
			for _, n in ipairs(self.npcs) do
				if optionalNative('DoesEntityExist', false, n.ped) then
					local pos = position(n.ped)
					if pos then
						local okC, sx, sy = ESP:project(pos.x, pos.y, pos.z)
						if okC then
							local okT, _, top = ESP:project(pos.x, pos.y, pos.z + 0.92)
							local okB, _, bot = ESP:project(pos.x, pos.y, pos.z - 0.92)
							local h = (okT and okB) and vClamp(math.abs(bot - top), 16, 120) or 38
							local w = h * 0.44
							local fade = math.max(0.28, 1 - n.dist / math.max(1, self.cfg.maxDist or 110))
							if self.cfg.showBox then
								B.DrawRect(sx - w * 0.5, sy - h * 0.5, w, h, 0.96, 0.72, 0.30, fade * 0.85, 1.1, 0)
							end
							if self.cfg.showHp then
								B.DrawRectFilled(sx - w * 0.5 - 4, sy - h * 0.5, 2.2, h, 0, 0, 0, 0.60 * fade, 1)
								local fh = h * n.hpPct
								B.DrawRectFilled(sx - w * 0.5 - 4, sy + h * 0.5 - fh, 2.2, fh, 1 - n.hpPct, n.hpPct, 0.25, 0.92 * fade, 1)
							end
							local lbl = ''
							if self.cfg.showDist then lbl = string.format('NPC %.0fm', n.dist) end
							if self.cfg.showWeapon and n.weapon ~= '' and n.weapon ~= 'Unarmed' then
								lbl = (lbl ~= '' and (lbl .. ' • ') or '') .. n.weapon
							end
							if lbl ~= '' then
								local tw = B.textWidth(lbl, 8.6, 'menu')
								B.DrawText(sx - tw * 0.5, sy + h * 0.5 + 3, lbl, 8.6, 0.98, 0.82, 0.46, fade * 0.95, 'menu')
							end
						end
					end
				end
			end
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_03_online_player_manager.lua (363L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 3: ONLINE PLAYER DIRECTORY & ACTIONS
		--   - Live throttled player scanner (250ms cache) with rich vitals:
		--     name, serverId, distance, HP, armor, weapon, vehicle, seat, speed,
		--     talking, staff, friend, coords, heading.
		--   - Sort modes: Distance / Server ID / Name A-Z / Staff First
		--   - Filter modes: All / Nearby / In Vehicle / Friends / Staff / Talking
		--   - Tracked Player system (golden ESP beacon + offscreen arrow + HUD pill)
		--   - Full Target Actions: Spectate, TP, TP into Vehicle, Clone Outfit,
		--     Track, Waypoint, Add/Remove Friend, Copy Coords, Copy Full Report.
		-- =========================================================================

		local U, H, S, Panel, Bypass = C.U, C.H, C.S, C.Panel, C.Bypass
		local optionalNative, cleanLabel, shortLabel, position = C.optionalNative, C.cleanLabel, C.shortLabel, C.position
		local stateName, seatFor, vClamp, notify = C.stateName, C.seatFor, C.vClamp, C.notify
		local V4 = C.V4

		local Online = {
			list = {},
			filtered = {},
			byPid = {},
			byServerId = {},
			nextScan = 0,
			sortIdx = 1,   -- 1=Distance, 2=Server ID, 3=Name A-Z, 4=Staff First
			filterIdx = 1, -- 1=All, 2=Nearby (<150m), 3=In Vehicle, 4=Friends, 5=Staff, 6=Talking
			selectedPid = nil,
			selectedServerId = nil,
			trackedServerId = nil,
			sortNames = {'Distance', 'Server ID', 'Name A-Z', 'Staff First'},
			filterNames = {'All', 'Nearby (<150m)', 'In Vehicle', 'Friends', 'Staff', 'Talking'},
			seatLabels = {[-1] = 'COND', [0] = 'COPI', [1] = 'TRAS-I', [2] = 'TRAS-D'},
		}
		V4.Online = Online

		function Online:isFriend(name)
			if not name or not Panel or not Panel.friends then return false end
			local low = tostring(name):lower()
			for _, fr in ipairs(Panel.friends) do
				local fl = tostring(fr):lower()
				if fl ~= '' and (low == fl or low:find(fl, 1, true)) then
					return true
				end
			end
			return false
		end

		function Online:toggleFriend(name)
			if not name or name == '' or not Panel or not Panel.friends then return end
			local low = tostring(name):lower()
			for i, fr in ipairs(Panel.friends) do
				if tostring(fr):lower() == low then
					table.remove(Panel.friends, i)
					if Panel.saveFriends then pcall(Panel.saveFriends, Panel) end
					notify('Amigo eliminado: ' .. name)
					self.nextScan = 0
					return
				end
			end
			if #Panel.friends >= 32 then
				notify('Lista de amigos llena (32)')
				return
			end
			Panel.friends[#Panel.friends + 1] = tostring(name):sub(1, 32)
			if Panel.saveFriends then pcall(Panel.saveFriends, Panel) end
			notify('Amigo añadido: ' .. name)
			self.nextScan = 0
		end

		function Online:isStaff(character, account)
			local a = tostring(character or ''):lower()
			local b = tostring(account or ''):lower()
			return a:find('staff', 1, true) ~= nil or b:find('staff', 1, true) ~= nil
				or a:find('admin', 1, true) ~= nil or b:find('admin', 1, true) ~= nil
				or a:find('mod_', 1, true) ~= nil
		end

		function Online:scan(now, force)
			if not force and now < self.nextScan then return end
			self.nextScan = now + 260
			if type(GetActivePlayers) ~= 'function' or type(PlayerId) ~= 'function' or type(PlayerPedId) ~= 'function' then
				self.list, self.filtered, self.byPid, self.byServerId = {}, {}, {}, {}
				return
			end

			local me = optionalNative('PlayerId', -1)
			local myPed = optionalNative('PlayerPedId', 0)
			local origin = myPed ~= 0 and position(myPed) or nil
			local ok, players = pcall(GetActivePlayers)
			if not ok or type(players) ~= 'table' then return end

			local out, byPid, bySid = {}, {}, {}
			for _, pid in ipairs(players) do
				if pid ~= me then
					local ped = optionalNative('GetPlayerPed', 0, pid)
					local exists = ped and ped ~= 0 and optionalNative('DoesEntityExist', false, ped)
					local account = cleanLabel(optionalNative('GetPlayerName', '', pid))
					local character = exists and stateName(ped) or ''
					local name = character ~= '' and character or account
					if name == '' then name = 'Player ' .. tostring(pid) end
					name = name:gsub('_', ' ')

					local sid = optionalNative('GetPlayerServerId', nil, pid)
					local coords = exists and position(ped) or nil
					local dist = nil
					if origin and coords then
						local dx, dy, dz = coords.x - origin.x, coords.y - origin.y, coords.z - origin.z
						dist = math.sqrt(dx * dx + dy * dy + dz * dz)
					end

					local hp = exists and (tonumber(optionalNative('GetEntityHealth', 200, ped)) or 0) or 0
					local maxHp = exists and (tonumber(optionalNative('GetEntityMaxHealth', 200, ped)) or 200) or 200
					local base = maxHp > 100 and 100 or 0
					local armor = exists and (tonumber(optionalNative('GetPedArmour', 0, ped)) or 0) or 0
					local dead = exists and (optionalNative('IsPedDeadOrDying', false, ped, true) == true) or false

					local wHash = (exists and type(GetSelectedPedWeapon) == 'function') and optionalNative('GetSelectedPedWeapon', 0, ped) or 0
					local wName = V4.getWeaponName and V4.getWeaponName(wHash) or ''

					local inVeh = exists and (optionalNative('IsPedInAnyVehicle', false, ped, false) == true) or false
					local veh = inVeh and optionalNative('GetVehiclePedIsIn', 0, ped, false) or 0
					local vehName = ''
					local seat = nil
					local speedKmh = 0
					if veh and veh ~= 0 then
						seat = seatFor(ped)
						if type(GetEntityModel) == 'function' and type(GetDisplayNameFromVehicleModel) == 'function' then
							local vm = optionalNative('GetEntityModel', 0, veh)
							vehName = tostring(optionalNative('GetDisplayNameFromVehicleModel', '', vm))
						end
						if type(GetEntitySpeed) == 'function' then
							speedKmh = math.floor((tonumber(optionalNative('GetEntitySpeed', 0, veh)) or 0) * 3.6 + 0.5)
						end
					elseif exists and type(GetEntitySpeed) == 'function' then
						speedKmh = math.floor((tonumber(optionalNative('GetEntitySpeed', 0, ped)) or 0) * 3.6 + 0.5)
					end

					local entry = {
						pid = pid,
						ped = ped,
						exists = exists,
						serverId = sid,
						name = shortLabel(name, 30),
						character = character,
						account = account,
						distance = dist,
						hp = hp,
						maxHp = maxHp,
						hpPct = vClamp((hp - base) / math.max(1, maxHp - base), 0, 1),
						armor = armor,
						armorPct = vClamp(armor / 100, 0, 1),
						dead = dead,
						weaponHash = wHash,
						weaponName = wName,
						inVeh = inVeh,
						veh = veh,
						vehName = vehName,
						seat = seat,
						speedKmh = speedKmh,
						talking = optionalNative('NetworkIsPlayerTalking', false, pid) == true,
						isStaff = self:isStaff(character, account),
						isFriend = self:isFriend(character ~= '' and character or account),
						coords = coords,
						heading = exists and optionalNative('GetEntityHeading', 0, ped) or 0,
					}
					out[#out + 1] = entry
					byPid[pid] = entry
					if sid ~= nil then bySid[sid] = entry end
				end
			end

			self.list = out
			self.byPid = byPid
			self.byServerId = bySid
			self:applyFilterAndSort()
		end

		function Online:applyFilterAndSort()
			local flt = self.filterIdx or 1
			local res = {}
			for _, p in ipairs(self.list) do
				local ok = false
				if flt == 1 then ok = true
				elseif flt == 2 then ok = p.distance ~= nil and p.distance <= 150
				elseif flt == 3 then ok = p.inVeh == true
				elseif flt == 4 then ok = p.isFriend == true
				elseif flt == 5 then ok = p.isStaff == true
				elseif flt == 6 then ok = p.talking == true end
				if ok then res[#res + 1] = p end
			end

			local srt = self.sortIdx or 1
			table.sort(res, function(a, b)
				if srt == 2 then
					return (tonumber(a.serverId) or 999999) < (tonumber(b.serverId) or 999999)
				elseif srt == 3 then
					return tostring(a.name):lower() < tostring(b.name):lower()
				elseif srt == 4 then
					if a.isStaff ~= b.isStaff then return a.isStaff end
					return (a.distance or 1e9) < (b.distance or 1e9)
				end
				return (a.distance or 1e9) < (b.distance or 1e9)
			end)
			self.filtered = res
		end

		function Online:getSelected()
			if self.selectedServerId and self.byServerId[self.selectedServerId] then
				return self.byServerId[self.selectedServerId]
			end
			if self.selectedPid and self.byPid[self.selectedPid] then
				return self.byPid[self.selectedPid]
			end
			return nil
		end

		function Online:teleportCoords(x, y, z)
			if type(x) ~= 'number' or type(y) ~= 'number' or type(z) ~= 'number' then
				notify('Coordenadas inválidas')
				return false
			end
			if Bypass and Bypass.enabled and Bypass.teleportCloak and Bypass.queueTeleport then
				local ok = pcall(Bypass.queueTeleport, Bypass, x, y, z)
				if ok then return true end
			end
			if type(RequestCollisionAtCoord) == 'function' then
				pcall(RequestCollisionAtCoord, x, y, z)
			end
			if type(PlayerPedId) == 'function' and type(SetEntityCoordsNoOffset) == 'function' then
				local myPed = optionalNative('PlayerPedId', 0)
				if myPed and myPed ~= 0 then
					local targetEnt = myPed
					if type(GetVehiclePedIsIn) == 'function' then
						local v = optionalNative('GetVehiclePedIsIn', 0, myPed, false)
						if v and v ~= 0 then targetEnt = v end
					end
					pcall(SetEntityCoordsNoOffset, targetEnt, x, y, z + 0.5, false, false, false)
					return true
				end
			end
			if type(H.setPosition) == 'function' then
				local ok = pcall(H.setPosition, x, y, z)
				return ok
			end
			notify('No se pudo teletransportar')
			return false
		end

		function Online:teleportToPlayer(target)
			if not target then notify('Jugador no disponible'); return end
			local pos = target.coords
			if not pos and target.ped and target.ped ~= 0 and optionalNative('DoesEntityExist', false, target.ped) then
				pos = position(target.ped)
			end
			if not pos then notify('Sin coordenadas (fuera de streaming)'); return end
			if self:teleportCoords(pos.x, pos.y, pos.z) then
				notify('TP a ' .. tostring(target.name))
			end
		end

		function Online:teleportIntoVehicle(target)
			if not target or not target.veh or target.veh == 0 then
				notify('El jugador no está en un vehículo')
				return
			end
			if not optionalNative('DoesEntityExist', false, target.veh) then
				notify('Vehículo no disponible')
				return
			end
			if type(GetVehicleMaxNumberOfPassengers) ~= 'function' or type(IsVehicleSeatFree) ~= 'function' or type(SetPedIntoVehicle) ~= 'function' then
				notify('Nativas de asiento no disponibles')
				return
			end
			local myPed = optionalNative('PlayerPedId', 0)
			local maxP = vClamp(optionalNative('GetVehicleMaxNumberOfPassengers', 3, target.veh), 0, 12)
			for s = 0, maxP - 1 do
				if optionalNative('IsVehicleSeatFree', false, target.veh, s) then
					pcall(SetPedIntoVehicle, myPed, target.veh, s)
					notify('Entraste al vehículo de ' .. tostring(target.name))
					return
				end
			end
			if optionalNative('IsVehicleSeatFree', false, target.veh, -1) then
				pcall(SetPedIntoVehicle, myPed, target.veh, -1)
				notify('Entraste de conductor')
				return
			end
			notify('No hay asientos libres')
		end

		function Online:setWaypoint(target)
			if not target or not target.coords then
				notify('Sin coordenadas')
				return
			end
			if type(SetNewWaypoint) == 'function' then
				pcall(SetNewWaypoint, target.coords.x + 0.0, target.coords.y + 0.0)
				notify('Waypoint en ' .. tostring(target.name))
			else
				notify('SetNewWaypoint no disponible')
			end
		end

		function Online:copyReport(target)
			if not target then return end
			local lines = {
				'Name: ' .. tostring(target.name),
				'Account: ' .. tostring(target.account),
				'Server ID: ' .. tostring(target.serverId or '-'),
				'Distance: ' .. (target.distance and string.format('%.1fm', target.distance) or '-'),
				string.format('HP: %d/%d  Armor: %d', math.floor(target.hp or 0), math.floor(target.maxHp or 200), math.floor(target.armor or 0)),
				'Weapon: ' .. tostring(target.weaponName or 'Unarmed'),
				'Vehicle: ' .. (target.vehName ~= '' and target.vehName or 'On foot'),
			}
			if target.coords then
				lines[#lines + 1] = string.format('Coords: vector3(%.3f, %.3f, %.3f)', target.coords.x, target.coords.y, target.coords.z)
			end
			if S.CopyToClipboard then
				pcall(S.CopyToClipboard, table.concat(lines, '\n'))
				notify('Reporte copiado')
			end
		end

		function Online:copyRoster()
			local _, now = C.frame()
			self:scan(now, true)
			local lines = {'K0 Online Roster (' .. #self.list .. ' players)'}
			for _, p in ipairs(self.list) do
				local ds = p.distance and string.format('%.0fm', p.distance) or '?'
				local tag = p.isStaff and ' [STAFF]' or (p.isFriend and ' [FRIEND]' or '')
				lines[#lines + 1] = string.format('#%s %s (%s)%s', tostring(p.serverId or '-'), p.name, ds, tag)
			end
			if S.CopyToClipboard then
				pcall(S.CopyToClipboard, table.concat(lines, '\n'))
				notify('Lista copiada (' .. #self.list .. ')')
			end
		end

		function Online:tpNearest()
			local _, now = C.frame()
			self:scan(now, true)
			local best = nil
			for _, p in ipairs(self.list) do
				if p.distance and p.coords and (not best or p.distance < best.distance) then
					best = p
				end
			end
			if not best then notify('Sin jugadores cercanos'); return end
			self:teleportToPlayer(best)
		end

		function Online:trackNearestStaff()
			local _, now = C.frame()
			self:scan(now, true)
			local best = nil
			for _, p in ipairs(self.list) do
				if p.isStaff and p.serverId and (not best or (p.distance or 1e9) < (best.distance or 1e9)) then
					best = p
				end
			end
			if not best then notify('Sin Staff detectado'); return end
			self.trackedServerId = best.serverId
			notify('Rastreando Staff: ' .. best.name)
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_04_combat_weapons_pro.lua (484L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 4: COMBAT, ARSENAL, TRIGGERBOT & FX
		--   - Weapon Modifiers with clean restore: No Recoil, Infinite Ammo,
		--     No Reload / Infinite Clip, Damage Multiplier, Melee Multiplier,
		--     Explosive Ammo, Fire Ammo, Explosive Melee, Fast Aim / No Sway
		--   - Categorized Arsenal Spawner (7 weapon classes + full loadout + attachments)
		--   - Triggerbot with hold key, delay, ignore friends/dead/vehicles
		--   - Live Bullet Tracers, Center X-Hitmarker & Floating Damage Popups
		-- =========================================================================

		local U, B, ESP = C.U, C.B, C.ESP
		local optionalNative, vClamp, notify = C.optionalNative, C.vClamp, C.notify
		local readInstantKey = C.readInstantKey
		local V4 = C.V4

		local Combat = {
			mods = {
				noRecoil = false,
				infAmmo = false,
				infClip = false,
				damageMult = 10,     -- /10 -> 1.0x..10.0x
				meleeMult = 10,      -- /10 -> 1.0x..10.0x
				explosiveAmmo = false,
				fireAmmo = false,
				explosiveMelee = false,
				fastAim = false,
			},
			trigger = {
				enabled = false,
				key = 18,            -- ALT default
				delay = 35,          -- ms
				ignoreFriends = true,
				ignoreDead = true,
				ignoreVehicles = false,
				playersOnly = true,
				targetAt = 0,
				lastTarget = 0,
			},
			fx = {
				hitmarker = true,
				damageNumbers = true,
				bulletTracers = true,
				tracerDuration = 900,
			},
			tracers = {},
			popups = {},
			hitAt = 0,
			hitCrit = false,
			lastHealth = {},
			ownedDamageMult = false,
			ownedMeleeMult = false,
			ownedInfClip = false,
		}
		V4.Combat = Combat

		-- Categorized GTA V Arsenal (name, spawnKey, defaultAmmo)
		Combat.categories = {'Pistols', 'SMGs', 'Rifles', 'Shotguns', 'Snipers', 'Heavy', 'Melee'}
		Combat.arsenal = {
			Pistols = {
				{'Pistol', 'WEAPON_PISTOL', 250},
				{'Pistol Mk II', 'WEAPON_PISTOL_MK2', 250},
				{'Combat Pistol', 'WEAPON_COMBATPISTOL', 250},
				{'AP Pistol', 'WEAPON_APPISTOL', 300},
				{'Heavy Pistol', 'WEAPON_HEAVYPISTOL', 250},
				{'Pistol .50', 'WEAPON_PISTOL50', 200},
				{'Revolver Mk II', 'WEAPON_REVOLVER_MK2', 120},
				{'Navy Revolver', 'WEAPON_NAVYREVOLVER', 120},
				{'Stun Gun', 'WEAPON_STUNGUN', 1},
				{'Flare Gun', 'WEAPON_FLAREGUN', 40},
				{'Up-n-Atomizer', 'WEAPON_RAYPISTOL', 1},
			},
			SMGs = {
				{'Micro SMG', 'WEAPON_MICROSMG', 450},
				{'SMG', 'WEAPON_SMG', 450},
				{'SMG Mk II', 'WEAPON_SMG_MK2', 450},
				{'Assault SMG', 'WEAPON_ASSAULTSMG', 450},
				{'Combat PDW', 'WEAPON_COMBATPDW', 450},
				{'Machine Pistol', 'WEAPON_MACHINEPISTOL', 400},
				{'Mini SMG', 'WEAPON_MINISMG', 400},
			},
			Rifles = {
				{'Carbine Rifle', 'WEAPON_CARBINERIFLE', 600},
				{'Carbine Mk II', 'WEAPON_CARBINERIFLE_MK2', 600},
				{'Special Carbine', 'WEAPON_SPECIALCARBINE', 600},
				{'Special Carbine Mk II', 'WEAPON_SPECIALCARBINE_MK2', 600},
				{'Assault Rifle', 'WEAPON_ASSAULTRIFLE', 600},
				{'Assault Rifle Mk II', 'WEAPON_ASSAULTRIFLE_MK2', 600},
				{'Advanced Rifle', 'WEAPON_ADVANCEDRIFLE', 600},
				{'Bullpup Rifle Mk II', 'WEAPON_BULLPUPRIFLE_MK2', 600},
				{'Military Rifle', 'WEAPON_MILITARYRIFLE', 500},
				{'Heavy Rifle', 'WEAPON_HEAVYRIFLE', 500},
				{'Tactical Rifle', 'WEAPON_TACTICALRIFLE', 500},
				{'Combat MG Mk II', 'WEAPON_COMBATMG_MK2', 800},
			},
			Shotguns = {
				{'Pump Shotgun', 'WEAPON_PUMPSHOTGUN', 120},
				{'Pump Shotgun Mk II', 'WEAPON_PUMPSHOTGUN_MK2', 120},
				{'Sawed-Off Shotgun', 'WEAPON_SAWNOFFSHOTGUN', 120},
				{'Assault Shotgun', 'WEAPON_ASSAULTSHOTGUN', 180},
				{'Heavy Shotgun', 'WEAPON_HEAVYSHOTGUN', 160},
				{'Combat Shotgun', 'WEAPON_COMBATSHOTGUN', 160},
			},
			Snipers = {
				{'Sniper Rifle', 'WEAPON_SNIPERRIFLE', 100},
				{'Heavy Sniper', 'WEAPON_HEAVYSNIPER', 100},
				{'Heavy Sniper Mk II', 'WEAPON_HEAVYSNIPER_MK2', 100},
				{'Marksman Rifle Mk II', 'WEAPON_MARKSMANRIFLE_MK2', 160},
				{'Precision Rifle', 'WEAPON_PRECISIONRIFLE', 100},
			},
			Heavy = {
				{'RPG', 'WEAPON_RPG', 20},
				{'Homing Launcher', 'WEAPON_HOMINGLAUNCHER', 20},
				{'Grenade Launcher', 'WEAPON_GRENADELAUNCHER', 20},
				{'Minigun', 'WEAPON_MINIGUN', 1200},
				{'Railgun', 'WEAPON_RAILGUN', 20},
				{'Grenade', 'WEAPON_GRENADE', 25},
				{'Sticky Bomb', 'WEAPON_STICKYBOMB', 25},
				{'Molotov', 'WEAPON_MOLOTOV', 25},
				{'Smoke Grenade', 'WEAPON_SMOKEGRENADE', 25},
			},
			Melee = {
				{'Knife', 'WEAPON_KNIFE', 1},
				{'Machete', 'WEAPON_MACHETE', 1},
				{'Switchblade', 'WEAPON_SWITCHBLADE', 1},
				{'Battle Axe', 'WEAPON_BATTLEAXE', 1},
				{'Bat', 'WEAPON_BAT', 1},
				{'Crowbar', 'WEAPON_CROWBAR', 1},
				{'Knuckles', 'WEAPON_KNUCKLE', 1},
				{'Flashlight', 'WEAPON_FLASHLIGHT', 1},
				{'Parachute', 'GADGET_PARACHUTE', 1},
			},
		}

		-- Common attachment component hashes applied when maxing current weapon
		local ATTACHMENTS = {
			'COMPONENT_AT_PI_SUPP', 'COMPONENT_AT_PI_SUPP_02', 'COMPONENT_AT_AR_SUPP',
			'COMPONENT_AT_AR_SUPP_02', 'COMPONENT_AT_SR_SUPP', 'COMPONENT_AT_SR_SUPP_03',
			'COMPONENT_AT_PI_FLSH', 'COMPONENT_AT_AR_FLSH', 'COMPONENT_AT_AR_AFGRIP',
			'COMPONENT_AT_AR_AFGRIP_02', 'COMPONENT_AT_SCOPE_MACRO', 'COMPONENT_AT_SCOPE_MEDIUM',
			'COMPONENT_AT_SCOPE_LARGE', 'COMPONENT_AT_SCOPE_MAX', 'COMPONENT_AT_SIGHTS',
			'COMPONENT_PISTOL_CLIP_02', 'COMPONENT_COMBATPISTOL_CLIP_02', 'COMPONENT_APPISTOL_CLIP_02',
			'COMPONENT_SMG_CLIP_02', 'COMPONENT_ASSAULTRIFLE_CLIP_02', 'COMPONENT_CARBINERIFLE_CLIP_02',
			'COMPONENT_SPECIALCARBINE_CLIP_02', 'COMPONENT_ADVANCEDRIFLE_CLIP_02',
			'COMPONENT_COMBATMG_CLIP_02', 'COMPONENT_HEAVYSNIPER_MK2_CLIP_02',
			'COMPONENT_CARBINERIFLE_MK2_CLIP_02', 'COMPONENT_SPECIALCARBINE_MK2_CLIP_02',
			'COMPONENT_ASSAULTRIFLE_MK2_CLIP_02', 'COMPONENT_PISTOL_MK2_CLIP_02',
			'COMPONENT_SMG_MK2_CLIP_02',
		}

		function Combat:giveWeapon(spawnName, ammo)
			if type(GiveWeaponToPed) ~= 'function' or type(GetHashKey) ~= 'function' or type(PlayerPedId) ~= 'function' then
				notify('Nativas de armas no disponibles')
				return
			end
			local ped = optionalNative('PlayerPedId', 0)
			if not ped or ped == 0 then return end
			local h = GetHashKey(spawnName)
			pcall(GiveWeaponToPed, ped, h, ammo or 250, false, true)
			if type(SetCurrentPedWeapon) == 'function' then pcall(SetCurrentPedWeapon, ped, h, true) end
			notify('Arma entregada: ' .. spawnName:gsub('WEAPON_', ''))
		end

		function Combat:maxAttachmentsCurrent()
			if type(GetSelectedPedWeapon) ~= 'function' or type(GiveWeaponComponentToPed) ~= 'function' or type(GetHashKey) ~= 'function' then
				notify('Nativas de accesorios no disponibles')
				return
			end
			local ped = optionalNative('PlayerPedId', 0)
			local wHash = optionalNative('GetSelectedPedWeapon', 0, ped)
			if not wHash or wHash == 0 or wHash == -1569615261 then
				notify('Equipa un arma primero')
				return
			end
			local applied = 0
			for _, cname in ipairs(ATTACHMENTS) do
				local ch = GetHashKey(cname)
				local canAttach = true
				if type(DoesWeaponTakeWeaponComponent) == 'function' then
					local ok, r = pcall(DoesWeaponTakeWeaponComponent, wHash, ch)
					canAttach = ok and r == true
				end
				if canAttach then
					local ok = pcall(GiveWeaponComponentToPed, ped, wHash, ch)
					if ok then applied = applied + 1 end
				end
			end
			notify(applied > 0 and ('Accesorios aplicados: ' .. applied) or 'Sin accesorios compatibles')
		end

		function Combat:giveTacticalLoadout()
			local pack = {
				{'WEAPON_COMBATPISTOL', 300},
				{'WEAPON_SPECIALCARBINE_MK2', 600},
				{'WEAPON_SMG_MK2', 450},
				{'WEAPON_PUMPSHOTGUN_MK2', 140},
				{'WEAPON_HEAVYSNIPER_MK2', 100},
				{'WEAPON_KNIFE', 1},
				{'GADGET_PARACHUTE', 1},
			}
			for _, w in ipairs(pack) do
				self:giveWeapon(w[1], w[2])
			end
			notify('Loadout táctico completo')
		end

		function Combat:refillAllAmmo()
			if type(PlayerPedId) ~= 'function' or type(SetPedAmmo) ~= 'function' or type(GetHashKey) ~= 'function' then
				notify('Nativas de munición no disponibles')
				return
			end
			local ped = optionalNative('PlayerPedId', 0)
			local count = 0
			for _, list in pairs(self.arsenal) do
				for _, w in ipairs(list) do
					local h = GetHashKey(w[2])
					if type(HasPedGotWeapon) ~= 'function' or optionalNative('HasPedGotWeapon', false, ped, h, false) then
						pcall(SetPedAmmo, ped, h, 9999)
						count = count + 1
					end
				end
			end
			notify('Munición rellenada (' .. count .. ' armas)')
		end

		function Combat:removeAllWeapons()
			if type(PlayerPedId) ~= 'function' or type(RemoveAllPedWeapons) ~= 'function' then
				notify('Nativa no disponible')
				return
			end
			pcall(RemoveAllPedWeapons, optionalNative('PlayerPedId', 0), true)
			notify('Todas las armas eliminadas')
		end

		function Combat:restore()
			if type(PlayerId) == 'function' then
				local me = optionalNative('PlayerId', 0)
				if self.ownedDamageMult and type(SetPlayerWeaponDamageModifier) == 'function' then
					pcall(SetPlayerWeaponDamageModifier, me, 1.0)
					self.ownedDamageMult = false
				end
				if self.ownedMeleeMult and type(SetPlayerMeleeWeaponDamageModifier) == 'function' then
					pcall(SetPlayerMeleeWeaponDamageModifier, me, 1.0)
					self.ownedMeleeMult = false
				end
			end
			if self.ownedInfClip and type(PlayerPedId) == 'function' and type(SetPedInfiniteAmmoClip) == 'function' then
				pcall(SetPedInfiniteAmmoClip, optionalNative('PlayerPedId', 0), false)
				self.ownedInfClip = false
			end
		end

		function Combat:updateMods(ped, me)
			local m = self.mods
			if (m.noRecoil or m.fastAim) and type(SetWeaponAnimationOverride) == 'function' then
				-- Zero recoil camera shake while aiming/shooting
				if type(IsPedShooting) == 'function' and optionalNative('IsPedShooting', false, ped) then
					if type(ShakeGameplayCam) == 'function' then pcall(ShakeGameplayCam, 'SMALL_EXPLOSION_SHAKE', 0.0) end
					if type(StopGameplayCamShaking) == 'function' then pcall(StopGameplayCamShaking, true) end
					if m.noRecoil and type(SetGameplayCamRelativePitch) == 'function' and type(GetGameplayCamRelativePitch) == 'function' then
						local p = optionalNative('GetGameplayCamRelativePitch', nil)
						if type(p) == 'number' and self.lastPitch then
							if math.abs(p - self.lastPitch) < 3.5 then
								pcall(SetGameplayCamRelativePitch, self.lastPitch, 0.0)
							end
						end
					end
				elseif type(GetGameplayCamRelativePitch) == 'function' then
					self.lastPitch = optionalNative('GetGameplayCamRelativePitch', nil)
				end
			end

			if m.infClip and type(SetPedInfiniteAmmoClip) == 'function' then
				pcall(SetPedInfiniteAmmoClip, ped, true)
				self.ownedInfClip = true
			elseif self.ownedInfClip and type(SetPedInfiniteAmmoClip) == 'function' then
				pcall(SetPedInfiniteAmmoClip, ped, false)
				self.ownedInfClip = false
			end

			if m.infAmmo and type(GetSelectedPedWeapon) == 'function' and type(SetPedInfiniteAmmo) == 'function' then
				local wh = optionalNative('GetSelectedPedWeapon', 0, ped)
				if wh and wh ~= 0 then pcall(SetPedInfiniteAmmo, ped, true, wh) end
			end

			local dmg = (m.damageMult or 10) / 10
			if dmg ~= 1.0 and type(SetPlayerWeaponDamageModifier) == 'function' then
				pcall(SetPlayerWeaponDamageModifier, me, dmg + 0.0)
				self.ownedDamageMult = true
			elseif self.ownedDamageMult and type(SetPlayerWeaponDamageModifier) == 'function' then
				pcall(SetPlayerWeaponDamageModifier, me, 1.0)
				self.ownedDamageMult = false
			end

			local mdmg = (m.meleeMult or 10) / 10
			if mdmg ~= 1.0 and type(SetPlayerMeleeWeaponDamageModifier) == 'function' then
				pcall(SetPlayerMeleeWeaponDamageModifier, me, mdmg + 0.0)
				self.ownedMeleeMult = true
			elseif self.ownedMeleeMult and type(SetPlayerMeleeWeaponDamageModifier) == 'function' then
				pcall(SetPlayerMeleeWeaponDamageModifier, me, 1.0)
				self.ownedMeleeMult = false
			end

			if m.explosiveAmmo and type(SetExplosiveAmmoThisFrame) == 'function' then pcall(SetExplosiveAmmoThisFrame, me) end
			if m.fireAmmo and type(SetFireAmmoThisFrame) == 'function' then pcall(SetFireAmmoThisFrame, me) end
			if m.explosiveMelee and type(SetExplosiveMeleeThisFrame) == 'function' then pcall(SetExplosiveMeleeThisFrame, me) end
		end

		function Combat:updateTrigger(me, now, blocked)
			local t = self.trigger
			if not t.enabled or blocked then
				t.lastTarget = 0
				return
			end
			if t.key and t.key ~= 0 and not readInstantKey(t.key) then
				t.lastTarget = 0
				return
			end
			if type(GetEntityPlayerIsFreeAimingAt) ~= 'function' then return end
			local ok, aiming, ent = pcall(GetEntityPlayerIsFreeAimingAt, me)
			if not ok or not aiming or not ent or ent == 0 or not optionalNative('DoesEntityExist', false, ent) then
				t.lastTarget = 0
				return
			end
			if t.ignoreDead and optionalNative('IsPedDeadOrDying', false, ent, true) then
				t.lastTarget = 0
				return
			end
			if t.playersOnly and type(IsPedAPlayer) == 'function' and not optionalNative('IsPedAPlayer', false, ent) then
				t.lastTarget = 0
				return
			end
			if t.ignoreVehicles and type(IsPedInAnyVehicle) == 'function' and optionalNative('IsPedInAnyVehicle', false, ent, false) then
				t.lastTarget = 0
				return
			end
			if t.ignoreFriends and V4.EspPro and type(NetworkGetPlayerIndexFromPed) == 'function' then
				local pid = optionalNative('NetworkGetPlayerIndexFromPed', -1, ent)
				if pid and pid >= 0 then
					local nm = optionalNative('GetPlayerName', '', pid)
					if V4.EspPro:isFriendName(nm) then return end
				end
			end

			if t.lastTarget ~= ent then
				t.lastTarget = ent
				t.targetAt = now + (t.delay or 35)
			end
			if now >= t.targetAt then
				if type(SetControlNormal) == 'function' then
					pcall(SetControlNormal, 0, 24, 1.0)
				end
			end
		end

		function Combat:updateTracersAndHits(ped, now)
			local fx = self.fx
			if fx.bulletTracers and type(IsPedShooting) == 'function' and optionalNative('IsPedShooting', false, ped) then
				if type(GetPedLastWeaponImpactCoord) == 'function' then
					local okI, hit, impact = pcall(GetPedLastWeaponImpactCoord, ped)
					if okI and hit and impact and impact.x then
						local startPos = nil
						if type(GetPedBoneCoords) == 'function' then
							local okB, bp = pcall(GetPedBoneCoords, ped, 57005, 0.0, 0.0, 0.0)
							if okB and bp and bp.x then startPos = {x = bp.x, y = bp.y, z = bp.z} end
						end
						if not startPos and type(GetEntityCoords) == 'function' then
							local cp = optionalNative('GetEntityCoords', nil, ped)
							if cp then startPos = {x = cp.x, y = cp.y, z = cp.z + 0.55} end
						end
						if startPos then
							self.tracers[#self.tracers + 1] = {
								a = startPos,
								b = {x = impact.x, y = impact.y, z = impact.z},
								t0 = now,
								dur = fx.tracerDuration or 900,
							}
							if #self.tracers > 24 then table.remove(self.tracers, 1) end
						end
					end
				end
			end

			-- Hitmarker + floating damage numbers from nearby damaged targets
			if (fx.hitmarker or fx.damageNumbers) and type(HasEntityBeenDamagedByEntity) == 'function' then
				local pool = (U.esp and U.esp.targets) or {}
				for _, tg in ipairs(pool) do
					local ent = tg.ped
					if ent and ent ~= 0 and optionalNative('DoesEntityExist', false, ent) then
						local hp = tonumber(optionalNative('GetEntityHealth', 200, ent)) or 0
						local prev = self.lastHealth[ent]
						if prev and hp < prev then
							local dmg = prev - hp
							local okH, hitByMe = pcall(HasEntityBeenDamagedByEntity, ent, ped, true)
							if okH and hitByMe and dmg > 0 and dmg < 500 then
								self.hitAt = now
								self.hitCrit = (dmg >= 90)
								if type(ClearEntityLastDamageEntity) == 'function' then pcall(ClearEntityLastDamageEntity, ent) end
								if fx.damageNumbers and type(GetEntityCoords) == 'function' then
									local p = optionalNative('GetEntityCoords', nil, ent)
									if p and p.x then
										self.popups[#self.popups + 1] = {
											x = p.x, y = p.y, z = p.z + 1.05,
											dmg = math.floor(dmg + 0.5),
											crit = self.hitCrit,
											t0 = now,
										}
										if #self.popups > 16 then table.remove(self.popups, 1) end
									end
								end
							end
						end
						self.lastHealth[ent] = hp
					end
				end
			end

			-- Prune expired tracers & damage popups
			for i = #self.tracers, 1, -1 do
				if now - self.tracers[i].t0 > self.tracers[i].dur then table.remove(self.tracers, i) end
			end
			for i = #self.popups, 1, -1 do
				if now - self.popups[i].t0 > 950 then table.remove(self.popups, i) end
			end
		end

		function Combat:update(blocked)
			local _, now = C.frame()
			if type(PlayerPedId) ~= 'function' or type(PlayerId) ~= 'function' then return end
			local ped = optionalNative('PlayerPedId', 0)
			local me = optionalNative('PlayerId', 0)
			if not ped or ped == 0 then return end
			self:updateMods(ped, me)
			self:updateTrigger(me, now, blocked)
			self:updateTracersAndHits(ped, now)
		end

		function Combat:drawFX()
			local _, now, sw, sh = C.frame()
			local pal = C.CrystalThemes.live or C.CrystalThemes:update()
			local ac = pal.accent

			-- Bullet tracers
			if self.fx.bulletTracers then
				for _, tr in ipairs(self.tracers) do
					local age = now - tr.t0
					local fade = vClamp(1 - age / tr.dur, 0, 1)
					local okA, ax, ay = ESP:project(tr.a.x, tr.a.y, tr.a.z)
					local okB, bx, by = ESP:project(tr.b.x, tr.b.y, tr.b.z)
					if okA and okB then
						B.DrawLine(ax, ay, bx, by, ac[1], ac[2], ac[3], 0.35 * fade, 3.2)
						B.DrawLine(ax, ay, bx, by, 1, 1, 1, 0.90 * fade, 1.3)
					end
				end
			end

			-- Floating damage numbers
			if self.fx.damageNumbers then
				for _, pp in ipairs(self.popups) do
					local u = vClamp((now - pp.t0) / 950, 0, 1)
					local okP, sx, sy = ESP:project(pp.x, pp.y, pp.z + u * 0.85)
					if okP then
						local txt = '-' .. tostring(pp.dmg)
						local col = pp.crit and {1.0, 0.26, 0.36} or {1.0, 0.96, 0.98}
						local tw = B.textWidth(txt, pp.crit and 13.5 or 11.2, 'bold')
						B.DrawText(sx - tw * 0.5 + 1, sy + 1, txt, pp.crit and 13.5 or 11.2, 0, 0, 0, (1 - u) * 0.85, 'bold')
						B.DrawText(sx - tw * 0.5, sy, txt, pp.crit and 13.5 or 11.2, col[1], col[2], col[3], 1 - u, 'bold')
					end
				end
			end

			-- Center X-hitmarker
			if self.fx.hitmarker and now - self.hitAt < 240 then
				local u = (now - self.hitAt) / 240
				local a = 1 - u
				local gap = 4 + u * 4
				local len = 6.5
				local col = self.hitCrit and {1.0, 0.24, 0.36} or {1.0, 1.0, 1.0}
				local cx, cy = sw * 0.5, sh * 0.5
				B.DrawLine(cx - gap - len, cy - gap - len, cx - gap, cy - gap, col[1], col[2], col[3], a, 1.8)
				B.DrawLine(cx + gap, cy - gap, cx + gap + len, cy - gap - len, col[1], col[2], col[3], a, 1.8)
				B.DrawLine(cx - gap - len, cy + gap + len, cx - gap, cy + gap, col[1], col[2], col[3], a, 1.8)
				B.DrawLine(cx + gap, cy + gap, cx + gap + len, cy + gap + len, col[1], col[2], col[3], a, 1.8)
			end
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_05_vehicle_garage_pro.lua (380L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 5: VEHICLE GARAGE, LSC & SPEEDO HUD
		--   - Categorized Vehicle Spawner (80+ real GTA V models across 8 classes)
		--   - Live LSC Customizer: Max Performance, Repair/Clean, Bulletproof Tires,
		--     14 Paint Presets, RGB Rainbow Paint, Neon Underglow (4 sides + RGB),
		--     13 Xenon Headlight Colors, 6 Window Tints, Custom License Plate
		--   - Vehicle Physics: Auto-Repair, Auto-Flip, Horn Boost, Drift Mode,
		--     Downforce, No Fall Off Bike, Door/Hood/Trunk & Lock Controls
		--   - Clean Crystal Glass Vehicle Speedometer HUD (only when driving!)
		-- =========================================================================

		local U, B, H, Services, ColorMath = C.U, C.B, C.H, C.Services, C.ColorMath
		local optionalNative, vClamp, notify = C.optionalNative, C.vClamp, C.notify
		local V4 = C.V4

		local Vehicle = {
			spawn = {
				catIdx = 1,
				enterInside = true,
				maxed = true,
				deletePrev = true,
				invincible = false,
				lastVeh = nil,
			},
			lsc = {
				rainbowPaint = false,
				rainbowNeon = false,
				neonEnabled = false,
				neonColorIdx = 1,
				paintIdx = 1,
				xenonIdx = 1,
				tintIdx = 1,
				plateIdx = 1,
			},
			phys = {
				autoRepair = false,
				autoFlip = false,
				hornBoost = false,
				hornBoostPower = 35, -- km/h surge
				driftMode = false,
				downforce = false,
				noFallBike = false,
			},
			hud = {
				speedo = true,
				useMph = false,
			},
			speedSmooth = 0,
			lastBoostAt = 0,
		}
		V4.Vehicle = Vehicle

		Vehicle.classes = {'Super', 'Sports', 'Muscle', 'SUV & Off-Road', 'Bikes', 'Helicopters', 'Planes', 'Military'}
		Vehicle.catalog = {
			Super = {'adder', 'zentorno', 't20', 'osiris', 'emerus', 'krieger', 'deveste', 'thrax', 'xa21', 'vagner', 'tezeract', 'ignus'},
			Sports = {'sultan', 'sultanrs', 'elegy', 'elegy2', 'jester', 'jester3', 'massacro', 'comet2', 'kuruma', 'pariah', 'italigto', 'drafter'},
			Muscle = {'buffalo', 'dominator', 'dominator3', 'gauntlet4', 'dukes', 'sabregt', 'blade', 'ruiner', 'vigero', 'ellie'},
			['SUV & Off-Road'] = {'dubsta2', 'baller4', 'toros', 'rebla', 'insurgent2', 'nightshark', 'sandking', 'trophytruck', 'kamacho', 'caracara2'},
			Bikes = {'bati', 'hakuchou2', 'shotaro', 'sanchez', 'bf400', 'akuma', 'faggio', 'shinobi', 'reever', 'oppressor2'},
			Helicopters = {'buzzard2', 'frogger', 'maverick', 'swift', 'volatus', 'akula', 'hunter', 'savage', 'valkyrie', 'sparrow'},
			Planes = {'lazer', 'hydra', 'besra', 'luxor2', 'shamal', 'strikeforce', 'molotok', 'pyro', 'starling', 'velum2'},
			Military = {'rhino', 'khanjali', 'apc', 'halftrack', 'police3', 'fbi2', 'sheriff2', 'riot', 'firetruk', 'ambulance'},
		}

		Vehicle.paintNames = {'Black', 'White', 'Crimson', 'Violet', 'Azure', 'Cyan', 'Emerald', 'Gold', 'Orange', 'Pink', 'Chrome', 'Matte Black', 'Midnight Blue', 'Lime'}
		Vehicle.paintRGB = {
			{12, 12, 16}, {245, 245, 250}, {225, 28, 52}, {152, 48, 245},
			{35, 130, 250}, {20, 225, 245}, {32, 215, 125}, {245, 195, 42},
			{248, 118, 24}, {248, 92, 180}, {210, 215, 225}, {18, 18, 22},
			{18, 32, 92}, {132, 245, 38},
		}
		Vehicle.neonNames = {'Violet', 'Cyan', 'Crimson', 'Emerald', 'Gold', 'White', 'Blue', 'Pink', 'Orange', 'Lime'}
		Vehicle.neonRGB = {
			{168, 62, 255}, {0, 232, 255}, {255, 38, 72}, {38, 242, 136},
			{255, 200, 42}, {255, 255, 255}, {48, 120, 255}, {255, 88, 186},
			{255, 122, 32}, {140, 255, 38},
		}
		Vehicle.xenonNames = {'Default', 'White', 'Blue', 'Electric Blue', 'Mint', 'Lime', 'Yellow', 'Gold', 'Orange', 'Red', 'Pink', 'Hot Pink', 'Purple'}
		Vehicle.tintNames = {'None', 'Pure Black', 'Dark Smoke', 'Light Smoke', 'Stock', 'Limo', 'Green'}
		Vehicle.platePresets = {'CRYSTAL', 'K0 HAM', 'VELVET', 'GHOST', 'VIPER', 'NIGHT', 'PHANTOM', 'APEX'}

		function Vehicle:currentVeh()
			if type(PlayerPedId) ~= 'function' or type(GetVehiclePedIsIn) ~= 'function' then return 0 end
			local ped = optionalNative('PlayerPedId', 0)
			if not ped or ped == 0 then return 0 end
			return optionalNative('GetVehiclePedIsIn', 0, ped, false) or 0
		end

		function Vehicle:hasDriverControl(veh)
			if not veh or veh == 0 then return false end
			if type(PlayerPedId) ~= 'function' or type(GetPedInVehicleSeat) ~= 'function' then return false end
			local ped = optionalNative('PlayerPedId', 0)
			if optionalNative('GetPedInVehicleSeat', 0, veh, -1) ~= ped then return false end
			if type(NetworkHasControlOfEntity) == 'function' then
				return optionalNative('NetworkHasControlOfEntity', true, veh) == true
			end
			return true
		end

		function Vehicle:applyMaxUpgrades(veh)
			if not veh or veh == 0 then return end
			if type(SetVehicleModKit) == 'function' then pcall(SetVehicleModKit, veh, 0) end
			if type(SetVehicleMod) == 'function' and type(GetNumVehicleMods) == 'function' then
				for _, modType in ipairs({11, 12, 13, 15, 16, 0, 1, 2, 3, 4, 6, 7, 10}) do
					local okN, n = pcall(GetNumVehicleMods, veh, modType)
					if okN and type(n) == 'number' and n > 0 then
						pcall(SetVehicleMod, veh, modType, n - 1, false)
					end
				end
			end
			if type(ToggleVehicleMod) == 'function' then
				pcall(ToggleVehicleMod, veh, 18, true) -- Turbo
				pcall(ToggleVehicleMod, veh, 22, true) -- Xenon
			end
			if type(SetVehicleTyresCanBurst) == 'function' then pcall(SetVehicleTyresCanBurst, veh, false) end
			if type(SetVehicleFixed) == 'function' then pcall(SetVehicleFixed, veh) end
			if type(SetVehicleDirtLevel) == 'function' then pcall(SetVehicleDirtLevel, veh, 0.0) end
		end

		function Vehicle:spawnModel(modelName)
			if type(CreateVehicle) ~= 'function' or type(PlayerPedId) ~= 'function' then
				notify('Nativas de vehículo no disponibles')
				return
			end
			Services:loadModel(modelName, function(hash)
				local ped = optionalNative('PlayerPedId', 0)
				local pos = optionalNative('GetOffsetFromEntityInWorldCoords', nil, ped, 0.0, 4.5, 0.2)
				local hdg = optionalNative('GetEntityHeading', 0.0, ped)
				if not pos then notify('Posición inválida'); return end

				if self.spawn.deletePrev and self.spawn.lastVeh and optionalNative('DoesEntityExist', false, self.spawn.lastVeh) then
					pcall(SetEntityAsMissionEntity, self.spawn.lastVeh, true, true)
					pcall(DeleteEntity, self.spawn.lastVeh)
					self.spawn.lastVeh = nil
				end

				local ok, veh = pcall(CreateVehicle, hash, pos.x, pos.y, pos.z, hdg, false, false, false)
				if not ok or not veh or veh == 0 then
					notify('Error creando ' .. modelName)
					return
				end
				self.spawn.lastVeh = veh
				Services.ownedEntities[#Services.ownedEntities + 1] = veh
				if type(SetVehicleOnGroundProperly) == 'function' then pcall(SetVehicleOnGroundProperly, veh) end
				if self.spawn.maxed then self:applyMaxUpgrades(veh) end
				if self.spawn.invincible and type(SetEntityCanBeDamaged) == 'function' then pcall(SetEntityCanBeDamaged, veh, false) end
				if type(SetVehicleNumberPlateText) == 'function' then
					local pl = self.platePresets[self.lsc.plateIdx or 1] or 'CRYSTAL'
					pcall(SetVehicleNumberPlateText, veh, pl)
				end
				if self.spawn.enterInside and type(SetPedIntoVehicle) == 'function' then
					pcall(SetPedIntoVehicle, ped, veh, -1)
				end
				notify('Vehículo creado: ' .. modelName:upper())
			end)
		end

		function Vehicle:setPaint(idx)
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			local rgb = self.paintRGB[idx or self.lsc.paintIdx] or self.paintRGB[1]
			self.lsc.paintIdx = idx or self.lsc.paintIdx
			if idx == 11 and type(SetVehicleColours) == 'function' then
				pcall(SetVehicleColours, veh, 120, 120) -- Chrome
			elseif type(SetVehicleCustomPrimaryColour) == 'function' then
				pcall(SetVehicleCustomPrimaryColour, veh, rgb[1], rgb[2], rgb[3])
				if type(SetVehicleCustomSecondaryColour) == 'function' then
					pcall(SetVehicleCustomSecondaryColour, veh, rgb[1], rgb[2], rgb[3])
				end
			end
			notify('Pintura: ' .. (self.paintNames[idx or self.lsc.paintIdx] or 'Custom'))
		end

		function Vehicle:applyNeon()
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			local on = self.lsc.neonEnabled
			if type(SetVehicleNeonLightEnabled) == 'function' then
				for i = 0, 3 do pcall(SetVehicleNeonLightEnabled, veh, i, on) end
			end
			local rgb = self.neonRGB[self.lsc.neonColorIdx or 1] or self.neonRGB[1]
			if on and type(SetVehicleNeonLightsColour) == 'function' then
				pcall(SetVehicleNeonLightsColour, veh, rgb[1], rgb[2], rgb[3])
			end
		end

		function Vehicle:applyXenon(idx)
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			if type(ToggleVehicleMod) == 'function' then pcall(ToggleVehicleMod, veh, 22, true) end
			if type(SetVehicleXenonLightsColor) == 'function' then
				local col = (idx == 1) and -1 or (idx - 2)
				pcall(SetVehicleXenonLightsColor, veh, col)
			end
			notify('Xenón: ' .. (self.xenonNames[idx] or 'Custom'))
		end

		function Vehicle:applyTint(idx)
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			if type(SetVehicleWindowTint) == 'function' then
				pcall(SetVehicleWindowTint, veh, vClamp(idx - 1, 0, 6))
			end
			notify('Tinte: ' .. (self.tintNames[idx] or 'None'))
		end

		function Vehicle:applyPlate(textVal)
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			if type(SetVehicleNumberPlateText) == 'function' then
				local clean = tostring(textVal or 'CRYSTAL'):gsub('[^%w%s]', ''):sub(1, 8):upper()
				if clean == '' then clean = 'CRYSTAL' end
				pcall(SetVehicleNumberPlateText, veh, clean)
				notify('Matrícula: ' .. clean)
			end
		end

		function Vehicle:toggleDoor(doorIdx)
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			if type(GetVehicleDoorAngleRatio) == 'function' and type(SetVehicleDoorOpen) == 'function' and type(SetVehicleDoorShut) == 'function' then
				local openAmt = optionalNative('GetVehicleDoorAngleRatio', 0, veh, doorIdx)
				if openAmt and openAmt > 0.1 then
					pcall(SetVehicleDoorShut, veh, doorIdx, false)
				else
					pcall(SetVehicleDoorOpen, veh, doorIdx, false, false)
				end
			end
		end

		function Vehicle:toggleAllDoors(open)
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			for d = 0, 5 do
				if open and type(SetVehicleDoorOpen) == 'function' then pcall(SetVehicleDoorOpen, veh, d, false, false)
				elseif not open and type(SetVehicleDoorShut) == 'function' then pcall(SetVehicleDoorShut, veh, d, false) end
			end
			notify(open and 'Puertas abiertas' or 'Puertas cerradas')
		end

		function Vehicle:toggleLock()
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			if type(GetVehicleDoorLockStatus) == 'function' and type(SetVehicleDoorsLocked) == 'function' then
				local cur = optionalNative('GetVehicleDoorLockStatus', 1, veh)
				local locked = (cur == 2 or cur == 3 or cur == 4)
				pcall(SetVehicleDoorsLocked, veh, locked and 1 or 2)
				notify(locked and 'Vehículo desbloqueado' or 'Vehículo bloqueado')
			end
		end

		function Vehicle:flipCurrent()
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			if type(SetVehicleOnGroundProperly) == 'function' then pcall(SetVehicleOnGroundProperly, veh) end
			notify('Vehículo enderezado')
		end

		function Vehicle:stopCurrent()
			local veh = self:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			if type(SetVehicleForwardSpeed) == 'function' then pcall(SetVehicleForwardSpeed, veh, 0.0) end
			notify('Vehículo frenado')
		end

		function Vehicle:update(blocked)
			local _, now = C.frame()
			local veh = self:currentVeh()
			local ped = type(PlayerPedId) == 'function' and optionalNative('PlayerPedId', 0) or 0

			if ped ~= 0 and type(SetPedCanBeKnockedOffVehicle) == 'function' then
				pcall(SetPedCanBeKnockedOffVehicle, ped, self.phys.noFallBike and 1 or 0)
			end

			if veh == 0 or not self:hasDriverControl(veh) then return end

			-- RGB Rainbow Paint
			if self.lsc.rainbowPaint and type(SetVehicleCustomPrimaryColour) == 'function' then
				local rgb = ColorMath.hslToRgb((now * 0.00018) % 1, 0.92, 0.50)
				local r, g, b = math.floor(rgb[1] * 255), math.floor(rgb[2] * 255), math.floor(rgb[3] * 255)
				pcall(SetVehicleCustomPrimaryColour, veh, r, g, b)
				if type(SetVehicleCustomSecondaryColour) == 'function' then
					pcall(SetVehicleCustomSecondaryColour, veh, r, g, b)
				end
			end

			-- RGB Rainbow Neon
			if self.lsc.rainbowNeon and self.lsc.neonEnabled and type(SetVehicleNeonLightsColour) == 'function' then
				local rgb = ColorMath.hslToRgb(((now * 0.00028) + 0.33) % 1, 0.96, 0.54)
				pcall(SetVehicleNeonLightsColour, veh, math.floor(rgb[1] * 255), math.floor(rgb[2] * 255), math.floor(rgb[3] * 255))
			end

			-- Auto-Repair
			if self.phys.autoRepair and type(GetVehicleBodyHealth) == 'function' and type(SetVehicleFixed) == 'function' then
				local bh = tonumber(optionalNative('GetVehicleBodyHealth', 1000, veh)) or 1000
				local eh = tonumber(optionalNative('GetVehicleEngineHealth', 1000, veh)) or 1000
				if bh < 995 or eh < 995 then
					pcall(SetVehicleFixed, veh)
					if type(SetVehicleDeformationFixed) == 'function' then pcall(SetVehicleDeformationFixed, veh) end
				end
			end

			-- Auto-Flip
			if self.phys.autoFlip and type(IsEntityUpsidedown) == 'function' and optionalNative('IsEntityUpsidedown', false, veh) then
				if type(SetVehicleOnGroundProperly) == 'function' then pcall(SetVehicleOnGroundProperly, veh) end
			end

			-- Drift mode
			if type(SetVehicleReduceGrip) == 'function' then
				pcall(SetVehicleReduceGrip, veh, self.phys.driftMode == true)
			end

			-- Downforce / ground glue
			if self.phys.downforce and type(ApplyForceToEntity) == 'function' and type(IsVehicleOnAllWheels) == 'function' then
				if optionalNative('IsVehicleOnAllWheels', false, veh) then
					pcall(ApplyForceToEntity, veh, 1, 0.0, 0.0, -0.35, 0.0, 0.0, 0.0, 0, true, true, true, false, true)
				end
			end

			-- Horn Boost (E / Horn control 86)
			if self.phys.hornBoost and not blocked and type(IsControlPressed) == 'function' and optionalNative('IsControlPressed', false, 0, 86) then
				if now - self.lastBoostAt >= 30 and type(GetEntitySpeed) == 'function' and type(SetVehicleForwardSpeed) == 'function' then
					self.lastBoostAt = now
					local cur = tonumber(optionalNative('GetEntitySpeed', 0, veh)) or 0
					local addMs = (self.phys.hornBoostPower or 35) / 3.6
					pcall(SetVehicleForwardSpeed, veh, cur + addMs * 0.25)
				end
			end
		end

		-- Crystal Glass Vehicle Speedometer HUD (drawn ONLY when driving!)
		function Vehicle:drawSpeedometer()
			if not self.hud.speedo then return end
			local veh = self:currentVeh()
			if veh == 0 then return end
			local dt, now, sw, sh = C.frame()
			local pal = C.CrystalThemes.live or C.CrystalThemes:update()

			local rawMs = tonumber(optionalNative('GetEntitySpeed', 0, veh)) or 0
			local mult = self.hud.useMph and 2.23694 or 3.6
			local spd = rawMs * mult
			self.speedSmooth = self.speedSmooth + (spd - self.speedSmooth) * math.min(1, dt * 14)
			local gear = optionalNative('GetVehicleCurrentGear', 0, veh)
			local engHp = vClamp((tonumber(optionalNative('GetVehicleEngineHealth', 1000, veh)) or 1000) / 1000, 0, 1)
			local rpm = vClamp(tonumber(optionalNative('GetVehicleCurrentRpm', 0.2, veh)) or 0.2, 0, 1)

			local w, h = 192, 68
			local x, y = sw - w - 22, sh - h - 22
			if V4.HUD and V4.HUD.resolvePos then
				x, y = V4.HUD:resolvePos('speedo', x, y, w, h, 'SPEEDO')
			end
			local base = U.settings.blur and pal.glassDark or pal.glassLight
			local op = vClamp((U.settings.panelOpacity or 90) / 100, 0.35, 0.96)

			B.DrawRectFilled(x, y, w, h, base[1], base[2], base[3], op * 0.92, 12)
			B.DrawRect(x, y, w, h, pal.border[1], pal.border[2], pal.border[3], 0.30, 1, 12)
			B.DrawLine(x + 12, y + 1, x + w - 12, y + 1, pal.rim[1], pal.rim[2], pal.rim[3], 0.32, 1)

			local spdTxt = string.format('%03d', math.floor(self.speedSmooth + 0.5))
			B.DrawText(x + 16, y + 10, spdTxt, 28, pal.rim[1], pal.rim[2], pal.rim[3], 1, 'bold')
			local unit = self.hud.useMph and 'MPH' or 'KM/H'
			B.DrawText(x + 86, y + 26, unit, 9.5, pal.soft[1], pal.soft[2], pal.soft[3], 0.92, 'bold')

			-- Gear badge
			local gTxt = (gear == 0) and 'R' or tostring(gear)
			B.DrawRectFilled(x + w - 42, y + 12, 28, 26, pal.accent[1], pal.accent[2], pal.accent[3], 0.26, 6)
			B.DrawRect(x + w - 42, y + 12, 28, 26, pal.soft[1], pal.soft[2], pal.soft[3], 0.48, 1, 6)
			local gw = B.textWidth(gTxt, 13, 'bold')
			B.DrawText(x + w - 28 - gw * 0.5, y + 16, gTxt, 13, pal.rim[1], pal.rim[2], pal.rim[3], 1, 'bold')

			-- RPM bar
			local bx, bw = x + 16, w - 32
			B.DrawRectFilled(bx, y + 48, bw, 4.5, 0.16, 0.15, 0.24, 0.85, 2)
			local rCol = rpm > 0.85 and {1, 0.28, 0.38} or pal.accent
			B.DrawRectFilled(bx, y + 48, bw * rpm, 4.5, rCol[1], rCol[2], rCol[3], 1, 2)

			-- Engine health micro-bar
			B.DrawRectFilled(bx, y + 57, bw, 2.5, 0.08, 0.08, 0.12, 0.8, 1)
			B.DrawRectFilled(bx, y + 57, bw * engHp, 2.5, 1 - engHp, engHp, 0.28, 0.95, 1)
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_06_player_world_pro.lua (495L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 6: PLAYER PRO, WORLD & TELEPORT ATLAS
		--   - Player Pro: Run/Swim Speed, Underwater Breath, Never Wanted, Anti-Headshot,
		--     Auto-Heal, Auto-Armor, Auto-Clean, Granular Proofs Manager (with restore),
		--     12 Scenarios/Emotes, 16 Ped Model Changer + Restore Original
		--   - World Controller: Local Clock Override, 12 Weathers, Gravity Levels,
		--     City Blackout, Traffic & Ped Density, Night/Thermal Vision, Timecycles,
		--     Area Cleaner (Vehicles/Peds/Objects)
		--   - Teleport Atlas: 40 curated GTA V coordinates across 6 categories +
		--     Map Waypoint TP (multi-step ground-Z probe), Nudge Forward/Up, Return.
		-- =========================================================================

		local U, Services, Bypass = C.U, C.Services, C.Bypass
		local optionalNative, vClamp, notify = C.optionalNative, C.vClamp, C.notify
		local V4 = C.V4

		-- =========================================================================
		-- PLAYER PRO MODS
		-- =========================================================================
		local Player = {
			mods = {
				runSpeed = 10,       -- /10 -> 1.0x..1.5x native + smooth boost up to 2.5x
				swimSpeed = 10,      -- /10 -> 1.0x..1.5x
				unlimitedBreath = false,
				neverWanted = false,
				antiHeadshot = false,
				autoHeal = false,
				autoHealPct = 50,
				autoArmor = false,
				autoArmorPct = 50,
				autoClean = false,
			},
			proofs = {
				bullet = false,
				fire = false,
				explosion = false,
				collision = false,
				melee = false,
			},
			originalModel = nil,
			ownedProofs = nil,
			ownedRun = false,
			ownedSwim = false,
			ownedWanted = false,
			ownedHeadshot = false,
			nextAutoTick = 0,
		}
		V4.Player = Player

		Player.scenarios = {
			{'Sit / Relax', 'WORLD_HUMAN_SEAT_WALL'},
			{'Smoke', 'WORLD_HUMAN_SMOKING'},
			{'Drink Coffee', 'WORLD_HUMAN_DRINKING'},
			{'Clipboard', 'WORLD_HUMAN_CLIPBOARD'},
			{'Guard Idle', 'WORLD_HUMAN_GUARD_STAND'},
			{'Lean Wall', 'WORLD_HUMAN_LEANING'},
			{'Binoculars', 'WORLD_HUMAN_BINOCULARS'},
			{'Pushups', 'WORLD_HUMAN_PUSH_UPS'},
			{'Situps', 'WORLD_HUMAN_SIT_UPS'},
			{'Yoga', 'WORLD_HUMAN_YOGA'},
			{'Cheer', 'WORLD_HUMAN_CHEERING'},
			{'Phone', 'WORLD_HUMAN_STAND_MOBILE'},
		}

		Player.pedModels = {
			{'SWAT Officer', 's_m_y_swat_01'},
			{'FIB Agent', 's_m_m_fiboffice_01'},
			{'Police Officer', 's_m_y_cop_01'},
			{'Marine', 's_m_y_marine_03'},
			{'Security', 's_m_m_security_01'},
			{'Paramedic', 's_m_m_paramedic_01'},
			{'Firefighter', 's_m_y_fireman_01'},
			{'Pilot', 's_m_m_pilot_02'},
			{'Business Man', 'a_m_y_business_02'},
			{'Business Woman', 'a_f_y_business_01'},
			{'Hipster', 'a_m_y_hipster_01'},
			{'Biker', 'g_m_y_lost_01'},
			{'Clown', 's_m_y_clown_01'},
			{'Astronaut', 's_m_m_movspace_01'},
			{'Alien', 's_m_m_movalien_01'},
			{'Zombie', 'u_m_y_zombie_01'},
		}

		function Player:playScenario(scen)
			if type(PlayerPedId) ~= 'function' or type(TaskStartScenarioInPlace) ~= 'function' then
				notify('Nativa de escenario no disponible')
				return
			end
			pcall(TaskStartScenarioInPlace, optionalNative('PlayerPedId', 0), scen, 0, true)
			notify('Escenario iniciado')
		end

		function Player:stopScenario()
			if type(PlayerPedId) == 'function' and type(ClearPedTasks) == 'function' then
				pcall(ClearPedTasks, optionalNative('PlayerPedId', 0))
				notify('Animación detenida')
			end
		end

		function Player:changeModel(modelName)
			if type(SetPlayerModel) ~= 'function' or type(PlayerId) ~= 'function' then
				notify('SetPlayerModel no disponible')
				return
			end
			if not self.originalModel and type(PlayerPedId) == 'function' and type(GetEntityModel) == 'function' then
				self.originalModel = optionalNative('GetEntityModel', nil, optionalNative('PlayerPedId', 0))
			end
			Services:loadModel(modelName, function(hash)
				local me = optionalNative('PlayerId', 0)
				pcall(SetPlayerModel, me, hash)
				if type(SetPedDefaultComponentVariation) == 'function' then
					pcall(SetPedDefaultComponentVariation, optionalNative('PlayerPedId', 0))
				end
				notify('Modelo cambiado: ' .. modelName)
			end)
		end

		function Player:restoreModel()
			if not self.originalModel then notify('Sin modelo original guardado'); return end
			if type(RequestModel) ~= 'function' or type(SetPlayerModel) ~= 'function' then return end
			local h = self.originalModel
			pcall(RequestModel, h)
			local me = optionalNative('PlayerId', 0)
			if type(HasModelLoaded) == 'function' and optionalNative('HasModelLoaded', false, h) then
				pcall(SetPlayerModel, me, h)
				self.originalModel = nil
				notify('Skin original restaurada')
			else
				notify('Cargando skin original, pulsa de nuevo')
			end
		end

		function Player:update()
			local _, now = C.frame()
			if type(PlayerPedId) ~= 'function' or type(PlayerId) ~= 'function' then return end
			local ped = optionalNative('PlayerPedId', 0)
			local me = optionalNative('PlayerId', 0)
			if not ped or ped == 0 then return end
			local m = self.mods

			-- Run speed
			local rs = (m.runSpeed or 10) / 10
			if rs > 1.0 and type(SetRunSprintMultiplierForPlayer) == 'function' then
				pcall(SetRunSprintMultiplierForPlayer, me, vClamp(rs, 1.0, 1.49))
				self.ownedRun = true
			elseif self.ownedRun and type(SetRunSprintMultiplierForPlayer) == 'function' then
				pcall(SetRunSprintMultiplierForPlayer, me, 1.0)
				self.ownedRun = false
			end

			-- Swim speed
			local ss = (m.swimSpeed or 10) / 10
			if ss > 1.0 and type(SetSwimMultiplierForPlayer) == 'function' then
				pcall(SetSwimMultiplierForPlayer, me, vClamp(ss, 1.0, 1.49))
				self.ownedSwim = true
			elseif self.ownedSwim and type(SetSwimMultiplierForPlayer) == 'function' then
				pcall(SetSwimMultiplierForPlayer, me, 1.0)
				self.ownedSwim = false
			end

			-- Underwater breath
			if m.unlimitedBreath then
				if type(SetPedMaxTimeUnderwater) == 'function' then pcall(SetPedMaxTimeUnderwater, ped, 999.0) end
				if type(SetEnableScuba) == 'function' then pcall(SetEnableScuba, ped, true) end
			end

			-- Never wanted
			if m.neverWanted then
				if type(ClearPlayerWantedLevel) == 'function' then pcall(ClearPlayerWantedLevel, me) end
				if type(SetMaxWantedLevel) == 'function' then pcall(SetMaxWantedLevel, 0) end
				self.ownedWanted = true
			elseif self.ownedWanted and type(SetMaxWantedLevel) == 'function' then
				pcall(SetMaxWantedLevel, 5)
				self.ownedWanted = false
			end

			-- Anti-headshot
			if m.antiHeadshot and type(SetPedSuffersCriticalHits) == 'function' then
				pcall(SetPedSuffersCriticalHits, ped, false)
				self.ownedHeadshot = true
			elseif self.ownedHeadshot and type(SetPedSuffersCriticalHits) == 'function' then
				pcall(SetPedSuffersCriticalHits, ped, true)
				self.ownedHeadshot = false
			end

			-- Granular proofs
			local anyProof = self.proofs.bullet or self.proofs.fire or self.proofs.explosion or self.proofs.collision or self.proofs.melee
			if anyProof and type(SetEntityProofs) == 'function' then
				if not self.ownedProofs and type(GetEntityProofs) == 'function' then
					local ok, b, f, e, c, ml, s, p7, d = pcall(GetEntityProofs, ped)
					if ok then self.ownedProofs = {b, f, e, c, ml, s, p7, d} end
				end
				pcall(SetEntityProofs, ped,
					self.proofs.bullet, self.proofs.fire, self.proofs.explosion,
					self.proofs.collision, self.proofs.melee, false, false, false)
			elseif self.ownedProofs and type(SetEntityProofs) == 'function' then
				pcall(SetEntityProofs, ped, table.unpack(self.ownedProofs))
				self.ownedProofs = nil
			end

			-- Throttled auto-heal / auto-armor / auto-clean
			if now >= self.nextAutoTick then
				self.nextAutoTick = now + 400
				if m.autoHeal and type(GetEntityHealth) == 'function' and type(GetEntityMaxHealth) == 'function' and type(SetEntityHealth) == 'function' then
					if not optionalNative('IsEntityDead', false, ped) then
						local hp = optionalNative('GetEntityHealth', 200, ped)
						local mx = optionalNative('GetEntityMaxHealth', 200, ped)
						local base = mx > 100 and 100 or 0
						local pct = (hp - base) / math.max(1, mx - base) * 100
						if pct < (m.autoHealPct or 50) then pcall(SetEntityHealth, ped, mx) end
					end
				end
				if m.autoArmor and type(GetPedArmour) == 'function' and type(SetPedArmour) == 'function' then
					local ar = optionalNative('GetPedArmour', 0, ped)
					if ar < (m.autoArmorPct or 50) then pcall(SetPedArmour, ped, 100) end
				end
				if m.autoClean and type(ClearPedBloodDamage) == 'function' then
					pcall(ClearPedBloodDamage, ped)
				end
			end
		end

		function Player:restore()
			if type(PlayerId) == 'function' then
				local me = optionalNative('PlayerId', 0)
				if self.ownedRun and type(SetRunSprintMultiplierForPlayer) == 'function' then pcall(SetRunSprintMultiplierForPlayer, me, 1.0) end
				if self.ownedSwim and type(SetSwimMultiplierForPlayer) == 'function' then pcall(SetSwimMultiplierForPlayer, me, 1.0) end
				if self.ownedWanted and type(SetMaxWantedLevel) == 'function' then pcall(SetMaxWantedLevel, 5) end
				self.ownedRun, self.ownedSwim, self.ownedWanted = false, false, false
			end
			if type(PlayerPedId) == 'function' then
				local ped = optionalNative('PlayerPedId', 0)
				if ped ~= 0 then
					if self.ownedHeadshot and type(SetPedSuffersCriticalHits) == 'function' then pcall(SetPedSuffersCriticalHits, ped, true) end
					if self.ownedProofs and type(SetEntityProofs) == 'function' then pcall(SetEntityProofs, ped, table.unpack(self.ownedProofs)) end
				end
				self.ownedHeadshot, self.ownedProofs = false, nil
			end
		end

		-- =========================================================================
		-- WORLD CONTROLLER (Clock, Weather, Gravity, Blackout, Density, Vision)
		-- =========================================================================
		local World = {
			clockOverride = false,
			hour = 12,
			minute = 0,
			weatherIdx = 1,
			weatherLocked = false,
			gravityIdx = 1,       -- 1=Normal, 2=Moon, 3=Low, 4=Zero-G
			blackout = false,
			trafficDensity = 100, -- %
			pedDensity = 100,     -- %
			nightVision = false,
			thermalVision = false,
			timecycleIdx = 1,
			ownedBlackout = false,
			ownedGravity = false,
			ownedNV = false,
			ownedTV = false,
			ownedTC = false,
			cleanRange = 60,
		}
		V4.World = World

		World.weathers = {'EXTRASUNNY', 'CLEAR', 'CLOUDS', 'OVERCAST', 'SMOG', 'FOGGY', 'RAIN', 'THUNDER', 'CLEARING', 'SNOW', 'BLIZZARD', 'HALLOWEEN'}
		World.gravityNames = {'Normal (9.8)', 'Moon (Low)', 'Float (Very Low)', 'Zero-G'}
		World.timecycles = {'None', 'cinema', 'hud_def_desat_Trevor', 'rply_saturation', 'NG_filmic03', 'MP_corona_switch'}
		World.timecycleLabels = {'Off', 'Cinema', 'Cold Desat', 'Vivid Sat', 'Noir Film', 'Bloom Soft'}

		function World:setTimePreset(h, m)
			self.clockOverride = true
			self.hour = h
			self.minute = m or 0
			if type(NetworkOverrideClockTime) == 'function' then
				pcall(NetworkOverrideClockTime, self.hour, self.minute, 0)
			end
			notify(string.format('Hora local: %02d:%02d', self.hour, self.minute))
		end

		function World:applyWeather()
			local w = self.weathers[self.weatherIdx or 1] or 'CLEAR'
			if type(SetWeatherTypeNowPersist) == 'function' then pcall(SetWeatherTypeNowPersist, w)
			elseif type(SetWeatherTypeNow) == 'function' then pcall(SetWeatherTypeNow, w) end
			notify('Clima local: ' .. w)
		end

		function World:clearNearby(kind)
			if type(GetGamePool) ~= 'function' or type(PlayerPedId) ~= 'function' or type(DeleteEntity) ~= 'function' then
				notify('Nativas de limpieza no disponibles')
				return
			end
			local myPed = optionalNative('PlayerPedId', 0)
			local myPos = optionalNative('GetEntityCoords', nil, myPed)
			if not myPos then return end
			local myVeh = optionalNative('GetVehiclePedIsIn', 0, myPed, false)
			local poolName = (kind == 'vehicles') and 'CVehicle' or ((kind == 'peds') and 'CPed' or 'CObject')
			local ok, pool = pcall(GetGamePool, poolName)
			if not ok or type(pool) ~= 'table' then return end
			local r2 = (self.cleanRange or 60) ^ 2
			local removed = 0
			for _, ent in ipairs(pool) do
				if ent ~= 0 and ent ~= myPed and ent ~= myVeh and optionalNative('DoesEntityExist', false, ent) then
					local skip = (kind == 'peds' and type(IsPedAPlayer) == 'function' and optionalNative('IsPedAPlayer', false, ent))
					if not skip then
						local p = optionalNative('GetEntityCoords', nil, ent)
						if p then
							local dx, dy, dz = p.x - myPos.x, p.y - myPos.y, p.z - myPos.z
							if dx * dx + dy * dy + dz * dz <= r2 then
								pcall(SetEntityAsMissionEntity, ent, true, true)
								pcall(DeleteEntity, ent)
								removed = removed + 1
							end
						end
					end
				end
			end
			notify(string.format('Limpiados %d %s (%dm)', removed, kind, self.cleanRange or 60))
		end

		function World:update()
			if self.clockOverride and type(NetworkOverrideClockTime) == 'function' then
				pcall(NetworkOverrideClockTime, self.hour or 12, self.minute or 0, 0)
			end
			if self.weatherLocked and type(SetWeatherTypeNowPersist) == 'function' then
				pcall(SetWeatherTypeNowPersist, self.weathers[self.weatherIdx or 1] or 'CLEAR')
			end
			if self.gravityIdx and self.gravityIdx > 1 and type(SetGravityLevel) == 'function' then
				pcall(SetGravityLevel, vClamp(self.gravityIdx - 1, 0, 3))
				self.ownedGravity = true
			elseif self.ownedGravity and type(SetGravityLevel) == 'function' then
				pcall(SetGravityLevel, 0)
				self.ownedGravity = false
			end
			if self.blackout and type(SetArtificialLightsState) == 'function' then
				pcall(SetArtificialLightsState, true)
				self.ownedBlackout = true
			elseif self.ownedBlackout and type(SetArtificialLightsState) == 'function' then
				pcall(SetArtificialLightsState, false)
				self.ownedBlackout = false
			end
			if self.trafficDensity < 100 then
				local d = vClamp(self.trafficDensity / 100, 0, 1)
				if type(SetVehicleDensityMultiplierThisFrame) == 'function' then pcall(SetVehicleDensityMultiplierThisFrame, d) end
				if type(SetParkedVehicleDensityMultiplierThisFrame) == 'function' then pcall(SetParkedVehicleDensityMultiplierThisFrame, d) end
			end
			if self.pedDensity < 100 then
				local d = vClamp(self.pedDensity / 100, 0, 1)
				if type(SetPedDensityMultiplierThisFrame) == 'function' then pcall(SetPedDensityMultiplierThisFrame, d) end
				if type(SetScenarioPedDensityMultiplierThisFrame) == 'function' then pcall(SetScenarioPedDensityMultiplierThisFrame, d, d) end
			end
			if self.nightVision and type(SetNightvision) == 'function' then
				pcall(SetNightvision, true); self.ownedNV = true
			elseif self.ownedNV and type(SetNightvision) == 'function' then
				pcall(SetNightvision, false); self.ownedNV = false
			end
			if self.thermalVision and type(SetSeethrough) == 'function' then
				pcall(SetSeethrough, true); self.ownedTV = true
			elseif self.ownedTV and type(SetSeethrough) == 'function' then
				pcall(SetSeethrough, false); self.ownedTV = false
			end
			if self.timecycleIdx > 1 and type(SetTimecycleModifier) == 'function' then
				pcall(SetTimecycleModifier, self.timecycles[self.timecycleIdx])
				self.ownedTC = true
			elseif self.ownedTC and type(ClearTimecycleModifier) == 'function' then
				pcall(ClearTimecycleModifier)
				self.ownedTC = false
			end
		end

		function World:restore()
			if self.ownedGravity and type(SetGravityLevel) == 'function' then pcall(SetGravityLevel, 0); self.ownedGravity = false end
			if self.ownedBlackout and type(SetArtificialLightsState) == 'function' then pcall(SetArtificialLightsState, false); self.ownedBlackout = false end
			if self.ownedNV and type(SetNightvision) == 'function' then pcall(SetNightvision, false); self.ownedNV = false end
			if self.ownedTV and type(SetSeethrough) == 'function' then pcall(SetSeethrough, false); self.ownedTV = false end
			if self.ownedTC and type(ClearTimecycleModifier) == 'function' then pcall(ClearTimecycleModifier); self.ownedTC = false end
		end

		-- =========================================================================
		-- TELEPORT ATLAS (40 Curated GTA V Locations + Smart Waypoint TP)
		-- =========================================================================
		local Teleport = {
			catIdx = 1,
			lastPos = nil,
		}
		V4.Teleport = Teleport

		Teleport.categories = {'City', 'Airports', 'North', 'Services', 'Shops', 'Islands'}
		Teleport.locations = {
			City = {
				{'Legion Square', 195.17, -933.77, 30.68},
				{'Maze Bank Tower Roof', -75.01, -818.21, 326.17},
				{'Diamond Casino', 924.21, 46.72, 81.10},
				{'Eclipse Towers', -773.40, 311.50, 85.70},
				{'Del Perro Pier', -1850.12, -1231.75, 13.01},
				{'Vespucci Beach', -1382.89, -1387.71, 4.30},
				{'Vinewood Sign', 711.36, 1198.13, 348.52},
				{'Observatory', -425.40, 1123.60, 325.85},
			},
			Airports = {
				{'LSIA Terminal', -1034.6, -2733.6, 13.8},
				{'LSIA Runway', -1336.0, -3044.0, 13.9},
				{'Fort Zancudo Gate', -1591.2, 2799.2, 16.9},
				{'Fort Zancudo Tower', -2358.1, 3249.7, 101.4},
				{'Sandy Shores Airfield', 1747.0, 3273.7, 41.1},
				{'McKenzie Airfield', 2121.7, 4796.3, 41.1},
				{'Helipad LSIA', -1146.5, -2864.2, 13.9},
			},
			North = {
				{'Mount Chiliad Peak', 501.77, 5604.85, 797.91},
				{'Paleto Bay', -275.52, 6228.56, 31.49},
				{'Sandy Shores', 1853.8, 3687.4, 34.2},
				{'Grapeseed', 1692.2, 4924.8, 42.1},
				{'Harmony', 553.8, 2673.4, 42.1},
				{'Altruist Camp', -1170.8, 4926.6, 224.2},
				{'Mount Josiah', -1571.6, 4480.8, 520.2},
			},
			Services = {
				{'Mission Row PD', 428.23, -984.28, 30.71},
				{'Sandy Shores PD', 1853.2, 3686.5, 34.26},
				{'Paleto PD', -448.2, 6008.2, 31.71},
				{'Pillbox Hospital', 298.6, -584.5, 43.26},
				{'Central LS Medical', 340.5, -1394.6, 32.51},
				{'Bolingbroke Prison', 1845.9, 2585.8, 45.67},
			},
			Shops = {
				{'LS Customs Central', -365.4, -131.8, 38.68},
				{'LS Customs Airport', -1145.9, -1991.1, 13.16},
				{'Bennys Motorworks', -205.6, -1307.9, 31.29},
				{'Ammu-Nation Pillbox', 21.8, -1107.2, 29.80},
				{'Pacific Standard Bank', 235.2, 216.8, 106.28},
				{'Ponsonbys Rockford', -710.1, -153.1, 37.41},
			},
			Islands = {
				{'Cayo Perico Dock', 4961.9, -5177.2, 2.4},
				{'Cayo Perico Compound', 5044.5, -5798.2, 15.8},
				{'Aircraft Carrier', 3082.3, -4717.1, 15.2},
				{'North Yankton', 3217.6, -4834.8, 111.8},
				{'Pacific Bluffs Pier', -3426.6, 967.7, 8.3},
				{'Chumash Pier', -3193.5, 1102.9, 20.8},
			},
		}

		function Teleport:go(x, y, z, label)
			if type(PlayerPedId) == 'function' then
				local cur = optionalNative('GetEntityCoords', nil, optionalNative('PlayerPedId', 0))
				if cur and cur.x then self.lastPos = {x = cur.x, y = cur.y, z = cur.z} end
			end
			if V4.Online then
				if V4.Online:teleportCoords(x, y, z) then
					notify('TP: ' .. tostring(label or 'Destino'))
				end
			end
		end

		function Teleport:goBack()
			if not self.lastPos then notify('Sin posición previa'); return end
			local p = self.lastPos
			self:go(p.x, p.y, p.z, 'Posición previa')
		end

		function Teleport:nudge(fwdDist, upDist)
			if type(PlayerPedId) ~= 'function' or type(GetOffsetFromEntityInWorldCoords) ~= 'function' then return end
			local ped = optionalNative('PlayerPedId', 0)
			local veh = optionalNative('GetVehiclePedIsIn', 0, ped, false)
			local ent = (veh and veh ~= 0) and veh or ped
			local dest = optionalNative('GetOffsetFromEntityInWorldCoords', nil, ent, 0.0, fwdDist + 0.0, upDist + 0.0)
			if dest then self:go(dest.x, dest.y, dest.z, 'Nudge') end
		end

		function Teleport:toWaypoint()
			if type(GetFirstBlipInfoId) ~= 'function' or type(DoesBlipExist) ~= 'function' or type(GetBlipInfoIdCoord) ~= 'function' then
				notify('Nativas de waypoint no disponibles')
				return
			end
			local blip = optionalNative('GetFirstBlipInfoId', 0, 8)
			if not blip or blip == 0 or not optionalNative('DoesBlipExist', false, blip) then
				notify('Coloca un marcador en el mapa primero')
				return
			end
			local c = optionalNative('GetBlipInfoIdCoord', nil, blip)
			if not c or not c.x then return end
			local z = 30.0
			if type(GetGroundZFor_3dCoord) == 'function' then
				for tryZ = 950, 0, -50 do
					if type(RequestCollisionAtCoord) == 'function' then pcall(RequestCollisionAtCoord, c.x, c.y, tryZ + 0.0) end
					local ok, found, gz = pcall(GetGroundZFor_3dCoord, c.x, c.y, tryZ + 0.0, false)
					if ok and found and type(gz) == 'number' and gz > -100 then
						z = gz + 1.5
						break
					end
				end
			end
			self:go(c.x, c.y, z, 'Waypoint')
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_07_ham_bypasses_scripting_pro.lua (231L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 7: HAM PROTECTIONS & SERVER INSPECTOR
		-- Strictly uses verified functions from the supplied docs.ham.cx API:
		--   - HamProt: camBypass, spoofTeleport, spoofAllVisible, antiTeleport,
		--     speedSpoof, antiBlockControl, pedSpoof, spectatorMode, disableWeather,
		--     lockEventLogger / unlockEventLogger (restores all owned states on unload)
		--   - Inspector: Server Overview, Resource Browser ([SAFE]/[INJ]),
		--     Anti-Cheat Scanner, Events & StateBags Browser, Clipboard Lua Runner.
		-- =========================================================================

		local H, S, Services, Bypass = C.H, C.S, C.Services, C.Bypass
		local notify = C.notify
		local V4 = C.V4

		-- =========================================================================
		-- HAM NATIVE PROTECTIONS
		-- =========================================================================
		local HamProt = {
			state = {
				camBypass = false,
				spoofTeleport = false,
				spoofAllVisible = false,
				antiTeleport = false,
				speedSpoof = false,
				antiBlockControl = false,
				pedSpoof = false,
				spectatorMode = false,
				disableWeather = false,
				lockEvents = false,
			},
			owned = {},
		}
		V4.HamProt = HamProt

		function HamProt:available(fnName)
			return type(H[fnName]) == 'function'
		end

		function HamProt:toggle(key)
			local desired = not self.state[key]
			if key == 'lockEvents' then
				local fn = desired and 'lockEventLogger' or 'unlockEventLogger'
				if not self:available(fn) then
					notify('Ham.' .. fn .. ' no disponible')
					return
				end
				local ok, err = pcall(H[fn])
				if not ok then notify('Error: ' .. tostring(err)); return end
				self.state[key] = desired
				self.owned[key] = desired
				notify('Event Logger ' .. (desired and 'BLOQUEADO' or 'DESBLOQUEADO'))
				return
			end
			if not self:available(key) then
				notify('Ham.' .. key .. ' no disponible')
				return
			end
			local ok, err = pcall(H[key], desired)
			if not ok then notify('Ham.' .. key .. ': ' .. tostring(err)); return end
			self.state[key] = desired
			self.owned[key] = true
			notify(key .. (desired and ' ON' or ' OFF'))
		end

		function HamProt:cleanup()
			for key, wasOwned in pairs(self.owned) do
				if wasOwned and self.state[key] then
					if key == 'lockEvents' then
						if self:available('unlockEventLogger') then pcall(H.unlockEventLogger) end
					elseif self:available(key) then
						pcall(H[key], false)
					end
					self.state[key] = false
				end
			end
		end

		-- =========================================================================
		-- SERVER & RESOURCE INSPECTOR
		-- =========================================================================
		local Inspector = {
			resources = {},
			safeSet = {},
			injSet = {},
			events = {},
			stateBags = {},
			antiCheats = {},
			lastScanAt = 0,
			filterMode = 1, -- 1=All, 2=Safe, 3=Injectable
			pageOffset = 0,
			pageSize = 18,
		}
		V4.Inspector = Inspector

		local function safeHamCall(name)
			if type(H[name]) ~= 'function' then return nil end
			local ok, val = pcall(H[name])
			if ok then return val end
			return nil
		end

		function Inspector:refresh()
			local res = safeHamCall('getResources')
			self.resources = type(res) == 'table' and res or {}

			self.safeSet = {}
			local sf = safeHamCall('getSafeResources')
			if type(sf) == 'table' then
				for _, nm in ipairs(sf) do self.safeSet[tostring(nm)] = true end
			end

			self.injSet = {}
			local ij = safeHamCall('getInjectableResources')
			if type(ij) == 'table' then
				for _, nm in ipairs(ij) do self.injSet[tostring(nm)] = true end
			end

			local ac = safeHamCall('getAntiCheats')
			self.antiCheats = type(ac) == 'table' and ac or {}

			local ev = safeHamCall('getAllEvents')
			self.events = type(ev) == 'table' and ev or {}

			local sb = safeHamCall('getAllStateBags')
			self.stateBags = type(sb) == 'table' and sb or {}

			self.lastScanAt = os and os.time and os.time() or 1
			notify(string.format('Escaneo: %d recursos, %d AC, %d eventos', #self.resources, #self.antiCheats, #self.events))
		end

		function Inspector:getOverview()
			return {
				user = tostring(safeHamCall('getName') or '-'),
				discord = tostring(safeHamCall('getDiscordName') or '-'),
				hostname = tostring(safeHamCall('getServerHostname') or '-'),
				endpoint = tostring(safeHamCall('getServerEndpoint') or '-'),
				totalRes = #self.resources,
				safeRes = (function()
					local n = 0; for _ in pairs(self.safeSet) do n = n + 1 end; return n
				end)(),
				injRes = (function()
					local n = 0; for _ in pairs(self.injSet) do n = n + 1 end; return n
				end)(),
				acCount = #self.antiCheats,
				evCount = #self.events,
				sbCount = #self.stateBags,
			}
		end

		function Inspector:filteredResources()
			local out = {}
			local f = self.filterMode or 1
			for _, nm in ipairs(self.resources) do
				local s = tostring(nm)
				local isSafe = self.safeSet[s] == true
				local isInj = self.injSet[s] == true
				if f == 1 or (f == 2 and isSafe) or (f == 3 and isInj) then
					local tag = isInj and 'INJ' or (isSafe and 'SAFE' or '')
					out[#out + 1] = {name = s, tag = tag}
				end
			end
			table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
			return out
		end

		function Inspector:copyServerReport()
			local ov = self:getOverview()
			local lines = {
				'=== K0 Ham Server Report ===',
				'User: ' .. ov.user .. ' (' .. ov.discord .. ')',
				'Server: ' .. ov.hostname,
				'Endpoint: ' .. ov.endpoint,
				string.format('Resources: %d total | %d safe | %d injectable', ov.totalRes, ov.safeRes, ov.injRes),
				'Anti-Cheats: ' .. (#self.antiCheats > 0 and table.concat(self.antiCheats, ', ') or 'None detected'),
				'Events: ' .. tostring(ov.evCount) .. ' | StateBags: ' .. tostring(ov.sbCount),
			}
			if Bypass and Bypass.detected and #Bypass.detected > 0 then
				lines[#lines + 1] = 'Bypass AC Scan: ' .. table.concat(Bypass.detected, ', ')
			end
			if S.CopyToClipboard then
				pcall(S.CopyToClipboard, table.concat(lines, '\n'))
				notify('Reporte del servidor copiado')
			end
		end

		function Inspector:copyList(list, label)
			if not list or #list == 0 then notify('Lista vacía'); return end
			local out = {}
			for i = 1, math.min(300, #list) do
				out[#out + 1] = tostring(list[i])
			end
			if S.CopyToClipboard then
				pcall(S.CopyToClipboard, table.concat(out, '\n'))
				notify(label .. ' copiados (' .. #out .. ')')
			end
		end

		function Inspector:runClipboardLua()
			if type(H.getClipboard) ~= 'function' then
				notify('Ham.getClipboard no disponible')
				return
			end
			local okC, code = pcall(H.getClipboard)
			if not okC or type(code) ~= 'string' or code:match('^%s*$') then
				notify('Portapapeles vacío')
				return
			end
			if type(H.Execute) == 'function' then
				local okE, err = pcall(H.Execute, code)
				if okE then
					Services:log('Executed clipboard Lua (' .. #code .. ' bytes)')
					notify('Código ejecutado vía Ham.Execute')
				else
					Services:log('Execute error: ' .. tostring(err), 'error')
					notify('Error: ' .. tostring(err):sub(1, 50))
				end
				return
			end
			local fn, loadErr = load(code, 'clipboard')
			if not fn then
				notify('Error de sintaxis: ' .. tostring(loadErr):sub(1, 46))
				return
			end
			local okR, runErr = pcall(fn)
			if okR then
				Services:log('Executed local Lua (' .. #code .. ' bytes)')
				notify('Código ejecutado')
			else
				notify('Runtime error: ' .. tostring(runErr):sub(1, 46))
			end
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_08_hud_crosshair_themes_pro.lua (654L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 8: THEMES, BORDERS, CROSSHAIR & SEARCH
		--   - Extends CrystalThemes from 8 -> 12 curated palettes
		--   - Upgrades GlassFX.drawCard to honor borderStyle (1..4) & cornerRadius (4..18)
		--   - Pro Crosshair Engine: 5 styles (Cross/Dot/Circle/T-Shape/Dynamic),
		--     gap, size, thickness, outline, center dot, 7 colors + rainbow
		--   - Clean Optional HUD: FPS Pill (3 styles), Compass & Coords Tape,
		--     Keybinds Card, Tracked Player Mini-Pill (only when tracking!),
		--     Toast Progress Drain Bar
		--   - QuickSearch (Ctrl+F) covering ALL real v4 pages & actions
		-- =========================================================================

		local U, H, B, Panel = C.U, C.H, C.B, C.Panel
		local CrystalFX, CrystalThemes, GlassFX, VelvetAnim = C.CrystalFX, C.CrystalThemes, C.GlassFX, C.VelvetAnim
		local fill, outline, line, circle, text, width = C.fill, C.outline, C.line, C.circle, C.text, C.width
		local vClamp, clamp, notify, readInstantKey = C.vClamp, C.clamp, C.notify, C.readInstantKey
		local V4 = C.V4

		-- Initialize v4 CrystalFX keys cleanly
		do
			local defs = {
				borderStyle = 1,   -- 1=Hairline, 2=Neon Glow, 3=Double Prism, 4=Minimal
				cornerRadius = 12, -- 4..18
				keybindHud = true,
				keybindDock = 1,   -- 1=Top Left, 2=Top Right, 3=Bottom Left
				compassHud = false,
				fpsPillStyle = 1,  -- 1=Crystal Pill, 2=Minimal, 3=Sparkline
				toastProgress = true,
				searchHint = true,
				accentGlow = 100,
			}
			for k, v in pairs(defs) do
				if CrystalFX[k] == nil then CrystalFX[k] = v end
			end
		end

		-- Extend CrystalThemes to 12 curated palettes
		do
			local extra = {
				{
					name = 'Sakura Glass',
					accent = {.97, .46, .74}, soft = {1.00, .78, .90},
					glowA = {.96, .42, .72}, glowB = {.78, .52, .98}, glowC = {1.00, .64, .76},
					glassDark = {.062, .038, .058}, glassLight = {.098, .062, .090},
					pillBase = {.54, .28, .44}, pillGradL = {.96, .48, .76}, pillGradR = {.30, .16, .28},
					border = {.98, .76, .89}, rim = {1.00, .93, .97},
					bar = {1.00, .62, .84}, prog = {.97, .46, .74}, dim = {.76, .64, .72},
				},
				{
					name = 'Cyber Lime',
					accent = {.52, .98, .18}, soft = {.80, 1.00, .58},
					glowA = {.46, .96, .16}, glowB = {.18, .86, .64}, glowC = {.78, 1.00, .24},
					glassDark = {.034, .056, .032}, glassLight = {.058, .090, .052},
					pillBase = {.28, .52, .16}, pillGradL = {.52, .98, .18}, pillGradR = {.16, .28, .12},
					border = {.76, .98, .58}, rim = {.94, 1.00, .86},
					bar = {.66, 1.00, .36}, prog = {.52, .98, .18}, dim = {.64, .74, .60},
				},
				{
					name = 'Midnight Indigo',
					accent = {.42, .46, 1.00}, soft = {.74, .78, 1.00},
					glowA = {.38, .42, .98}, glowB = {.56, .30, .98}, glowC = {.26, .64, 1.00},
					glassDark = {.030, .032, .072}, glassLight = {.052, .056, .112},
					pillBase = {.24, .26, .58}, pillGradL = {.42, .46, 1.00}, pillGradR = {.14, .16, .36},
					border = {.68, .72, .98}, rim = {.90, .92, 1.00},
					bar = {.58, .62, 1.00}, prog = {.42, .46, 1.00}, dim = {.58, .60, .76},
				},
				{
					name = 'Frost Silver',
					accent = {.80, .86, .96}, soft = {.93, .96, 1.00},
					glowA = {.74, .82, .94}, glowB = {.56, .70, .88}, glowC = {.88, .92, .98},
					glassDark = {.044, .048, .058}, glassLight = {.074, .080, .096},
					pillBase = {.38, .42, .50}, pillGradL = {.78, .84, .94}, pillGradR = {.22, .25, .32},
					border = {.86, .90, .96}, rim = {.98, .99, 1.00},
					bar = {.90, .94, 1.00}, prog = {.80, .86, .96}, dim = {.66, .69, .75},
				},
			}
			local seen = {}
			for _, nm in ipairs(CrystalThemes.names or {}) do seen[nm] = true end
			for _, pr in ipairs(extra) do
				if not seen[pr.name] then
					CrystalThemes.names[#CrystalThemes.names + 1] = pr.name
					CrystalThemes.presets[#CrystalThemes.presets + 1] = pr
					seen[pr.name] = true
				end
			end
		end

		-- Upgrade GlassFX.drawCard to honor borderStyle & cornerRadius
		do
			local baseDrawCard = GlassFX.drawCard
			local function drawPrismCorners(x, y, w, ht, r, col, a, len, thick)
				local l = math.min(len, w * 0.24, ht * 0.24)
				local inset = math.max(1.5, r * 0.28)
				line(x + inset, y + inset + l, x + inset, y + inset + 2, col, a, thick)
				line(x + inset + 2, y + inset, x + inset + l, y + inset, col, a, thick)
				line(x + w - inset - l, y + inset, x + w - inset - 2, y + inset, col, a, thick)
				line(x + w - inset, y + inset + 2, x + w - inset, y + inset + l, col, a, thick)
				line(x + inset, y + ht - inset - l, x + inset, y + ht - inset - 2, col, a, thick)
				line(x + inset + 2, y + ht - inset, x + inset + l, y + ht - inset, col, a, thick)
				line(x + w - inset - l, y + ht - inset, x + w - inset - 2, y + ht - inset, col, a, thick)
				line(x + w - inset, y + ht - inset - l, x + w - inset, y + ht - inset - 2, col, a, thick)
			end

			function GlassFX.drawCard(px, py, x, y, w, ht, r, opts)
				opts = opts or {}
				local useR = opts.forceRadius or vClamp(tonumber(CrystalFX.cornerRadius) or r or 12, 4, 18)
				local style = vClamp(math.floor(tonumber(CrystalFX.borderStyle) or 1), 1, 4)
				local pal = CrystalThemes.live or CrystalThemes:update()
				local glowMul = vClamp((tonumber(CrystalFX.accentGlow) or 100) / 100, 0, 1.5)
				local passOpts = opts
				if style == 4 then
					passOpts = {}; for k, v in pairs(opts) do passOpts[k] = v end
					passOpts.borderAlpha = 0.08
				elseif style == 2 then
					passOpts = {}; for k, v in pairs(opts) do passOpts[k] = v end
					passOpts.borderColor = opts.borderColor or pal.accent
					passOpts.borderAlpha = (opts.borderAlpha or 0.42) * math.min(1.25, 0.75 + 0.5 * glowMul)
				end
				baseDrawCard(px, py, x, y, w, ht, useR, passOpts)
				if style == 2 and U.settings.glow and glowMul > 0.02 then
					local _, now = C.frame()
					local pulse = U.settings.motion and (0.5 + 0.5 * math.sin(now * 0.0024 + (opts.phase or 0))) or 0.5
					outline(x - 1.5, y - 1.5, w + 3, ht + 3, pal.accent, (0.10 + 0.08 * pulse) * glowMul, useR + 1.5, 1.3)
				elseif style == 3 then
					outline(x + 3, y + 3, w - 6, ht - 6, pal.soft, 0.16, math.max(2, useR - 3), 1)
					drawPrismCorners(x, y, w, ht, useR, pal.rim, 0.40 * math.max(0.4, glowMul), 11, 1.2)
				end
			end
		end

		-- =========================================================================
		-- PRO CROSSHAIR ENGINE (5 Styles + Outline + Center Dot + Dynamic)
		-- =========================================================================
		local Crosshair = {
			cfg = {
				style = 1,       -- 1=Cross, 2=Dot, 3=Circle, 4=T-Shape, 5=Dynamic
				gap = 4,
				outline = true,
				centerDot = false,
				colorIdx = 1,
			},
			palette = {
				{0.68, 0.28, 0.99}, {1.0, 1.0, 1.0}, {0.22, 0.94, 0.56},
				{0.18, 0.86, 1.00}, {1.0, 0.84, 0.22}, {1.0, 0.26, 0.38}, {1.0, 0.56, 0.18},
			},
			colorNames = {'Violet', 'White', 'Emerald', 'Cyan', 'Gold', 'Crimson', 'Orange'},
			styleNames = {'Cross', 'Dot', 'Circle', 'T-Shape', 'Dynamic'},
		}
		V4.Crosshair = Crosshair

		function Crosshair:draw()
			local _, now, sw, sh = C.frame()
			local v = U.values and U.values[U.tab or 1]
			local c = self.palette[self.cfg.colorIdx or 1] or self.palette[1]
			if U.visual.rainbow then
				local t = now / 1200
				c = {.55 + .45 * math.sin(t), .55 + .45 * math.sin(t + 2.09), .55 + .45 * math.sin(t + 4.18)}
			end
			if v and v.fov then
				B.DrawCircle(sw * 0.5, sh * 0.5, math.max(5, (v.radius or 30) * 5), false, c[1], c[2], c[3], 0.82, 1.4, 96)
			end
			if not ((v and v.marker) or U.visual.crosshair) then return end

			local cx, cy = sw * 0.5, sh * 0.5
			local size = vClamp(U.visual.radius or 5, 1, 24)
			local thick = vClamp(U.visual.thickness or 1.4, 1, 4)
			local gap = vClamp(self.cfg.gap or 4, 0, 16)
			local st = self.cfg.style or 1
			if st == 5 and type(IsPedShooting) == 'function' and type(PlayerPedId) == 'function' then
				if C.optionalNative('IsPedShooting', false, C.optionalNative('PlayerPedId', 0)) then
					gap = gap + 5
				end
			end

			local function drawArm(x1, y1, x2, y2)
				if self.cfg.outline then B.DrawLine(x1, y1, x2, y2, 0, 0, 0, 0.72, thick + 1.8) end
				B.DrawLine(x1, y1, x2, y2, c[1], c[2], c[3], 1, thick)
			end

			if st == 2 then
				if self.cfg.outline then B.DrawCircle(cx, cy, size * 0.45 + 1.2, true, 0, 0, 0, 0.75, 1, 16) end
				B.DrawCircle(cx, cy, math.max(1.5, size * 0.45), true, c[1], c[2], c[3], 1, 1, 16)
			elseif st == 3 then
				if self.cfg.outline then B.DrawCircle(cx, cy, size + gap * 0.6, false, 0, 0, 0, 0.65, thick + 1.6, 36) end
				B.DrawCircle(cx, cy, size + gap * 0.6, false, c[1], c[2], c[3], 1, thick, 36)
				if self.cfg.centerDot then B.DrawCircle(cx, cy, 1.8, true, c[1], c[2], c[3], 1, 1, 12) end
			else
				drawArm(cx - gap - size, cy, cx - gap, cy)
				drawArm(cx + gap, cy, cx + gap + size, cy)
				drawArm(cx, cy + gap, cx, cy + gap + size)
				if st ~= 4 then
					drawArm(cx, cy - gap - size, cx, cy - gap)
				end
				if self.cfg.centerDot then
					if self.cfg.outline then B.DrawCircle(cx, cy, 2.2, true, 0, 0, 0, 0.78, 1, 12) end
					B.DrawCircle(cx, cy, 1.4, true, c[1], c[2], c[3], 1, 1, 12)
				end
			end
		end

		-- =========================================================================
		-- CLEAN HUD (FPS Pill, Compass Tape, Keybinds, Tracked Player Mini-Pill)
		-- =========================================================================
		if CrystalFX.hudEditMode == nil then CrystalFX.hudEditMode = false end
		local HUD = {
			kbAlpha = {val = 0, vel = 0},
			kbH = {val = 60, vel = 0},
			fpsSmooth = 60,
			fpsHist = {},
			fpsHistAt = 0,
			headingSmooth = 0,
			pos = {},
			dragId = nil,
			dragOX = 0,
			dragOY = 0,
		}
		V4.HUD = HUD

		function HUD:resetLayout()
			self.pos = {}
			self.dragId = nil
			notify('HUD layout restablecido')
		end

		function HUD:resolvePos(id, defX, defY, w, h, label)
			local _, _, sw, sh = C.frame()
			local saved = self.pos[id]
			local x = saved and saved.x or defX
			local y = saved and saved.y or defY
			x = clamp(x, 4, math.max(4, sw - w - 4))
			y = clamp(y, 4, math.max(4, sh - h - 4))

			if CrystalFX.hudEditMode and not U.inputSuppressed then
				local rawX, rawY = C.Input.x or 0, C.Input.y or 0
				local click = C.Input:pressed(237)
				local held = C.Input:held(237)
				local over = rawX >= x and rawX <= x + w and rawY >= y and rawY <= y + h
				if click and over and self.dragId == nil then
					self.dragId = id
					self.dragOX = rawX - x
					self.dragOY = rawY - y
				end
				if self.dragId == id then
					if held then
						local nx = clamp(rawX - self.dragOX, 4, math.max(4, sw - w - 4))
						local ny = clamp(rawY - self.dragOY, 4, math.max(4, sh - h - 4))
						-- Subtle center & edge snap (10px)
						local midX = (sw - w) * 0.5
						if math.abs(nx - midX) <= 10 then nx = midX end
						if math.abs(nx - 18) <= 8 then nx = 18 end
						if math.abs(ny - 18) <= 8 then ny = 18 end
						if math.abs(nx - (sw - w - 18)) <= 8 then nx = sw - w - 18 end
						if math.abs(ny - (sh - h - 18)) <= 8 then ny = sh - h - 18 end
						self.pos[id] = {x = math.floor(nx + 0.5), y = math.floor(ny + 0.5)}
						x, y = self.pos[id].x, self.pos[id].y
					else
						self.dragId = nil
					end
				end
				local pal = CrystalThemes.live or CrystalThemes:update()
				local active = (self.dragId == id) or over
				B.DrawRect(x - 2, y - 2, w + 4, h + 4, pal.accent[1], pal.accent[2], pal.accent[3], active and 0.95 or 0.55, active and 1.8 or 1.1, 8)
				local tag = 'DRAG: ' .. tostring(label or id)
				local tw = B.textWidth(tag, 7.6, 'bold') + 10
				local ty = y > 22 and (y - 16) or (y + h + 4)
				B.DrawRectFilled(x, ty, tw, 13, pal.glassDark[1], pal.glassDark[2], pal.glassDark[3], 0.92, 4)
				B.DrawText(x + 5, ty + 2, tag, 7.6, pal.rim[1], pal.rim[2], pal.rim[3], 1, 'bold')
			end
			return x, y
		end

		function HUD:drawEditBanner()
			if not CrystalFX.hudEditMode then return end
			local _, _, sw = C.frame()
			local pal = CrystalThemes.live or CrystalThemes:update()
			local msg = 'HUD LAYOUT EDITOR  •  Arrastra con el ratón'
			local w = B.textWidth(msg, 10.2, 'bold') + 76
			local x, y = math.floor((sw - w) * 0.5), 10
			self:glass(x, y, w, 28, 10, pal, 0.96)
			B.DrawCircle(x + 14, y + 14, 3.0, true, pal.accent[1], pal.accent[2], pal.accent[3], 1, 1, 10)
			B.DrawText(x + 24, y + 7.5, msg, 10.2, pal.rim[1], pal.rim[2], pal.rim[3], 1, 'bold')
			-- Done button
			local bx, bw = x + w - 48, 42
			local rawX, rawY = C.Input.x or 0, C.Input.y or 0
			local over = (not U.inputSuppressed) and rawX >= bx and rawX <= bx + bw and rawY >= y + 4 and rawY <= y + 24
			B.DrawRectFilled(bx, y + 4, bw, 20, pal.accent[1], pal.accent[2], pal.accent[3], over and 0.95 or 0.72, 6)
			B.DrawText(bx + 10, y + 8, 'OK', 8.8, 1, 1, 1, 1, 'bold')
			if over and C.Input:pressed(237) then
				CrystalFX.hudEditMode = false
				self.dragId = nil
				notify('HUD layout guardado')
			end
		end

		function HUD:glass(x, y, w, h, r, pal, a)
			local base = U.settings.blur and pal.glassDark or pal.glassLight
			local op = vClamp((U.settings.panelOpacity or 90) / 100, 0.30, 0.96) * a
			B.DrawRectFilled(x, y, w, h, base[1], base[2], base[3], op * 0.92, r)
			B.DrawRect(x, y, w, h, pal.border[1], pal.border[2], pal.border[3], 0.28 * a, 1, r)
			B.DrawLine(x + r, y + 1, x + w - r, y + 1, pal.rim[1], pal.rim[2], pal.rim[3], 0.26 * a, 1)
		end

		function HUD:drawFpsPill()
			if not U.visual.fps then return end
			local dt, now = C.frame()
			local pal = CrystalThemes.live or CrystalThemes:update()
			local inst = 1 / math.max(0.001, dt or 0.016)
			self.fpsSmooth = self.fpsSmooth + (inst - self.fpsSmooth) * 0.14
			local fps = math.floor(self.fpsSmooth + 0.5)
			if now - self.fpsHistAt >= 110 then
				self.fpsHistAt = now
				self.fpsHist[#self.fpsHist + 1] = fps
				if #self.fpsHist > 24 then table.remove(self.fpsHist, 1) end
			end
			local dc = fps >= 55 and {.30, .94, .56} or (fps >= 30 and {1, .78, .28} or {.98, .30, .42})
			local st = CrystalFX.fpsPillStyle or 1
			if st == 2 then
				local t = string.format('%d FPS', fps)
				local w = B.textWidth(t, 10.6, 'bold') + 24
				local fx, fy = self:resolvePos('fps', 18, 18, w, 24, 'FPS')
				self:glass(fx, fy, w, 24, 9, pal, 0.90)
				B.DrawCircle(fx + 10, fy + 12, 2.8, true, dc[1], dc[2], dc[3], 1, 1, 10)
				B.DrawText(fx + 18, fy + 5, t, 10.6, .97, .98, 1, 1, 'bold')
			elseif st == 3 then
				local fx, fy = self:resolvePos('fps', 18, 18, 148, 32, 'FPS')
				self:glass(fx, fy, 148, 32, 10, pal, 0.94)
				B.DrawCircle(fx + 10, fy + 16, 3.0, true, dc[1], dc[2], dc[3], 1, 1, 10)
				B.DrawText(fx + 18, fy + 6, tostring(fps), 13.0, .98, .98, 1, 1, 'bold')
				local n = #self.fpsHist
				if n >= 2 then
					for i = 2, n do
						local x1 = fx + 58 + (i - 2) / 23 * 80
						local x2 = fx + 58 + (i - 1) / 23 * 80
						local y1 = fy + 26 - vClamp(self.fpsHist[i - 1] / 120, 0.08, 1) * 18
						local y2 = fy + 26 - vClamp(self.fpsHist[i] / 120, 0.08, 1) * 18
						B.DrawLine(x1, y1, x2, y2, pal.soft[1], pal.soft[2], pal.soft[3], 0.85, 1.3)
					end
				end
			else
				local ft = string.format('%d FPS', fps)
				local mt = string.format('%.1f ms', 1000 / math.max(1, self.fpsSmooth))
				local w = B.textWidth(ft, 10.8, 'bold') + B.textWidth(mt, 9.2, 'menu') + 40
				local fx, fy = self:resolvePos('fps', 18, 18, w, 25, 'FPS')
				self:glass(fx, fy, w, 25, 9, pal, 0.94)
				B.DrawCircle(fx + 10, fy + 12.5, 2.6, true, dc[1], dc[2], dc[3], 1, 1, 10)
				B.DrawText(fx + 19, fy + 6, ft, 10.8, .97, .98, 1, 1, 'bold')
				local dx = fx + 19 + B.textWidth(ft, 10.8, 'bold') + 7
				B.DrawLine(dx, fy + 6, dx, fy + 19, pal.border[1], pal.border[2], pal.border[3], 0.28, 1)
				B.DrawText(dx + 7, fy + 7, mt, 9.2, pal.soft[1], pal.soft[2], pal.soft[3], 0.92, 'menu')
			end
		end

		function HUD:drawCompassAndCoords()
			if not (U.visual.coordinates or CrystalFX.compassHud) then return end
			local dt, _, sw = C.frame()
			local pal = CrystalThemes.live or CrystalThemes:update()
			local hdg, cx, cy, cz, hasC = 0, 0, 0, 0, false
			if type(GetGameplayCamRot) == 'function' then
				local ok, r = pcall(GetGameplayCamRot, 2)
				if ok and r and r.z then hdg = (-tonumber(r.z)) % 360 end
			end
			if type(PlayerPedId) == 'function' and type(GetEntityCoords) == 'function' then
				local ok, p = pcall(GetEntityCoords, C.optionalNative('PlayerPedId', 0))
				if ok and p and p.x then cx, cy, cz, hasC = p.x, p.y, p.z, true end
			end
			local diff = ((hdg - self.headingSmooth + 540) % 360) - 180
			self.headingSmooth = (self.headingSmooth + diff * math.min(1, dt * 14)) % 360

			if CrystalFX.compassHud then
				local tw, th = 276, 28
				local tx, ty = self:resolvePos('compass', math.floor((sw - tw) * 0.5), 14, tw, th, 'COMPASS')
				self:glass(tx, ty, tw, th, 9, pal, 0.92)
				local cards = {[0]='N',[45]='NE',[90]='E',[135]='SE',[180]='S',[225]='SW',[270]='W',[315]='NW'}
				local mid = tx + tw * 0.5
				B.PushClipRect(tx + 8, ty + 2, tw - 16, th - 4)
				for deg = 0, 345, 15 do
					local d = ((deg - self.headingSmooth + 540) % 360) - 180
					if math.abs(d) <= 82 then
						local lx = mid + d * ((tw - 24) / 150)
						local a = vClamp(1 - math.abs(d) / 80, 0, 1)
						local lbl = cards[deg]
						if lbl then
							local tc = deg == 0 and pal.accent or (deg % 90 == 0 and {.98, .97, 1} or pal.soft)
							local lw = B.textWidth(lbl, 9.2, 'bold')
							B.DrawText(lx - lw * 0.5, ty + 7, lbl, 9.2, tc[1], tc[2], tc[3], a, 'bold')
						else
							B.DrawLine(lx, ty + th - 6, lx, ty + th - 3, pal.dim[1], pal.dim[2], pal.dim[3], a * 0.45, 1)
						end
					end
				end
				B.PopClipRect()
				B.DrawLine(mid, ty + 1, mid, ty + 5, pal.accent[1], pal.accent[2], pal.accent[3], 0.95, 1.8)
			end

			if U.visual.coordinates and hasC then
				local cs = string.format('X %.1f   Y %.1f   Z %.1f', cx, cy, cz)
				local cw = B.textWidth(cs, 9.8, 'bold') + 22
				local px, py = self:resolvePos('coords', math.floor((sw - cw) * 0.5), CrystalFX.compassHud and 48 or 14, cw, 22, 'COORDS')
				self:glass(px, py, cw, 22, 8, pal, 0.90)
				B.DrawText(px + 11, py + 5, cs, 9.8, .94, .95, .99, 0.96, 'bold')
			end
		end

		function HUD:drawKeybinds()
			if not CrystalFX.hudGlass or not CrystalFX.keybindHud then return end
			local _, _, sw, sh = C.frame()
			local entries = {}
			local function add(lbl, key, on) entries[#entries + 1] = {lbl, key, on} end
			add('Menu', Panel.keyLabel and Panel:keyLabel() or 'F3', U.open)
			if U.values and U.values[1] and U.values[1].enabled then
				add('Aimbot', ({'RMB', 'LMB', 'ALT'})[U.values[1].ignore or 1] or 'RMB', true)
			end
			if C.GlitchAim and C.GlitchAim.enabled then add('Glitch Aim', C.instantKeyName(C.GlitchAim.key), true) end
			if V4.Combat and V4.Combat.trigger and V4.Combat.trigger.enabled then add('Triggerbot', C.instantKeyName(V4.Combat.trigger.key), true) end
			if C.Warp and C.Warp.enabled then add('Click Warp', C.instantKeyName(C.Warp.key), true) end
			if C.NoCollision and C.NoCollision.enabled then add('No Collision', 'ON', true) end
			if C.FreezeTime and C.FreezeTime.active then add('Freeze Time', 'ON', true) end
			if C.Bypass and C.Bypass.enabled then add('Pegasus Shield', 'ON', true) end

			local show = U.open or #entries > 1
			local a = clamp(VelvetAnim:stepSpring(self.kbAlpha, show and 1 or 0, 260, 26), 0, 1)
			if a <= 0.02 then return end
			local pal = CrystalThemes.live or CrystalThemes:update()
			local w = 188
			local rh = 20
			local targetH = 26 + #entries * rh + 6
			local h = VelvetAnim:stepSpring(self.kbH, targetH, 320, 28)
			local dock = CrystalFX.keybindDock or 1
			local x = dock == 2 and (sw - w - 18) or 18
			local y = dock == 3 and (sh - h - 22) or (dock == 2 and 64 or (U.visual.fps and 56 or 18))
			x, y = self:resolvePos('keybinds', x, y, w, h, 'KEYBINDS')

			self:glass(x, y, w, h, 10, pal, a)
			B.DrawText(x + 12, y + 6.5, 'KEYBINDS', 8.8, pal.soft[1], pal.soft[2], pal.soft[3], 0.95 * a, 'menu')
			B.PushClipRect(x + 2, y + 24, w - 4, math.max(1, h - 26))
			for i, e in ipairs(entries) do
				local ry = y + 25 + (i - 1) * rh
				local dc = e[3] and {.32, .94, .56} or pal.dim
				B.DrawCircle(x + 14, ry + 8, 2.2, true, dc[1], dc[2], dc[3], 0.95 * a, 1, 10)
				B.DrawText(x + 22, ry + 2, e[1], 10.0, .94, .95, .99, 0.94 * a, 'menu')
				local kw = B.textWidth(e[2], 8.2, 'bold')
				B.DrawText(x + w - 12 - kw, ry + 3, e[2], 8.2, pal.soft[1], pal.soft[2], pal.soft[3], a, 'bold')
			end
			B.PopClipRect()
		end

		function HUD:drawTrackedPlayer()
			local sid = V4.Online and V4.Online.trackedServerId
			if not sid then return end
			local entry = V4.Online.byServerId and V4.Online.byServerId[sid]
			local _, _, sw = C.frame()
			local pal = CrystalThemes.live or CrystalThemes:update()
			local label = entry and (entry.name .. '  #' .. tostring(sid) .. (entry.distance and string.format('  %.0fm', entry.distance) or ''))
				or ('Tracking #' .. tostring(sid) .. ' (out of range)')
			local w = B.textWidth(label, 9.6, 'bold') + 30
			local x, y = self:resolvePos('tracked', sw - w - 18, 18, w, 25, 'TRACKED')
			self:glass(x, y, w, 25, 9, pal, 0.94)
			B.DrawCircle(x + 12, y + 12.5, 3.0, true, 1, 0.84, 0.22, 1, 1, 10)
			B.DrawText(x + 20, y + 6.2, label, 9.6, 1, 0.94, 0.72, 1, 'bold')
		end

		-- Toast bottom progress bar
		do
			local baseToast = Panel.toast
			function Panel:toast()
				baseToast(self)
				if not CrystalFX.toastProgress or not VelvetAnim or not VelvetAnim.toastStack then return end
				if #VelvetAnim.toastStack == 0 then return end
				local _, now, sw, sh = C.frame()
				local pal = CrystalThemes.live or CrystalThemes:update()
				local baseY = sh - 66
				for idx, item in ipairs(VelvetAnim.toastStack) do
					local left = item.expires - now
					if left > 0 and item.aSpring and item.aSpring.val > 0.08 then
						local p = clamp(item.aSpring.val, 0, 1)
						local w = math.min(sw - 24, B.textWidth(item.message, 12.8, 'menu') + 48)
						local x = math.floor((sw - w) * 0.5)
						local y = math.floor(baseY + (item.ySpring and item.ySpring.val or ((idx - 1) * -46)))
						local bw = math.max(2, (w - 20) * vClamp(left / 2600, 0, 1))
						B.DrawRectFilled(x + 10, y + 34, bw, 2.2, pal.accent[1], pal.accent[2], pal.accent[3], 0.92 * p, 1)
					end
				end
			end
		end

		-- =========================================================================
		-- QUICK SEARCH PALETTE (Ctrl+F)
		-- =========================================================================
		local QuickSearch = {
			open = false,
			query = '',
			pos = 1,
			results = {},
			alpha = {val = 0, vel = 0},
			prevKeys = {},
			catalog = {
				{'Online Players', 'Online'}, {'Session', 'Online'}, {'Friends', 'Online'}, {'Spectate', 'FUN'},
				{'Player ESP', 'Visuals'}, {'ESP Style & Colors', 'Visuals'}, {'Vehicle ESP', 'Visuals'},
				{'World & NPC ESP', 'Visuals'}, {'Crosshair & HUD', 'Visuals'}, {'Visual FX', 'Visuals'}, {'Spectators', 'Visuals'},
				{'Glitch Aimbot', 'Combat'}, {'Vector Aimbot', 'Combat'}, {'Triggerbot', 'Combat'},
				{'Weapon Modifiers', 'Combat'}, {'Arsenal & Loadouts', 'Combat'}, {'Hitmarker & Tracers', 'Combat'},
				{'Vehicle Spawner', 'Vehicle'}, {'LSC Customizer', 'Vehicle'}, {'Vehicle Physics', 'Vehicle'},
				{'Vehicle Doors', 'Vehicle'}, {'No Collision', 'Vehicle'}, {'Instant Speed', 'Vehicle'}, {'Vehicle Settings', 'Vehicle'},
				{'Player Settings', 'Player'}, {'Player Pro Mods', 'Player'}, {'Ped Model Changer', 'Player'},
				{'Quick Animations', 'Player'}, {'Outfit Clone', 'Player'}, {'Click Warp', 'Player'},
				{'Teleport Atlas', 'World'}, {'Time & Weather', 'World'}, {'Gravity & Density', 'World'}, {'Area Cleaner', 'World'},
				{'Waypoints', 'FUN'}, {'Freeze Time', 'FUN'}, {'Nombre animado', 'FUN'}, {'Staff Swarm', 'FUN'},
				{'Pegasus Shield', 'Bypasses'}, {'AC Monitor', 'Bypasses'}, {'Ham Protections', 'Bypasses'},
				{'Server Overview', 'Scripting'}, {'Resource Browser', 'Scripting'}, {'Events & StateBags', 'Scripting'},
				{'Input Monitor', 'Scripting'}, {'Activity', 'Scripting'},
				{'Appearance', 'Settings'}, {'Profiles', 'Settings'},
			},
		}
		V4.QuickSearch = QuickSearch

		function QuickSearch:refresh()
			local q = self.query:lower()
			local out = {}
			for _, it in ipairs(self.catalog) do
				local nm = it[1]:lower()
				local cat = it[2]:lower()
				if q == '' or nm:find(q, 1, true) or cat:find(q, 1, true) then
					out[#out + 1] = it
				end
			end
			self.results = out
			self.pos = vClamp(self.pos, 1, math.max(1, #out))
		end

		function QuickSearch:show()
			self.open = true
			self.query = ''
			self.pos = 1
			self.prevKeys = {}
			for vk = 8, 90 do self.prevKeys[vk] = readInstantKey(vk) end
			self:refresh()
		end

		function QuickSearch:close()
			self.open = false
		end

		function QuickSearch:jump(entry)
			if not entry then return end
			local map = {['Vector Aimbot'] = 'More settings', ['Pegasus Shield'] = 'Bypasses', ['Input Monitor'] = 'Input monitor'}
			local target = map[entry[1]] or entry[1]
			self:close()
			Panel:enter(target)
		end

		function QuickSearch:handleInput()
			local function edge(vk)
				local down = readInstantKey(vk)
				local was = self.prevKeys[vk]
				self.prevKeys[vk] = down
				return down and not was
			end
			if edge(27) then self:close(); return end -- Esc
			if edge(13) then self:jump(self.results[self.pos]); return end -- Enter
			if edge(38) then self.pos = math.max(1, self.pos - 1) end -- Up
			if edge(40) then self.pos = math.min(math.max(1, #self.results), self.pos + 1) end -- Down
			if edge(8) and #self.query > 0 then self.query = self.query:sub(1, -2); self.pos = 1; self:refresh() end -- Backspace
			local shift = readInstantKey(16) or readInstantKey(160) or readInstantKey(161)
			for vk = 65, 90 do
				if edge(vk) and #self.query < 24 then
					local ch = string.char(shift and vk or (vk + 32))
					self.query = self.query .. ch
					self.pos = 1; self:refresh()
				end
			end
			for vk = 48, 57 do
				if edge(vk) and #self.query < 24 then
					self.query = self.query .. string.char(vk)
					self.pos = 1; self:refresh()
				end
			end
			if edge(32) and #self.query < 24 then
				self.query = self.query .. ' '
				self.pos = 1; self:refresh()
			end
		end

		function QuickSearch:draw()
			local _, _, sw, sh = C.frame()
			local rawMx, rawMy = (C.Input and C.Input.x) or 0, (C.Input and C.Input.y) or 0
			local mouseClick = self.open and C.Input and C.Input.pressed and C.Input:pressed(237)
			local a = clamp(VelvetAnim:stepSpring(self.alpha, self.open and 1 or 0, 320, 28), 0, 1)
			if a <= 0.02 then return end
			local pal = CrystalThemes.live or CrystalThemes:update()
			local w, maxShow = 340, 8
			local n = math.min(maxShow, #self.results)
			local h = 52 + math.max(1, n) * 28 + 10
			local x, y = math.floor((sw - w) * 0.5), math.floor(sh * 0.22)
			local overModal = rawMx >= x and rawMx <= x + w and rawMy >= y and rawMy <= y + h
			if mouseClick and not overModal then
				self:close()
				return
			end
			local base = U.settings.blur and pal.glassDark or pal.glassLight
			B.DrawRectFilled(0, 0, sw, sh, 0, 0, 0, 0.35 * a, 0)
			B.DrawRectFilled(x, y, w, h, base[1], base[2], base[3], 0.94 * a, 12)
			B.DrawRect(x, y, w, h, pal.accent[1], pal.accent[2], pal.accent[3], 0.52 * a, 1.2, 12)

			local qTxt = self.query == '' and 'Buscar función o menú...' or self.query
			B.DrawText(x + 16, y + 16, qTxt, 13.5, self.query == '' and pal.dim[1] or pal.rim[1], self.query == '' and pal.dim[2] or pal.rim[2], self.query == '' and pal.dim[3] or pal.rim[3], a, 'menu')
			B.DrawLine(x + 12, y + 42, x + w - 12, y + 42, pal.border[1], pal.border[2], pal.border[3], 0.20 * a, 1)

			if #self.results == 0 then
				B.DrawText(x + 16, y + 54, 'Sin resultados', 11, pal.dim[1], pal.dim[2], pal.dim[3], a, 'menu')
				return
			end
			for i = 1, n do
				local it = self.results[i]
				local ry = y + 48 + (i - 1) * 28
				local hovered = rawMx >= x + 8 and rawMx <= x + w - 8 and rawMy >= ry and rawMy <= ry + 25
				if hovered then self.pos = i end
				local cur = (i == self.pos)
				if cur then
					B.DrawRectFilled(x + 8, ry, w - 16, 25, pal.accent[1], pal.accent[2], pal.accent[3], 0.28 * a, 6)
					B.DrawRect(x + 8, ry, w - 16, 25, pal.soft[1], pal.soft[2], pal.soft[3], 0.45 * a, 1, 6)
				end
				B.DrawText(x + 18, ry + 5, it[1], 11.4, cur and pal.rim[1] or .90, cur and pal.rim[2] or .91, cur and pal.rim[3] or .96, a, 'menu')
				local cw = B.textWidth(it[2], 9.0, 'bold')
				B.DrawText(x + w - 18 - cw, ry + 6.5, it[2], 9.0, pal.soft[1], pal.soft[2], pal.soft[3], 0.86 * a, 'bold')
				if hovered and mouseClick then
					self:jump(it)
					return
				end
			end
		end

		-- Expose HUD Layout Editor toggle & reset cleanly in Crosshair & HUD, Settings, Appearance
		V4.pageExtensions = V4.pageExtensions or {}
		V4.pageExtensions[#V4.pageExtensions + 1] = function(self, name, rows)
			if name == 'Crosshair & HUD' or name == 'Settings' or name == 'Appearance' then
				rows[#rows + 1] = {
					label = 'HUD Layout Editor (Drag)',
					value = CrystalFX.hudEditMode == true,
					kind = 'toggle',
					run = function()
						CrystalFX.hudEditMode = not CrystalFX.hudEditMode
						HUD.dragId = nil
						notify(CrystalFX.hudEditMode and 'HUD Editor ON — arrastra elementos' or 'HUD Editor OFF')
					end,
				}
				rows[#rows + 1] = {
					label = 'Reset HUD Layout',
					value = nil,
					kind = 'action',
					run = function() HUD:resetLayout() end,
				}
			end
			return rows
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_09_menu_router_wiring.lua (900L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 9: UNIFIED MENU ROUTER & HOOKS
		--   - Clean, zero-duplicate Panel:rows() covering EVERY original working
		--     page + ALL new v4 modules (Online, Visuals Pro, Combat/Arsenal,
		--     Vehicle Garage/LSC/Physics, Player Pro, World/Teleport Atlas,
		--     Ham Protections, Server/Resource Inspector, Clean Appearance).
		--   - STRICT right-side panel rule:
		--       Visuals ('Player ESP', 'ESP Style & Colors') -> Real 3D GTA Ped + ESP
		--       Online  ('Online', 'Online Players', 'Spectate', 'Outfit Players')
		--                                                     -> Real 3D Target Player
		--       EVERYTHING ELSE                               -> ZERO side panel!
		--   - Clean lifecycle hooks: update, drawWorld, drawEspExtras, drawOverlays,
		--     cleanup, Panel:input (Ctrl+F), Panel:release, banner search pill.
		-- =========================================================================

		local U, H, B, S, Panel, Banner = C.U, C.H, C.B, C.S, C.Panel, C.Banner
		local Native, Bypass, Warp, Alias, StaffSwarm = C.Native, C.Bypass, C.Warp, C.Alias, C.StaffSwarm
		local Follow, Outfit, Waypoints, FreezeTime, NoCollision = C.Follow, C.Outfit, C.Waypoints, C.FreezeTime, C.NoCollision
		local GlitchAim, InstantSpeed, Services = C.GlitchAim, C.InstantSpeed, C.Services
		local CrystalFX, CrystalThemes = C.CrystalFX, C.CrystalThemes
		local clamp, notify, set, optionalNative, position = C.clamp, C.notify, C.set, C.optionalNative, C.position
		local captureKeys, instantKeyName, readInstantKey = C.captureKeys, C.instantKeyName, C.readInstantKey
		local fill, outline, line, circle, text, width = C.fill, C.outline, C.line, C.circle, C.text, C.width
		local V4 = C.V4

		-- Preserve original Panel:rows for safe fallback on any unexpected page
		local origPanelRows = Panel.rows

		-- Keep track of custom capture bindings (e.g. Triggerbot key)
		local trigPrevF = false

		local function startCapture(panelSelf, mode)
			panelSelf.capture = mode
			panelSelf.prior = {}
			for _, k in ipairs(captureKeys) do
				if k < 256 then panelSelf.prior[k] = readInstantKey(k) end
			end
		end

		function Panel:rows()
			local rows = {}
			local function row(label, value, run, kind, ico, extra)
				local r = {label = label, value = value, run = run, kind = kind, ico = ico}
				if extra then
					for k, v in pairs(extra) do r[k] = v end
				end
				rows[#rows + 1] = r
				return r
			end
			local function go(name, id)
				row(name, nil, function() self:enter(name) end, 'link', id)
			end
			local function toggle(name, obj, key)
				row(name, obj[key], function() obj[key] = not obj[key] end, 'toggle')
			end
			local function range(label, v, lo, hi, step, write, suffix, divisor)
				hi = math.max(lo + step, hi)
				local val = divisor and ('%.1f'):format(v / divisor) or tostring(v)
				local r = row(label, val .. (suffix or ''), function(dir, ratio)
					local n = ratio and (lo + step * math.floor(0.5 + ratio * (hi - lo) / step)) or (v + dir * step)
					n = clamp(n, lo, hi)
					if n ~= v then write(n) end
				end, 'adjust')
				r.ratio = clamp((v - lo) / (hi - lo), 0, 1)
			end
			local function number(label, obj, key, lo, hi, step, suffix, divisor)
				range(label, obj[key], lo, hi, step, function(n) obj[key] = n end, suffix, divisor)
			end
			local function choice(label, obj, key, list, write)
				row(label, list[obj[key]] or '-', function(dir)
					local nv = (obj[key] + dir - 1) % #list + 1
					if write then write(nv) else obj[key] = nv end
				end, 'choice')
			end
			local function action(id)
				row(id, nil, function() U.runAction(id) end, 'action')
			end
			local function native(label, key)
				for _, fn in ipairs(Native.requirements[key] or {}) do
					if not Native.state[key] and type(_G[fn]) ~= 'function' then
						row(label, 'Unavailable', nil, 'off')
						return
					end
				end
				row(label, Native.state[key], function() Native:toggle(key) end, 'toggle')
			end
			local function stat(label, getter, setter, limit)
				if not (PlayerPedId and getter and setter) then row(label, 'Unavailable', nil, 'off'); return end
				local ped = PlayerPedId()
				local ok, val = pcall(getter, ped)
				if not ok or type(val) ~= 'number' then row(label, 'Unavailable', nil, 'off'); return end
				range(label, val, 0, limit or optionalNative('GetEntityMaxHealth', 200, ped), 1, function(v) setter(ped, v) end)
			end

			local name = self.name
			local _, now, sw, sh, mx, my, _, held = C.frame()
			local dt = C.frame()

			-- =====================================================================
			-- MAIN MENU (Clean 10-category root)
			-- =====================================================================
			if name == 'Main Menu' then
				local items = {'Player', 'Vehicle', 'Combat', 'Online', 'Visuals', 'World', 'FUN', 'Bypasses', 'Scripting', 'Settings'}
				for i, lbl in ipairs(items) do go(lbl, i) end
				return rows

			-- =====================================================================
			-- ONLINE (LIVE 3D TARGET PREVIEW ON RIGHT)
			-- =====================================================================
			elseif name == 'Online' then
				V4.Online:scan(now, false)
				row('Online Players', tostring(#V4.Online.list), function() self:enter('Online Players') end, 'link', 4)
				go('Session')
				go('Friends')
				row('Teleport to Nearest', nil, function() V4.Online:tpNearest() end, 'action')
				row('Track Nearest Staff', nil, function() V4.Online:trackNearestStaff() end, 'action')
				if V4.Online.trackedServerId then
					row('Clear Tracked Player', '#' .. tostring(V4.Online.trackedServerId), function() V4.Online.trackedServerId = nil; notify('Tracking limpiado') end, 'action')
				end
				row('Copy Player Roster', nil, function() V4.Online:copyRoster() end, 'action')
				action('Copy server name')
				action('Copy coordinates')
				return rows

			elseif name == 'Online Players' then
				V4.Online:scan(now, false)
				choice('Sort', V4.Online, 'sortIdx', V4.Online.sortNames, function(v)
					V4.Online.sortIdx = v; V4.Online:applyFilterAndSort()
				end)
				choice('Filter', V4.Online, 'filterIdx', V4.Online.filterNames, function(v)
					V4.Online.filterIdx = v; V4.Online:applyFilterAndSort()
				end)
				row('Refresh List', tostring(#V4.Online.filtered), function() V4.Online:scan(now, true) end, 'action')
				for _, pl in ipairs(V4.Online.filtered) do
					local tag = ''
					if pl.isStaff then tag = 'STAFF'
					elseif pl.isFriend then tag = 'FRIEND'
					elseif pl.distance then tag = string.format('%.0fm', pl.distance)
					elseif pl.serverId then tag = '#' .. tostring(pl.serverId) end
					row(pl.name, tag, function()
						V4.Online.selectedPid = pl.pid
						V4.Online.selectedServerId = pl.serverId
						self:enter('Online Player Detail')
					end, 'link', nil, {_playerId = pl.pid, _serverId = pl.serverId})
				end
				if #V4.Online.filtered == 0 then
					row('Sin jugadores con este filtro', '', nil, 'log')
				end
				return rows

			elseif name == 'Online Player Detail' then
				V4.Online:scan(now, false)
				local tg = V4.Online:getSelected()
				if not tg then
					row('Jugador desconectado', '', function() self:back() end, 'action')
					return rows
				end
				row('Spectate', Follow.active and Follow.target == tg.pid and 'ON' or nil, function()
					Follow:start(tg.pid); U.open = false
				end, 'action')
				row('Teleport to Player', nil, function() V4.Online:teleportToPlayer(tg) end, 'action')
				row('Teleport Into Vehicle', tg.vehName ~= '' and tg.vehName or 'A pie', function() V4.Online:teleportIntoVehicle(tg) end, 'action')
				row('Clone Outfit', nil, function() Outfit:beginScan(tg.pid, tg.name); U.open = false end, 'action')
				row('Track on ESP', V4.Online.trackedServerId == tg.serverId and 'ON' or 'OFF', function()
					if V4.Online.trackedServerId == tg.serverId then V4.Online.trackedServerId = nil else V4.Online.trackedServerId = tg.serverId end
				end, 'action')
				row('Set Map Waypoint', nil, function() V4.Online:setWaypoint(tg) end, 'action')
				row(tg.isFriend and 'Remove Friend' or 'Add Friend', nil, function() V4.Online:toggleFriend(tg.name) end, 'action')
				row('Copy Coordinates', nil, function()
					if tg.coords and S.CopyToClipboard then
						S.CopyToClipboard(('vector3(%.3f, %.3f, %.3f)'):format(tg.coords.x, tg.coords.y, tg.coords.z))
						notify('Coordenadas copiadas')
					end
				end, 'action')
				row('Copy Player Report', nil, function() V4.Online:copyReport(tg) end, 'action')
				row('Server ID', tostring(tg.serverId or '-'), nil, 'log')
				row('Distance', tg.distance and string.format('%.1f m', tg.distance) or '-', nil, 'log')
				row('HP / Armor', string.format('%d%% / %d%%', math.floor(tg.hpPct * 100), math.floor(tg.armorPct * 100)), nil, 'log')
				row('Weapon', tg.weaponName ~= '' and tg.weaponName or 'Unarmed', nil, 'log')
				row('Speed', tostring(tg.speedKmh or 0) .. ' km/h', nil, 'log')
				return rows

			-- =====================================================================
			-- VISUALS (REAL 3D GTA PED + LIVE ESP ONLY ON 'Player ESP' & 'ESP Style & Colors')
			-- =====================================================================
			elseif name == 'Visuals' then
				go('Player ESP', 6)
				go('ESP Style & Colors', 14)
				go('Vehicle ESP', 2)
				go('World & NPC ESP', 7)
				go('Crosshair & HUD', 16)
				go('Visual FX', 14)
				go('Spectators', 4)
				return rows

			elseif name == 'Player ESP' then
				local cfg = U.espConfig
				local pro = U.espPro
				toggle('Player ESP', cfg, 'enabled')
				choice('3D Preview Engine', CrystalFX, 'ped3dMode', {'Real 3D GTA Ped', '3D Bone Rig'}, function(v)
					CrystalFX.ped3dMode = v
					if v == 2 then V4.Ped3D:destroyClone() end
				end)
				toggle('Boxes', cfg, 'showBox')
				toggle('3D Bounding Box', pro, 'show3DBox')
				toggle('3D Skeleton', pro, 'showSkeleton')
				toggle('Box fill', cfg, 'showFill')
				toggle('Health bar', cfg, 'showHp')
				toggle('Armour bar', cfg, 'showArmor')
				toggle('Head marker', cfg, 'showHead')
				toggle('Snaplines', cfg, 'showSnap')
				toggle('Names', cfg, 'showName')
				toggle('Server ID', cfg, 'showId')
				toggle('Distance', cfg, 'showDist')
				toggle('Vehicle seat', cfg, 'showSeat')
				toggle('Weapon name', pro, 'showWeapon')
				toggle('Voice highlight', cfg, 'showVoice')
				toggle('Visible / Hidden color', pro, 'showVisibleColor')
				toggle('Highlight Friends', pro, 'friendHighlight')
				toggle('Highlight Tracked', pro, 'trackedHighlight')
				toggle('Offscreen FOV Arrows', pro, 'offscreenArrows')
				number('Max distance', cfg, 'maxDist', 50, 500, 25, ' m')
				return rows

			elseif name == 'ESP Style & Colors' then
				local cfg = U.espConfig
				local pro = U.espPro
				choice('Box style', cfg, 'boxStyle', {'Curved', 'Corners', 'Full'})
				choice('Color theme', cfg, 'colorIdx', {'Azure', 'Gold', 'Cyan', 'Emerald', 'Crimson', 'Purple', 'White'})
				toggle('Rainbow color', cfg, 'rainbow')
				number('Box scale', cfg, 'boxScale', 50, 200, 10, '%')
				number('Corner length', cfg, 'cornerLen', 14, 46, 2, '%')
				number('Line width', cfg, 'thickness', 6, 30, 1, ' px', 10)
				number('Text scale', cfg, 'textScale', 50, 200, 10, '%')
				number('Arrow radius', pro, 'arrowRadius', 80, 280, 10, ' px')
				choice('3D Ped Pose', CrystalFX, 'ped3dPose', V4.Ped3D.poseList)
				toggle('Auto-spin 3D Ped', CrystalFX, 'ped3dSpin')
				return rows

			elseif name == 'Vehicle ESP' then
				local vc = V4.VehESP.cfg
				toggle('Vehicle ESP', vc, 'enabled')
				choice('Filter', vc, 'filter', {'All', 'Occupied Only', 'Empty Only'})
				toggle('2D Box', vc, 'showBox')
				toggle('3D Box', vc, 'show3DBox')
				toggle('Model name', vc, 'showName')
				toggle('License plate', vc, 'showPlate')
				toggle('Distance', vc, 'showDist')
				toggle('Engine HP bar', vc, 'showHp')
				toggle('Lock state', vc, 'showLock')
				toggle('Occupants count', vc, 'showOccupants')
				toggle('Snaplines', vc, 'showSnap')
				choice('Color', vc, 'colorIdx', {'Azure', 'Gold', 'Cyan', 'Emerald', 'Crimson', 'Purple', 'White'})
				number('Max distance', vc, 'maxDist', 40, 400, 20, ' m')
				return rows

			elseif name == 'World & NPC ESP' then
				local wc = V4.WorldESP.cfg
				toggle('NPC Ped ESP', wc, 'enabled')
				toggle('Ignore dead', wc, 'ignoreDead')
				toggle('Boxes', wc, 'showBox')
				toggle('Health bar', wc, 'showHp')
				toggle('Distance', wc, 'showDist')
				toggle('Weapon', wc, 'showWeapon')
				number('Max distance', wc, 'maxDist', 30, 250, 10, ' m')
				number('Max NPC count', wc, 'maxCount', 5, 35, 5, '')
				return rows

			elseif name == 'Crosshair & HUD' then
				toggle('Crosshair', U.visual, 'crosshair')
				choice('Crosshair style', V4.Crosshair.cfg, 'style', V4.Crosshair.styleNames)
				choice('Crosshair color', V4.Crosshair.cfg, 'colorIdx', V4.Crosshair.colorNames)
				toggle('Rainbow crosshair', U.visual, 'rainbow')
				number('Size', U.visual, 'radius', 1, 20, 1, ' px')
				number('Gap', V4.Crosshair.cfg, 'gap', 0, 16, 1, ' px')
				number('Thickness', U.visual, 'thickness', 1, 4, 1, ' px')
				toggle('Dark outline', V4.Crosshair.cfg, 'outline')
				toggle('Center dot', V4.Crosshair.cfg, 'centerDot')
				toggle('FPS counter', U.visual, 'fps')
				choice('FPS pill style', CrystalFX, 'fpsPillStyle', {'Crystal Pill', 'Minimal', 'Sparkline'})
				toggle('Coordinates', U.visual, 'coordinates')
				toggle('Compass tape', CrystalFX, 'compassHud')
				toggle('Keybinds HUD', CrystalFX, 'keybindHud')
				choice('Keybinds dock', CrystalFX, 'keybindDock', {'Top Left', 'Top Right', 'Bottom Left'})
				toggle('Vehicle Speedometer', V4.Vehicle.hud, 'speedo')
				toggle('Use MPH', V4.Vehicle.hud, 'useMph')
				return rows

			elseif name == 'Visual FX' then
				toggle('Night Vision', V4.World, 'nightVision')
				toggle('Thermal Vision', V4.World, 'thermalVision')
				choice('Screen Filter', V4.World, 'timecycleIdx', V4.World.timecycleLabels)
				return rows

			-- =====================================================================
			-- COMBAT (Aimbot, Glitch Aimbot, Triggerbot, Weapon Mods, Arsenal, FX)
			-- =====================================================================
			elseif name == 'Combat' then
				row('Glitch Aimbot', GlitchAim.enabled and 'ON' or 'OFF', function() self:enter('Glitch Aimbot') end, 'link', 3)
				go('More settings')
				row('Triggerbot', V4.Combat.trigger.enabled and 'ON' or 'OFF', function() self:enter('Triggerbot') end, 'link')
				go('Weapon Modifiers')
				go('Arsenal & Loadouts')
				go('Hitmarker & Tracers')
				go('Friends')
				native('Anti-Aim', 'antiAim')
				native('Bypass AntiAim', 'bypassAntiAim')
				native('Force PvP / Friendly Fire', 'friendlyFire')
				return rows

			elseif name == 'Triggerbot' then
				local t = V4.Combat.trigger
				toggle('Enable Triggerbot', t, 'enabled')
				row('Hold key', instantKeyName(t.key or 0), function() startCapture(self, 'trigger') end, 'bind')
				number('Reaction delay', t, 'delay', 0, 250, 5, ' ms')
				toggle('Players only', t, 'playersOnly')
				toggle('Ignore friends', t, 'ignoreFriends')
				toggle('Ignore dead', t, 'ignoreDead')
				toggle('Ignore vehicles', t, 'ignoreVehicles')
				return rows

			elseif name == 'Weapon Modifiers' then
				local m = V4.Combat.mods
				toggle('No recoil', m, 'noRecoil')
				toggle('Infinite ammo', m, 'infAmmo')
				toggle('No reload (Inf. clip)', m, 'infClip')
				number('Damage multiplier', m, 'damageMult', 10, 100, 5, 'x', 10)
				number('Melee multiplier', m, 'meleeMult', 10, 100, 5, 'x', 10)
				toggle('Explosive ammo', m, 'explosiveAmmo')
				toggle('Fire ammo', m, 'fireAmmo')
				toggle('Explosive melee', m, 'explosiveMelee')
				row('Max attachments (current)', nil, function() V4.Combat:maxAttachmentsCurrent() end, 'action')
				row('Refill all ammo', nil, function() V4.Combat:refillAllAmmo() end, 'action')
				row('Remove all weapons', nil, function() V4.Combat:removeAllWeapons() end, 'action')
				return rows

			elseif name == 'Arsenal & Loadouts' then
				row('Give Full Tactical Loadout', nil, function() V4.Combat:giveTacticalLoadout() end, 'action')
				row('Max attachments (current)', nil, function() V4.Combat:maxAttachmentsCurrent() end, 'action')
				for _, cat in ipairs(V4.Combat.categories) do
					go('Arsenal: ' .. cat)
				end
				return rows

			elseif name:sub(1, 9) == 'Arsenal: ' then
				local cat = name:sub(10)
				local list = V4.Combat.arsenal[cat] or {}
				for _, w in ipairs(list) do
					row(w[1], tostring(w[3]), function() V4.Combat:giveWeapon(w[2], w[3]) end, 'action')
				end
				return rows

			elseif name == 'Hitmarker & Tracers' then
				local fx = V4.Combat.fx
				toggle('Center X-Hitmarker', fx, 'hitmarker')
				toggle('Floating Damage Numbers', fx, 'damageNumbers')
				toggle('Bullet Tracers', fx, 'bulletTracers')
				number('Tracer duration', fx, 'tracerDuration', 250, 2500, 50, ' ms')
				return rows

			-- =====================================================================
			-- VEHICLE (Spawner 8 classes, LSC Customizer, Physics, Doors, Zero stubs!)
			-- =====================================================================
			elseif name == 'Vehicle' then
				go('Vehicle Spawner', 2)
				go('LSC Customizer', 14)
				go('Vehicle Physics', 17)
				go('Vehicle Doors', 2)
				row('No Collision', NoCollision.enabled and 'ON' or 'OFF', function() self:enter('No Collision') end, 'link', 2)
				go('Instant Speed')
				action('Repair vehicle')
				action('Clean vehicle')
				row('Flip vehicle', nil, function() V4.Vehicle:flipCurrent() end, 'action')
				row('Stop vehicle', nil, function() V4.Vehicle:stopCurrent() end, 'action')
				row('Max upgrade', nil, function() V4.Vehicle:applyMaxUpgrades(V4.Vehicle:currentVeh()); notify('Vehículo mejorado al máximo') end, 'action')
				action('Toggle engine')
				go('Vehicle settings')
				return rows

			elseif name == 'Vehicle settings' then
				native('Godmode', 'vehicleGod')
				native('Enable engine', 'engine')
				native('Speedhack', 'boost')
				native('Autopilot', 'autopilot')
				native('Fly', 'fly')
				native('Instant Enter Vehicle', 'instantEnter')
				native('Instant Exit', 'instantExit')
				native('Skip enter animation', 'skipEnter')
				number('Torque', Native.tuning, 'boost', 10, 30, 1, 'x', 10)
				number('Flight speed', Native.tuning, 'fly', 5, 100, 5, ' m/s')
				return rows

			elseif name == 'Vehicle Spawner' then
				toggle('Enter after spawn', V4.Vehicle.spawn, 'enterInside')
				toggle('Spawn maxed out', V4.Vehicle.spawn, 'maxed')
				toggle('Delete previous', V4.Vehicle.spawn, 'deletePrev')
				toggle('Invincible on spawn', V4.Vehicle.spawn, 'invincible')
				for _, cat in ipairs(V4.Vehicle.classes) do
					go('VehClass: ' .. cat)
				end
				return rows

			elseif name:sub(1, 10) == 'VehClass: ' then
				local cat = name:sub(11)
				local list = V4.Vehicle.catalog[cat] or {}
				for _, model in ipairs(list) do
					row(model:upper(), 'Spawn', function() V4.Vehicle:spawnModel(model) end, 'action')
				end
				return rows

			elseif name == 'LSC Customizer' then
				local l = V4.Vehicle.lsc
				row('Max Performance Upgrade', nil, function()
					local v = V4.Vehicle:currentVeh()
					if v == 0 then notify('Entra en un vehículo'); return end
					V4.Vehicle:applyMaxUpgrades(v); notify('Full Upgrade aplicado')
				end, 'action')
				choice('Paint Preset', l, 'paintIdx', V4.Vehicle.paintNames, function(i) V4.Vehicle:setPaint(i) end)
				toggle('RGB Rainbow Paint', l, 'rainbowPaint')
				row('Neon Underglow', l.neonEnabled, function() l.neonEnabled = not l.neonEnabled; V4.Vehicle:applyNeon() end, 'toggle')
				choice('Neon Color', l, 'neonColorIdx', V4.Vehicle.neonNames, function(i) l.neonColorIdx = i; V4.Vehicle:applyNeon() end)
				toggle('RGB Rainbow Neon', l, 'rainbowNeon')
				choice('Xenon Headlights', l, 'xenonIdx', V4.Vehicle.xenonNames, function(i) l.xenonIdx = i; V4.Vehicle:applyXenon(i) end)
				choice('Window Tint', l, 'tintIdx', V4.Vehicle.tintNames, function(i) l.tintIdx = i; V4.Vehicle:applyTint(i) end)
				choice('License Plate', l, 'plateIdx', V4.Vehicle.platePresets, function(i) l.plateIdx = i; V4.Vehicle:applyPlate(V4.Vehicle.platePresets[i]) end)
				row('Paste Plate (Clipboard)', nil, function()
					if H.getClipboard then
						local ok, raw = pcall(H.getClipboard)
						if ok and raw then V4.Vehicle:applyPlate(raw) end
					end
				end, 'action')
				return rows

			elseif name == 'Vehicle Physics' then
				local p = V4.Vehicle.phys
				toggle('Auto-repair', p, 'autoRepair')
				toggle('Auto-flip', p, 'autoFlip')
				toggle('Horn Boost (E)', p, 'hornBoost')
				number('Horn Boost strength', p, 'hornBoostPower', 10, 120, 5, ' km/h')
				toggle('Drift Mode (Low grip)', p, 'driftMode')
				toggle('Downforce (Stick ground)', p, 'downforce')
				toggle('No fall off bike', p, 'noFallBike')
				native('Seatbelt', 'belt')
				return rows

			elseif name == 'Vehicle Doors' then
				row('Lock / Unlock Doors', nil, function() V4.Vehicle:toggleLock() end, 'action')
				row('Open All Doors', nil, function() V4.Vehicle:toggleAllDoors(true) end, 'action')
				row('Close All Doors', nil, function() V4.Vehicle:toggleAllDoors(false) end, 'action')
				row('Front Left Door', nil, function() V4.Vehicle:toggleDoor(0) end, 'action')
				row('Front Right Door', nil, function() V4.Vehicle:toggleDoor(1) end, 'action')
				row('Rear Left Door', nil, function() V4.Vehicle:toggleDoor(2) end, 'action')
				row('Rear Right Door', nil, function() V4.Vehicle:toggleDoor(3) end, 'action')
				row('Hood', nil, function() V4.Vehicle:toggleDoor(4) end, 'action')
				row('Trunk', nil, function() V4.Vehicle:toggleDoor(5) end, 'action')
				return rows

			-- =====================================================================
			-- PLAYER (Original + Pro Mods + Proofs + Models + Animations)
			-- =====================================================================
			elseif name == 'Player' then
				go('Player settings')
				go('Player Pro Mods')
				go('Ped Model Changer')
				go('Quick Animations')
				row('Outfit Clone', Outfit.cloned and 'ON' or 'OFF', function() self:enter('Outfit Clone') end, 'link')
				row('Click Warp', Warp.enabled and 'On' or 'Off', function() self:enter('Click Warp') end, 'link')
				action('Restore health')
				action('Full armour')
				action('Clear blood')
				action('Stop animation')
				return rows

			elseif name == 'Player Pro Mods' then
				local m = V4.Player.mods
				local pr = V4.Player.proofs
				number('Run speed', m, 'runSpeed', 10, 15, 1, 'x', 10)
				number('Swim speed', m, 'swimSpeed', 10, 15, 1, 'x', 10)
				toggle('Unlimited breath', m, 'unlimitedBreath')
				toggle('Never wanted', m, 'neverWanted')
				toggle('Anti-headshot', m, 'antiHeadshot')
				toggle('Auto-heal', m, 'autoHeal')
				number('Auto-heal threshold', m, 'autoHealPct', 20, 90, 5, '%')
				toggle('Auto-armor', m, 'autoArmor')
				number('Auto-armor threshold', m, 'autoArmorPct', 20, 90, 5, '%')
				toggle('Auto-clean blood', m, 'autoClean')
				toggle('Proof: Bullet', pr, 'bullet')
				toggle('Proof: Fire', pr, 'fire')
				toggle('Proof: Explosion', pr, 'explosion')
				toggle('Proof: Collision', pr, 'collision')
				toggle('Proof: Melee', pr, 'melee')
				return rows

			elseif name == 'Ped Model Changer' then
				row('Restore Original Skin', nil, function() V4.Player:restoreModel() end, 'action')
				for _, pm in ipairs(V4.Player.pedModels) do
					row(pm[1], pm[2], function() V4.Player:changeModel(pm[2]) end, 'action')
				end
				return rows

			elseif name == 'Quick Animations' then
				row('Stop Animation', nil, function() V4.Player:stopScenario() end, 'action')
				for _, sc in ipairs(V4.Player.scenarios) do
					row(sc[1], nil, function() V4.Player:playScenario(sc[2]) end, 'action')
				end
				return rows

			-- =====================================================================
			-- WORLD (Teleport Atlas, Time/Weather, Gravity/Density, Area Cleaner)
			-- =====================================================================
			elseif name == 'World' then
				go('Teleport Atlas')
				go('Time & Weather')
				go('Gravity & Density')
				go('Area Cleaner')
				toggle('No clip', U.player, 'noclip')
				toggle('Free camera', U.camera, 'enabled')
				number('Noclip speed', U.player, 'noclipSpeed', 5, 100, 5, 'x', 10)
				number('Camera speed', U.camera, 'speed', 5, 100, 5, 'x', 10)
				action('Save position')
				action('Return to position')
				action('Copy coordinates')
				action('Paste position')
				return rows

			elseif name == 'Teleport Atlas' then
				row('Teleport to Map Waypoint', nil, function() V4.Teleport:toWaypoint() end, 'action')
				row('Return to Previous Pos', V4.Teleport.lastPos and 'Ready' or '-', function() V4.Teleport:goBack() end, 'action')
				row('Nudge Forward (+10m)', nil, function() V4.Teleport:nudge(10, 0) end, 'action')
				row('Nudge Up (+10m)', nil, function() V4.Teleport:nudge(0, 10) end, 'action')
				for _, cat in ipairs(V4.Teleport.categories) do
					go('TP: ' .. cat)
				end
				return rows

			elseif name:sub(1, 4) == 'TP: ' then
				local cat = name:sub(5)
				local list = V4.Teleport.locations[cat] or {}
				for _, loc in ipairs(list) do
					row(loc[1], nil, function() V4.Teleport:go(loc[2], loc[3], loc[4], loc[1]) end, 'action')
				end
				return rows

			elseif name == 'Time & Weather' then
				local w = V4.World
				toggle('Override Local Clock', w, 'clockOverride')
				number('Hour', w, 'hour', 0, 23, 1, 'h')
				number('Minute', w, 'minute', 0, 59, 5, 'm')
				row('Preset: Dawn (06:00)', nil, function() w:setTimePreset(6, 0) end, 'action')
				row('Preset: Noon (12:00)', nil, function() w:setTimePreset(12, 0) end, 'action')
				row('Preset: Sunset (20:00)', nil, function() w:setTimePreset(20, 0) end, 'action')
				row('Preset: Midnight (00:00)', nil, function() w:setTimePreset(0, 0) end, 'action')
				choice('Weather', w, 'weatherIdx', w.weathers, function(i) w.weatherIdx = i; w:applyWeather() end)
				toggle('Lock Weather', w, 'weatherLocked')
				return rows

			elseif name == 'Gravity & Density' then
				local w = V4.World
				choice('World Gravity', w, 'gravityIdx', w.gravityNames)
				toggle('City Blackout', w, 'blackout')
				number('Traffic Density', w, 'trafficDensity', 0, 100, 10, '%')
				number('Ped Density', w, 'pedDensity', 0, 100, 10, '%')
				return rows

			elseif name == 'Area Cleaner' then
				local w = V4.World
				number('Clean Radius', w, 'cleanRange', 25, 150, 5, ' m')
				row('Clear Nearby Vehicles', nil, function() w:clearNearby('vehicles') end, 'action')
				row('Clear Nearby NPCs', nil, function() w:clearNearby('peds') end, 'action')
				row('Clear Nearby Objects', nil, function() w:clearNearby('objects') end, 'action')
				return rows

			-- =====================================================================
			-- BYPASSES (Original Pegasus + AC Monitor + Real Ham Protections)
			-- =====================================================================
			elseif name == 'Bypasses' then
				row('Pegasus Shield', Bypass.enabled, function()
					Bypass.enabled = not Bypass.enabled
					if not Bypass.enabled then
						Bypass:teardownGhost(true)
						Bypass:cancelTeleport('disabled')
						notify('Pegasus Shield OFF')
					else
						notify('Pegasus Shield ON  /  ' .. Bypass:shieldSummary())
					end
					Bypass:save()
				end, 'toggle')
				row('Escudo', Bypass:shieldSummary(), nil, 'log')
				row('Monitor AC', Bypass:threatLabel(), function() self:enter('AC Monitor') end, 'link')
				go('Ham Protections')
				row('Ghost noclip', Bypass.ghostNoClip, function() Bypass.ghostNoClip = not Bypass.ghostNoClip; Bypass:save() end, 'toggle')
				choice('Modo noclip', Bypass, 'noclipMode', {'Cliente', 'Servidor'}, function(v) Bypass.noclipMode = v; Bypass:save() end)
				row('Teleport cloak', Bypass.teleportCloak, function() Bypass.teleportCloak = not Bypass.teleportCloak; Bypass:save() end, 'toggle')
				choice('Modo teleport', Bypass, 'teleportMode', {'Instantaneo', 'Sigilo'}, function(v) Bypass.teleportMode = v; Bypass:save() end)
				range('Velocidad sigilo', Bypass.teleportSpeed, 8, 60, 2, function(n) Bypass.teleportSpeed = n; Bypass:save() end, ' m/s')
				row('Event firewall', Bypass.eventFirewall, function() Bypass.eventFirewall = not Bypass.eventFirewall; Bypass:save() end, 'toggle')
				row('Auto cold mode', Bypass.autoCold, function() Bypass.autoCold = not Bypass.autoCold; Bypass:save() end, 'toggle')
				row('AC probe listener', Bypass.probeListener, function() Bypass.probeListener = not Bypass.probeListener; Bypass:save() end, 'toggle')
				row('Sanitizer', Bypass.sanitizer, function() Bypass.sanitizer = not Bypass.sanitizer; Bypass:save() end, 'toggle')
				row('Anti-aim cloak', Bypass.antiAimCloak, function() Bypass.antiAimCloak = not Bypass.antiAimCloak; Bypass:save() end, 'toggle')
				row('Panic key', instantKeyName(Bypass.panicKey or 0), function() startCapture(self, 'bypass') end, 'bind')
				native('Bypass AntiAim', 'bypassAntiAim')
				native('Anti-Aim', 'antiAim')
				native('Force PvP / Friendly Fire', 'friendlyFire')
				native('No ragdoll', 'ragdoll')
				native('Seatbelt', 'belt')
				return rows

			elseif name == 'Ham Protections' then
				local hp = V4.HamProt
				local function hTog(lbl, key)
					if hp:available(key == 'lockEvents' and 'lockEventLogger' or key) then
						row(lbl, hp.state[key], function() hp:toggle(key) end, 'toggle')
					else
						row(lbl, 'Unavailable', nil, 'off')
					end
				end
				hTog('Cam Bypass', 'camBypass')
				hTog('Spoof Teleport', 'spoofTeleport')
				hTog('Spoof All Visible', 'spoofAllVisible')
				hTog('Anti Teleport', 'antiTeleport')
				hTog('Speed Spoof', 'speedSpoof')
				hTog('Anti Block Control', 'antiBlockControl')
				hTog('Ped Spoof', 'pedSpoof')
				hTog('Spectator Mode', 'spectatorMode')
				hTog('Disable Weather', 'disableWeather')
				hTog('Lock Event Logger', 'lockEvents')
				return rows

			-- =====================================================================
			-- SCRIPTING (Real Server Overview, Resources, Events, StateBags, Runner)
			-- =====================================================================
			elseif name == 'Scripting' then
				go('Server Overview')
				go('Resource Browser')
				go('Events & StateBags')
				row('Run Clipboard Lua', nil, function() V4.Inspector:runClipboardLua() end, 'action')
				go('Input monitor')
				go('Activity')
				action('Copy log')
				action('Clear log')
				return rows

			elseif name == 'Server Overview' then
				if V4.Inspector.lastScanAt == 0 then V4.Inspector:refresh() end
				local ov = V4.Inspector:getOverview()
				row('Refresh Scan', nil, function() V4.Inspector:refresh() end, 'action')
				row('Copy Server Report', nil, function() V4.Inspector:copyServerReport() end, 'action')
				row('User', ov.user, nil, 'log')
				row('Discord', ov.discord, nil, 'log')
				row('Server', ov.hostname:sub(1, 28), nil, 'log')
				row('Endpoint', ov.endpoint:sub(1, 28), nil, 'log')
				row('Resources', string.format('%d (%d Safe / %d Inj)', ov.totalRes, ov.safeRes, ov.injRes), nil, 'log')
				row('Anti-Cheats', tostring(ov.acCount), nil, 'log')
				row('Events / StateBags', string.format('%d / %d', ov.evCount, ov.sbCount), nil, 'log')
				return rows

			elseif name == 'Resource Browser' then
				if V4.Inspector.lastScanAt == 0 then V4.Inspector:refresh() end
				choice('Filter', V4.Inspector, 'filterMode', {'All', 'Safe', 'Injectable'})
				row('Refresh', tostring(#V4.Inspector.resources), function() V4.Inspector:refresh() end, 'action')
				local list = V4.Inspector:filteredResources()
				for i = 1, math.min(24, #list) do
					local it = list[i]
					row(it.name, it.tag ~= '' and it.tag or 'RES', function()
						if S.CopyToClipboard then S.CopyToClipboard(it.name); notify('Copiado: ' .. it.name) end
					end, 'action')
				end
				if #list == 0 then row('Sin recursos', '', nil, 'log') end
				return rows

			elseif name == 'Events & StateBags' then
				if V4.Inspector.lastScanAt == 0 then V4.Inspector:refresh() end
				row('Refresh', nil, function() V4.Inspector:refresh() end, 'action')
				row('Copy All Events', tostring(#V4.Inspector.events), function() V4.Inspector:copyList(V4.Inspector.events, 'Eventos') end, 'action')
				row('Copy All StateBags', tostring(#V4.Inspector.stateBags), function() V4.Inspector:copyList(V4.Inspector.stateBags, 'StateBags') end, 'action')
				for i = 1, math.min(10, #V4.Inspector.events) do
					row(tostring(V4.Inspector.events[i]):sub(1, 32), 'EVT', function()
						if S.CopyToClipboard then S.CopyToClipboard(tostring(V4.Inspector.events[i])); notify('Evento copiado') end
					end, 'action')
				end
				return rows

			-- Fixed Input monitor (real banner status!)
			elseif name == 'Input monitor' then
				local bStatus = (Banner and Banner.pngTexture) and 'PNG Loaded'
					or ((Banner and Banner.pngReqId) and 'Loading PNG' or 'Pixel Fallback')
				row('Input', 'Ham VK', nil, 'log')
				row('Screen', ('%d x %d'):format(sw, sh), nil, 'log')
				row('Cursor X / Y', ('%.0f / %.0f'):format(C.Input.x, C.Input.y), nil, 'log')
				row('Panel X / Y', ('%.0f / %.0f'):format(mx, my), nil, 'log')
				row('Scale', ('%.0f%%'):format(U.scale * 100), nil, 'log')
				row('Selection', tostring(self.pos), nil, 'log')
				row('Left mouse', held and 'Down' or 'Up', nil, 'log')
				row('Frame', ('%.1f ms'):format(dt * 1000), nil, 'log')
				row('Draw calls', tostring(self.drawCount or 0), nil, 'log')
				row('Banner', bStatus, nil, 'log')
				return rows

			-- Clean Appearance (zero filler toggles)
			elseif name == 'Appearance' then
				choice('Color theme', CrystalFX, 'theme', CrystalThemes.names)
				choice('Border style', CrystalFX, 'borderStyle', {'Hairline', 'Neon Glow', 'Double Prism', 'Minimal'})
				number('Corner radius', CrystalFX, 'cornerRadius', 4, 18, 1, ' px')
				choice('Animation speed', CrystalFX, 'animSpeed', {'Snappy', 'Smooth', 'Cinematic'})
				toggle('Animations', U.settings, 'motion')
				toggle('Surface contrast', U.settings, 'blur')
				toggle('Edge lighting', U.settings, 'glow')
				toggle('Aurora FX', CrystalFX, 'aurora')
				toggle('Crystal particles', CrystalFX, 'particles')
				toggle('Rim glint', CrystalFX, 'glint')
				toggle('3D parallax', CrystalFX, 'parallax')
				toggle('Watermark', U.settings, 'watermark')
				toggle('Cursor trail', CrystalFX, 'cursorTrail')
				toggle('Search pill (Ctrl+F)', CrystalFX, 'searchHint')
				number('Menu scale', U.settings, 'scale', 65, 160, 5, '%')
				number('Panel opacity', U.settings, 'panelOpacity', 20, 99, 1, '%')
				choice('Banner quality', Banner, 'quality', {'x10', 'x5', 'x3'}, function(v) Banner.quality = v; Banner.step = v == 3 and 2 or 1 end)
				row('Paste banner URL', nil, function()
					local ok, raw = pcall(H.getClipboard)
					local _, msg = Banner:setCustomUrl(ok and raw or nil)
					notify(msg)
				end, 'action')
				row('Reset banner PNG', nil, function() notify(Banner:resetUrl()) end, 'action')
				toggle('Banner reflection', self, 'shine')
				toggle('Menu icons', self, 'showIcons')
				choice('Dock', self, 'side', {'Left', 'Right'}, function(v) self.side = v; self.docked = true end)
				return rows

			-- Fix Nombre animado duplicate 'Texto' row (distinct label when editing)
			elseif name == 'Nombre animado' and self.editing then
				row('Borrador', self.editing.value, nil, 'field')
				row('Guardar', 'Enter', nil, 'action')
				row('Pegar', 'Ctrl + V', nil, 'action')
				row('Cancelar', 'Esc', nil, 'action')
				return rows
			end

			-- Delegate untouched original pages (AC Monitor, Player settings, Glitch Aimbot,
			-- More settings, Friends, Remove friend, Session, Spectators, FUN, Waypoints,
			-- Waypoint Detail, Freeze Time, Spectate, Outfit Clone, Outfit Players,
			-- Nombre animado, Staff Swarm*, Click Warp, Activity, Settings, Profiles)
			return origPanelRows(self)
		end

		-- Unified page registry: single Panel:rows() wrapper dispatching pageHandlers & pageExtensions
		V4.pageHandlers = V4.pageHandlers or {}
		V4.pageExtensions = V4.pageExtensions or {}
		do
			local coreRows = Panel.rows
			function Panel:rows()
				local name = self.name
				if V4.pageHandlers[name] then
					local custom = V4.pageHandlers[name](self)
					if custom then return custom end
				end
				local rows = coreRows(self)
				for _, extFn in ipairs(V4.pageExtensions) do
					local res = extFn(self, name, rows)
					if res then rows = res end
				end
				return rows
			end
		end

		-- =========================================================================
		-- STRICT RIGHT-SIDE PANEL GATE (ONLY Visuals ESP, Enemy Visuals & Online!)
		-- =========================================================================
		local ESP_PREVIEW_PAGES = {
			['Player ESP'] = true,
			['ESP Style & Colors'] = true,
		}

		local ENEMY_PREVIEW_PAGES = {
			['Enemy List & Visuals'] = true,
		}

		local ONLINE_PREVIEW_PAGES = {
			['Online'] = true,
			['Online Players'] = true,
			['Spectate'] = true,
			['Outfit Players'] = true,
		}

		function V4.drawSidePanel(px, py, W, card2Y, card2H, item, cardAlpha, cardOffY)
			local pName = Panel.name or 'Main Menu'
			if ENEMY_PREVIEW_PAGES[pName] then
				V4.Ped3D:draw(px, py, W, card2Y, card2H, item, cardAlpha, cardOffY, 'enemy')
				return
			end
			if ESP_PREVIEW_PAGES[pName] then
				V4.Ped3D:draw(px, py, W, card2Y, card2H, item, cardAlpha, cardOffY, 'esp')
				return
			end
			if ONLINE_PREVIEW_PAGES[pName] then
				V4.Ped3D:draw(px, py, W, card2Y, card2H, item, cardAlpha, cardOffY, 'online')
				return
			end
			-- ZERO right-side panels on every other page (destroy any lingering clone immediately)
			V4.Ped3D:destroyClone()
		end

		-- Hook Panel:readBind() to support 'trigger' keybind capture
		do
			local origReadBind = Panel.readBind
			function Panel:readBind()
				if self.capture == 'trigger' then
					for _, vk in ipairs(captureKeys) do
						local down = readInstantKey(vk)
						local was = self.prior and self.prior[vk]
						if self.prior then self.prior[vk] = down end
						if down and not was then
							if vk == 27 then
								self.capture = nil
								return
							end
							V4.Combat.trigger.key = vk
							self.capture = nil
							notify('Triggerbot key: ' .. instantKeyName(vk))
							return
						end
					end
					return
				end
				return origReadBind(self)
			end
		end

		-- Hook Panel:input() for Ctrl+F QuickSearch
		do
			local origInput = Panel.input
			function Panel:input()
				if V4.QuickSearch and V4.QuickSearch.open then
					V4.QuickSearch:handleInput()
					self.right, self.bs = readInstantKey(2), readInstantKey(8)
					return
				end
				local ctrlDown = readInstantKey(17) or readInstantKey(162) or readInstantKey(163)
				local fDown = readInstantKey(70)
				if ctrlDown and fDown and not trigPrevF and not self.editing and not self.capture then
					trigPrevF = fDown
					V4.QuickSearch:show()
					return
				end
				trigPrevF = fDown
				return origInput(self)
			end
		end

		-- Hook Panel:release() to close QuickSearch & stop 3D Ped dragging
		do
			local origRelease = Panel.release
			function Panel:release()
				if V4.QuickSearch and V4.QuickSearch.open then V4.QuickSearch:close() end
				if V4.Ped3D then V4.Ped3D.dragging = false end
				return origRelease(self)
			end
		end

		-- =========================================================================
		-- PUBLIC LIFECYCLE HOOKS CALLED FROM frame(), drawWorldOverlay(), ESP, cleanup()
		-- =========================================================================
		function V4.update(blocked)
			local _, now = C.frame()
			V4.Ped3D:tickCleanup(now)
			V4.Combat:update(blocked)
			V4.Vehicle:update(blocked)
			V4.Player:update()
			V4.World:update()
		end

		function V4.drawWorld()
			V4.Crosshair:draw()
			V4.HUD:drawFpsPill()
			V4.HUD:drawCompassAndCoords()
			V4.HUD:drawTrackedPlayer()
			V4.Combat:drawFX()
			V4.Vehicle:drawSpeedometer()
		end

		function V4.drawEspExtras(espObj)
			V4.EspPro:drawPlayerExtras(espObj)
			V4.VehESP:draw()
			V4.WorldESP:draw()
		end

		function V4.drawOverlays()
			if U.renderHidden then return end
			V4.HUD:drawKeybinds()
			if V4.HUD and V4.HUD.drawEditBanner then V4.HUD:drawEditBanner() end
			V4.QuickSearch:draw()
		end

		function V4.cleanup()
			V4.Ped3D:destroyClone()
			V4.Combat:restore()
			V4.Player:restore()
			V4.World:restore()
			V4.HamProt:cleanup()
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_10_vehicle_tuner_presets.lua (513L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 10: LSC VISUAL TUNER, GARAGE & TOOLS
		--   - Full GTA V Visual Mod Slot Tuner (Spoiler, Bumpers, Skirts, Exhaust,
		--     Rollcage, Grille, Hood, Fender, Roof, Wheels, Rim Color, Tire Smoke,
		--     Livery, Horn, Plate Style)
		--   - Animated Neon Light Patterns (Solid, Pulse, Breathing, Police Strobe)
		--   - Saved Local Garage Slots (6 complete vehicle builds in memory)
		--   - Quick Vehicle Styling Presets (Drift, Track, Off-Road, Stealth, VIP, PD)
		--   - Nearby Vehicle Remote Utilities (Repair, Unlock, Flip, Inspect)
		-- =========================================================================

		local U, Services, ColorMath = C.U, C.Services, C.ColorMath
		local optionalNative, vClamp, position, notify = C.optionalNative, C.vClamp, C.position, C.notify
		local V4 = C.V4
		local Veh = V4.Vehicle

		local Tuner = {
			neonPattern = 1, -- 1=Solid, 2=Pulse, 3=Breathing, 4=Police Strobe, 5=Wave
			neonPatternNames = {'Solid', 'Pulse', 'Breathing', 'Strobe', 'Wave'},
			wheelCatIdx = 1,
			wheelCats = {'Sport', 'Muscle', 'Lowrider', 'SUV', 'Offroad', 'Tuner', 'Bike', 'High End', 'Benny Orig', 'Benny Bespoke', 'Open Wheel', 'Street', 'Track'},
			wheelColorIdx = 1,
			smokeColorIdx = 1,
			smokeNames = {'White', 'Violet', 'Cyan', 'Crimson', 'Emerald', 'Gold', 'Orange', 'Pink', 'Blue', 'Black'},
			smokeRGB = {
				{255, 255, 255}, {168, 62, 255}, {0, 232, 255}, {255, 34, 68}, {38, 240, 134},
				{255, 204, 38}, {255, 118, 24}, {255, 88, 186}, {38, 128, 255}, {10, 10, 12},
			},
			plateStyleIdx = 1,
			plateStyles = {'Blue/White', 'Yellow/Black', 'Yellow/Blue', 'Blue/White 2', 'Blue/White 3', 'Yankton'},
			hornIdx = 1,
			hornNames = {
				'Stock', 'Truck', 'Cop', 'Clown', 'Musical 1', 'Musical 2', 'Musical 3',
				'Musical 4', 'Musical 5', 'Sad Trombone', 'Classical 1', 'Classical 2',
				'Classical 3', 'Classical 4', 'Classical 5', 'Classical 6', 'Classical 7',
				'Scale Do', 'Scale Re', 'Scale Mi', 'Scale Fa', 'Scale Sol', 'Scale La',
				'Scale Ti', 'Jazz 1',
			},
			wheelColorNames = {
				'Black', 'Graphite', 'Anthracite', 'Silver', 'White', 'Red', 'Torino Red',
				'Pink', 'Orange', 'Yellow', 'Lime', 'Green', 'Blue', 'Electric Blue', 'Purple', 'Gold',
			},
			wheelColorIds = {0, 1, 11, 4, 111, 27, 28, 135, 38, 88, 92, 53, 64, 73, 145, 158},
			garageSlot = 1,
			garage = {},
			presetList = {
				{
					name = 'Drift King',
					desc = 'Low grip, violet neon, matte',
					apply = function(self, veh)
						Veh:applyMaxUpgrades(veh)
						if type(SetVehicleCustomPrimaryColour) == 'function' then pcall(SetVehicleCustomPrimaryColour, veh, 26, 22, 38) end
						if type(SetVehicleCustomSecondaryColour) == 'function' then pcall(SetVehicleCustomSecondaryColour, veh, 168, 52, 255) end
						Veh.lsc.neonEnabled = true; Veh.lsc.neonColorIdx = 1; Veh:applyNeon()
						Veh.lsc.xenonIdx = 13; Veh:applyXenon(13)
						Veh.lsc.tintIdx = 2; Veh:applyTint(2)
						Veh.phys.driftMode = true
						self:setTireSmoke(veh, 2)
					end,
				},
				{
					name = 'Track Grip',
					desc = 'Full downforce, crisp cyan',
					apply = function(self, veh)
						Veh:applyMaxUpgrades(veh)
						if type(SetVehicleCustomPrimaryColour) == 'function' then pcall(SetVehicleCustomPrimaryColour, veh, 16, 18, 24) end
						if type(SetVehicleCustomSecondaryColour) == 'function' then pcall(SetVehicleCustomSecondaryColour, veh, 0, 220, 255) end
						Veh.lsc.neonEnabled = true; Veh.lsc.neonColorIdx = 2; Veh:applyNeon()
						Veh.lsc.xenonIdx = 4; Veh:applyXenon(4)
						Veh.lsc.tintIdx = 3; Veh:applyTint(3)
						Veh.phys.driftMode = false; Veh.phys.downforce = true
						self:setTireSmoke(veh, 3)
					end,
				},
				{
					name = 'Stealth Matte',
					desc = 'Obsidian matte + pure limo',
					apply = function(self, veh)
						Veh:applyMaxUpgrades(veh)
						if type(SetVehicleColours) == 'function' then pcall(SetVehicleColours, veh, 12, 12) end
						Veh.lsc.neonEnabled = false; Veh:applyNeon()
						Veh.lsc.xenonIdx = 2; Veh:applyXenon(2)
						Veh.lsc.tintIdx = 2; Veh:applyTint(2)
						self:setTireSmoke(veh, 10)
					end,
				},
				{
					name = 'VIP Gold Chrome',
					desc = 'Chrome gold + white xenon',
					apply = function(self, veh)
						Veh:applyMaxUpgrades(veh)
						if type(SetVehicleColours) == 'function' then pcall(SetVehicleColours, veh, 120, 158) end
						if type(SetVehicleExtraColours) == 'function' then pcall(SetVehicleExtraColours, veh, 158, 158) end
						Veh.lsc.neonEnabled = true; Veh.lsc.neonColorIdx = 5; Veh:applyNeon()
						Veh.lsc.xenonIdx = 8; Veh:applyXenon(8)
						Veh.lsc.tintIdx = 2; Veh:applyTint(2)
						self:setTireSmoke(veh, 6)
					end,
				},
				{
					name = 'Crimson Beast',
					desc = 'Deep red + strobe neon',
					apply = function(self, veh)
						Veh:applyMaxUpgrades(veh)
						if type(SetVehicleCustomPrimaryColour) == 'function' then pcall(SetVehicleCustomPrimaryColour, veh, 196, 18, 36) end
						if type(SetVehicleCustomSecondaryColour) == 'function' then pcall(SetVehicleCustomSecondaryColour, veh, 14, 14, 18) end
						Veh.lsc.neonEnabled = true; Veh.lsc.neonColorIdx = 3; Veh:applyNeon()
						self.neonPattern = 2
						Veh.lsc.xenonIdx = 10; Veh:applyXenon(10)
						Veh.lsc.tintIdx = 2; Veh:applyTint(2)
						self:setTireSmoke(veh, 4)
					end,
				},
				{
					name = 'Interceptor',
					desc = 'Black/white + police strobe',
					apply = function(self, veh)
						Veh:applyMaxUpgrades(veh)
						if type(SetVehicleCustomPrimaryColour) == 'function' then pcall(SetVehicleCustomPrimaryColour, veh, 12, 14, 22) end
						if type(SetVehicleCustomSecondaryColour) == 'function' then pcall(SetVehicleCustomSecondaryColour, veh, 240, 244, 250) end
						Veh.lsc.neonEnabled = true; self.neonPattern = 4; Veh:applyNeon()
						Veh.lsc.xenonIdx = 3; Veh:applyXenon(3)
						Veh.lsc.tintIdx = 2; Veh:applyTint(2)
						self:setTireSmoke(veh, 9)
					end,
				},
			},
			modSlots = {
				{0,  'Spoiler'},
				{1,  'Front Bumper'},
				{2,  'Rear Bumper'},
				{3,  'Side Skirt'},
				{4,  'Exhaust'},
				{5,  'Roll Cage'},
				{6,  'Grille'},
				{7,  'Hood'},
				{8,  'Left Fender'},
				{9,  'Right Fender'},
				{10, 'Roof'},
				{11, 'Engine'},
				{12, 'Brakes'},
				{13, 'Transmission'},
				{15, 'Suspension'},
				{16, 'Armor'},
				{23, 'Front Wheels'},
				{24, 'Rear Wheels'},
				{25, 'Plate Holder'},
				{27, 'Trim Design'},
				{28, 'Ornaments'},
				{33, 'Steering Wheel'},
				{38, 'Hydraulics'},
				{48, 'Livery'},
			},
			lastPatternAt = 0,
			remoteRange = 25,
		}
		V4.VehTuner = Tuner

		function Tuner:ensureModKit(veh)
			if veh and veh ~= 0 and type(SetVehicleModKit) == 'function' then
				pcall(SetVehicleModKit, veh, 0)
			end
		end

		function Tuner:getModCount(veh, modType)
			if not veh or veh == 0 or type(GetNumVehicleMods) ~= 'function' then return 0 end
			self:ensureModKit(veh)
			local ok, n = pcall(GetNumVehicleMods, veh, modType)
			return (ok and type(n) == 'number' and n > 0) and n or 0
		end

		function Tuner:getModIndex(veh, modType)
			if not veh or veh == 0 or type(GetVehicleMod) ~= 'function' then return -1 end
			local ok, idx = pcall(GetVehicleMod, veh, modType)
			return (ok and type(idx) == 'number') and idx or -1
		end

		function Tuner:cycleMod(modType, dir, label)
			local veh = Veh:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			self:ensureModKit(veh)
			local count = self:getModCount(veh, modType)
			if count <= 0 then notify('Sin opciones para ' .. tostring(label)); return end
			local cur = self:getModIndex(veh, modType)
			local nxt = cur + (dir or 1)
			if nxt < -1 then nxt = count - 1 end
			if nxt >= count then nxt = -1 end
			if type(SetVehicleMod) == 'function' then
				pcall(SetVehicleMod, veh, modType, nxt, false)
			end
			notify(string.format('%s: %d / %d', tostring(label), nxt + 1, count))
		end

		function Tuner:setWheelType(idx)
			local veh = Veh:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			self:ensureModKit(veh)
			self.wheelCatIdx = vClamp(idx, 1, #self.wheelCats)
			if type(SetVehicleWheelType) == 'function' then
				pcall(SetVehicleWheelType, veh, self.wheelCatIdx - 1)
			end
			notify('Ruedas: ' .. self.wheelCats[self.wheelCatIdx])
		end

		function Tuner:setWheelColor(idx)
			local veh = Veh:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			self.wheelColorIdx = vClamp(idx, 1, #self.wheelColorIds)
			local colId = self.wheelColorIds[self.wheelColorIdx]
			if type(GetVehicleExtraColours) == 'function' and type(SetVehicleExtraColours) == 'function' then
				local ok, pearl = pcall(GetVehicleExtraColours, veh)
				pcall(SetVehicleExtraColours, veh, ok and pearl or 0, colId)
			end
			notify('Color llantas: ' .. self.wheelColorNames[self.wheelColorIdx])
		end

		function Tuner:setTireSmoke(veh, idx)
			veh = veh or Veh:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			self.smokeColorIdx = vClamp(idx, 1, #self.smokeRGB)
			local rgb = self.smokeRGB[self.smokeColorIdx]
			if type(ToggleVehicleMod) == 'function' then pcall(ToggleVehicleMod, veh, 20, true) end
			if type(SetVehicleTyreSmokeColor) == 'function' then
				pcall(SetVehicleTyreSmokeColor, veh, rgb[1], rgb[2], rgb[3])
			end
			notify('Humo neumáticos: ' .. self.smokeNames[self.smokeColorIdx])
		end

		function Tuner:setPlateStyle(idx)
			local veh = Veh:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			self.plateStyleIdx = vClamp(idx, 1, #self.plateStyles)
			if type(SetVehicleNumberPlateTextIndex) == 'function' then
				pcall(SetVehicleNumberPlateTextIndex, veh, self.plateStyleIdx - 1)
			end
			notify('Estilo matrícula: ' .. self.plateStyles[self.plateStyleIdx])
		end

		function Tuner:setHorn(idx)
			local veh = Veh:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			self:ensureModKit(veh)
			self.hornIdx = vClamp(idx, 1, #self.hornNames)
			if type(SetVehicleMod) == 'function' then
				pcall(SetVehicleMod, veh, 14, self.hornIdx - 2, false)
			end
			notify('Bocina: ' .. self.hornNames[self.hornIdx])
		end

		function Tuner:applyPreset(preset)
			local veh = Veh:currentVeh()
			if veh == 0 then notify('Entra en un vehículo'); return end
			local ok, err = pcall(preset.apply, self, veh)
			if ok then
				notify('Preset aplicado: ' .. preset.name)
			else
				notify('Error preset: ' .. tostring(err):sub(1, 48))
			end
		end

		-- Save / Restore complete vehicle build to one of 6 in-memory garage slots
		function Tuner:saveSlot(slot)
			local veh = Veh:currentVeh()
			if veh == 0 then notify('Entra en un vehículo primero'); return end
			self:ensureModKit(veh)
			local model = optionalNative('GetEntityModel', 0, veh)
			local display = type(GetDisplayNameFromVehicleModel) == 'function'
				and tostring(optionalNative('GetDisplayNameFromVehicleModel', 'VEHICLE', model)) or 'VEHICLE'
			local plate = type(GetVehicleNumberPlateText) == 'function'
				and tostring(optionalNative('GetVehicleNumberPlateText', 'CRYSTAL', veh)) or 'CRYSTAL'
			local r1, g1, b1 = 16, 16, 22
			if type(GetVehicleCustomPrimaryColour) == 'function' then
				local ok, a, b, c = pcall(GetVehicleCustomPrimaryColour, veh)
				if ok then r1, g1, b1 = a, b, c end
			end
			local r2, g2, b2 = r1, g1, b1
			if type(GetVehicleCustomSecondaryColour) == 'function' then
				local ok, a, b, c = pcall(GetVehicleCustomSecondaryColour, veh)
				if ok then r2, g2, b2 = a, b, c end
			end
			local mods = {}
			for _, slotInfo in ipairs(self.modSlots) do
				mods[slotInfo[1]] = self:getModIndex(veh, slotInfo[1])
			end
			local tint = optionalNative('GetVehicleWindowTint', 0, veh)
			local turbo = type(IsToggleModOn) == 'function' and optionalNative('IsToggleModOn', false, veh, 18) or false
			local xenon = type(IsToggleModOn) == 'function' and optionalNative('IsToggleModOn', false, veh, 22) or false
			self.garage[slot] = {
				model = model,
				name = display,
				plate = plate,
				c1 = {r1, g1, b1},
				c2 = {r2, g2, b2},
				mods = mods,
				tint = tint,
				turbo = turbo,
				xenon = xenon,
				neon = Veh.lsc.neonEnabled,
				neonIdx = Veh.lsc.neonColorIdx,
				smokeIdx = self.smokeColorIdx,
				wheelCat = self.wheelCatIdx,
				wheelCol = self.wheelColorIdx,
				plateStyle = self.plateStyleIdx,
			}
			notify(string.format('Slot %d guardado: %s', slot, display))
		end

		function Tuner:spawnSlot(slot)
			local data = self.garage[slot]
			if not data then notify('Slot ' .. slot .. ' vacío'); return end
			if type(CreateVehicle) ~= 'function' or type(RequestModel) ~= 'function' then
				notify('Nativas no disponibles')
				return
			end
			local hash = data.model
			pcall(RequestModel, hash)
			local okL, loaded = pcall(HasModelLoaded, hash)
			if not (okL and loaded) then
				notify('Cargando modelo... pulsa de nuevo en 1s')
				return
			end
			local ped = optionalNative('PlayerPedId', 0)
			local pos = optionalNative('GetOffsetFromEntityInWorldCoords', nil, ped, 0.0, 4.5, 0.2)
			local hdg = optionalNative('GetEntityHeading', 0.0, ped)
			if not pos then return end
			local ok, veh = pcall(CreateVehicle, hash, pos.x, pos.y, pos.z, hdg, false, false, false)
			if not ok or not veh or veh == 0 then notify('Error creando slot'); return end
			Services.ownedEntities[#Services.ownedEntities + 1] = veh
			self:ensureModKit(veh)
			if type(SetVehicleCustomPrimaryColour) == 'function' then
				pcall(SetVehicleCustomPrimaryColour, veh, data.c1[1], data.c1[2], data.c1[3])
			end
			if type(SetVehicleCustomSecondaryColour) == 'function' then
				pcall(SetVehicleCustomSecondaryColour, veh, data.c2[1], data.c2[2], data.c2[3])
			end
			if type(SetVehicleWheelType) == 'function' then
				pcall(SetVehicleWheelType, veh, (data.wheelCat or 1) - 1)
			end
			if type(SetVehicleMod) == 'function' then
				for mType, mVal in pairs(data.mods or {}) do
					if mVal >= 0 then pcall(SetVehicleMod, veh, mType, mVal, false) end
				end
			end
			if type(ToggleVehicleMod) == 'function' then
				pcall(ToggleVehicleMod, veh, 18, data.turbo == true)
				pcall(ToggleVehicleMod, veh, 22, data.xenon == true)
			end
			if type(SetVehicleWindowTint) == 'function' then pcall(SetVehicleWindowTint, veh, data.tint or 0) end
			if type(SetVehicleNumberPlateText) == 'function' then pcall(SetVehicleNumberPlateText, veh, data.plate or 'CRYSTAL') end
			if type(SetVehicleNumberPlateTextIndex) == 'function' then pcall(SetVehicleNumberPlateTextIndex, veh, (data.plateStyle or 1) - 1) end
			if type(SetVehicleOnGroundProperly) == 'function' then pcall(SetVehicleOnGroundProperly, veh) end
			if type(SetPedIntoVehicle) == 'function' then pcall(SetPedIntoVehicle, ped, veh, -1) end
			Veh.lsc.neonEnabled = data.neon == true
			Veh.lsc.neonColorIdx = data.neonIdx or 1
			Veh:applyNeon()
			notify('Restaurado: ' .. tostring(data.name))
		end

		function Tuner:deleteSlot(slot)
			if not self.garage[slot] then notify('Slot vacío'); return end
			self.garage[slot] = nil
			notify('Slot ' .. slot .. ' borrado')
		end

		function Tuner:slotSummary(slot)
			local d = self.garage[slot]
			if not d then return 'Vacío' end
			return tostring(d.name) .. ' [' .. tostring(d.plate):gsub('%s+', '') .. ']'
		end

		-- Nearby vehicle remote utilities
		function Tuner:findNearestVehicle()
			if type(GetGamePool) ~= 'function' or type(PlayerPedId) ~= 'function' then return 0, nil end
			local myPed = optionalNative('PlayerPedId', 0)
			local origin = position(myPed)
			if not origin then return 0, nil end
			local ok, pool = pcall(GetGamePool, 'CVehicle')
			if not ok or type(pool) ~= 'table' then return 0, nil end
			local best, bestD2 = 0, (self.remoteRange or 25) ^ 2
			for _, v in ipairs(pool) do
				if v ~= 0 and optionalNative('DoesEntityExist', false, v) then
					local vp = position(v)
					if vp then
						local dx, dy, dz = vp.x - origin.x, vp.y - origin.y, vp.z - origin.z
						local d2 = dx * dx + dy * dy + dz * dz
						if d2 < bestD2 then bestD2 = d2; best = v end
					end
				end
			end
			return best, best ~= 0 and math.sqrt(bestD2) or nil
		end

		function Tuner:remoteRepair()
			local v = self:findNearestVehicle()
			if v == 0 then notify('Sin vehículos cerca'); return end
			if type(SetVehicleFixed) == 'function' then pcall(SetVehicleFixed, v) end
			if type(SetVehicleDeformationFixed) == 'function' then pcall(SetVehicleDeformationFixed, v) end
			if type(SetVehicleDirtLevel) == 'function' then pcall(SetVehicleDirtLevel, v, 0.0) end
			notify('Vehículo cercano reparado')
		end

		function Tuner:remoteUnlock()
			local v = self:findNearestVehicle()
			if v == 0 then notify('Sin vehículos cerca'); return end
			if type(SetVehicleDoorsLocked) == 'function' then pcall(SetVehicleDoorsLocked, v, 1) end
			if type(SetVehicleDoorsLockedForAllPlayers) == 'function' then pcall(SetVehicleDoorsLockedForAllPlayers, v, false) end
			notify('Vehículo cercano desbloqueado')
		end

		function Tuner:remoteFlip()
			local v = self:findNearestVehicle()
			if v == 0 then notify('Sin vehículos cerca'); return end
			if type(SetVehicleOnGroundProperly) == 'function' then pcall(SetVehicleOnGroundProperly, v) end
			notify('Vehículo cercano enderezado')
		end

		function Tuner:remoteInspect()
			local v, dist = self:findNearestVehicle()
			if v == 0 then notify('Sin vehículos cerca'); return end
			local model = optionalNative('GetEntityModel', 0, v)
			local name = type(GetDisplayNameFromVehicleModel) == 'function'
				and tostring(optionalNative('GetDisplayNameFromVehicleModel', 'VEH', model)) or 'VEH'
			local plate = type(GetVehicleNumberPlateText) == 'function'
				and tostring(optionalNative('GetVehicleNumberPlateText', '', v)):gsub('%s+', '') or '-'
			local msg = string.format('%s [%s] %.0fm', name, plate, dist or 0)
			if C.S.CopyToClipboard then pcall(C.S.CopyToClipboard, msg) end
			notify('Copiado: ' .. msg)
		end

		-- Neon light pattern animator tick (called from V4.update)
		function Tuner:update()
			if not Veh.lsc.neonEnabled or self.neonPattern == 1 then return end
			local _, now = C.frame()
			if now - self.lastPatternAt < 45 then return end
			self.lastPatternAt = now
			local veh = Veh:currentVeh()
			if veh == 0 or type(SetVehicleNeonLightEnabled) ~= 'function' then return end
			local pat = self.neonPattern
			if pat == 2 then -- Pulse on/off all sides
				local on = ((math.floor(now / 320)) % 2) == 0
				for i = 0, 3 do pcall(SetVehicleNeonLightEnabled, veh, i, on) end
			elseif pat == 3 then -- Smooth breathing intensity
				local rgb = Veh.neonRGB[Veh.lsc.neonColorIdx or 1] or Veh.neonRGB[1]
				local b = 0.20 + 0.80 * (0.5 + 0.5 * math.sin(now * 0.0055))
				for i = 0, 3 do pcall(SetVehicleNeonLightEnabled, veh, i, true) end
				if type(SetVehicleNeonLightsColour) == 'function' then
					pcall(SetVehicleNeonLightsColour, veh, math.floor(rgb[1] * b), math.floor(rgb[2] * b), math.floor(rgb[3] * b))
				end
			elseif pat == 4 then -- Red / Blue Police strobe
				local phase = (math.floor(now / 140)) % 4
				for i = 0, 3 do pcall(SetVehicleNeonLightEnabled, veh, i, true) end
				if type(SetVehicleNeonLightsColour) == 'function' then
					if phase == 0 then pcall(SetVehicleNeonLightsColour, veh, 255, 22, 42)
					elseif phase == 1 then pcall(SetVehicleNeonLightsColour, veh, 20, 20, 40)
					elseif phase == 2 then pcall(SetVehicleNeonLightsColour, veh, 22, 110, 255)
					else pcall(SetVehicleNeonLightsColour, veh, 20, 20, 40) end
				end
			elseif pat == 5 then -- Traveling side wave
				local active = (math.floor(now / 180)) % 4
				for i = 0, 3 do pcall(SetVehicleNeonLightEnabled, veh, i, i == active) end
			end
		end

		-- Helper to inject Vehicle Tuner submenus cleanly
		function Tuner:extendMenu(name, rows, helpers)
			if name == 'Vehicle' then
				helpers.go('LSC Visual Mods')
				helpers.go('Vehicle Presets')
				helpers.go('Saved Garage')
				helpers.go('Remote Vehicle Tools')
				return true
			elseif name == 'LSC Visual Mods' then
				helpers.choice('Wheel Type', self, 'wheelCatIdx', self.wheelCats, function(i) self:setWheelType(i) end)
				helpers.choice('Wheel Color', self, 'wheelColorIdx', self.wheelColorNames, function(i) self:setWheelColor(i) end)
				helpers.choice('Tire Smoke', self, 'smokeColorIdx', self.smokeNames, function(i) self:setTireSmoke(nil, i) end)
				helpers.choice('Plate Style', self, 'plateStyleIdx', self.plateStyles, function(i) self:setPlateStyle(i) end)
				helpers.choice('Horn', self, 'hornIdx', self.hornNames, function(i) self:setHorn(i) end)
				helpers.choice('Neon Pattern', self, 'neonPattern', self.neonPatternNames)
				local veh = Veh:currentVeh()
				for _, s in ipairs(self.modSlots) do
					local cnt = veh ~= 0 and self:getModCount(veh, s[1]) or 0
					local cur = veh ~= 0 and self:getModIndex(veh, s[1]) or -1
					local valStr = cnt > 0 and string.format('%d / %d', cur + 1, cnt) or 'N/A'
					helpers.row(s[2], valStr, function(dir) self:cycleMod(s[1], dir or 1, s[2]) end, 'choice')
				end
				return true
			elseif name == 'Vehicle Presets' then
				for _, pr in ipairs(self.presetList) do
					helpers.row(pr.name, pr.desc, function() self:applyPreset(pr) end, 'action')
				end
				return true
			elseif name == 'Saved Garage' then
				helpers.choice('Active Slot', self, 'garageSlot', {'Slot 1', 'Slot 2', 'Slot 3', 'Slot 4', 'Slot 5', 'Slot 6'})
				helpers.row('Save Current Vehicle', self:slotSummary(self.garageSlot), function() self:saveSlot(self.garageSlot) end, 'action')
				helpers.row('Spawn Saved Slot', self:slotSummary(self.garageSlot), function() self:spawnSlot(self.garageSlot) end, 'action')
				helpers.row('Delete Slot', nil, function() self:deleteSlot(self.garageSlot) end, 'action')
				for i = 1, 6 do
					helpers.row('Slot ' .. i, self:slotSummary(i), function()
						self.garageSlot = i
						if self.garage[i] then self:spawnSlot(i) else self:saveSlot(i) end
					end, 'action')
				end
				return true
			elseif name == 'Remote Vehicle Tools' then
				helpers.number('Detection Range', self, 'remoteRange', 5, 100, 5, ' m')
				helpers.row('Repair Nearest Vehicle', nil, function() self:remoteRepair() end, 'action')
				helpers.row('Unlock Nearest Vehicle', nil, function() self:remoteUnlock() end, 'action')
				helpers.row('Flip Nearest Vehicle', nil, function() self:remoteFlip() end, 'action')
				helpers.row('Copy Nearest Info', nil, function() self:remoteInspect() end, 'action')
				return true
			end
			return false
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_11_weapon_skin_tuner.lua (321L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 11: WEAPON SKIN TUNER & TELEMETRY
		--   - Live Per-Weapon Tint Selector (Classic 8 + Mk II 32 GTA V finishes)
		--   - Individual Attachment Toggles (Suppressor, Scope, Grip, Flashlight,
		--     Extended Clip, Heavy Barrel, Muzzle Brake, Compensator)
		--   - 5 Saved Weapon Loadout Presets + Current Loadout Save/Load
		--   - Optional Combat Telemetry Pill (Shots, Hits, Crits, Accuracy %, Damage)
		--   - Quick Aimbot Tuning Presets (Legit Soft, Balanced, Snap Fast, Sniper)
		-- =========================================================================

		local U, B, CrystalFX, CrystalThemes = C.U, C.B, C.CrystalFX, C.CrystalThemes
		local optionalNative, vClamp, notify = C.optionalNative, C.vClamp, C.notify
		local V4 = C.V4
		local Combat = V4.Combat

		local WTuner = {
			tintIdx = 1,
			tintNames = {
				'Black', 'Green', 'Gold', 'Pink', 'Army', 'LSPD', 'Orange', 'Platinum',
				'Mk2 Classic Black', 'Mk2 Classic Gray', 'Mk2 Two-Tone', 'Mk2 White',
				'Mk2 Beige', 'Mk2 Green', 'Mk2 Blue', 'Mk2 Earth', 'Mk2 Brown',
				'Mk2 Red Contrast', 'Mk2 Blue Contrast', 'Mk2 Yellow Contrast',
				'Mk2 Orange Contrast', 'Mk2 Bold Pink', 'Mk2 Bold Purple',
				'Mk2 Bold Orange', 'Mk2 Bold Green', 'Mk2 Bold Red', 'Mk2 Metallic Purple',
				'Mk2 Metallic Gold', 'Mk2 Metallic Blue', 'Mk2 Metallic Cyan',
			},
			tintIds = {
				0, 1, 2, 3, 4, 5, 6, 7,
				0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 25, 23, 28, 30,
			},
			loadoutSlot = 1,
			savedLoadouts = {},
			stats = {
				enabled = false,
				shots = 0,
				hits = 0,
				crits = 0,
				damage = 0,
				wasShooting = false,
				lastHitSeen = 0,
			},
			aimPresets = {
				{name = 'Legit Soft', fov = 18, smooth = 85, glitchFov = 110, glitchSmooth = 80},
				{name = 'Balanced', fov = 30, smooth = 55, glitchFov = 180, glitchSmooth = 55},
				{name = 'Snap Fast', fov = 55, smooth = 22, glitchFov = 260, glitchSmooth = 25},
				{name = 'Sniper Precise', fov = 14, smooth = 70, glitchFov = 95, glitchSmooth = 72},
			},
			quickLoadouts = {
				{
					name = 'Tactical CQB',
					weapons = {
						{'WEAPON_COMBATPISTOL', 300},
						{'WEAPON_SMG_MK2', 500},
						{'WEAPON_PUMPSHOTGUN_MK2', 140},
						{'WEAPON_SPECIALCARBINE_MK2', 600},
						{'WEAPON_KNIFE', 1},
					},
				},
				{
					name = 'Sniper Recon',
					weapons = {
						{'WEAPON_PISTOL_MK2', 250},
						{'WEAPON_HEAVYSNIPER_MK2', 120},
						{'WEAPON_MARKSMANRIFLE_MK2', 180},
						{'WEAPON_CARBINERIFLE_MK2', 500},
						{'GADGET_PARACHUTE', 1},
					},
				},
				{
					name = 'Heavy Assault',
					weapons = {
						{'WEAPON_COMBATMG_MK2', 900},
						{'WEAPON_ASSAULTSHOTGUN', 200},
						{'WEAPON_ASSAULTRIFLE_MK2', 600},
						{'WEAPON_RPG', 20},
						{'WEAPON_GRENADE', 25},
					},
				},
				{
					name = 'Stealth Agent',
					weapons = {
						{'WEAPON_HEAVYPISTOL', 250},
						{'WEAPON_ASSAULTSMG', 450},
						{'WEAPON_CARBINERIFLE', 550},
						{'WEAPON_SWITCHBLADE', 1},
						{'WEAPON_SMOKEGRENADE', 25},
					},
				},
				{
					name = 'Street Classic',
					weapons = {
						{'WEAPON_PISTOL50', 220},
						{'WEAPON_MICROSMG', 450},
						{'WEAPON_SAWNOFFSHOTGUN', 120},
						{'WEAPON_COMPACTRIFLE', 500},
						{'WEAPON_BAT', 1},
					},
				},
			},
			compGroups = {
				{'Suppressor', {
					'COMPONENT_AT_PI_SUPP', 'COMPONENT_AT_PI_SUPP_02', 'COMPONENT_AT_AR_SUPP',
					'COMPONENT_AT_AR_SUPP_02', 'COMPONENT_AT_SR_SUPP', 'COMPONENT_AT_SR_SUPP_03',
				}},
				{'Extended Mag', {
					'COMPONENT_PISTOL_CLIP_02', 'COMPONENT_COMBATPISTOL_CLIP_02', 'COMPONENT_APPISTOL_CLIP_02',
					'COMPONENT_PISTOL_MK2_CLIP_02', 'COMPONENT_SMG_CLIP_02', 'COMPONENT_SMG_MK2_CLIP_02',
					'COMPONENT_ASSAULTRIFLE_CLIP_02', 'COMPONENT_ASSAULTRIFLE_MK2_CLIP_02',
					'COMPONENT_CARBINERIFLE_CLIP_02', 'COMPONENT_CARBINERIFLE_MK2_CLIP_02',
					'COMPONENT_SPECIALCARBINE_CLIP_02', 'COMPONENT_SPECIALCARBINE_MK2_CLIP_02',
					'COMPONENT_COMBATMG_CLIP_02', 'COMPONENT_HEAVYSNIPER_MK2_CLIP_02',
					'COMPONENT_MARKSMANRIFLE_MK2_CLIP_02', 'COMPONENT_PUMPSHOTGUN_MK2_CLIP_02',
				}},
				{'Optic / Scope', {
					'COMPONENT_AT_SIGHTS', 'COMPONENT_AT_SCOPE_MACRO', 'COMPONENT_AT_SCOPE_MACRO_02',
					'COMPONENT_AT_SCOPE_MEDIUM', 'COMPONENT_AT_SCOPE_MEDIUM_MK2',
					'COMPONENT_AT_SCOPE_LARGE', 'COMPONENT_AT_SCOPE_LARGE_MK2', 'COMPONENT_AT_SCOPE_MAX',
					'COMPONENT_AT_PI_RAIL',
				}},
				{'Foregrip', {
					'COMPONENT_AT_AR_AFGRIP', 'COMPONENT_AT_AR_AFGRIP_02',
				}},
				{'Flashlight', {
					'COMPONENT_AT_PI_FLSH', 'COMPONENT_AT_PI_FLSH_02', 'COMPONENT_AT_AR_FLSH',
				}},
				{'Heavy Barrel', {
					'COMPONENT_AT_AR_BARREL_02', 'COMPONENT_AT_CR_BARREL_02', 'COMPONENT_AT_SC_BARREL_02',
					'COMPONENT_AT_SR_BARREL_02', 'COMPONENT_AT_MG_BARREL_02', 'COMPONENT_AT_BP_BARREL_02',
				}},
				{'Compensator / Muzzle', {
					'COMPONENT_AT_PI_COMP', 'COMPONENT_AT_MUZZLE_01', 'COMPONENT_AT_MUZZLE_02',
					'COMPONENT_AT_MUZZLE_04', 'COMPONENT_AT_MUZZLE_08',
				}},
			},
		}
		V4.WeaponTuner = WTuner

		function WTuner:currentWeapon()
			if type(PlayerPedId) ~= 'function' or type(GetSelectedPedWeapon) ~= 'function' then return 0, 0 end
			local ped = optionalNative('PlayerPedId', 0)
			if not ped or ped == 0 then return 0, 0 end
			local wh = optionalNative('GetSelectedPedWeapon', 0, ped)
			if not wh or wh == 0 or wh == -1569615261 then return ped, 0 end
			return ped, wh
		end

		function WTuner:applyTint(idx)
			local ped, wh = self:currentWeapon()
			if wh == 0 then notify('Equipa un arma primero'); return end
			self.tintIdx = vClamp(idx, 1, #self.tintIds)
			local tId = self.tintIds[self.tintIdx]
			if type(SetPedWeaponTintIndex) == 'function' then
				pcall(SetPedWeaponTintIndex, ped, wh, tId)
				notify('Acabado: ' .. self.tintNames[self.tintIdx])
			else
				notify('SetPedWeaponTintIndex no disponible')
			end
		end

		function WTuner:toggleComponentGroup(label, hashes)
			local ped, wh = self:currentWeapon()
			if wh == 0 then notify('Equipa un arma primero'); return end
			if type(GetHashKey) ~= 'function' or type(GiveWeaponComponentToPed) ~= 'function' then
				notify('Nativas de accesorios no disponibles')
				return
			end
			for _, cname in ipairs(hashes) do
				local ch = GetHashKey(cname)
				local compat = true
				if type(DoesWeaponTakeWeaponComponent) == 'function' then
					local ok, r = pcall(DoesWeaponTakeWeaponComponent, wh, ch)
					compat = ok and r == true
				end
				if compat then
					local hasIt = type(HasPedGotWeaponComponent) == 'function' and optionalNative('HasPedGotWeaponComponent', false, ped, wh, ch)
					if hasIt and type(RemoveWeaponComponentFromPed) == 'function' then
						pcall(RemoveWeaponComponentFromPed, ped, wh, ch)
						notify(label .. ' quitado')
					else
						pcall(GiveWeaponComponentToPed, ped, wh, ch)
						notify(label .. ' equipado')
					end
					return
				end
			end
			notify(label .. ' no compatible con esta arma')
		end

		function WTuner:saveCurrentInventory(slot)
			local ped = type(PlayerPedId) == 'function' and optionalNative('PlayerPedId', 0) or 0
			if ped == 0 or type(HasPedGotWeapon) ~= 'function' or type(GetHashKey) ~= 'function' then
				notify('Nativas no disponibles')
				return
			end
			local list = {}
			for _, group in pairs(Combat.arsenal) do
				for _, w in ipairs(group) do
					local h = GetHashKey(w[2])
					if optionalNative('HasPedGotWeapon', false, ped, h, false) then
						local ammo = type(GetAmmoInPedWeapon) == 'function' and optionalNative('GetAmmoInPedWeapon', w[3], ped, h) or w[3]
						list[#list + 1] = {w[2], math.max(1, tonumber(ammo) or w[3])}
					end
				end
			end
			self.savedLoadouts[slot] = list
			notify(string.format('Loadout %d guardado (%d armas)', slot, #list))
		end

		function WTuner:loadSavedInventory(slot)
			local list = self.savedLoadouts[slot]
			if not list or #list == 0 then notify('Slot vacío'); return end
			for _, w in ipairs(list) do
				Combat:giveWeapon(w[1], w[2])
			end
			notify(string.format('Loadout %d cargado (%d armas)', slot, #list))
		end

		function WTuner:applyAimPreset(pr)
			if U.values and U.values[1] then
				U.values[1].radius = pr.fov
				U.values[1].speed = pr.smooth
			end
			if C.GlitchAim then
				C.GlitchAim.fov = pr.glitchFov
				C.GlitchAim.smooth = pr.glitchSmooth
			end
			notify('Aim Preset: ' .. pr.name)
		end

		function WTuner:resetStats()
			self.stats.shots = 0
			self.stats.hits = 0
			self.stats.crits = 0
			self.stats.damage = 0
			notify('Telemetría reiniciada')
		end

		function WTuner:updateStats()
			local st = self.stats
			if not st.enabled then return end
			if type(PlayerPedId) ~= 'function' or type(IsPedShooting) ~= 'function' then return end
			local ped = optionalNative('PlayerPedId', 0)
			if ped == 0 then return end
			local shooting = optionalNative('IsPedShooting', false, ped) == true
			if shooting and not st.wasShooting then
				st.shots = st.shots + 1
			end
			st.wasShooting = shooting

			if Combat.hitAt > st.lastHitSeen then
				st.lastHitSeen = Combat.hitAt
				st.hits = st.hits + 1
				if Combat.hitCrit then st.crits = st.crits + 1 end
			end
		end

		function WTuner:drawTelemetryHUD()
			local st = self.stats
			if not st.enabled then return end
			local _, _, sw, sh = C.frame()
			local pal = CrystalThemes.live or CrystalThemes:update()
			local acc = st.shots > 0 and vClamp(math.floor(st.hits / st.shots * 100 + 0.5), 0, 100) or 0
			local line1 = string.format('SHOTS %d  •  HITS %d  •  CRITS %d  •  %d%%', st.shots, st.hits, st.crits, acc)
			local w = B.textWidth(line1, 9.2, 'bold') + 26
			local x = math.floor((sw - w) * 0.5)
			local y = sh - 46
			local base = U.settings.blur and pal.glassDark or pal.glassLight
			B.DrawRectFilled(x, y, w, 24, base[1], base[2], base[3], 0.88, 9)
			B.DrawRect(x, y, w, 24, pal.border[1], pal.border[2], pal.border[3], 0.28, 1, 9)
			B.DrawText(x + 13, y + 6, line1, 9.2, pal.rim[1], pal.rim[2], pal.rim[3], 1, 'bold')
		end

		function WTuner:extendMenu(name, rows, helpers)
			if name == 'Combat' then
				helpers.go('Weapon Skin Tuner')
				helpers.go('Saved Loadouts')
				helpers.go('Aim Presets')
				helpers.go('Combat Telemetry')
				return true
			elseif name == 'Weapon Skin Tuner' then
				local _, wh = self:currentWeapon()
				local wn = (wh ~= 0 and V4.getWeaponName) and V4.getWeaponName(wh) or 'Equipa un arma'
				helpers.row('Current Weapon', wn ~= '' and wn or 'Equipa un arma', nil, 'log')
				helpers.choice('Weapon Finish', self, 'tintIdx', self.tintNames, function(i) self:applyTint(i) end)
				for _, grp in ipairs(self.compGroups) do
					helpers.row('Toggle ' .. grp[1], nil, function() self:toggleComponentGroup(grp[1], grp[2]) end, 'action')
				end
				helpers.row('Max All Attachments', nil, function() Combat:maxAttachmentsCurrent() end, 'action')
				return true
			elseif name == 'Saved Loadouts' then
				for _, pr in ipairs(self.quickLoadouts) do
					helpers.row(pr.name, #pr.weapons .. ' armas', function()
						for _, w in ipairs(pr.weapons) do Combat:giveWeapon(w[1], w[2]) end
						notify('Loadout aplicado: ' .. pr.name)
					end, 'action')
				end
				helpers.choice('Custom Slot', self, 'loadoutSlot', {'Slot 1', 'Slot 2', 'Slot 3', 'Slot 4', 'Slot 5'})
				helpers.row('Save Current Inventory', self.savedLoadouts[self.loadoutSlot] and (#self.savedLoadouts[self.loadoutSlot] .. ' armas') or 'Vacío', function()
					self:saveCurrentInventory(self.loadoutSlot)
				end, 'action')
				helpers.row('Load Saved Slot', self.savedLoadouts[self.loadoutSlot] and (#self.savedLoadouts[self.loadoutSlot] .. ' armas') or 'Vacío', function()
					self:loadSavedInventory(self.loadoutSlot)
				end, 'action')
				return true
			elseif name == 'Aim Presets' then
				for _, pr in ipairs(self.aimPresets) do
					helpers.row(pr.name, string.format('FOV %d / Sm %d', pr.fov, pr.smooth), function() self:applyAimPreset(pr) end, 'action')
				end
				return true
			elseif name == 'Combat Telemetry' then
				helpers.toggle('Show Telemetry Bar', self.stats, 'enabled')
				helpers.row('Shots Fired', tostring(self.stats.shots), nil, 'log')
				helpers.row('Hits Landed', tostring(self.stats.hits), nil, 'log')
				helpers.row('Critical Hits', tostring(self.stats.crits), nil, 'log')
				local acc = self.stats.shots > 0 and math.floor(self.stats.hits / self.stats.shots * 100 + 0.5) or 0
				helpers.row('Accuracy', tostring(acc) .. '%', nil, 'log')
				helpers.row('Reset Counters', nil, function() self:resetStats() end, 'action')
				return true
			end
			return false
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_12_world_objects_interiors.lua (251L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 12: INTERIORS, PROP SPAWNER & OBJ ESP
		--   - 35 Curated GTA V IPL / Interior Teleports with RequestIpl + ground-Z
		--   - 30 Tactical & RP Prop Spawner entries (owned & cleanly removable)
		--   - Optional CObject / Pickup ESP (throttled pool scanner, filterable)
		-- =========================================================================

		local U, B, Services, ESP = C.U, C.B, C.Services, C.ESP
		local optionalNative, vClamp, position, notify = C.optionalNative, C.vClamp, C.position, C.notify
		local V4 = C.V4

		local WorldPlus = {
			intCatIdx = 1,
			propCatIdx = 1,
			spawnedProps = {},
			objEsp = {
				enabled = false,
				maxDist = 80,
				maxCount = 20,
				filterIdx = 1, -- 1=All, 2=Crates/Bags, 3=Weapons/Tech, 4=Barriers/Cones
				list = {},
				nextScan = 0,
			},
		}
		V4.WorldPlus = WorldPlus

		-- 35 Real GTA V Interiors & Hidden IPL Locations (name, x, y, z, optional IPL)
		WorldPlus.interiors = {
			{'FIB Floor 47',          134.58,  -766.48,  234.15, 'FIBlobby'},
			{'FIB Floor 49',          136.00,  -750.00,  262.86, nil},
			{'FIB Lobby',             105.45,  -745.48,  45.75,  'FIBlobby'},
			{'Humane Labs Tunnel',    3525.49, 3705.30,  20.99,  nil},
			{'Humane Labs Interior',  3619.74, 3743.91,  28.69,  nil},
			{'Union Depository Vault',2.69,    -667.01,  16.13,  nil},
			{'Pacific Standard Vault',255.85,  217.03,   101.68, nil},
			{'Diamond Casino Lobby',  935.91,  47.19,    81.09,  nil},
			{'Diamond Penthouse',     976.63,  70.29,    115.16, nil},
			{'Diamond Casino Vault',  2511.20, -238.50,  -70.74, nil},
			{'Maze Bank CEO Office',  -75.84,  -826.98,  243.38, nil},
			{'Lester Garment Factory',716.84,  -962.05,  30.40,  nil},
			{'Lifeinvader Office',    -1047.9, -233.0,   39.0,   'facelobby'},
			{'Trevor Trailer',        1972.61, 3817.04,  33.42,  nil},
			{'Michael House',         -813.60, 179.47,   72.15,  nil},
			{'Franklin Vinewood',     7.11,    536.61,   176.02, nil},
			{'Franklin Aunt House',   -14.38,  -1438.51, 31.10,  nil},
			{'Galaxy Yacht Deck',     -2043.9, -1031.5,  11.98,  'hei_yacht_heist'},
			{'Zancudo Bunker',        899.55,  -3246.03, -98.04, nil},
			{'IAA Facility',          483.20,  4810.50,  -58.90, nil},
			{'Avenger Interior',      514.31,  4885.87,  -62.58, nil},
			{'Kosatka Submarine',     1561.23, 385.87,   -49.68, nil},
			{'Airport Hangar',        -1266.0, -3014.0,  -48.5,  nil},
			{'O-Neil Farmhouse',      2441.2,  4968.5,   51.7,   nil},
			{'LS Morgue',             275.44,  -1361.11, 24.53,  'Coroner_Int_on'},
			{'Psychiatrist Office',   -1902.6, -572.6,   19.1,   nil},
			{'Bahama Mamas',          -1388.0, -618.4,   30.8,   'bkr_bi_hw1_13_int'},
			{'Tequi-la-la',           -556.5,  286.3,    82.2,   'v_rockclub'},
			{'Comedy Club',           -430.0,  261.2,    83.0,   nil},
			{'Vanilla Unicorn',       128.8,   -1298.2,  29.2,   nil},
			{'Meat Packing Plant',    981.5,   -2167.8,  29.5,   nil},
			{'Recycling Plant',       -595.4,  -1616.2,  33.0,   nil},
			{'IAA Server Farm',       2168.0,  2920.0,   -81.0,  nil},
			{'Cluckin Bell Factory',  -72.6,   6255.2,   31.1,   nil},
			{'Torture Room',          136.5,   -2203.1,  7.3,    nil},
			{'Cargo Plane Hold',      -975.0,  -2997.0,  13.9,   'cargoship'},
		}

		-- 30 Real GTA V Tactical / RP Prop Models
		WorldPlus.propCats = {'Barriers', 'Tactical', 'RP & Camp', 'Ramps & Stunt'}
		WorldPlus.props = {
			Barriers = {
				{'Road Cone', 'prop_roadcone02a'},
				{'Striped Cone', 'prop_roadcone01a'},
				{'Work Barrier', 'prop_barrier_work05'},
				{'Concrete Barrier', 'prop_mp_conc_barrier_01'},
				{'Police Barrier', 'prop_barrier_work06a'},
				{'Metal Barricade', 'prop_fnclink_03b'},
				{'Sandbag Wall', 'prop_mb_sandblock_01'},
				{'Bollard Post', 'prop_bollard_02a'},
			},
			Tactical = {
				{'Weapon Crate', 'prop_box_ammo03a'},
				{'Military Crate', 'prop_mil_crate_01'},
				{'Money Bag', 'prop_money_bag_01'},
				{'Gold Case', 'prop_security_case_01'},
				{'Laptop', 'prop_laptop_01a'},
				{'Floodlight', 'prop_worklight_03b'},
				{'Radar Dish', 'prop_air_radar_01'},
				{'Safe Box', 'prop_ld_int_safe_01'},
			},
			['RP & Camp'] = {
				{'Camp Tent', 'prop_skid_tent_01'},
				{'Campfire', 'prop_beach_fire'},
				{'Folding Table', 'prop_table_03'},
				{'Folding Chair', 'prop_skid_chair_01'},
				{'Cooler Box', 'prop_coolbox_01'},
				{'Speaker Box', 'prop_speaker_01'},
				{'Radio', 'prop_radio_01'},
				{'Garbage Bin', 'prop_bin_05a'},
			},
			['Ramps & Stunt'] = {
				{'Small Ramp', 'prop_mp_ramp_01'},
				{'Medium Ramp', 'prop_mp_ramp_02'},
				{'Large Ramp', 'prop_mp_ramp_03'},
				{'Stunt Platform', 'stt_prop_stunt_landing_zone_01'},
				{'Speed Boost Pad', 'stt_prop_track_speedup'},
				{'Jump Gate', 'stt_prop_hoop_tyre_01a'},
			},
		}

		function WorldPlus:tpInterior(entry)
			local name, x, y, z, ipl = entry[1], entry[2], entry[3], entry[4], entry[5]
			if ipl and type(RequestIpl) == 'function' then
				pcall(RequestIpl, ipl)
			end
			if type(RequestCollisionAtCoord) == 'function' then
				pcall(RequestCollisionAtCoord, x, y, z)
			end
			if V4.Teleport then
				V4.Teleport:go(x, y, z, name)
			elseif V4.Online then
				V4.Online:teleportCoords(x, y, z)
			end
		end

		function WorldPlus:spawnProp(modelName, label)
			if type(CreateObject) ~= 'function' or type(PlayerPedId) ~= 'function' then
				notify('CreateObject no disponible')
				return
			end
			Services:loadModel(modelName, function(hash)
				local ped = optionalNative('PlayerPedId', 0)
				local pos = optionalNative('GetOffsetFromEntityInWorldCoords', nil, ped, 0.0, 2.5, 0.0)
				local hdg = optionalNative('GetEntityHeading', 0.0, ped)
				if not pos then return end
				local ok, obj = pcall(CreateObject, hash, pos.x, pos.y, pos.z, false, false, false)
				if not ok or not obj or obj == 0 then
					notify('Error creando prop: ' .. tostring(label))
					return
				end
				if type(SetEntityHeading) == 'function' then pcall(SetEntityHeading, obj, hdg) end
				if type(PlaceObjectOnGroundProperly) == 'function' then pcall(PlaceObjectOnGroundProperly, obj) end
				if type(FreezeEntityPosition) == 'function' then pcall(FreezeEntityPosition, obj, true) end
				self.spawnedProps[#self.spawnedProps + 1] = obj
				Services.ownedEntities[#Services.ownedEntities + 1] = obj
				notify('Prop creado: ' .. tostring(label))
			end)
		end

		function WorldPlus:clearSpawnedProps()
			local n = 0
			for _, obj in ipairs(self.spawnedProps) do
				if optionalNative('DoesEntityExist', false, obj) then
					if type(SetEntityAsMissionEntity) == 'function' then pcall(SetEntityAsMissionEntity, obj, true, true) end
					if type(DeleteEntity) == 'function' then pcall(DeleteEntity, obj); n = n + 1 end
				end
			end
			self.spawnedProps = {}
			notify('Props eliminados: ' .. n)
		end

		function WorldPlus:scanObjects(now)
			local cfg = self.objEsp
			if not cfg.enabled then cfg.list = {}; return end
			if now < cfg.nextScan then return end
			cfg.nextScan = now + 450
			if type(GetGamePool) ~= 'function' or type(PlayerPedId) ~= 'function' then cfg.list = {}; return end
			local origin = position(optionalNative('PlayerPedId', 0))
			if not origin then cfg.list = {}; return end
			local ok, pool = pcall(GetGamePool, 'CObject')
			if not ok or type(pool) ~= 'table' then cfg.list = {}; return end

			local maxD2 = (cfg.maxDist or 80) ^ 2
			local cap = vClamp(cfg.maxCount or 20, 5, 35)
			local out = {}
			for _, obj in ipairs(pool) do
				if obj ~= 0 and optionalNative('DoesEntityExist', false, obj) then
					local p = position(obj)
					if p then
						local dx, dy, dz = p.x - origin.x, p.y - origin.y, p.z - origin.z
						local d2 = dx * dx + dy * dy + dz * dz
						if d2 <= maxD2 then
							local model = optionalNative('GetEntityModel', 0, obj)
							out[#out + 1] = {
								obj = obj,
								model = model,
								dist = math.sqrt(d2),
							}
							if #out >= cap then break end
						end
					end
				end
			end
			table.sort(out, function(a, b) return a.dist < b.dist end)
			cfg.list = out
		end

		function WorldPlus:drawObjectESP()
			local cfg = self.objEsp
			if not cfg.enabled then return end
			local _, now = C.frame()
			self:scanObjects(now)
			for _, item in ipairs(cfg.list) do
				if optionalNative('DoesEntityExist', false, item.obj) then
					local p = position(item.obj)
					if p then
						local okS, sx, sy = ESP:project(p.x, p.y, p.z + 0.35)
						if okS then
							local fade = math.max(0.28, 1 - item.dist / math.max(1, cfg.maxDist or 80))
							B.DrawCircle(sx, sy, 3.0, true, 0.72, 0.56, 1.0, fade * 0.9, 1, 10)
							local lbl = string.format('OBJ %.0fm', item.dist)
							local tw = B.textWidth(lbl, 8.2, 'menu')
							B.DrawText(sx - tw * 0.5, sy + 5, lbl, 8.2, 0.86, 0.78, 1.0, fade * 0.9, 'menu')
						end
					end
				end
			end
		end

		function WorldPlus:extendMenu(name, rows, helpers)
			if name == 'World' then
				helpers.go('Interior Teleports')
				helpers.go('Prop Spawner')
				helpers.go('Object ESP')
				return true
			elseif name == 'Interior Teleports' then
				for _, it in ipairs(self.interiors) do
					helpers.row(it[1], it[5] and 'IPL' or 'INT', function() self:tpInterior(it) end, 'action')
				end
				return true
			elseif name == 'Prop Spawner' then
				helpers.row('Remove Spawned Props', tostring(#self.spawnedProps), function() self:clearSpawnedProps() end, 'action')
				for _, cat in ipairs(self.propCats) do
					helpers.go('Props: ' .. cat)
				end
				return true
			elseif name:sub(1, 7) == 'Props: ' then
				local cat = name:sub(8)
				local list = self.props[cat] or {}
				for _, pr in ipairs(list) do
					helpers.row(pr[1], 'Spawn', function() self:spawnProp(pr[2], pr[1]) end, 'action')
				end
				return true
			elseif name == 'Object ESP' then
				helpers.toggle('Enable Object ESP', self.objEsp, 'enabled')
				helpers.number('Max distance', self.objEsp, 'maxDist', 20, 200, 10, ' m')
				helpers.number('Max objects', self.objEsp, 'maxCount', 5, 35, 5, '')
				helpers.row('Active Objects Found', tostring(#self.objEsp.list), nil, 'log')
				return true
			end
			return false
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_13_player_wardrobe_presets.lua (251L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 13: WARDROBE, OUTFIT IO & EMOTES
		--   - Direct GTA V Ped Component & Prop Editor (drawable + texture live!)
		--   - Safe Outfit Clipboard Export / Import (K0OUT/1 whitelisted format)
		--   - Randomize Outfit / Strip Props / Reset Default Components
		--   - Extended Emote & Animation Library (28 real GTA V scenarios/anims)
		-- =========================================================================

		local H, S = C.H, C.S
		local optionalNative, vClamp, notify = C.optionalNative, C.vClamp, C.notify
		local V4 = C.V4

		local Wardrobe = {
			components = {
				{1,  'Mask'},
				{2,  'Hair'},
				{3,  'Torso / Arms'},
				{4,  'Pants'},
				{5,  'Bag / Parachute'},
				{6,  'Shoes'},
				{7,  'Accessories'},
				{8,  'Undershirt'},
				{9,  'Body Armor'},
				{10, 'Decals'},
				{11, 'Jacket / Top'},
			},
			props = {
				{0, 'Hat'},
				{1, 'Glasses'},
				{2, 'Ears'},
				{6, 'Watch'},
				{7, 'Bracelet'},
			},
			emotes = {
				{'Salute',          'anim', 'mp_player_int_uppersalute', 'mp_player_int_salute'},
				{'Hands Up',        'anim', 'missminuteman_1ig_2', 'handsup_enter'},
				{'Facepalm',        'anim', 'anim@mp_player_intcelebrationmale@face_palm', 'face_palm'},
				{'Wave',            'anim', 'friends@frj@ig_1', 'wave_a'},
				{'Clap',            'anim', 'amb@world_human_cheering@male_a', 'base'},
				{'Cross Arms',      'anim', 'amb@world_human_cop_idles@male@idle_b', 'idle_e'},
				{'Kneel',           'scen', 'CODE_HUMAN_MEDIC_KNEEL'},
				{'Sit Ground',      'scen', 'WORLD_HUMAN_PICNIC'},
				{'Sit Wall',        'scen', 'WORLD_HUMAN_SEAT_WALL'},
				{'Lean Bar',        'scen', 'PROP_HUMAN_BUM_SHOPPING_CART'},
				{'Lean Wall',       'scen', 'WORLD_HUMAN_LEANING'},
				{'Pushups',         'scen', 'WORLD_HUMAN_PUSH_UPS'},
				{'Situps',          'scen', 'WORLD_HUMAN_SIT_UPS'},
				{'Yoga',            'scen', 'WORLD_HUMAN_YOGA'},
				{'Smoke',           'scen', 'WORLD_HUMAN_SMOKING'},
				{'Coffee',          'scen', 'WORLD_HUMAN_AA_COFFEE'},
				{'Drink',           'scen', 'WORLD_HUMAN_DRINKING'},
				{'Phone',           'scen', 'WORLD_HUMAN_STAND_MOBILE'},
				{'Binoculars',      'scen', 'WORLD_HUMAN_BINOCULARS'},
				{'Clipboard',       'scen', 'WORLD_HUMAN_CLIPBOARD'},
				{'Guitar',          'scen', 'WORLD_HUMAN_MUSICIAN'},
				{'Security Torch',  'scen', 'WORLD_HUMAN_SECURITY_SHINE_TORCH'},
				{'Mechanic Fix',    'scen', 'WORLD_HUMAN_VEHICLE_MECHANIC'},
				{'Weld',            'scen', 'WORLD_HUMAN_WELDING'},
				{'Dig / Hammer',    'scen', 'WORLD_HUMAN_HAMMERING'},
				{'CPR',             'scen', 'CODE_HUMAN_MEDIC_TEND_TO_DEAD'},
				{'Guard Stand',     'scen', 'WORLD_HUMAN_GUARD_STAND'},
				{'Cheer',           'scen', 'WORLD_HUMAN_CHEERING'},
			},
			lastDict = nil,
		}
		V4.Wardrobe = Wardrobe

		function Wardrobe:myPed()
			if type(PlayerPedId) ~= 'function' then return 0 end
			return optionalNative('PlayerPedId', 0) or 0
		end

		function Wardrobe:cycleComponent(compId, dir, isTex)
			local ped = self:myPed()
			if ped == 0 or type(SetPedComponentVariation) ~= 'function' then notify('Nativas no disponibles'); return end
			local maxD = type(GetNumberOfPedDrawableVariations) == 'function' and optionalNative('GetNumberOfPedDrawableVariations', 0, ped, compId) or 0
			if maxD <= 0 then notify('Sin variaciones'); return end
			local curD = optionalNative('GetPedDrawableVariation', 0, ped, compId)
			local curT = optionalNative('GetPedTextureVariation', 0, ped, compId)
			if isTex then
				local maxT = type(GetNumberOfPedTextureVariations) == 'function' and optionalNative('GetNumberOfPedTextureVariations', 1, ped, compId, curD) or 1
				local nxtT = (curT + (dir or 1)) % math.max(1, maxT)
				pcall(SetPedComponentVariation, ped, compId, curD, nxtT, 2)
			else
				local nxtD = (curD + (dir or 1)) % maxD
				pcall(SetPedComponentVariation, ped, compId, nxtD, 0, 2)
			end
		end

		function Wardrobe:cycleProp(propId, dir)
			local ped = self:myPed()
			if ped == 0 or type(SetPedPropIndex) ~= 'function' then notify('Nativas no disponibles'); return end
			local maxP = type(GetNumberOfPedPropDrawableVariations) == 'function' and optionalNative('GetNumberOfPedPropDrawableVariations', 0, ped, propId) or 0
			local curP = optionalNative('GetPedPropIndex', -1, ped, propId)
			local nxt = curP + (dir or 1)
			if nxt < -1 then nxt = maxP - 1 end
			if nxt >= maxP then nxt = -1 end
			if nxt < 0 then
				if type(ClearPedProp) == 'function' then pcall(ClearPedProp, ped, propId) end
			else
				pcall(SetPedPropIndex, ped, propId, nxt, 0, true)
			end
		end

		function Wardrobe:randomize()
			local ped = self:myPed()
			if ped == 0 or type(SetPedComponentVariation) ~= 'function' then notify('Nativas no disponibles'); return end
			for _, c in ipairs(self.components) do
				local maxD = type(GetNumberOfPedDrawableVariations) == 'function' and optionalNative('GetNumberOfPedDrawableVariations', 0, ped, c[1]) or 0
				if maxD > 0 then
					local d = math.random(0, maxD - 1)
					local maxT = type(GetNumberOfPedTextureVariations) == 'function' and optionalNative('GetNumberOfPedTextureVariations', 1, ped, c[1], d) or 1
					local t = maxT > 1 and math.random(0, maxT - 1) or 0
					pcall(SetPedComponentVariation, ped, c[1], d, t, 2)
				end
			end
			notify('Outfit aleatorizado')
		end

		function Wardrobe:stripProps()
			local ped = self:myPed()
			if ped == 0 or type(ClearAllPedProps) ~= 'function' then notify('Nativa no disponible'); return end
			pcall(ClearAllPedProps, ped)
			notify('Accesorios quitados')
		end

		function Wardrobe:resetDefault()
			local ped = self:myPed()
			if ped == 0 or type(SetPedDefaultComponentVariation) ~= 'function' then notify('Nativa no disponible'); return end
			pcall(SetPedDefaultComponentVariation, ped)
			notify('Ropa reseteada por defecto')
		end

		function Wardrobe:exportOutfit()
			local ped = self:myPed()
			if ped == 0 then notify('Ped no disponible'); return end
			local lines = {'K0OUT/1'}
			for _, c in ipairs(self.components) do
				local d = optionalNative('GetPedDrawableVariation', 0, ped, c[1])
				local t = optionalNative('GetPedTextureVariation', 0, ped, c[1])
				lines[#lines + 1] = string.format('c.%d=%d:%d', c[1], d, t)
			end
			for _, pr in ipairs(self.props) do
				local d = optionalNative('GetPedPropIndex', -1, ped, pr[1])
				local t = optionalNative('GetPedPropTextureIndex', 0, ped, pr[1])
				lines[#lines + 1] = string.format('p.%d=%d:%d', pr[1], d, t)
			end
			if S.CopyToClipboard then
				pcall(S.CopyToClipboard, table.concat(lines, '\n'))
				notify('Outfit copiado al portapapeles')
			end
		end

		function Wardrobe:importOutfit()
			if type(H.getClipboard) ~= 'function' then notify('Portapapeles no disponible'); return end
			local okR, raw = pcall(H.getClipboard)
			if not okR or type(raw) ~= 'string' or not raw:match('^K0OUT/1[\r\n]') then
				notify('El portapapeles no contiene un outfit K0OUT/1')
				return
			end
			local ped = self:myPed()
			if ped == 0 then return end
			local applied = 0
			for line in raw:gmatch('[^\r\n]+') do
				local kind, idS, dS, tS = line:match('^([cp])%.(%d+)=(%-?%d+):(%-?%d+)$')
				if kind then
					local id, d, t = tonumber(idS), tonumber(dS), tonumber(tS)
					if id and d and t then
						if kind == 'c' and d >= 0 and type(SetPedComponentVariation) == 'function' then
							pcall(SetPedComponentVariation, ped, id, d, math.max(0, t), 2)
							applied = applied + 1
						elseif kind == 'p' then
							if d < 0 and type(ClearPedProp) == 'function' then
								pcall(ClearPedProp, ped, id)
							elseif type(SetPedPropIndex) == 'function' then
								pcall(SetPedPropIndex, ped, id, d, math.max(0, t), true)
							end
							applied = applied + 1
						end
					end
				end
			end
			notify('Outfit importado (' .. applied .. ' partes)')
		end

		function Wardrobe:playEmote(em)
			local ped = self:myPed()
			if ped == 0 then return end
			if em[2] == 'scen' then
				if type(TaskStartScenarioInPlace) == 'function' then
					pcall(TaskStartScenarioInPlace, ped, em[3], 0, true)
					notify('Emote: ' .. em[1])
				end
				return
			end
			if type(RequestAnimDict) ~= 'function' or type(TaskPlayAnim) ~= 'function' then
				notify('Nativas de animación no disponibles')
				return
			end
			local dict, anim = em[3], em[4]
			pcall(RequestAnimDict, dict)
			if type(HasAnimDictLoaded) == 'function' and optionalNative('HasAnimDictLoaded', false, dict) then
				if self.lastDict and self.lastDict ~= dict and type(RemoveAnimDict) == 'function' then
					pcall(RemoveAnimDict, self.lastDict)
				end
				self.lastDict = dict
				pcall(TaskPlayAnim, ped, dict, anim, 8.0, -8.0, -1, 49, 0.0, false, false, false)
				notify('Emote: ' .. em[1])
			else
				notify('Cargando animación... pulsa de nuevo')
			end
		end

		function Wardrobe:extendMenu(name, rows, helpers)
			if name == 'Player' then
				helpers.go('Wardrobe Editor')
				helpers.go('Outfit Export/Import')
				helpers.go('Extended Emotes')
				return true
			elseif name == 'Wardrobe Editor' then
				local ped = self:myPed()
				for _, c in ipairs(self.components) do
					local d = ped ~= 0 and optionalNative('GetPedDrawableVariation', 0, ped, c[1]) or 0
					local t = ped ~= 0 and optionalNative('GetPedTextureVariation', 0, ped, c[1]) or 0
					helpers.row(c[2], string.format('D%d T%d', d, t), function(dir) self:cycleComponent(c[1], dir or 1, false) end, 'choice')
				end
				for _, pr in ipairs(self.props) do
					local d = ped ~= 0 and optionalNative('GetPedPropIndex', -1, ped, pr[1]) or -1
					helpers.row('Prop: ' .. pr[2], d < 0 and 'None' or ('#' .. d), function(dir) self:cycleProp(pr[1], dir or 1) end, 'choice')
				end
				return true
			elseif name == 'Outfit Export/Import' then
				helpers.row('Export Outfit (Clipboard)', nil, function() self:exportOutfit() end, 'action')
				helpers.row('Import Outfit (Clipboard)', nil, function() self:importOutfit() end, 'action')
				helpers.row('Randomize Outfit', nil, function() self:randomize() end, 'action')
				helpers.row('Strip All Props', nil, function() self:stripProps() end, 'action')
				helpers.row('Reset Default Skin', nil, function() self:resetDefault() end, 'action')
				return true
			elseif name == 'Extended Emotes' then
				helpers.row('Stop Animation', nil, function()
					local ped = self:myPed()
					if ped ~= 0 and type(ClearPedTasks) == 'function' then pcall(ClearPedTasks, ped) end
					notify('Animación detenida')
				end, 'action')
				for _, em in ipairs(self.emotes) do
					helpers.row(em[1], em[2] == 'anim' and 'ANIM' or 'SCEN', function() self:playEmote(em) end, 'action')
				end
				return true
			end
			return false
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_14_config_manager_extensions.lua (349L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 14: CONFIG MANAGER, DIAGNOSTICS & WIRE
		--   - Unified whitelisted Config Export / Import (K0CFG/4 — NEVER evaluates Lua!)
		--   - Live Native Capability Diagnostics viewer (ClonePed, GamePool, Bones, etc.)
		--   - Wires modules v4_10..v4_13 cleanly into Panel:rows(), V4.update(),
		--     V4.drawWorld(), V4.drawEspExtras(), and V4.QuickSearch.catalog.
		--   - Strictly preserves ZERO side panels outside Visuals ESP & Online Players.
		-- =========================================================================

		local U, H, S, Panel = C.U, C.H, C.S, C.Panel
		local CrystalFX, notify = C.CrystalFX, C.notify
		local V4 = C.V4

		local ConfigMgr = {}
		V4.ConfigMgr = ConfigMgr

		local function serializeFlat(prefix, tbl, out)
			if type(tbl) ~= 'table' then return end
			local keys = {}
			for k, v in pairs(tbl) do
				if type(k) == 'string' and (type(v) == 'boolean' or type(v) == 'number') then
					keys[#keys + 1] = k
				end
			end
			table.sort(keys)
			for _, k in ipairs(keys) do
				out[#out + 1] = prefix .. '.' .. k .. '=' .. tostring(tbl[k])
			end
		end

		function ConfigMgr:exportAll()
			local out = {'K0CFG/4'}
			serializeFlat('s', U.settings, out)
			serializeFlat('c', CrystalFX, out)
			serializeFlat('e', U.espConfig, out)
			serializeFlat('p', U.espPro, out)
			if V4.VehESP then serializeFlat('ve', V4.VehESP.cfg, out) end
			if V4.WorldESP then serializeFlat('we', V4.WorldESP.cfg, out) end
			if V4.Crosshair then serializeFlat('ch', V4.Crosshair.cfg, out) end
			if V4.Combat then
				serializeFlat('cm', V4.Combat.mods, out)
				serializeFlat('ct', V4.Combat.trigger, out)
				serializeFlat('cf', V4.Combat.fx, out)
			end
			if V4.Vehicle then
				serializeFlat('vl', V4.Vehicle.lsc, out)
				serializeFlat('vp', V4.Vehicle.phys, out)
				serializeFlat('vh', V4.Vehicle.hud, out)
			end
			if V4.Player then
				serializeFlat('pm', V4.Player.mods, out)
				serializeFlat('pp', V4.Player.proofs, out)
			end
			if V4.World then serializeFlat('w', V4.World, out) end
			if V4.Enemies then
				serializeFlat('en', V4.Enemies.cfg, out)
				if #V4.Enemies.list > 0 then
					out[#out + 1] = 'el=' .. table.concat(V4.Enemies.list, '|')
				end
			end
			if S.CopyToClipboard then
				pcall(S.CopyToClipboard, table.concat(out, '\n'))
				notify('Config K0CFG/4 copiada (' .. (#out - 1) .. ' claves)')
			end
		end

		function ConfigMgr:importAll()
			if type(H.getClipboard) ~= 'function' then notify('Portapapeles no disponible'); return end
			local okR, raw = pcall(H.getClipboard)
			if not okR or type(raw) ~= 'string' or not raw:match('^K0CFG/4[\r\n]') then
				notify('El portapapeles no contiene K0CFG/4')
				return
			end
			local map = {
				s = U.settings,
				c = CrystalFX,
				e = U.espConfig,
				p = U.espPro,
				ve = V4.VehESP and V4.VehESP.cfg,
				we = V4.WorldESP and V4.WorldESP.cfg,
				ch = V4.Crosshair and V4.Crosshair.cfg,
				cm = V4.Combat and V4.Combat.mods,
				ct = V4.Combat and V4.Combat.trigger,
				cf = V4.Combat and V4.Combat.fx,
				vl = V4.Vehicle and V4.Vehicle.lsc,
				vp = V4.Vehicle and V4.Vehicle.phys,
				vh = V4.Vehicle and V4.Vehicle.hud,
				pm = V4.Player and V4.Player.mods,
				pp = V4.Player and V4.Player.proofs,
				w = V4.World,
				en = V4.Enemies and V4.Enemies.cfg,
			}
			local applied = 0
			for line in raw:gmatch('[^\r\n]+') do
				local elBody = line:match('^el=(.+)$')
				if elBody and V4.Enemies then
					local nextList = {}
					for item in elBody:gmatch('[^|]+') do
						if #nextList < 32 then
							local clean = V4.Enemies:normalize(item)
							if clean ~= '' then nextList[#nextList + 1] = clean end
						end
					end
					V4.Enemies.list = nextList
					if V4.Enemies.saveKvp then V4.Enemies:saveKvp() end
					applied = applied + #nextList
				else
				local grp, key, val = line:match('^([a-z]+)%.([%w_]+)=([%w%.%-]+)$')
				local dst = grp and map[grp]
				if dst and dst[key] ~= nil then
					local def = dst[key]
					if type(def) == 'boolean' and (val == 'true' or val == 'false') then
						dst[key] = (val == 'true'); applied = applied + 1
					elseif type(def) == 'number' then
						local n = tonumber(val)
						if n and n == n and math.abs(n) <= 10000 then
							dst[key] = n; applied = applied + 1
						end
					end
				end
				end
			end
			if V4.Enemies and V4.Enemies.saveKvp then V4.Enemies:saveKvp() end
			notify('Config importada (' .. applied .. ' ajustes)')
		end

		function ConfigMgr:getDiagnostics()
			local checks = {
				{'ClonePed (3D Preview)',    type(ClonePed) == 'function'},
				{'GetPedBoneCoords (Skel)',  type(GetPedBoneCoords) == 'function'},
				{'GetGamePool (Veh/NPC/Obj)',type(GetGamePool) == 'function'},
				{'HasEntityClearLosToEntity',type(HasEntityClearLosToEntity) == 'function'},
				{'GiveWeaponToPed',          type(GiveWeaponToPed) == 'function'},
				{'SetVehicleModKit (LSC)',   type(SetVehicleModKit) == 'function'},
				{'CreateObject (Props)',     type(CreateObject) == 'function'},
				{'SetPedComponentVariation', type(SetPedComponentVariation) == 'function'},
				{'Ham.worldToScreen',        type(H.worldToScreen) == 'function'},
				{'Ham.addCustomTextureAsync',type(H.addCustomTextureAsync) == 'function'},
				{'Ham.getResources',         type(H.getResources) == 'function'},
				{'Ham.getAntiCheats',        type(H.getAntiCheats) == 'function'},
				{'Ham.Execute',              type(H.Execute) == 'function'},
				{'Ham.camBypass',            type(H.camBypass) == 'function'},
				{'Ham.spoofTeleport',        type(H.spoofTeleport) == 'function'},
				{'Ham.antiTeleport',         type(H.antiTeleport) == 'function'},
			}
			return checks
		end

		-- Add all new v4_10..v4_14 pages to QuickSearch catalog
		if V4.QuickSearch and V4.QuickSearch.catalog then
			local extraPages = {
				{'LSC Visual Mods', 'Vehicle'},
				{'Vehicle Presets', 'Vehicle'},
				{'Saved Garage', 'Vehicle'},
				{'Remote Vehicle Tools', 'Vehicle'},
				{'Weapon Skin Tuner', 'Combat'},
				{'Saved Loadouts', 'Combat'},
				{'Aim Presets', 'Combat'},
				{'Combat Telemetry', 'Combat'},
				{'Interior Teleports', 'World'},
				{'Prop Spawner', 'World'},
				{'Object ESP', 'Visuals'},
				{'Wardrobe Editor', 'Player'},
				{'Outfit Export/Import', 'Player'},
				{'Extended Emotes', 'Player'},
				{'Config Manager', 'Settings'},
				{'Native Diagnostics', 'Scripting'},
			}
			for _, e in ipairs(extraPages) do
				V4.QuickSearch.catalog[#V4.QuickSearch.catalog + 1] = e
			end
		end

		-- Register v4_10..v4_14 pages into unified V4.pageExtensions (no Panel:rows wrap!)
		V4.pageExtensions = V4.pageExtensions or {}
		V4.pageExtensions[#V4.pageExtensions + 1] = function(self, name, rows)
			local helpers = {
				row = function(label, value, run, kind)
					rows[#rows + 1] = {label = label, value = value, run = run, kind = kind}
				end,
				go = function(pName)
					rows[#rows + 1] = {label = pName, value = nil, run = function() self:enter(pName) end, kind = 'link'}
				end,
				toggle = function(label, obj, key)
					rows[#rows + 1] = {label = label, value = obj[key], run = function() obj[key] = not obj[key] end, kind = 'toggle'}
				end,
				number = function(label, obj, key, lo, hi, step, suffix)
					local v = obj[key] or lo
					local r = {
						label = label,
						value = tostring(v) .. (suffix or ''),
						kind = 'adjust',
						ratio = C.clamp((v - lo) / math.max(1, hi - lo), 0, 1),
						run = function(dir, ratio)
							local n = ratio and (lo + step * math.floor(0.5 + ratio * (hi - lo) / step)) or (v + dir * step)
							obj[key] = C.clamp(n, lo, hi)
						end,
					}
					rows[#rows + 1] = r
				end,
				choice = function(label, obj, key, list, write)
					rows[#rows + 1] = {
						label = label,
						value = list[obj[key]] or '-',
						kind = 'choice',
						run = function(dir)
							local nv = (obj[key] + dir - 1) % #list + 1
							if write then write(nv) else obj[key] = nv end
						end,
					}
				end,
			}

			if name == 'Vehicle' or name == 'LSC Visual Mods' or name == 'Vehicle Presets' or name == 'Saved Garage' or name == 'Remote Vehicle Tools' then
				if name ~= 'Vehicle' then rows = {} end
				if V4.VehTuner then V4.VehTuner:extendMenu(name, rows, helpers) end
			end
			if name == 'Combat' or name == 'Weapon Skin Tuner' or name == 'Saved Loadouts' or name == 'Aim Presets' or name == 'Combat Telemetry' then
				if name ~= 'Combat' then rows = {} end
				if V4.WeaponTuner then V4.WeaponTuner:extendMenu(name, rows, helpers) end
			end
			if name == 'World' or name == 'Interior Teleports' or name == 'Prop Spawner' or name == 'Object ESP' or name:sub(1, 7) == 'Props: ' then
				if name ~= 'World' then rows = {} end
				if V4.WorldPlus then V4.WorldPlus:extendMenu(name, rows, helpers) end
			end
			if name == 'Player' or name == 'Wardrobe Editor' or name == 'Outfit Export/Import' or name == 'Extended Emotes' then
				if name ~= 'Player' then rows = {} end
				if V4.Wardrobe then V4.Wardrobe:extendMenu(name, rows, helpers) end
			end
			if name == 'Settings' then
				helpers.go('Config Manager')
			elseif name == 'Scripting' then
				helpers.go('Native Diagnostics')
			elseif name == 'Config Manager' then
				rows = {}
				helpers.row('Export Full Config (K0CFG/4)', nil, function() ConfigMgr:exportAll() end, 'action')
				helpers.row('Import Full Config (Clipboard)', nil, function() ConfigMgr:importAll() end, 'action')
				helpers.row('Reset v4 Protections / Mods', nil, function()
					V4.cleanup()
					notify('Mods y protecciones restauradas')
				end, 'action')
			elseif name == 'Native Diagnostics' then
				rows = {}
				for _, d in ipairs(ConfigMgr:getDiagnostics()) do
					helpers.row(d[1], d[2] and 'OK' or 'MISSING', nil, 'log')
				end
			end
			return rows
		end

		-- Auto-save & load key v4 preferences & HUD positions via KVP
		do
			local kvpPrefix = 'k0.crystal.v4.'
			local hasKvp = (type(GetResourceKvpString) == 'function' and type(SetResourceKvp) == 'function')
			local lastSnap, lastHudSnap = '', ''
			local nextSaveAt = 0
			if hasKvp then
				local ok, raw = pcall(GetResourceKvpString, kvpPrefix .. 'prefs')
				if ok and type(raw) == 'string' and #raw > 0 then
					local fc, fg, th, bs, cr, lg, mk, sd, sc, op = raw:match('^(%d),(%d),(%d+),(%d+),(%d+),?(%d*),?(%d*),?(%d*),?(%d*),?(%d*)$')
					if fc then
						CrystalFX.freeCamera = (fc == '1')
						CrystalFX.focusGuard = (fg == '1')
						CrystalFX.theme = C.clamp(tonumber(th) or 1, 1, 12)
						CrystalFX.borderStyle = C.clamp(tonumber(bs) or 1, 1, 4)
						CrystalFX.cornerRadius = C.clamp(tonumber(cr) or 12, 4, 18)
						if lg ~= '' then CrystalFX.lang = (lg == '2') and 2 or 1 end
						if mk ~= '' and tonumber(mk) and tonumber(mk) > 0 and C.controlKeys then
							C.controlKeys[166] = tonumber(mk)
						end
						if sd ~= '' and tonumber(sd) then Panel.side = (tonumber(sd) == 2) and 2 or 1 end
						if sc ~= '' and tonumber(sc) then U.settings.scale = C.clamp(tonumber(sc), 65, 160) end
						if op ~= '' and tonumber(op) then U.settings.panelOpacity = C.clamp(tonumber(op), 20, 99) end
						lastSnap = raw
					end
				end
				local okH, rawH = pcall(GetResourceKvpString, kvpPrefix .. 'hudpos')
				if okH and type(rawH) == 'string' and #rawH > 0 and V4.HUD then
					local loaded = {}
					for seg in rawH:gmatch('[^;]+') do
						local id, hx, hy = seg:match('^([a-z]+):([%-%d]+),([%-%d]+)$')
						local nx, ny = tonumber(hx), tonumber(hy)
						if id and nx and ny and nx >= 0 and ny >= 0 and nx < 8000 and ny < 5000 then
							loaded[id] = {x = nx, y = ny}
						end
					end
					V4.HUD.pos = loaded
					lastHudSnap = rawH
				end
			end
			function ConfigMgr:tickAutoSave()
				if not hasKvp then return end
				local _, now = C.frame()
				if now and now < nextSaveAt then return end
				nextSaveAt = (now or 0) + 1500
				local snap = string.format('%d,%d,%d,%d,%d,%d,%d,%d,%d,%d',
					CrystalFX.freeCamera and 1 or 0,
					CrystalFX.focusGuard and 1 or 0,
					math.floor(CrystalFX.theme or 1),
					math.floor(CrystalFX.borderStyle or 1),
					math.floor(CrystalFX.cornerRadius or 12),
					math.floor(CrystalFX.lang or 1),
					math.floor((C.controlKeys and C.controlKeys[166]) or 114),
					math.floor(Panel.side or 1),
					math.floor(U.settings.scale or 100),
					math.floor(U.settings.panelOpacity or 94))
				if snap ~= lastSnap then
					lastSnap = snap
					pcall(SetResourceKvp, kvpPrefix .. 'prefs', snap)
				end
				if V4.HUD and V4.HUD.pos then
					local parts = {}
					for _, id in ipairs({'fps', 'compass', 'coords', 'keybinds', 'tracked', 'speedo'}) do
						local p = V4.HUD.pos[id]
						if p and p.x and p.y then
							parts[#parts + 1] = string.format('%s:%d,%d', id, math.floor(p.x), math.floor(p.y))
						end
					end
					local hSnap = table.concat(parts, ';')
					if hSnap ~= lastHudSnap then
						lastHudSnap = hSnap
						pcall(SetResourceKvp, kvpPrefix .. 'hudpos', hSnap)
					end
				end
			end
		end

		-- Chain update / world / ESP extra hooks cleanly
		do
			local prevUpdate = V4.update
			function V4.update(blocked)
				prevUpdate(blocked)
				if V4.VehTuner then V4.VehTuner:update() end
				if V4.WeaponTuner then V4.WeaponTuner:updateStats() end
				if ConfigMgr.tickAutoSave then ConfigMgr:tickAutoSave() end
			end

			local prevWorld = V4.drawWorld
			function V4.drawWorld()
				prevWorld()
				if V4.WeaponTuner then V4.WeaponTuner:drawTelemetryHUD() end
			end

			local prevEsp = V4.drawEspExtras
			function V4.drawEspExtras(espObj)
				prevEsp(espObj)
				if V4.WorldPlus then V4.WorldPlus:drawObjectESP() end
			end
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_15_focus_and_camera_guard.lua (279L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 15: FREE-CAMERA & ALT-TAB FOCUS GUARD
		-- FIXED:
		--   - Removed the idle > 3500ms lockout and mouseMoved false-positive latch
		--     that caused the assigned menu key (F3/HOME/INS/etc.) and keyboard
		--     navigation to stop responding when standing still in GTA V!
		--   - Refreshed hostOpen/nuiFocused BEFORE Input:poll() (wired in apply_v4.py)
		--   - Per-key cross-check NEVER blocks controlKeys[166] (menu toggle key) or
		--     menu navigation keys while U.open is true.
		--   - Alt-Tab / Win key / cursor-outside-viewport latch resets instantly the
		--     moment GTA V receives genuine input (idle < 150, idle drop, cam normal,
		--     or any GTA control pressed).
		-- =========================================================================

		local U, H, Panel, CrystalFX, CrystalThemes = C.U, C.H, C.Panel, C.CrystalFX, C.CrystalThemes
		local fill, outline, text, width = C.fill, C.outline, C.text, C.width
		local V4 = C.V4

		if CrystalFX.freeCamera == nil then CrystalFX.freeCamera = true end
		if CrystalFX.focusGuard == nil then CrystalFX.focusGuard = true end
		if U.mouseCursorToggle == nil then U.mouseCursorToggle = false end
		if U.windowFocused == nil then U.windowFocused = true end
		if U.mouseCursorActive == nil then U.mouseCursorActive = false end

		local FocusGuard = {
			prevIdle = nil,
			hasIdleNative = nil,
			altTabCooldownUntil = 0,
			lastCheckedAt = -1,
			idleMs = nil,
			-- Menu-nav controls disabled ONLY while menu is open in Free Camera mode
			navControls = {27, 172, 173, 174, 175, 176, 177, 191, 194, 200},
			-- Gameplay hotkey VK -> GTA V Control ID cross-check table
			-- NOTE: menu nav & toggle keys are intentionally excluded from latching unfocused!
			vkToCtrl = {
				[0x01] = 24,  -- LMB
				[0x02] = 25,  -- RMB
				[0x51] = 44,  -- Q / Cover (Instant Speed default)
				[0x45] = 38,  -- E
				[0x52] = 45,  -- R
				[0x46] = 23,  -- F
				[0x47] = 47,  -- G
				[0x48] = 74,  -- H
				[0x58] = 73,  -- X
				[0x5A] = 20,  -- Z
				[0x43] = 26,  -- C
				[0x56] = 0,   -- V
				[0x42] = 29,  -- B
				[0x4D] = 244, -- M
				[0x4B] = 311, -- K
				[0x4C] = 182, -- L
				[0x54] = 245, -- T
				[0x59] = 246, -- Y
				[0x55] = 303, -- U
				[0x50] = 199, -- P
				[0x57] = 32,  -- W
				[0x53] = 33,  -- S
				[0x41] = 34,  -- A
				[0x44] = 35,  -- D
				[0x20] = 22,  -- Space
				[0x10] = 21,  -- Shift
				[0xA0] = 21,  -- LShift
				[0x11] = 36,  -- Ctrl
				[0xA2] = 36,  -- LCtrl
				[0x12] = 19,  -- Alt
				[0xA4] = 19,  -- LAlt
				[0x09] = 37,  -- Tab
				[0x31] = 157, [0x32] = 158, [0x33] = 160, [0x34] = 164,
				[0x35] = 165, [0x36] = 159, [0x37] = 161, [0x38] = 162, [0x39] = 163,
			},
			-- Menu navigation VKs never blocked while U.open is true
			navVks = {
				[0x26] = true, [0x28] = true, [0x25] = true, [0x27] = true,
				[0x0D] = true, [0x08] = true, [0x1B] = true, [0x21] = true, [0x22] = true,
			},
		}
		V4.FocusGuard = FocusGuard

		-- Raw Ham VK down check (bypasses readInstantKey to prevent recursion)
		local function rawKeyDown(vk)
			if type(H.getKeyState) ~= 'function' then return false end
			local ok, st = pcall(H.getKeyState, vk)
			return ok and type(st) == 'number' and (st % 65536 >= 32768)
		end

		-- Query GTA V _GET_TIME_SINCE_LAST_INPUT (0xD7D22F5592AED8BA, pad 0)
		function FocusGuard:getGtaIdleMs()
			if self.hasIdleNative == false then return nil end
			if type(GetTimeSinceLastInput) == 'function' then
				local ok, v = pcall(GetTimeSinceLastInput, 0)
				if ok and type(v) == 'number' and v >= 0 then
					self.hasIdleNative = true
					return v
				end
			end
			if type(Citizen) == 'table' and type(Citizen.InvokeNative) == 'function' then
				local ok, v = pcall(Citizen.InvokeNative, 0xD7D22F5592AED8BA, 0)
				if ok and type(v) == 'number' and v >= 0 then
					self.hasIdleNative = true
					return v
				end
			end
			self.hasIdleNative = false
			return nil
		end

		function FocusGuard:isGtaCtrlDown(ctrl)
			if type(IsDisabledControlPressed) == 'function' then
				local ok, r = pcall(IsDisabledControlPressed, 0, ctrl)
				if ok and (r == true or r == 1) then return true end
			end
			if type(IsControlPressed) == 'function' then
				local ok, r = pcall(IsControlPressed, 0, ctrl)
				if ok and (r == true or r == 1) then return true end
			end
			return false
		end

		function FocusGuard:getCamNormalActive()
			if type(GetDisabledControlNormal) ~= 'function' then return false end
			local ok1, lx = pcall(GetDisabledControlNormal, 0, 1)
			local ok2, ly = pcall(GetDisabledControlNormal, 0, 2)
			if (ok1 and type(lx) == 'number' and math.abs(lx) > 0.001)
				or (ok2 and type(ly) == 'number' and math.abs(ly) > 0.001) then
				return true
			end
			return false
		end

		function FocusGuard:anyGtaInputActive()
			if self:getCamNormalActive() then return true end
			for _, ctrl in ipairs({24, 25, 32, 33, 34, 35, 22, 21, 36, 44, 38, 170, 172, 173, 174, 175, 191, 194, 200}) do
				if self:isGtaCtrlDown(ctrl) then return true end
			end
			return false
		end

		function FocusGuard:update()
			if not CrystalFX.focusGuard then
				U.windowFocused = true
				return
			end
			local _, now, sw, sh = C.frame()
			if now and now == self.lastCheckedAt then return end
			self.lastCheckedAt = now

			-- Never treat Ham GUI / NUI overlay as Alt-Tab away from GTA
			if U.hostOpen or U.nuiFocused then
				local cur = self:getGtaIdleMs()
				self.prevIdle = cur
				self.idleMs = cur
				return
			end

			local idle = self:getGtaIdleMs()
			self.idleMs = idle
			local prevIdle = self.prevIdle
			self.prevIdle = idle

			local overlayBlocking = (C.Input and C.Input.overlayState == true)

			-- Signal A: Instant Alt+Tab or Windows key latch (genuine OS window switch)
			local altDown = rawKeyDown(0x12) or rawKeyDown(0xA4)
			local tabDown = rawKeyDown(0x09)
			local winDown = rawKeyDown(0x5B) or rawKeyDown(0x5C)
			if (altDown and tabDown) or winDown then
				U.windowFocused = false
				if now then self.altTabCooldownUntil = now + 350 end
				return
			end

			-- Signal B: Instant recovery whenever GTA V registers real input
			if U.windowFocused == false then
				if not now or now >= self.altTabCooldownUntil then
					local idleReset = (idle ~= nil and (idle < 150 or (prevIdle ~= nil and idle < prevIdle - 10)))
					local ctrlActive = self:anyGtaInputActive()
					local menuVk = C.controlKeys and C.controlKeys[166]
					local menuDown = menuVk and rawKeyDown(menuVk) and (idle == nil or idle < 300)
					if idleReset or ctrlActive or menuDown then
						U.windowFocused = true
					end
				end
			end
		end

		-- Per-key zero-latency guard called inside readInstantKey(vk)
		function FocusGuard:allowKey(vk)
			if not CrystalFX.focusGuard then return true end
			if U.hostOpen or U.nuiFocused then return false end

			-- NEVER block the assigned menu toggle key during normal focused play
			local menuVk = C.controlKeys and C.controlKeys[166]
			if vk == menuVk then
				return U.windowFocused ~= false
			end

			-- NEVER block menu navigation keys while menu is open
			if U.open and self.navVks[vk] then
				return U.windowFocused ~= false
			end

			if U.windowFocused == false then return false end

			-- While mouse cursor overlay intentionally blocks GTA input, trust OS keys
			if C.Input and C.Input.overlayState == true then
				return true
			end

			-- Gameplay hotkey cross-check (stops Q Instant Speed on frame 0 in another window!)
			local ctrl = self.vkToCtrl[vk]
			if ctrl ~= nil and rawKeyDown(vk) then
				local idle = self.idleMs
				local gtaHasKey = self:isGtaCtrlDown(ctrl)
				if gtaHasKey then
					U.windowFocused = true
					return true
				end
				if idle ~= nil and idle > 450 then
					if not U.open then U.windowFocused = false end
					return false
				end
			end
			return true
		end

		-- Should the Ham mouse cursor / input block be active right now?
		function FocusGuard:computeCursorActive()
			if U.inputSuppressed then return false end
			if Panel.welcome or Panel.picker then return true end
			-- Visual HUD Layout Editor needs active cursor even when menu is closed
			if CrystalFX.hudEditMode then return true end
			if not U.open then return false end
			-- Always enable cursor when typing, searching, or using explicit mouse lock
			if Panel.editing or (V4.QuickSearch and V4.QuickSearch.open) then return true end
			if (not CrystalFX.freeCamera) or U.mouseCursorToggle then return true end
			-- On-demand cursor: hold Right Alt (0xA5) while menu is open
			if rawKeyDown(0xA5) then return true end
			return false
		end

		-- Disable ONLY menu navigation GTA controls while menu is open in Free Camera mode
		function FocusGuard:disableNavControls()
			if type(DisableControlAction) ~= 'function' then return end
			for _, ctrl in ipairs(self.navControls) do
				pcall(DisableControlAction, 0, ctrl, true)
			end
		end

		-- Register clean toggles into unified V4.pageExtensions (no extra Panel:rows wrap!)
		V4.pageExtensions = V4.pageExtensions or {}
		V4.pageExtensions[#V4.pageExtensions + 1] = function(self, name, rows)
			if name == 'Settings' or name == 'Appearance' then
				rows[#rows + 1] = {
					label = 'Free camera when open',
					value = CrystalFX.freeCamera,
					kind = 'toggle',
					run = function()
						CrystalFX.freeCamera = not CrystalFX.freeCamera
						if CrystalFX.freeCamera then U.mouseCursorToggle = false end
					end,
				}
				rows[#rows + 1] = {
					label = 'Mouse cursor lock',
					value = U.mouseCursorToggle,
					kind = 'toggle',
					run = function() U.mouseCursorToggle = not U.mouseCursorToggle end,
				}
				rows[#rows + 1] = {
					label = 'Block input on Alt-Tab',
					value = CrystalFX.focusGuard,
					kind = 'toggle',
					run = function()
						CrystalFX.focusGuard = not CrystalFX.focusGuard
						if not CrystalFX.focusGuard then U.windowFocused = true end
					end,
				}
			end
			return rows
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_16_enemy_list_visuals.lua (687L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 16: ENEMY LIST & DEDICATED ENEMY ESP
		-- FIXED:
		--   - Normalized matching for '_', '-', and spaces (fixes adding from Online
		--     where spaces replaced underscores, e.g. "Juan Perez" vs "Juan_Perez")
		--     plus '#serverId' matching!
		--   - Shared V4.Online:scan(now, false) cache (Fix #6: no duplicate scans)
		--   - Runs inside ESP:draw() so Enemy Visuals work even when Player ESP is OFF
		--   - shouldSkipBaseEsp(target) prevents double box when both ESPs are ON (Fix #1)
		--   - Auto-saves/loads list & cfg via KVP 'k0.crystal.v4.' (Fix #2)
		--   - Registers cleanly via V4.pageHandlers / V4.pageExtensions (Fix #5)
		--   - Live 'Matched Online: N' status readout in Enemy List & Visuals
		-- =========================================================================

		local U, H, B, S, Panel, ESP = C.U, C.H, C.B, C.S, C.Panel, C.ESP
		local optionalNative, cleanLabel, shortLabel, position = C.optionalNative, C.cleanLabel, C.shortLabel, C.position
		local stateName, vClamp, clamp, notify = C.stateName, C.vClamp, C.clamp, C.notify
		local readInstantKey = C.readInstantKey
		local V4 = C.V4

		local KVP_PREFIX = 'k0.crystal.v4.'
		local HAS_KVP = (type(GetResourceKvpString) == 'function' and type(SetResourceKvp) == 'function')

		local Enemies = {
			list = {},           -- array of string patterns (max 32)
			matchedCount = 0,
			removeIdx = nil,
			cfg = {
				enabled = true,
				showBox = true,
				boxStyle = 3,      -- 1=Curved, 2=Corners, 3=Full, 4=3D Box
				showFill = true,
				showSnap = true,
				snapOrigin = 1,    -- 1=Bottom, 2=Center, 3=Top
				showSkeleton = false,
				showHp = true,
				showArmor = true,
				showHead = true,
				showName = true,
				showTag = true,
				showDist = true,
				showWeapon = true,
				offscreenArrow = true,
				proximityAlert = true,
				alertRange = 120,  -- m
				colorIdx = 1,      -- 1..7
				maxDist = 350,     -- m
				thickness = 18,    -- /10 -> 1.8 px
			},
			colorNames = {'Crimson Red', 'Neon Red', 'Orange Alert', 'Magenta', 'Yellow Hazard', 'White', 'Pulsing Red'},
			colorRGB = {
				{1.00, 0.18, 0.24},
				{1.00, 0.06, 0.14},
				{1.00, 0.46, 0.12},
				{0.98, 0.18, 0.78},
				{1.00, 0.86, 0.16},
				{1.00, 1.00, 1.00},
				{1.00, 0.12, 0.20},
			},
			nearestAlert = nil,  -- {name, dist}
			editKeys = {},
			skelBones = {
				{31086, 39317}, {39317, 24818}, {24818, 24816}, {24816, 11816},
				{24818, 45509}, {45509, 61163}, {61163, 18905},
				{24818, 40269}, {40269, 28252}, {28252, 57005},
				{11816, 58271}, {58271, 63931}, {63931, 14201},
				{11816, 51826}, {51826, 36867}, {36867, 52301},
			},
		}
		V4.Enemies = Enemies

		-- Normalize '_', '-', and repeated spaces for rock-solid matching
		local function canon(str)
			if type(str) ~= 'string' then return '' end
			return str:lower():gsub('[_%-%s]+', ' '):gsub('^%s+', ''):gsub('%s+$', '')
		end

		function Enemies:normalize(str)
			if type(str) ~= 'string' then return '' end
			local s = str:gsub('[%c]', ''):gsub('^%s+', ''):gsub('%s+$', '')
			return s:sub(1, 32)
		end

		-- KVP Auto-Save & Auto-Load
		function Enemies:saveKvp()
			if not HAS_KVP then return end
			pcall(SetResourceKvp, KVP_PREFIX .. 'enemies_list', table.concat(self.list, '|'))
			local cfgParts = {}
			for k, v in pairs(self.cfg) do
				if type(v) == 'boolean' or type(v) == 'number' then
					cfgParts[#cfgParts + 1] = k .. '=' .. tostring(v)
				end
			end
			table.sort(cfgParts)
			pcall(SetResourceKvp, KVP_PREFIX .. 'enemies_cfg', table.concat(cfgParts, ';'))
		end

		function Enemies:loadKvp()
			if not HAS_KVP then return end
			local okL, rawL = pcall(GetResourceKvpString, KVP_PREFIX .. 'enemies_list')
			if okL and type(rawL) == 'string' and #rawL > 0 then
				local out = {}
				for part in rawL:gmatch('[^|]+') do
					if #out < 32 then
						local clean = self:normalize(part)
						if clean ~= '' then out[#out + 1] = clean end
					end
				end
				self.list = out
			end
			local okC, rawC = pcall(GetResourceKvpString, KVP_PREFIX .. 'enemies_cfg')
			if okC and type(rawC) == 'string' and #rawC > 0 then
				for kv in rawC:gmatch('[^;]+') do
					local k, v = kv:match('^([%w_]+)=([%w%.%-]+)$')
					if k and self.cfg[k] ~= nil then
						if type(self.cfg[k]) == 'boolean' and (v == 'true' or v == 'false') then
							self.cfg[k] = (v == 'true')
						elseif type(self.cfg[k]) == 'number' then
							local n = tonumber(v)
							if n and n == n then self.cfg[k] = n end
						end
					end
				end
			end
		end
		Enemies:loadKvp()

		function Enemies:isEnemyMatch(character, account, displayName, serverId)
			if #self.list == 0 then return false end
			local ca = canon(character)
			local cb = canon(account)
			local cd = canon(displayName)
			local ra = tostring(character or ''):lower()
			local rb = tostring(account or ''):lower()
			local sidStr = serverId and ('#' .. tostring(serverId)) or nil
			for _, pat in ipairs(self.list) do
				local rawP = tostring(pat):lower()
				local cp = canon(pat)
				if sidStr and rawP == sidStr then return true, pat end
				if rawP ~= '' and ((ra ~= '' and ra:find(rawP, 1, true)) or (rb ~= '' and rb:find(rawP, 1, true))) then
					return true, pat
				end
				if cp ~= '' and ((ca ~= '' and ca:find(cp, 1, true)) or (cb ~= '' and cb:find(cp, 1, true)) or (cd ~= '' and cd:find(cp, 1, true))) then
					return true, pat
				end
			end
			return false
		end

		-- Backward-compatible helper name
		function Enemies:isEnemyName(character, account, serverId)
			return self:isEnemyMatch(character, account, nil, serverId)
		end

		-- Used inside ESP:drawPlayers() to prevent double box/label on matched enemies (Fix #1)
		function Enemies:shouldSkipBaseEsp(target)
			if not self.cfg.enabled or #self.list == 0 or not target then return false end
			local entry = V4.Online and V4.Online.byPid and V4.Online.byPid[target.pid]
			if entry then
				return self:isEnemyMatch(entry.character, entry.account, entry.name, entry.serverId) == true
			end
			local acc = target.pid ~= nil and cleanLabel(optionalNative('GetPlayerName', '', target.pid)) or ''
			local chr = target.ped and target.ped ~= 0 and stateName(target.ped) or ''
			local sid = target.pid ~= nil and optionalNative('GetPlayerServerId', nil, target.pid) or nil
			return self:isEnemyMatch(chr, acc, target.label, sid) == true
		end

		function Enemies:hasPattern(str)
			local target = canon(self:normalize(str))
			if target == '' then return nil end
			for i, pat in ipairs(self.list) do
				if canon(pat) == target then return i end
			end
			return nil
		end

		function Enemies:add(str)
			local clean = self:normalize(str)
			if clean == '' then notify('Escribe un nombre válido (ej. xx_xx)'); return false end
			if self:hasPattern(clean) then notify('Ya está en Enemy List: ' .. clean); return false end
			if #self.list >= 32 then notify('Enemy List llena (32)'); return false end
			self.list[#self.list + 1] = clean
			self:saveKvp()
			notify('Enemy añadido: ' .. clean)
			return true
		end

		function Enemies:remove(idx)
			local nm = self.list[idx]
			if not nm then return end
			table.remove(self.list, idx)
			self:saveKvp()
			notify('Enemy eliminado: ' .. nm)
		end

		function Enemies:toggleName(str)
			local idx = self:hasPattern(str)
			if idx then
				self:remove(idx)
			else
				self:add(str)
			end
		end

		function Enemies:exportClipboard()
			local lines = {'K0ENEMY/1'}
			for _, nm in ipairs(self.list) do lines[#lines + 1] = nm end
			if S.CopyToClipboard then
				pcall(S.CopyToClipboard, table.concat(lines, '\n'))
				notify('Enemy List copiada (' .. #self.list .. ')')
			end
		end

		function Enemies:importClipboard()
			if type(H.getClipboard) ~= 'function' then notify('Portapapeles no disponible'); return end
			local ok, raw = pcall(H.getClipboard)
			if not ok or type(raw) ~= 'string' or not raw:match('^K0ENEMY/1[\r\n]') then
				notify('El portapapeles no contiene K0ENEMY/1')
				return
			end
			local added = 0
			for line in raw:gmatch('[^\r\n]+') do
				if line ~= 'K0ENEMY/1' and #self.list < 32 then
					local c = self:normalize(line)
					if c ~= '' and not self:hasPattern(c) then
						self.list[#self.list + 1] = c
						added = added + 1
					end
				end
			end
			if added > 0 then self:saveKvp() end
			notify('Enemies importados: ' .. added)
		end

		function Enemies:beginEdit(panelSelf)
			panelSelf.editing = {enemy = true, value = '', before = ''}
			self.editKeys = {}
			for vk = 8, 222 do self.editKeys[vk] = readInstantKey(vk) end
		end

		function Enemies:editInput(panelSelf)
			local ed = panelSelf.editing
			if not ed or not ed.enemy then return end
			local function edge(vk)
				local down = readInstantKey(vk)
				local was = self.editKeys[vk]
				self.editKeys[vk] = down
				return down and not was
			end
			if edge(27) then panelSelf.editing = nil; return end
			if edge(13) then self:add(ed.value); panelSelf.editing = nil; return end
			if edge(8) and #ed.value > 0 then
				ed.value = ed.value:sub(1, -2); ed.before = ed.value; return
			end
			local ctrl = readInstantKey(17) or readInstantKey(162) or readInstantKey(163)
			if ctrl and edge(86) then
				if type(H.getClipboard) == 'function' then
					local ok, raw = pcall(H.getClipboard)
					if ok and type(raw) == 'string' then
						ed.value = self:normalize(ed.value .. raw); ed.before = ed.value
					end
				end
				return
			end
			local shift = readInstantKey(16) or readInstantKey(160) or readInstantKey(161)
			if #ed.value < 32 then
				for vk = 65, 90 do
					if edge(vk) then
						ed.value = ed.value .. string.char(shift and vk or (vk + 32)); ed.before = ed.value
					end
				end
				for vk = 48, 57 do
					if edge(vk) then
						local ch = (vk == 51 and shift) and '#' or string.char(vk)
						ed.value = ed.value .. ch; ed.before = ed.value
					end
				end
				if edge(189) then ed.value = ed.value .. (shift and '_' or '-'); ed.before = ed.value end
				if edge(190) then ed.value = ed.value .. '.'; ed.before = ed.value end
				if edge(32) then ed.value = ed.value .. ' '; ed.before = ed.value end
			end
		end

		function Enemies:getColor(now)
			local idx = vClamp(self.cfg.colorIdx or 1, 1, #self.colorRGB)
			local c = self.colorRGB[idx]
			if idx == 7 then
				local p = 0.55 + 0.45 * math.sin(now * 0.008)
				return c[1], c[2] * p + 0.04, c[3] * p + 0.04
			end
			return c[1], c[2], c[3]
		end

		function Enemies:drawSkeleton(ped, r, g, b, a, thick)
			if type(GetPedBoneCoords) ~= 'function' then return end
			local cache = {}
			local function getPt(id)
				local c = cache[id]
				if c ~= nil then return c ~= false and c or nil end
				local okB, bp = pcall(GetPedBoneCoords, ped, id, 0.0, 0.0, 0.0)
				if okB and bp and bp.x then
					local okP, sx, sy = ESP:project(bp.x, bp.y, bp.z)
					if okP then cache[id] = {sx, sy}; return cache[id] end
				end
				cache[id] = false
				return nil
			end
			for _, pair in ipairs(self.skelBones) do
				local p1, p2 = getPt(pair[1]), getPt(pair[2])
				if p1 and p2 then
					B.DrawLine(p1[1], p1[2], p2[1], p2[2], 0, 0, 0, 0.55 * a, thick + 1.0)
					B.DrawLine(p1[1], p1[2], p2[1], p2[2], r, g, b, a, thick)
				end
			end
		end

		function Enemies:drawOffscreen(dx, dy, r, g, b, a, dist, sw, sh)
			local len = math.sqrt(dx * dx + dy * dy)
			if len < 1e-4 then return end
			local nx, ny = dx / len, dy / len
			local rad, sz = 148, 9
			local cx, cy = sw * 0.5 + nx * rad, sh * 0.5 + ny * rad
			local px, py = -ny, nx
			local tipX, tipY = cx + nx * sz, cy + ny * sz
			local lX, lY = cx - nx * sz * 0.7 + px * sz * 0.7, cy - ny * sz * 0.7 + py * sz * 0.7
			local rX, rY = cx - nx * sz * 0.7 - px * sz * 0.7, cy - ny * sz * 0.7 - py * sz * 0.7
			B.DrawLine(tipX, tipY, lX, lY, r, g, b, a, 2.0)
			B.DrawLine(tipX, tipY, rX, rY, r, g, b, a, 2.0)
			B.DrawLine(lX, lY, rX, rY, r, g, b, a * 0.85, 1.5)
			if dist then
				local ds = string.format('%.0fm', dist)
				local tw = B.textWidth(ds, 8.8, 'bold')
				B.DrawText(cx - tw * 0.5, cy + sz + 2, ds, 8.8, r, g, b, a, 'bold')
			end
		end

		-- Independent Enemy Visuals using SHARED V4.Online scan cache (Fix #6!)
		function Enemies:drawVisuals()
			self.nearestAlert = nil
			self.matchedCount = 0
			local cfg = self.cfg
			if not cfg.enabled or #self.list == 0 or not V4.Online then return end

			local _, now, sw, sh = C.frame()
			V4.Online:scan(now, false)
			local list = V4.Online.list
			if not list or #list == 0 then return end

			local r, g, b = self:getColor(now)
			local maxD = cfg.maxDist or 350
			local thick = vClamp((cfg.thickness or 18) / 10, 1.0, 3.0)
			local originY = (cfg.snapOrigin == 2) and (sh * 0.5) or ((cfg.snapOrigin == 3) and 8 or (sh - 6))

			local camOrigin, camFwdX, camFwdY, camRightX, camRightY
			if cfg.offscreenArrow and type(GetGameplayCamCoord) == 'function' and type(GetGameplayCamRot) == 'function' then
				local okC, cc = pcall(GetGameplayCamCoord)
				local okR, cr = pcall(GetGameplayCamRot, 2)
				if okC and okR and cc and cr then
					camOrigin = cc
					local yaw = math.rad(tonumber(cr.z) or 0)
					camFwdX, camFwdY = -math.sin(yaw), math.cos(yaw)
					camRightX, camRightY = math.cos(yaw), math.sin(yaw)
				end
			end

			for _, pl in ipairs(list) do
				if pl.exists and pl.ped and pl.ped ~= 0 and self:isEnemyMatch(pl.character, pl.account, pl.name, pl.serverId) then
					self.matchedCount = self.matchedCount + 1
					local pos = position(pl.ped)
					if pos then
						local dist = pl.distance or 0
						local displayName = shortLabel(tostring(pl.name or ('Enemy ' .. tostring(pl.pid))), 24)
						if cfg.proximityAlert and dist <= (cfg.alertRange or 120) then
							if not self.nearestAlert or dist < self.nearestAlert.dist then
								self.nearestAlert = {name = displayName, dist = dist}
							end
						end
						if dist <= maxD then
							local fade = math.max(0.45, 1 - dist / math.max(1, maxD) * 0.55)
							local onScreen, sx, sy = ESP:project(pos.x, pos.y, pos.z)
							if onScreen then
								local topZ, botZ = pos.z + 0.96, pos.z - 0.98
								local topX, topY3, botX, botY3 = pos.x, pos.y, pos.x, pos.y
								if type(GetPedBoneCoords) == 'function' then
									local okH, hc = pcall(GetPedBoneCoords, pl.ped, 31086, 0.0, 0.0, 0.0)
									if okH and hc and hc.z then topX, topY3, topZ = hc.x, hc.y, hc.z + 0.22 end
									local okFL, fl = pcall(GetPedBoneCoords, pl.ped, 14201, 0.0, 0.0, 0.0)
									local okFR, fr = pcall(GetPedBoneCoords, pl.ped, 52301, 0.0, 0.0, 0.0)
									if okFL and fl and fl.z and okFR and fr and fr.z then
										botX, botY3, botZ = (fl.x + fr.x) * 0.5, (fl.y + fr.y) * 0.5, math.min(fl.z, fr.z) - 0.08
									elseif okFL and fl and fl.z then
										botX, botY3, botZ = fl.x, fl.y, fl.z - 0.08
									elseif okFR and fr and fr.z then
										botX, botY3, botZ = fr.x, fr.y, fr.z - 0.08
									end
								end
								local onT, _, top = ESP:project(topX, topY3, topZ)
								local onB, _, bot = ESP:project(botX, botY3, botZ)
								local rawH, boxCy
								if onT and onB then
									local tY, bY = math.min(top, bot), math.max(top, bot)
									rawH = bY - tY
									boxCy = (tY + bY) * 0.5
								elseif onT then
									rawH = math.abs(sy - top) * 2
									boxCy = top + rawH * 0.5
								elseif onB then
									rawH = math.abs(bot - sy) * 2
									boxCy = bot - rawH * 0.5
								else
									local fov = tonumber(optionalNative('GetGameplayCamFov', 50)) or 50
									local focal = (sh * 0.5) / math.max(0.1, math.tan(math.rad(fov * 0.5)))
									rawH = (1.94 * focal) / math.max(0.5, dist)
									boxCy = sy
								end
								local h = vClamp(rawH, 10, sh * 1.35)
								local w = h * 0.48
								local bx, by = sx - w * 0.5, boxCy - h * 0.5

								if cfg.showFill then
									B.DrawRectFilled(bx, by, w, h, r, g, b, 0.14 * fade, 0)
								end
								if cfg.showBox then
									if cfg.boxStyle == 4 and V4.EspPro and V4.EspPro.draw3DBox then
										V4.EspPro:draw3DBox(pl.ped, r, g, b, fade, thick)
									elseif cfg.boxStyle == 3 then
										B.DrawRect(bx, by, w, h, 0, 0, 0, 0.55 * fade, thick + 1.0, 0)
										B.DrawRect(bx, by, w, h, r, g, b, fade, thick, 0)
									elseif cfg.boxStyle == 2 then
										local lx, ly = w * 0.28, h * 0.28
										for _, side in ipairs({-1, 1}) do
											local xx = sx + side * w * 0.5
											B.DrawLine(xx, by, xx - side * lx, by, r, g, b, fade, thick)
											B.DrawLine(xx, by, xx, by + ly, r, g, b, fade, thick)
											B.DrawLine(xx, by + h, xx - side * lx, by + h, r, g, b, fade, thick)
											B.DrawLine(xx, by + h, xx, by + h - ly, r, g, b, fade, thick)
										end
									else
										B.DrawRect(bx, by, w, h, r, g, b, fade, thick, 4)
									end
								end
								if cfg.showSkeleton and dist <= 200 then
									self:drawSkeleton(pl.ped, r, g, b, fade, math.max(1, thick * 0.8))
								end
								if cfg.showSnap then
									B.DrawLine(sw * 0.5, originY, sx, by + h, r, g, b, 0.84 * fade, math.max(1.2, thick * 0.85))
								end
								local hpPct = clamp(pl.hpPct or 0, 0, 1)
								local arPct = clamp(pl.armorPct or 0, 0, 1)
								if cfg.showHp then
									B.DrawRectFilled(bx - 6, by, 3, h, 0, 0, 0, 0.72 * fade, 1)
									local fh = h * hpPct
									B.DrawRectFilled(bx - 6, by + h - fh, 3, fh, 1 - hpPct, hpPct, 0.24, fade, 1)
								end
								if cfg.showArmor then
									B.DrawRectFilled(bx + w + 3, by, 3, h, 0, 0, 0, 0.72 * fade, 1)
									local fa = h * arPct
									B.DrawRectFilled(bx + w + 3, by + h - fa, 3, fa, 0.22, 0.72, 1.0, fade, 1)
								end
								if cfg.showHead then
									B.DrawCircle(sx, by + h * 0.12, 3.0, true, r, g, b, fade, 1, 12)
								end
								if cfg.showTag then
									local tg = 'ENEMY'
									local tw = B.textWidth(tg, 8.4, 'bold') + 8
									B.DrawRectFilled(sx - tw * 0.5, by - 15, tw, 12, r * 0.45, g * 0.15, b * 0.15, 0.86 * fade, 3)
									B.DrawText(sx - tw * 0.5 + 4, by - 13.8, tg, 8.4, r, g, b, fade, 'bold')
								end
								local parts = {}
								if cfg.showName then parts[#parts + 1] = displayName end
								if cfg.showDist then parts[#parts + 1] = string.format('[%.0fm]', dist) end
								local lbl = table.concat(parts, ' ')
								local ly = by + h + 4
								if lbl ~= '' then
									local tw = B.textWidth(lbl, 10.0, 'bold')
									B.DrawText(sx - tw * 0.5 + 1, ly + 1, lbl, 10.0, 0, 0, 0, 0.85 * fade, 'bold')
									B.DrawText(sx - tw * 0.5, ly, lbl, 10.0, r, g, b, fade, 'bold')
									ly = ly + 12
								end
								if cfg.showWeapon and pl.weaponName and pl.weaponName ~= '' and pl.weaponName ~= 'Unarmed' then
									local tw = B.textWidth(pl.weaponName, 8.8, 'menu')
									B.DrawText(sx - tw * 0.5 + 1, ly + 1, pl.weaponName, 8.8, 0, 0, 0, 0.80 * fade, 'menu')
									B.DrawText(sx - tw * 0.5, ly, pl.weaponName, 8.8, 1, 0.86, 0.86, fade, 'menu')
								end
							elseif cfg.offscreenArrow and camOrigin then
								local wx, wy = pos.x - camOrigin.x, pos.y - camOrigin.y
								local sxOff = wx * camRightX + wy * camRightY
								local szOff = wx * camFwdX + wy * camFwdY
								self:drawOffscreen(sxOff, -szOff, r, g, b, math.max(0.6, fade), dist, sw, sh)
							end
						end
					end
				end
			end
		end

		function Enemies:drawAlertPill()
			if not self.cfg.enabled or not self.cfg.proximityAlert or not self.nearestAlert then return end
			local _, now, sw = C.frame()
			local r, g, b = self:getColor(now)
			local txt = string.format('ENEMY NEAR: %s  (%.0fm)', self.nearestAlert.name, self.nearestAlert.dist)
			local w = B.textWidth(txt, 10.0, 'bold') + 30
			local x = math.floor((sw - w) * 0.5)
			local y = 78
			local pulse = 0.65 + 0.35 * math.sin(now * 0.01)
			B.DrawRectFilled(x, y, w, 24, 0.14, 0.03, 0.04, 0.90, 9)
			B.DrawRect(x, y, w, 24, r, g, b, 0.78 * pulse, 1.3, 9)
			B.DrawCircle(x + 12, y + 12, 3.0, true, r, g, b, pulse, 1, 10)
			B.DrawText(x + 20, y + 6, txt, 10.0, 1, 0.90, 0.90, 1, 'bold')
		end

		-- Add to QuickSearch catalog
		if V4.QuickSearch and V4.QuickSearch.catalog then
			V4.QuickSearch.catalog[#V4.QuickSearch.catalog + 1] = {'Enemy List & Visuals', 'Visuals'}
			V4.QuickSearch.catalog[#V4.QuickSearch.catalog + 1] = {'Enemy Names', 'Visuals'}
			V4.QuickSearch.catalog[#V4.QuickSearch.catalog + 1] = {'Add Enemy from Online', 'Visuals'}
		end

		-- Hook Panel:input() for Enemy text editing
		do
			local prevInput = Panel.input
			function Panel:input()
				if self.editing and self.editing.enemy then
					Enemies:editInput(self)
					self.right, self.bs = readInstantKey(2), readInstantKey(8)
					return
				end
				return prevInput(self)
			end
		end

		-- Register pages cleanly via unified V4.pageHandlers / V4.pageExtensions (Fix #5!)
		V4.pageHandlers = V4.pageHandlers or {}
		V4.pageExtensions = V4.pageExtensions or {}

		local function makeHelpers(panelSelf, rows)
			local function row(label, value, run, kind)
				rows[#rows + 1] = {label = label, value = value, run = run, kind = kind}
			end
			local function toggle(label, obj, key)
				row(label, obj[key], function() obj[key] = not obj[key]; Enemies:saveKvp() end, 'toggle')
			end
			local function number(label, obj, key, lo, hi, step, suffix, div)
				local v = obj[key] or lo
				local val = div and ('%.1f'):format(v / div) or tostring(v)
				rows[#rows + 1] = {
					label = label,
					value = val .. (suffix or ''),
					kind = 'adjust',
					ratio = clamp((v - lo) / math.max(1, hi - lo), 0, 1),
					run = function(dir, ratio)
						local n = ratio and (lo + step * math.floor(0.5 + ratio * (hi - lo) / step)) or (v + dir * step)
						obj[key] = clamp(n, lo, hi)
						Enemies:saveKvp()
					end,
				}
			end
			local function choice(label, obj, key, list)
				rows[#rows + 1] = {
					label = label,
					value = list[obj[key]] or '-',
					kind = 'choice',
					run = function(dir)
						obj[key] = (obj[key] + dir - 1) % #list + 1
						Enemies:saveKvp()
					end,
				}
			end
			return row, toggle, number, choice
		end

		V4.pageHandlers['Enemy List & Visuals'] = function(self)
			local rows = {}
			local row, toggle, number, choice = makeHelpers(self, rows)
			local c = Enemies.cfg
			row('Enemy Names', #Enemies.list .. ' / 32', function() self:enter('Enemy Names') end, 'link')
			row('Add from Online Players', nil, function() self:enter('Add Enemy from Online') end, 'link')
			row('Matched Online', tostring(Enemies.matchedCount or 0), nil, 'log')
			toggle('Enable Enemy Visuals', c, 'enabled')
			choice('Enemy Color', c, 'colorIdx', Enemies.colorNames)
			toggle('Enemy Box', c, 'showBox')
			choice('Box Style', c, 'boxStyle', {'Curved', 'Corners', 'Full', '3D Box'})
			toggle('Box Fill', c, 'showFill')
			toggle('Snapline', c, 'showSnap')
			choice('Snapline Origin', c, 'snapOrigin', {'Bottom', 'Center', 'Top'})
			toggle('3D Skeleton', c, 'showSkeleton')
			toggle('Health Bar', c, 'showHp')
			toggle('Armour Bar', c, 'showArmor')
			toggle('Head Marker', c, 'showHead')
			toggle('Show Name', c, 'showName')
			toggle('Show [ENEMY] Tag', c, 'showTag')
			toggle('Show Distance', c, 'showDist')
			toggle('Show Weapon', c, 'showWeapon')
			toggle('Offscreen Red Arrow', c, 'offscreenArrow')
			toggle('Proximity Alert', c, 'proximityAlert')
			number('Alert Range', c, 'alertRange', 30, 300, 10, ' m')
			number('Max Distance', c, 'maxDist', 50, 500, 25, ' m')
			number('Line Width', c, 'thickness', 10, 30, 1, ' px', 10)
			return rows
		end

		V4.pageHandlers['Enemy Names'] = function(self)
			local rows = {}
			local row = makeHelpers(self, rows)
			if self.editing and self.editing.enemy then
				row('Nombre (ej. xx_xx)', self.editing.value, nil, 'field')
				row('Guardar', 'Enter', nil, 'action')
				row('Pegar', 'Ctrl + V', nil, 'action')
				row('Cancelar', 'Esc', nil, 'log')
			else
				row('Add Enemy Name', #Enemies.list .. ' / 32', function()
					self.pos = 1; self.scroll = 0; Enemies:beginEdit(self)
				end, 'action')
				row('Add from Online Players', nil, function() self:enter('Add Enemy from Online') end, 'link')
				row('Export List (Clipboard)', nil, function() Enemies:exportClipboard() end, 'action')
				row('Import List (Clipboard)', nil, function() Enemies:importClipboard() end, 'action')
				if #Enemies.list > 0 then
					row('Clear All Enemies', tostring(#Enemies.list), function()
						Enemies.list = {}; Enemies:saveKvp(); notify('Enemy List vaciada')
					end, 'action')
				end
				for i, nm in ipairs(Enemies.list) do
					row(nm, 'Remove', function() Enemies:remove(i) end, 'action')
				end
				if #Enemies.list == 0 then
					row('Sin enemigos añadidos', 'Pulsa arriba', nil, 'log')
				end
			end
			return rows
		end

		V4.pageHandlers['Add Enemy from Online'] = function(self)
			local rows = {}
			local row = makeHelpers(self, rows)
			if V4.Online then
				local _, now = C.frame()
				V4.Online:scan(now, false)
				for _, pl in ipairs(V4.Online.list) do
					local already = Enemies:hasPattern(pl.name) ~= nil
					row(pl.name, already and 'ADDED' or 'ADD', function()
						Enemies:toggleName(pl.name)
					end, 'action')
				end
				if #V4.Online.list == 0 then
					row('Sin jugadores online', '', nil, 'log')
				end
			end
			return rows
		end

		V4.pageExtensions[#V4.pageExtensions + 1] = function(self, name, rows)
			if name == 'Visuals' or name == 'Online' then
				rows[#rows + 1] = {
					label = 'Enemy List & Visuals',
					value = tostring(#Enemies.list),
					kind = 'link',
					run = function() self:enter('Enemy List & Visuals') end,
				}
			elseif name == 'Online Player Detail' and V4.Online then
				local tg = V4.Online:getSelected()
				if tg then
					local isE = Enemies:hasPattern(tg.name) ~= nil
					rows[#rows + 1] = {
						label = isE and 'Remove from Enemy List' or 'Mark as Enemy',
						value = isE and 'ENEMY' or '+',
						kind = 'action',
						run = function() Enemies:toggleName(tg.name) end,
					}
				end
			end
			return rows
		end

		-- Hook drawEspExtras & drawWorld cleanly
		do
			local prevEsp = V4.drawEspExtras
			function V4.drawEspExtras(espObj)
				prevEsp(espObj)
				Enemies:drawVisuals()
			end

			local prevWorld = V4.drawWorld
			function V4.drawWorld()
				prevWorld()
				Enemies:drawAlertPill()
			end
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_17_crystal_bento_mouse_ui.lua (440L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 17: CRYSTAL LOGO & REBRANDED LOAD UI
		--   - Shared async PNG logo loader (CrystalLogo) with faceted fallback
		--   - Fully rebranded LOAD / Dashboard screen (zero Vanity glyphs)
		--   - Keyboard UI (Free Cam) launcher card with LOAD button & Crystal Glass
		-- =========================================================================

		local U, H, B, S, Panel = C.U, C.H, C.B, C.S, C.Panel
		local CrystalFX, CrystalThemes, GlassFX = C.CrystalFX, C.CrystalThemes, C.GlassFX
		local Input = C.Input
		local fill, outline, line, circle, text, width = C.fill, C.outline, C.line, C.circle, C.text, C.width
		local clamp, follow, easeOutBack = C.clamp, C.follow, C.easeOutBack
		local captureKeys, controlKeys, instantKeyName = C.captureKeys, C.controlKeys, C.instantKeyName
		local V4 = C.V4

		local function easeOutQuint(t)
			local u = 1 - clamp(t, 0, 1)
			return 1 - u * u * u * u * u
		end

		local function mixCol(a, b, t)
			a = a or {0.65, 0.62, 0.74}
			b = b or {1, 1, 1}
			t = clamp(tonumber(t) or 0, 0, 1)
			return {
				a[1] + (b[1] - a[1]) * t,
				a[2] + (b[2] - a[2]) * t,
				a[3] + (b[3] - a[3]) * t,
			}
		end

		-- =========================================================================
		-- 1. SHARED ASYNC CRYSTAL LOGO LOADER (PNG + crisp faceted C fallback)
		-- =========================================================================
		local CrystalLogo = {
			name = 'crystal_logo_v4.png',
			url = 'https://cdn.discordapp.com/attachments/1560658348842422272/1583904895130411018/EE9BB793-42B2-44EC-A619-E0208BEF1F85-Photoroom.png?ex=6b2815e2&is=6b26c462&hm=e8f76dcf20a2ba9d9f69101e27ff0b09d7819430e7f9e289929b619d51343825&',
			tex = nil,
			req = nil,
			failed = false,
			lastAttempt = -99999,
		}
		V4.CrystalLogo = CrystalLogo

		function CrystalLogo:resolve(now)
			if self.tex then return self.tex end
			local shared = rawget(_G, '__K0_CRYSTAL_LOGO_TEX')
			if shared then
				self.tex = shared
				return self.tex
			end
			if not H or type(H.drawTexture) ~= 'function' then return nil end
			if self.failed then
				-- Retry once every 30s in case transient CDN hiccup cleared
				if (now or 0) - self.lastAttempt < 30000 then return nil end
				self.failed = false
			end
			if self.req ~= nil then
				if type(H.getAsyncTextureResult) ~= 'function' then
					self.req = nil; self.failed = true; self.lastAttempt = now or 0
					return nil
				end
				local ok, res = pcall(H.getAsyncTextureResult, self.req)
				if not ok or type(res) ~= 'table' then
					self.req = nil; self.failed = true; self.lastAttempt = now or 0
					return nil
				end
				if res.ready then
					self.req = nil
					if res.success and res.texture then
						self.tex = res.texture
						_G.__K0_CRYSTAL_LOGO_TEX = res.texture
						return self.tex
					end
					self.failed = true; self.lastAttempt = now or 0
				end
				return nil
			end
			self.lastAttempt = now or 0
			if type(H.addCustomTextureAsync) == 'function' and type(H.getAsyncTextureResult) == 'function' then
				local ok, reqId = pcall(H.addCustomTextureAsync, self.name, self.url)
				if ok and type(reqId) == 'number' and reqId >= 0 then
					self.req = reqId
				else
					self.failed = true
				end
				return nil
			end
			if type(H.addCustomTexture) == 'function' then
				local ok, tex = pcall(H.addCustomTexture, self.name, self.url)
				if ok and tex then
					self.tex = tex
					_G.__K0_CRYSTAL_LOGO_TEX = tex
					return self.tex
				end
			end
			self.failed = true
			return nil
		end

		function CrystalLogo:drawFallback(cx, cy, size, pal, alphaMul)
			local a = (alphaMul or 1)
			local r = size * 0.44
			local pts = {}
			for i = 0, 5 do
				local ang = math.rad(i * 60 - 90)
				pts[#pts + 1] = {cx + math.cos(ang) * r, cy + math.sin(ang) * r}
			end
			if U.settings and U.settings.glow then
				circle(cx, cy, r * 1.18, pal.accent, 0.22 * a, true)
			end
			for i = 1, 6 do
				local p, q = pts[i], pts[i % 6 + 1]
				line(p[1], p[2], q[1], q[2], pal.soft, 0.90 * a, 1.5)
			end
			-- Clean geometric faceted 'C' inside the hex emblem
			local cr = r * 0.56
			local cPts = {
				{cx + cr * 0.65, cy - cr * 0.58},
				{cx - cr * 0.25, cy - cr * 0.85},
				{cx - cr * 0.85, cy - cr * 0.10},
				{cx - cr * 0.25, cy + cr * 0.85},
				{cx + cr * 0.65, cy + cr * 0.58},
			}
			for i = 1, #cPts - 1 do
				line(cPts[i][1], cPts[i][2], cPts[i + 1][1], cPts[i + 1][2], {1, 1, 1}, 0.96 * a, 2.2)
			end
			circle(cx - cr * 0.12, cy, r * 0.11, pal.rim, 0.85 * a, true)
		end

		function CrystalLogo:draw(x, y, size, pal, now, alphaMul, rounding)
			local a = (alphaMul or 1) * U.opacity
			if a <= 0.005 then return end
			local tex = self:resolve(now)
			if tex and type(H.drawTexture) == 'function' then
				local sx = U.renderX + x * U.scale
				local sy = U.renderY + y * U.scale
				local sw = size * U.scale
				local aByte = math.min(255, math.max(0, math.floor(a * 255 + 0.5)))
				local ok = pcall(H.drawTexture, tex, {sx, sy}, {sx + sw, sy + sw}, {255, 255, 255, aByte}, (rounding or 0) * U.scale)
				if ok then return end
				self.tex = nil; self.failed = true; self.lastAttempt = now or 0
			end
			self:drawFallback(x + size * 0.5, y + size * 0.5, size, pal, alphaMul or 1)
		end

		-- =========================================================================
		-- 2. REBRANDED CRYSTAL VELVET LOAD / DASHBOARD SCREEN (ZERO VANITY BRANDING)
		-- =========================================================================
		local function resolveUserName(d)
			if d.user then return d.user end
			local ok, user = pcall(H.getName)
			d.user = ok and type(user) == 'string' and user:gsub('[%z\1-\31\127]', '') or ''
			if d.user == '' or #d.user > 128 or (utf8 and utf8.len and not utf8.len(d.user)) then
				d.user = 'User'
			end
			return d.user
		end

		local function drawDashCard(px, py, x, y, w, h, title, desc, statusTxt, hv, pal, now, isMouse)
			local lift = hv * 2.2
			local cy = y - lift
			if hv > 0.03 then
				fill(x - 1, cy - 1, w + 2, h + 2, pal.accent, 0.16 * hv, 12)
			end
			fill(x, cy, w, h, mixCol(pal.glassLight, pal.pillBase, hv * 0.45), 0.66 + 0.20 * hv, 11)
			if hv > 0.02 then
				fill(x + 1, cy + 1, w - 2, h - 2, pal.accent, 0.16 * hv, 10)
			end
			outline(x, cy, w, h, mixCol(pal.border, pal.rim, hv * 0.72), 0.24 + 0.44 * hv, 11, 1)

			-- Icon container with new Crystal PNG logo / subtle mode icon
			fill(x + 11, cy + 11, 46, 46, pal.glassDark, 0.78, 9)
			outline(x + 11, cy + 11, 46, 46, pal.soft, 0.22 + 0.34 * hv, 9, 1)
			CrystalLogo:draw(x + 16, cy + 16, 36, pal, now, 0.92 + 0.08 * hv, 6)

			text(x + 68, cy + 12, title, 13.0, {1, 1, 1}, 1, 'title')
			text(x + 68, cy + 31, desc, 8.9, pal.dim, 0.92, 'regular')
			-- Status badge
			fill(x + 68, cy + 47, 56, 14, {0.14, 0.42, 0.24}, 0.50, 5)
			circle(x + 76, cy + 54, 2.3, {0.28, 0.90, 0.50}, 1, true)
			text(x + 83, cy + 49, statusTxt, 7.6, {0.42, 0.96, 0.62}, 1, 'bold')

			-- Animated Load pill button on right
			local bx, bw, bh = x + w - 82, 70, 28
			local by = cy + (h - bh) * 0.5
			local bFill = mixCol(pal.pillBase, pal.accent, 0.30 + 0.58 * hv)
			fill(bx, by, bw, bh, bFill, 0.90, 8)
			outline(bx, by, bw, bh, pal.rim, 0.26 + 0.52 * hv, 8, 1)
			local lw = width('LOAD', 9.2, 'bold')
			text(bx + (bw - lw) * 0.5 + hv * 1.5, by + 8.5, 'LOAD', 9.2, {1, 1, 1}, 1, 'bold')
		end

		function Panel:dashboard()
			local d = self.welcome
			if not d then return end
			if U.renderHidden then d.ready = false; return end
			local dt, now, sw, sh = C.frame()
			local pal = CrystalThemes:update()
			local ready = d.ready and (not U.inputSuppressed)
			d.ready = not U.inputSuppressed

			local access = (not U.inputSuppressed) and (B.GetAsyncKeyState(36) or B.GetAsyncKeyState(114))
			local reopen = access and not d.held
			d.held = access
			if not U.open then
				if ready and (Input:pressed(166) or reopen) then
					U.open = true; d.age = 0; d.ready = false
					Input:setOverlay(true)
				end
				return
			end

			local userName = resolveUserName(d)
			local motion = U.settings.motion
			d.age = (d.age or 0) + (dt or 0.016)
			local t = motion and d.age or 0
			local shown = motion and easeOutQuint(t / 0.28) or 1
			local W, Hcard = 564, 344
			local s = math.min(1.06, (sw - 16) / W, (sh - 16) / Hcard)
			U.scale, U.opacity = s, shown
			U.renderX = math.floor((sw - W * s) / 2 + 0.5)
			U.renderY = math.floor((sh - Hcard * s) / 2 + 14 * (1 - shown) + 0.5)
			local px, py = U.renderX, U.renderY
			local lx, ly = (Input.x - px) / s, (Input.y - py) / s
			local function over(a, b, w, h) return lx >= a and ly >= b and lx < a + w and ly < b + h end

			local hitKb = over(208, 102, 334, 78)
			local clicked = ready and Input:pressed(237)

			if ready and Input:pressed(200) then
				U.open = false; Input:setOverlay(false); return
			end
			if ready and (Input:pressed(191) or (clicked and hitKb)) then
				self.welcome = nil
				self:chooseKey()
				return self:pickKey()
			end

			d.hoverKb = follow(d.hoverKb or 0, hitKb and 1 or 0, 20)

			-- Full frosted Crystal Velvet Glass card
			GlassFX.drawCard(px, py, 0, 0, W, Hcard, 16, {phase = 0.4, auroraIntensity = 1.35, glintSpeed = 0.9})

			-- Animated ribbon waves matching Crystal Velvet palette
			if type(H.drawRectGradient) == 'function' then
				local function ribbon(y0, amp, phase, spread, tone)
					local left = px
					local clear = {tone[1], tone[2], tone[3], 0}
					local tint = {tone[1], tone[2], tone[3], math.floor(shown * tone[4])}
					for j = 1, 90 do
						local right = px + math.floor(j * W * s / 90 + 0.5)
						local u = (j - 0.5) / 90
						local cy = py + math.floor((y0 + amp * math.cos(4 * u + phase) + 6 * math.sin(9 * u + phase)) * s + 0.5)
						local r = math.floor(spread * s)
						local hh = math.min(r, py + math.floor((Hcard - 10) * s) - cy)
						if hh > 0 then
							H.drawRectGradient({left, cy - r, right - left, r}, clear, tint, true)
							H.drawRectGradient({left, cy, right - left, hh}, tint, clear, true)
						end
						left = right
					end
				end
				ribbon(224, 24, 0.1 + math.sin(t * 0.27) * 0.34, 48,
					{math.floor(pal.glowA[1] * 255), math.floor(pal.glowA[2] * 255), math.floor(pal.glowA[3] * 255), 44})
				ribbon(278, 18, 0.35 + math.sin(t * 0.24) * 0.29, 32,
					{math.floor(pal.soft[1] * 255), math.floor(pal.soft[2] * 255), math.floor(pal.soft[3] * 255), 34})
				-- Soft glass divider lines
				GlassFX.gradient(px, py, 192, 18, 1, Hcard - 36,
					{pal.rim[1], pal.rim[2], pal.rim[3], 0}, {pal.rim[1], pal.rim[2], pal.rim[3], 0.18}, true)
				GlassFX.gradient(px, py, 208, 72, 334, 1,
					{pal.soft[1], pal.soft[2], pal.soft[3], 0.22}, {pal.soft[1], pal.soft[2], pal.soft[3], 0}, false)
			end

			-- Subtle floating crystal motes
			for i = 1, 20 do
				local ax = 18 + (i * 137 + i * i * 31 + 12 * math.sin(t * 0.14 + i)) % (W - 36)
				local ay = 20 + (i * 97 + i * i * 19 + 3 * math.sin(i) * t) % (Hcard - 40)
				circle(ax, ay, i % 5 == 0 and 0.9 or 0.5, pal.soft, 0.22 + 0.16 * math.cos(i * 17 + t), true)
			end

			-- Left column: New Crystal PNG Logo + Brand + Status + User Card
			if U.settings.glow then circle(42, 42, 26, pal.accent, 0.18, true) end
			CrystalLogo:draw(21, 21, 42, pal, now, 1, 8)
			text(72, 25, 'CRYSTAL', 15.5, {1, 1, 1}, 1, 'title')
			text(72, 45, 'VELVET  v4.0', 8.5, pal.soft, 0.92, 'bold')

			-- Theme info strip + PWF Auth Support ID / Time Remaining
			local sess = rawget(_G, 'K0_PWF_SESSION')
			fill(18, 92, 158, 56, pal.glassDark, 0.56, 10)
			outline(18, 92, 158, 56, pal.border, 0.20, 10, 1)
			text(30, 103, 'LICENSE STATUS', 7.3, pal.dim, 0.85, 'bold')
			if type(sess) == 'table' then
				local dTxt = sess.daysRemaining and (tostring(sess.daysRemaining) .. 'd left') or 'Active'
				text(30, 118, 'ID: ' .. tostring(sess.supportId or '--'), 10.2, {1, 1, 1}, 1, 'menu')
				text(30, 134, dTxt .. '  •  PWF Auth', 8.2, {0.42, 0.96, 0.62}, 0.92, 'regular')
			else
				text(30, 118, 'Keyboard Free-Cam', 10.6, {1, 1, 1}, 1, 'menu')
				text(30, 134, 'Alt-Tab Safe Overlay', 8.2, pal.soft, 0.88, 'regular')
			end

			-- Feature summary bullets
			local feats = {
				'Real 3D Ped Preview',
				'Enemy List & Visuals',
				'QuickSearch (Ctrl+F)',
				'Auto-Saved Configs',
			}
			for i, ft in ipairs(feats) do
				local fy = 166 + (i - 1) * 24
				circle(28, fy + 6.5, 2.2, pal.soft, 0.85, true)
				text(37, fy, ft, 9.4, pal.dim, 0.94, 'regular')
			end

			-- User profile footer card
			fill(18, 286, 158, 40, pal.glassDark, 0.68, 10)
			outline(18, 286, 158, 40, pal.border, 0.22, 10, 1)
			circle(36, 306, 11, pal.pillBase, 0.95, true)
			text(36 - width(userName:sub(1, 1):upper(), 9.5, 'bold') * 0.5, 300, userName:sub(1, 1):upper(), 9.5, pal.rim, 1, 'bold')
			circle(44, 313, 3.6, {0.04, 0.03, 0.07}, 1, true)
			circle(44, 313, 2.2, {0.28, 0.90, 0.50}, 1, true)
			B.PushClipRect(px + 54 * s, py + 290 * s, 114 * s, 32 * s)
			text(54, 294, userName, 10.6, {1, 1, 1}, 1, 'menu')
			text(54, 309, 'Authenticated', 7.8, pal.soft, 0.82, 'regular')
			B.PopClipRect()

			-- Right column: Header + Crystal Keyboard Launcher Card
			text(209, 26, 'Crystal Velvet', 16.5, {1, 1, 1}, 1, 'title')
			text(209, 51, 'Press LOAD or Enter to choose your menu key', 10.2, pal.dim, 0.92, 'regular')

			drawDashCard(px, py, 208, 102, 334, 78,
				'Keyboard UI', 'Free-Cam List  •  Flechas / Enter', 'Working',
				d.hoverKb, pal, now, false)

			-- Controls tip banner at bottom-right
			fill(208, 206, 334, 120, pal.glassDark, 0.46, 11)
			outline(208, 206, 334, 120, pal.border, 0.18, 11, 1)
			text(222, 220, 'CONTROLS', 7.6, pal.soft, 0.92, 'bold')
			text(222, 238, 'Arrows  —  Navigate & adjust values', 9.2, pal.dim, 0.92, 'regular')
			text(222, 256, 'Enter / Backspace  —  Open & go back', 9.2, pal.dim, 0.92, 'regular')
			text(222, 274, 'Ctrl + F  —  Instant QuickSearch', 9.2, pal.dim, 0.92, 'regular')
			text(222, 292, 'Right Alt  —  Temporary cursor on demand', 9.2, pal.dim, 0.92, 'regular')
		end

		-- =========================================================================
		-- 3. COMPACT FLOATING MENU KEYBIND CARD (Crystal Velvet pill style)
		-- =========================================================================
		local function formatKeybindLabel(k)
			local names = {
				[2] = 'M2', [4] = 'M3', [5] = 'M4', [6] = 'M5',
				[36] = 'HOME', [35] = 'END', [33] = 'PGUP', [34] = 'PGDN',
				[45] = 'INS', [46] = 'DEL', [8] = 'BACK', [32] = 'SPACE',
				[37] = 'LEFT', [38] = 'UP', [39] = 'RIGHT', [40] = 'DOWN',
				[91] = 'LeftSuper', [92] = 'RightSuper',
			}
			return names[k] or instantKeyName(k)
		end

		function Panel:pickKey()
			local modal = self.picker
			if not modal then return end
			if U.renderHidden then modal.ready = false; return end
			local dt, now, sw, sh = C.frame()
			local pal = CrystalThemes:update()
			local confirm = false
			local cancel = false

			if not U.inputSuppressed then
				for _, k in ipairs(captureKeys) do
					if k > 1 and k < 255 and k ~= 3 then
						local down, edge = B.GetAsyncKeyState(k)
						if modal.ready and (down or edge) and not modal.prior[k] then
							if k == 13 then
								confirm = true
							elseif k == 27 then
								cancel = true
							else
								modal.pending = k
							end
						end
						modal.prior[k] = down
					end
				end
			end
			modal.ready = not U.inputSuppressed
			modal.age = (modal.age or 0) + (dt or 0.016)

			if confirm then
				self:assignMenuKey(modal.pending or controlKeys[166])
				return
			end
			if cancel then
				self:assignMenuKey(controlKeys[166])
				return
			end

			local W, Hc = 428, 98
			local baseS = math.min(1.06, (sw - 36) / W, (sh - 36) / Hc)
			local rawT = clamp(modal.age / 0.22, 0, 1)
			local shown = U.settings.motion and easeOutQuint(rawT) or 1
			local pop = U.settings.motion and (0.94 + 0.06 * easeOutBack(rawT, 1.08)) or 1
			local s = baseS * pop
			U.scale, U.opacity = s, shown
			U.renderX = math.floor((sw - W * s) / 2 + 0.5)
			U.renderY = math.floor(sh * 0.68 - Hc * s * 0.5 + 14 * (1 - shown) + 0.5)
			local px, py = U.renderX, U.renderY

			-- Floating dark Crystal Velvet pill card (matches reference layout cleanly)
			if U.settings.glow then
				fill(-3, -2, W + 6, Hc + 6, {0.01, 0.008, 0.022}, 0.34, 18)
			end
			fill(0, 0, W, Hc, pal.glassDark, 0.94, 15)
			fill(1, 1, W - 2, 26, pal.rim, 0.032, 14)
			outline(0, 0, W, Hc, pal.border, 0.22, 15, 1)

			-- Top-left glowing status dot + Menu Keybind title
			local pulse = U.settings.motion and (0.72 + 0.28 * math.cos(modal.age * 4.0)) or 1
			if U.settings.glow then circle(24, 28, 7.5, pal.accent, 0.24 * pulse, true) end
			circle(24, 28, 3.6, pal.accent, 1, true)
			text(38, 19, 'Menu Keybind', 14.5, {1, 1, 1}, 1, 'title')

			-- Subtitle adapts live when a new key is staged
			local hasPending = modal.pending ~= nil
			local subTxt = hasPending and 'Press Enter to confirm' or 'Choose the key that opens the menu'
			text(38, 43, subTxt, 10.6, hasPending and pal.soft or {0.86, 0.87, 0.92}, 0.95, 'menu')

			-- Top-right Crystal PNG Logo + frosted keycap pill
			CrystalLogo:draw(W - 42, 19, 22, pal, now, 0.96, 4)
			local keyStr = formatKeybindLabel(modal.pending or controlKeys[166])
			local kw = math.max(54, width(keyStr, 10.5, 'bold') + 26)
			local kx, ky, kh = W - 52 - kw, 17, 28
			fill(kx, ky, kw, kh, hasPending and pal.pillBase or pal.glassLight, hasPending and 0.90 or 0.78, 8)
			outline(kx, ky, kw, kh, hasPending and pal.rim or pal.soft, hasPending and 0.62 or 0.34, 8, 1)
			text(kx + (kw - width(keyStr, 10.5, 'bold')) * 0.5, ky + 7.2, keyStr, 10.5, {1, 1, 1}, 1, 'bold')

			-- Bottom-center hint
			local hintTxt = hasPending and 'Press another key to change' or 'Press any key  |  ENTER keeps current'
			local hw = width(hintTxt, 9.2, 'regular')
			text((W - hw) * 0.5, Hc - 22, hintTxt, 9.2, pal.dim, 0.92, 'regular')
		end
			end
			_mod(V4.ctx)
		end

		-- >>> v4_18_commercial_keyboard_upgrade.lua (411L)
		do
			local _mod = function(C)
		-- =========================================================================
		-- CRYSTAL VELVET BENTO v4.0 — MODULE 18: COMMERCIAL KEYBOARD UPGRADE
		--   #4  Directional submenu transitions (enter/back slide impulse)
		--   #7  English main default + live EN / ES language toggle (V4.L)
		--   #15 Remember last page & row position across navigation and reopen
		--   #16 Named Config Profiles (Auto-Save, Legit, Stream, Custom) in KVP
		--   #19 Clean menu noise (technical pages tucked under Scripting -> Advanced)
		--   #20 Pixel-snapped rendering (crisp across 1080p / 1440p / 4K / ultrawide)
		--   #21 Per-frame Panel:rows() cache (invalidated on input/navigation)
		--   #22 Memoized B.textWidth cache (bounded 512 entries)
		--   #23 Panel:paint() error isolation via xpcall + internal log
		-- =========================================================================

		local U, H, B, Panel, Services = C.U, C.H, C.B, C.Panel, C.Services
		local CrystalFX, notify, clamp, follow = C.CrystalFX, C.notify, C.clamp, C.follow
		local V4 = C.V4

		if CrystalFX.lang == nil then CrystalFX.lang = 1 end -- 1 = English (default), 2 = Español

		-- Disable moving rectangular aurora gradients & floating lattice noise inside cards
		CrystalFX.aurora = false
		CrystalFX.particles = false
		CrystalFX.lattice = false
		if C.GlassFX then
			C.GlassFX.drawAurora = function() end
		end

		-- =========================================================================
		-- #7 ENGLISH MAIN DEFAULT + LIVE SPANISH DICTIONARY (V4.L)
		-- =========================================================================
		local ES_DICT = {
			-- Categories & common pages
			['Player'] = 'Jugador',
			['Vehicle'] = 'Vehículo',
			['Combat'] = 'Combate',
			['Online'] = 'En línea',
			['Visuals'] = 'Visuales',
			['World'] = 'Mundo',
			['Settings'] = 'Ajustes',
			['Appearance'] = 'Apariencia',
			['Config Profiles'] = 'Perfiles de Config',
			['Config Manager'] = 'Gestor de Config',
			['Advanced'] = 'Avanzado',
			['Crosshair & HUD'] = 'Mira y HUD',
			['Player ESP'] = 'ESP Jugadores',
			['Enemy List & Visuals'] = 'Enemigos y Visuales',
			['Online Players'] = 'Jugadores Online',
			-- Controls & settings
			['Language'] = 'Idioma',
			['Free camera when open'] = 'Cámara libre al abrir',
			['Mouse cursor lock'] = 'Bloqueo de cursor',
			['Block input on Alt-Tab'] = 'Bloquear teclas en Alt-Tab',
			['HUD Layout Editor (Drag)'] = 'Editor HUD (Arrastrar)',
			['Reset HUD Layout'] = 'Restablecer HUD',
			['Restore health'] = 'Restaurar vida',
			['Full armour'] = 'Armadura al máximo',
			['Repair vehicle'] = 'Reparar vehículo',
			['Clean vehicle'] = 'Limpiar vehículo',
			['Toggle engine'] = 'Encender/Apagar motor',
			['Save position'] = 'Guardar posición',
			['Return to position'] = 'Volver a posición',
			['Copy coordinates'] = 'Copiar coordenadas',
			['Save profile'] = 'Guardar perfil',
			['Load profile'] = 'Cargar perfil',
			['Reset settings'] = 'Restablecer ajustes',
			['Export Full Config (K0CFG/4)'] = 'Exportar Config (K0CFG/4)',
			['Import Full Config (Clipboard)'] = 'Importar Config (Portapapeles)',
			['Native Diagnostics'] = 'Diagnóstico de Nativas',
			['Server Info'] = 'Info del Servidor',
			['Resources'] = 'Recursos',
			['Event Logger'] = 'Registro de Eventos',
			['Support ID'] = 'ID de Soporte',
			['License'] = 'Licencia',
			['Active'] = 'Activa',
			['Working'] = 'Operativo',
			['Unavailable'] = 'No disponible',
		}

		local EN_DICT = {
			-- Normalize common base Spanish labels into crisp English when lang == 1
			['Escudo'] = 'Shield Status',
			['Monitor AC'] = 'AC Monitor',
			['Modo noclip'] = 'NoClip Mode',
			['Modo teleport'] = 'Teleport Mode',
			['Velocidad sigilo'] = 'Stealth Speed',
			['Cliente'] = 'Client',
			['Servidor'] = 'Server',
			['Instantaneo'] = 'Instant',
			['Sigilo'] = 'Stealth',
			['Apagado'] = 'Off',
			['Activo'] = 'Active',
			['ACTIVO'] = 'ACTIVE',
			['APAGADO'] = 'OFF',
		}

		function V4.L(str)
			if type(str) ~= 'string' then return str end
			if (CrystalFX.lang or 1) == 2 then
				return ES_DICT[str] or str
			end
			return EN_DICT[str] or str
		end

		-- =========================================================================
		-- #20 PIXEL-SNAPPED RENDERING (1080p / 1440p / 4K / Ultrawide crispness)
		-- =========================================================================
		do
			local rawRectFilled = B.DrawRectFilled
			local rawRect = B.DrawRect
			local rawText = B.DrawText
			local floor = math.floor

			function B.DrawRectFilled(x, y, w, h, r, g, b, a, rounding)
				return rawRectFilled(floor(x + 0.5), floor(y + 0.5), w, h, r, g, b, a, rounding)
			end
			function B.DrawRect(x, y, w, h, r, g, b, a, width, rounding)
				return rawRect(floor(x + 0.5), floor(y + 0.5), w, h, r, g, b, a, width, rounding)
			end
			function B.DrawText(x, y, value, size, r, g, b, a, style)
				return rawText(floor(x + 0.5), floor(y + 0.5), value, size, r, g, b, a, style)
			end
		end

		-- =========================================================================
		-- #22 MEMOIZED B.textWidth CACHE (bounded 512 entries)
		-- =========================================================================
		do
			local rawTextWidth = B.textWidth
			local twCache = {}
			local twCount = 0
			local lastFontsRef = B.fonts

			function B.textWidth(value, size, style)
				if B.fonts ~= lastFontsRef then
					twCache = {}
					twCount = 0
					lastFontsRef = B.fonts
				end
				local s = tostring(value)
				local sz = math.floor((size or 13) * 10 + 0.5)
				local key = (style or 'body') .. ':' .. sz .. ':' .. s
				local hit = twCache[key]
				if hit ~= nil then return hit end
				local res = rawTextWidth(s, size, style)
				if twCount >= 512 then
					twCache = {}
					twCount = 0
				end
				twCache[key] = res
				twCount = twCount + 1
				return res
			end
		end

		-- =========================================================================
		-- #16 NAMED CONFIG PROFILES (Auto-Save, Legit, Stream, Custom)
		-- =========================================================================
		local Profiles = {
			names = {'Auto-Save', 'Legit', 'Stream', 'Custom'},
			active = 1,
			prefix = 'k0.crystal.v4.prof.',
		}
		V4.Profiles = Profiles

		local function encodeProfileSlot()
			local parts = {
				tostring(CrystalFX.theme or 1),
				tostring(CrystalFX.borderStyle or 1),
				tostring(CrystalFX.cornerRadius or 12),
				CrystalFX.freeCamera and '1' or '0',
				CrystalFX.focusGuard and '1' or '0',
				tostring(CrystalFX.lang or 1),
				tostring(U.settings.scale or 100),
				tostring(U.settings.panelOpacity or 94),
				(U.espConfig and U.espConfig.enabled) and '1' or '0',
				tostring((U.espConfig and U.espConfig.maxDist) or 250),
				tostring((U.espConfig and U.espConfig.boxScale) or 100),
				(U.espConfig and U.espConfig.showBox) and '1' or '0',
				(U.espConfig and U.espConfig.showName) and '1' or '0',
				(U.espConfig and U.espConfig.showHp) and '1' or '0',
				(U.espConfig and U.espConfig.showArmor) and '1' or '0',
			}
			return table.concat(parts, ',')
		end

		local function applyProfileSlot(raw)
			if type(raw) ~= 'string' or raw == '' then return false end
			local vals = {}
			for tok in raw:gmatch('[^,]+') do vals[#vals + 1] = tok end
			if #vals < 15 then return false end
			CrystalFX.theme = clamp(tonumber(vals[1]) or 1, 1, 12)
			CrystalFX.borderStyle = clamp(tonumber(vals[2]) or 1, 1, 4)
			CrystalFX.cornerRadius = clamp(tonumber(vals[3]) or 12, 4, 18)
			CrystalFX.freeCamera = (vals[4] == '1')
			CrystalFX.focusGuard = (vals[5] == '1')
			CrystalFX.lang = (vals[6] == '2') and 2 or 1
			U.settings.scale = clamp(tonumber(vals[7]) or 100, 65, 160)
			U.settings.panelOpacity = clamp(tonumber(vals[8]) or 94, 20, 99)
			if U.espConfig then
				U.espConfig.enabled = (vals[9] == '1')
				U.espConfig.maxDist = clamp(tonumber(vals[10]) or 250, 20, 1000)
				U.espConfig.boxScale = clamp(tonumber(vals[11]) or 100, 50, 200)
				U.espConfig.showBox = (vals[12] == '1')
				U.espConfig.showName = (vals[13] == '1')
				U.espConfig.showHp = (vals[14] == '1')
				U.espConfig.showArmor = (vals[15] == '1')
			end
			return true
		end

		function Profiles:save(slot)
			slot = clamp(tonumber(slot) or 1, 1, 4)
			self.active = slot
			if type(SetResourceKvp) == 'function' then
				pcall(SetResourceKvp, self.prefix .. tostring(slot), encodeProfileSlot())
				notify('Profile saved: ' .. self.names[slot])
			else
				notify('KVP unavailable for profile save')
			end
		end

		function Profiles:load(slot)
			slot = clamp(tonumber(slot) or 1, 1, 4)
			if type(GetResourceKvpString) ~= 'function' then
				notify('KVP unavailable for profile load')
				return
			end
			local ok, raw = pcall(GetResourceKvpString, self.prefix .. tostring(slot))
			if ok and applyProfileSlot(raw) then
				self.active = slot
				notify('Profile loaded: ' .. self.names[slot])
			else
				notify('Empty profile: ' .. self.names[slot])
			end
		end

		-- =========================================================================
		-- #4 DIRECTIONAL TRANSITIONS + #15 PAGE/POS MEMORY + #21 ROWS CACHE + #23 ISOLATION
		-- =========================================================================
		do
			Panel._posMemory = Panel._posMemory or {}
			local rowsCache = {clock = -1, name = nil, data = nil}
			local lastPaintErr = nil

			local function invalidateRowsCache()
				rowsCache.clock = -1
				rowsCache.data = nil
			end
			V4.invalidateRowsCache = invalidateRowsCache

			local origEnter = Panel.enter
			function Panel:enter(name)
				if self.name then Panel._posMemory[self.name] = self.pos or 1 end
				origEnter(self, name)
				local mem = Panel._posMemory[name]
				if mem and mem >= 1 then self.pos = mem end
				invalidateRowsCache()
			end

			local origBack = Panel.back
			function Panel:back()
				if self.name then Panel._posMemory[self.name] = self.pos or 1 end
				origBack(self)
				invalidateRowsCache()
			end

			local origInput = Panel.input
			function Panel:input()
				invalidateRowsCache()
				return origInput(self)
			end

			-- #21 Per-frame Panel:rows() cache + #7 transparent EN/ES label translation
			local chainedRows = Panel.rows
			Panel.rows = function(self)
				local _, now = C.frame()
				if rowsCache.data and rowsCache.clock == now and rowsCache.name == self.name then
					return rowsCache.data
				end
				local list = chainedRows(self)
				if type(list) == 'table' then
					for i = 1, #list do
						local r = list[i]
						if r then
							if type(r.label) == 'string' then r.label = V4.L(r.label) end
							if type(r.value) == 'string' then r.value = V4.L(r.value) end
						end
					end
				end
				rowsCache.clock = now
				rowsCache.name = self.name
				rowsCache.data = list
				return list
			end

			-- #23 Error isolation around Panel:paint() so a widget error never closes the menu
			local origPaint = Panel.paint
			function Panel:paint()
				local ok, err = xpcall(function() origPaint(self) end, debug.traceback)
				if not ok then
					local msg = tostring(err):match('^[^\n]+') or 'Render error'
					if lastPaintErr ~= msg then
						lastPaintErr = msg
						if Services and Services.log then Services:log('UI Paint: ' .. msg, 'error') end
						notify('UI Error: ' .. msg:sub(1, 48))
					end
				end
			end
		end

		-- =========================================================================
		-- #7 LANGUAGE, #16 PROFILES, #19 ADVANCED SUBMENU & LICENSE INFO IN PANEL
		-- =========================================================================
		V4.pageExtensions = V4.pageExtensions or {}
		V4.pageExtensions[#V4.pageExtensions + 1] = function(self, name, rows)
			if name == 'Settings' or name == 'Appearance' then
				local langs = {'English', 'Español'}
				rows[#rows + 1] = {
					label = 'Language',
					value = langs[CrystalFX.lang or 1] or 'English',
					kind = 'choice',
					run = function(dir)
						CrystalFX.lang = ((CrystalFX.lang or 1) + (dir or 1) - 1) % #langs + 1
						if V4.invalidateRowsCache then V4.invalidateRowsCache() end
						notify('Language: ' .. langs[CrystalFX.lang])
					end,
				}
				if name == 'Settings' then
					rows[#rows + 1] = {
						label = 'Config Profiles',
						value = Profiles.names[Profiles.active] or 'Auto-Save',
						kind = 'link',
						run = function() self:enter('Config Profiles') end,
					}
					local sess = rawget(_G, 'K0_PWF_SESSION')
					if type(sess) == 'table' then
						rows[#rows + 1] = {
							label = 'Support ID',
							value = tostring(sess.supportId or '--'),
							kind = 'log',
						}
						if sess.daysRemaining ~= nil then
							rows[#rows + 1] = {
								label = 'License',
								value = tostring(sess.daysRemaining) .. 'd left',
								kind = 'log',
							}
						end
					end
				end

			elseif name == 'Config Profiles' then
				rows = {}
				rows[#rows + 1] = {
					label = 'Active Profile',
					value = Profiles.names[Profiles.active] or 'Auto-Save',
					kind = 'choice',
					run = function(dir)
						Profiles.active = ((Profiles.active - 1 + (dir or 1)) % #Profiles.names) + 1
					end,
				}
				for i, pName in ipairs(Profiles.names) do
					rows[#rows + 1] = {
						label = 'Load: ' .. pName,
						value = (i == Profiles.active) and 'Active' or nil,
						kind = 'action',
						run = function() Profiles:load(i) end,
					}
					rows[#rows + 1] = {
						label = 'Save: ' .. pName,
						value = nil,
						kind = 'action',
						run = function() Profiles:save(i) end,
					}
				end

			-- #19 Tuck technical/debug pages under Scripting -> Advanced
			elseif name == 'Scripting' then
				local filtered = {}
				local moved = false
				for _, r in ipairs(rows) do
					if r.label == 'Native Diagnostics' or r.label == 'Server Info'
						or r.label == 'Resources' or r.label == 'Event Logger' then
						moved = true
					else
						filtered[#filtered + 1] = r
					end
				end
				if moved then
					filtered[#filtered + 1] = {
						label = 'Advanced',
						value = nil,
						kind = 'link',
						run = function() self:enter('Advanced') end,
					}
				end
				rows = filtered

			elseif name == 'Advanced' then
				rows = {}
				for _, p in ipairs({'Native Diagnostics', 'Server Info', 'Resources', 'Event Logger'}) do
					rows[#rows + 1] = {
						label = p,
						value = nil,
						kind = 'link',
						run = function() self:enter(p) end,
					}
				end
			end
			return rows
		end
			end
			_mod(V4.ctx)
		end
	end

	local function frame(delta)
		dt=clamp(tonumber(delta) or (type(GetFrameTime)=='function' and GetFrameTime()) or 1/60,.001,.08)
		U.clock=(U.clock or 0)+dt*1000
		now=U.clock
		sw,sh=H.getResolution()
		if type(K0_GLASS_VIEWPORT)=='table' then
			sw=K0_GLASS_VIEWPORT.width or sw
			sh=K0_GLASS_VIEWPORT.height or sh
		end
		U.hostOpen=H.isGuiOpen()
		U.nuiFocused=false
		Input:poll()
		U.renderHidden=U.hostOpen
		U.inputSuppressed=U.renderHidden or (U.windowFocused==false)
		if Panel.welcome or Panel.picker then
			Alias:tick()
			StaffSwarm:tick()
			U.mouseCursorActive = (U.open and not U.inputSuppressed)
			Input:setOverlay(U.mouseCursorActive)
			Input:cursor()
			S.BeginFrame()
			if Panel.welcome then Panel:dashboard() else Panel:pickKey() end
			drawCursor()
			S.SubmitFrame()
			return
		end
		if Panel.skipUntilUp and not Input:held(166) then Panel.skipUntilUp=nil end
		local menuWasOpen=U.open
		if Input:pressed(166) and not Panel.capture and not Panel.editing and not U.inputSuppressed and not Panel.skipUntilUp then
			U.open=not U.open
			U.popup=nil
			U.binding=nil
		end
		local wantCursor = (U.v4 and U.v4.FocusGuard and U.v4.FocusGuard:computeCursorActive()) or false
		U.mouseCursorActive = wantCursor
		Input:setOverlay(wantCursor)
		local openProgress=clamp(tween('open',U.open and not U.renderHidden and 1 or 0,16),0,1)
		local wasBinding=Panel.capture~=nil or Panel.editing~=nil
		Input:cursor()
		click=wantCursor and Input:pressed(237)
		held=wantCursor and Input:held(237)
		Panel:layout(openProgress)
		if U.open and not U.inputSuppressed then
			if not wantCursor and U.v4 and U.v4.FocusGuard then U.v4.FocusGuard:disableNavControls() end
			if menuWasOpen and not Panel.skipUntilUp then Panel:input() end
			if not U.running then return end
			if not U.open then U.mouseCursorActive=false; Input:setOverlay(false) end
		else
			Panel:release()
		end
		if not wasBinding and not Panel.capture and not Panel.editing and not U.inputSuppressed then
			for key,binding in pairs(U.binds) do
				if controlKeys[binding[1]]~=controlKeys[166] and Input:pressed(binding[1]) then
					local tabIndex,id=key:match('^(%d+):(.+)$')
					local values=U.values[tonumber(tabIndex)]
					if values and type(values[id])=='boolean' then
						values[id]=not values[id]
						emit(id,values[id],tonumber(tabIndex))
					end
				end
			end
		end
		Services:runQueue()
		if not U.running then return end
		Services:updateModels()
		Panel:checkFriends()
		if Bypass and Bypass.update then Bypass:update(menuWasOpen or U.open or U.inputSuppressed) end
		Features:update()
		Native:update()
		if U.v4 and U.v4.update then pcall(U.v4.update, menuWasOpen or U.open or U.inputSuppressed or Panel.capture~=nil or Panel.editing~=nil) end
		Follow:update()
		Outfit:update()
		FreezeTime:update(menuWasOpen or U.open or U.inputSuppressed or Panel.capture~=nil or Panel.editing~=nil)
		NoCollision:update(menuWasOpen or U.open or U.inputSuppressed or Panel.capture~=nil or Panel.editing~=nil)
		pcall(GlitchAim.update,GlitchAim,menuWasOpen or U.open or U.inputSuppressed or Panel.capture~=nil or Panel.editing~=nil)
		InstantSpeed:update(menuWasOpen or U.open or U.inputSuppressed)
		ESP:update()
		S.BeginFrame()
		VelvetAnim:sampleFps()
		if not U.renderHidden then drawWorldOverlay();ESP:draw();pcall(GlitchAim.draw,GlitchAim);drawFeatureStrip();Outfit:draw();VelvetHUD:drawWatermark();VelvetFX:drawAmbientBackdrop() end
		if Warp.enabled or Warp.pending then
			local ok,err=pcall(Warp.update,Warp,menuWasOpen or U.open or U.inputSuppressed)
			if not ok then
				Warp:clear()
				Warp.enabled=false;Warp.pending=nil
				notify('Click Warp: '..tostring(err):sub(1,64))
			end
		end
		Alias:tick()
		StaffSwarm:tick()
		if not U.renderHidden then
			if U.opacity>.005 and U.running then Panel:paint() end
			Panel:toast()
			Panel.drawCount=B.drawCalls
		end
		if U.v4 and U.v4.drawOverlays then U.v4.drawOverlays() end
		VelvetFX:updateAndDrawCursorTrail()
		drawCursor()
		S.SubmitFrame()

	end
	local function cleanup()
		if U.cleaned then return end
		U.cleaned=true
		if U.v4 and U.v4.cleanup then pcall(U.v4.cleanup) end
		Alias:stop()
		StaffSwarm:stop()
		Follow:stop()
		Outfit:cleanup()
		if Bypass and Bypass.cleanup then Bypass:cleanup() end
		FreezeTime:stop()
		NoCollision:stop()
		GlitchAim:clear()
		Features:cleanup()
		Native:cleanup()
		ESP:clear()
		if U.resourceStopHandler and type(RemoveEventHandler)=='function' then
			pcall(RemoveEventHandler,U.resourceStopHandler)
			U.resourceStopHandler=nil
		end
		if K0Ham==U then Input:release() end
		for _,item in ipairs(Services.pendingModels) do
			if type(SetModelAsNoLongerNeeded)=='function' then pcall(SetModelAsNoLongerNeeded,item.hash) end
		end
		Services.pendingModels={}
		if S.ResetFrame then pcall(S.ResetFrame)
		else pcall(function() S.BeginFrame();S.SubmitFrame() end) end
	end
	local function safeRender(delta)
		if not U.running then return false end
		local ok,err=xpcall(function() frame(delta) end,debug.traceback)
		if not ok then
			U.lastError=tostring(err)
			U.running=false
			cleanup()
			print('[K0 HAM] '..tostring(err))
			return false
		end
		return true
	end
	U.render=safeRender
	U.cleanup=cleanup
	function U.stop()
		if not U.running then return end
		U.running=false
		U.open=false
		cleanup()
	end
	return U
end

local ham = _SUSANO_ADAPTER
local previousMenu = rawget(_G, "K0Ham")
if previousMenu and previousMenu.stop then previousMenu.stop() end

-- =========================================================================
-- CHRYSTAL v4.0 — KEYAUTH 1.3 GATE FOR SUSANO (via Susano.HttpGet)
-- Uses headerless GET query strings (verified HTTP 200 on keyauth.win/api/1.3/)
-- and sandboxed .ssn license persistence with zero FiveM KVP calls.
-- =========================================================================
local ham = _SUSANO_ADAPTER
local previousMenu = rawget(_G, "K0Ham")
if previousMenu and previousMenu.stop then previousMenu.stop() end

local KA = {
	name = "Asdasdas24241's Application",
	ownerId = "xPTSUvSc7T",
	version = "1.0",
	secret = "559f32f8c92f69a1a04fc8a626435c40e202e91ffdabacb6d0d27d6ffa420df0",
	endpoint = "https://keyauth.win/api/1.3/",
	sessionId = nil,
	activeKey = nil,
	activeHwid = nil,
	autoChecked = false,
}

local floor = math.floor

-- Pure Lua 5.1-5.5 integer-safe bitwise op (no bit32, no float drift)
function KA.bitOp(a, b, mode)
	local out, place = 0, 1
	a = floor(a) % 4294967296
	b = floor(b) % 4294967296
	while a > 0 or b > 0 do
		local la, lb = a % 2, b % 2
		if (mode == 1 and la ~= lb) or (mode == 0 and la == 1 and lb == 1) then
			out = out + place
		end
		a = floor(a / 2)
		b = floor(b / 2)
		place = place * 2
	end
	return out
end

function KA.sha256Hex(value)
	local wordSize = 4294967296
	local function bxor(a, b, c)
		local r = KA.bitOp(a, b, 1)
		return c and KA.bitOp(r, c, 1) or r
	end
	local function band(a, b) return KA.bitOp(a, b, 0) end
	local function ror(word, bits)
		local div = floor(2 ^ bits)
		word = floor(word) % wordSize
		return floor(word / div) + (word % div) * floor(wordSize / div)
	end
	local state = {
		0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
		0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
	}
	local k = {
		0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
		0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
		0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
		0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
		0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
		0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
		0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
		0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
	}
	value = tostring(value or "")
	local bitLen = #value * 8
	local tail = {}
	for i = 8, 1, -1 do
		tail[i] = string.char(bitLen % 256)
		bitLen = floor(bitLen / 256)
	end
	value = value .. "\128" .. string.rep("\0", (55 - #value) % 64) .. table.concat(tail)
	for start = 1, #value, 64 do
		local w = {}
		for i = 1, 16 do
			local off = start + (i - 1) * 4
			local b1, b2, b3, b4 = value:byte(off, off + 3)
			w[i] = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
		end
		for i = 17, 64 do
			local x, y = w[i - 15], w[i - 2]
			local s0 = bxor(ror(x, 7), ror(x, 18), floor(x / 8))
			local s1 = bxor(ror(y, 17), ror(y, 19), floor(y / 1024))
			w[i] = (w[i - 16] + s0 + w[i - 7] + s1) % wordSize
		end
		local a, b, c, d, e, f, g, h = state[1], state[2], state[3], state[4], state[5], state[6], state[7], state[8]
		for i = 1, 64 do
			local S1 = bxor(ror(e, 6), ror(e, 11), ror(e, 25))
			local ch = bxor(band(e, f), band(wordSize - 1 - e, g))
			local t1 = (h + S1 + ch + k[i] + w[i]) % wordSize
			local S0 = bxor(ror(a, 2), ror(a, 13), ror(a, 22))
			local maj = bxor(band(a, b), band(a, c), band(b, c))
			a, b, c, d, e, f, g, h = (t1 + S0 + maj) % wordSize, a, b, c, (d + t1) % wordSize, e, f, g
		end
		state[1] = (state[1] + a) % wordSize
		state[2] = (state[2] + b) % wordSize
		state[3] = (state[3] + c) % wordSize
		state[4] = (state[4] + d) % wordSize
		state[5] = (state[5] + e) % wordSize
		state[6] = (state[6] + f) % wordSize
		state[7] = (state[7] + g) % wordSize
		state[8] = (state[8] + h) % wordSize
	end
	local out = {}
	for i = 1, 8 do out[i] = string.format("%08x", floor(state[i])) end
	return table.concat(out)
end

local function licenseAccountId()
	if type(ham.getDiscordId) == "function" then
		local ok, id = pcall(ham.getDiscordId)
		if ok and id ~= nil then
			local s = tostring(id)
			if #s >= 1 and #s <= 64 and s:match("^[%w_%-]+$") then
				return KA.sha256Hex("chrystal-ka-susano-v1:" .. KA.ownerId .. ":" .. s)
			end
		end
	end
	if type(ham.getName) == "function" then
		local ok, name = pcall(ham.getName)
		if ok and type(name) == "string" and #name <= 128 and name:find("%S") and not name:find("%c") then
			return KA.sha256Hex("chrystal-ka-user-v1:" .. KA.ownerId .. ":" .. name)
		end
	end
	return nil
end

local function saveStoredLicense(hwid, key)
	if not hwid or not key or key == "" then return end
	if type(ham.writeFile) == "function" then
		pcall(ham.writeFile, "chrystal_lic.ssn", hwid:sub(1, 16) .. ":" .. key)
	end
end

local function clearStoredLicense()
	if type(ham.writeFile) == "function" then
		pcall(ham.writeFile, "chrystal_lic.ssn", "")
	end
end

local function loadStoredLicense(hwid)
	if not hwid or type(ham.readFile) ~= "function" then return nil end
	local okF, fData = pcall(ham.readFile, "chrystal_lic.ssn")
	if not okF or type(fData) ~= "string" or fData == "" then return nil end
	local tag, key = fData:match("^([0-9a-f]+):(.+)$")
	if tag == hwid:sub(1, 16) and key and #key >= 4 and #key <= 256 and not key:find("[^!-~]") then
		return key
	end
	return nil
end

local function encodeForm(fields)
	local parts = {}
	for key, value in pairs(fields) do
		parts[#parts + 1] = tostring(key) .. "=" .. tostring(value):gsub("([^A-Za-z0-9._~-])", function(ch)
			return string.format("%%%02X", ch:byte())
		end)
	end
	return table.concat(parts, "&")
end

local function decodeJson(data)
	assert(type(data) == "string" and #data <= 65536)
	local cursor = 1
	local null = {}
	local escapes = {['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t'}
	local function whitespace()
		local _, last = data:find("^[ \t\r\n]*", cursor)
		cursor = last + 1
	end
	local function take(symbol)
		whitespace()
		if data:sub(cursor, cursor) ~= symbol then return false end
		cursor = cursor + 1
		return true
	end
	local function hexCode()
		local hex = data:sub(cursor, cursor + 3)
		assert(hex:match("^%x%x%x%x$"))
		cursor = cursor + 4
		return tonumber(hex, 16)
	end
	local function readString()
		local parts = {}
		while cursor <= #data do
			local ch = data:sub(cursor, cursor)
			cursor = cursor + 1
			if ch == '"' then return table.concat(parts) end
			if ch == '\\' then
				local escaped = data:sub(cursor, cursor)
				cursor = cursor + 1
				if escaped == 'u' then
					local number = hexCode()
					if number >= 0xD800 and number <= 0xDBFF then
						assert(data:sub(cursor, cursor + 1) == "\\u")
						cursor = cursor + 2
						local low = hexCode()
						assert(low >= 0xDC00 and low <= 0xDFFF)
						number = (number - 0xD800) * 1024 + low - 0xDC00 + 0x10000
					end
					assert(number < 0xD800 or number > 0xDFFF)
					ch = utf8.char(number)
				else
					ch = assert(escapes[escaped])
				end
			else
				assert(ch:byte() >= 32)
			end
			parts[#parts + 1] = ch
		end
		error("JSON string incompleto")
	end
	local function readValue(depth)
		assert(depth <= 32)
		if take('"') then return readString() end
		if take('{') then
			local object = {}
			if take('}') then return object end
			repeat
				assert(take('"'))
				local key = readString()
				assert(object[key] == nil and take(':'))
				object[key] = readValue(depth + 1)
			until not take(',')
			assert(take('}'))
			return object
		end
		if take('[') then
			local array = {}
			if take(']') then return array end
			repeat array[#array + 1] = readValue(depth + 1) until not take(',')
			assert(take(']'))
			return array
		end
		for word, value in pairs({['true'] = true, ['false'] = false, ['null'] = null}) do
			if data:sub(cursor, cursor + #word - 1) == word then
				cursor = cursor + #word
				return value
			end
		end
		local integer = data:match("^%-?0", cursor) or data:match("^%-?[1-9]%d*", cursor)
		assert(integer)
		cursor = cursor + #integer
		local fraction = data:match("^%.%d+", cursor) or ""
		cursor = cursor + #fraction
		local exponent = data:match("^[eE][+-]?%d+", cursor) or ""
		cursor = cursor + #exponent
		return assert(tonumber(integer .. fraction .. exponent))
	end
	whitespace()
	assert(data:sub(cursor, cursor) == '{')
	local object = readValue(1)
	whitespace()
	assert(cursor > #data)
	return object
end

local startThread = (type(Citizen) == "table" and Citizen.CreateThread) or rawget(_G, "CreateThread")
local waitFrame = (type(Citizen) == "table" and Citizen.Wait) or rawget(_G, "Wait")
local autostart = K0_HAM_AUTOSTART ~= false and type(startThread) == "function" and type(waitFrame) == "function"
local gate = {running = true, startMode = autostart and "resource loop" or "external render callback required"}
local PWFAuth = KA
local menu, stopMenu, stopHandler
local visible, ownsInput = false, false
local lastKeys = {}
local input, request, retryAt, time = "", nil, 0, 0
local status, statusError = "Enter your license key.", false
local inputKeys = {0x72, 0x1B, 0x0D, 0x08, 0x11, 0x10, 0xBD, 0x6D}
for key = 0x30, 0x39 do inputKeys[#inputKeys + 1] = key end
for key = 0x60, 0x69 do inputKeys[#inputKeys + 1] = key end
for key = 0x41, 0x5A do inputKeys[#inputKeys + 1] = key end

local function setInput(active)
	if ownsInput == active then return end
	ownsInput = active
	ham.toggleInputBlock(active)
	if active and type(ham.toggleMouse) == "function" then ham.toggleMouse(false) end
end

local function closePrompt()
	visible = false
	input, request = "", nil
	status, statusError = "Enter your license key.", false
	ownsInput = false
	if type(ham.toggleInputBlock) == "function" then pcall(ham.toggleInputBlock, false) end
	if type(ham.resetFrame) == "function" then pcall(ham.resetFrame) end
end

function gate.stop()
	if not gate.running then return end
	gate.running = false
	if stopMenu then stopMenu() end
	closePrompt()
	KA.sessionId = nil
	if stopHandler and type(RemoveEventHandler) == "function" then
		pcall(RemoveEventHandler, stopHandler)
	end
end

local function reportError(message)
	request = nil
	status, statusError = message, true
	retryAt = time + 1.5
end

local function startStage(stage, key, hwid, isAuto)
	local fields = {type = stage, name = KA.name, ownerid = KA.ownerId}
	if stage == "init" then
		fields.ver = KA.version
	else
		fields.sessionid = KA.sessionId
		fields.key = key
		fields.hwid = hwid
	end
	local url = KA.endpoint .. "?" .. encodeForm(fields)
	local ok, id = pcall(ham.httpGetAsync, url)
	if not ok or type(id) ~= "number" or id < 0 then
		KA.sessionId = nil
		if isAuto then visible = true end
		reportError("Could not connect to KeyAuth.")
		return
	end
	request = {id = id, stage = stage, key = key, hwid = hwid, isAuto = isAuto, deadline = time + 20}
	status, statusError = "Validating license...", false
end

local function beginLogin(key, hwid, isAuto)
	startStage(KA.sessionId and "license" or "init", key, hwid, isAuto)
end

local function submit()
	if request or time < retryAt then return end
	if type(ham.httpGetAsync) ~= "function" or type(ham.getAsyncResult) ~= "function" then
		reportError("Async HTTP API unavailable in this environment.")
		return
	end
	if input == "" then
		status, statusError = "Enter a license key first.", true
		return
	end
	local hwid = licenseAccountId()
	if not hwid then
		reportError("Could not resolve account HWID binding.")
		return
	end
	local key = input
	input = ""
	beginLogin(key, hwid, false)
end

local function startAuthenticatedMenu(payload, key, hwid)
	closePrompt()
	saveStoredLicense(hwid, key)
	local info = type(payload.info) == "table" and payload.info or {}
	local subs = type(info.subscriptions) == "table" and info.subscriptions or {}
	local sub1 = type(subs[1]) == "table" and subs[1] or {}
	local timeLeft = tonumber(sub1.timeleft)
	local daysLeft = timeLeft and math.max(0, floor(timeLeft / 86400)) or nil
	KA.activeKey = key
	KA.activeHwid = hwid
	_G.K0_PWF_SESSION = {
		appName = KA.name,
		supportId = tostring(info.username or KA.ownerId),
		daysRemaining = daysLeft,
		expiresAt = sub1.expiry,
		keyType = tostring(sub1.subscription or "license"),
		status = "active",
	}
	local started, instance = pcall(startMenu)
	if not started then
		print("[CRYSTAL] Failed to start menu: " .. tostring(instance))
		visible = true
		reportError("License verified, menu failed to start.")
		return
	end
	menu = instance
	stopMenu = menu.stop
	menu.stop = gate.stop
	menu.startMode = gate.startMode
	menu.open = true
	K0Ham = menu
end

local function pollHeartbeat()
	-- KeyAuth 1.3 GET session stays valid client-side after license activation
end

local function pollRequest()
	if not request then return end
	if time >= request.deadline then
		KA.sessionId = nil
		if request.isAuto then visible = true end
		reportError("KeyAuth timed out. Please try again.")
		return
	end
	local ok, result = pcall(ham.getAsyncResult, request.id)
	if not ok or type(result) ~= "table" then
		KA.sessionId = nil
		if request.isAuto then visible = true end
		reportError("Could not read KeyAuth response.")
		return
	end
	if result.ready ~= true then return end
	local req = request
	request = nil
	if result.status == 429 then
		if req.isAuto then visible = true end
		reportError("Too many attempts. Wait a few seconds.")
		retryAt = time + 10
		return
	end
	if result.status ~= 200 or result.success ~= true or type(result.data) ~= "string" or result.data == "" then
		KA.sessionId = nil
		if req.isAuto then visible = true end
		reportError("Connection error with KeyAuth.")
		return
	end
	if result.data == "KeyAuth_Invalid" then
		KA.sessionId = nil
		if req.isAuto then visible = true end
		reportError("KeyAuth application not found.")
		return
	end
	local okP, payload = pcall(decodeJson, result.data)
	if not okP or type(payload) ~= "table" then
		KA.sessionId = nil
		if req.isAuto then visible = true end
		reportError("Invalid response from KeyAuth.")
		return
	end
	if payload.success ~= true then
		KA.sessionId = nil
		if req.isAuto then
			clearStoredLicense()
			visible = true
		end
		reportError(tostring(payload.message or "License rejected."))
		return
	end
	if req.stage == "init" then
		if type(payload.sessionid) ~= "string" or payload.sessionid == "" then
			if req.isAuto then visible = true end
			reportError("KeyAuth did not return a session.")
			return
		end
		KA.sessionId = payload.sessionid
		startStage("license", req.key, req.hwid, req.isAuto)
		return
	end
	startAuthenticatedMenu(payload, req.key, req.hwid)
end

local function createLicensePrompt(ham)
	local prompt = {
		width = 1000,
		height = 660,
		progress = 0,
		hover = {},
		fonts = {},
		buttons = {
			paste = {731, 322, 54, 41},
			submit = {206, 407, 588, 53},
			pasteHint = {216, 506, 146, 38},
			submitHint = {440, 506, 158, 38},
			close = {672, 506, 142, 38},
		},
	}

	local frame = {
		30, 9, 970, 9, 990, 29, 990, 159, 984, 166, 984, 485,
		990, 492, 990, 631, 970, 651, 30, 651, 10, 631, 10, 492,
		16, 485, 16, 166, 10, 159, 10, 29, 30, 9,
	}
	local innerTop = {52, 84, 80, 56, 276, 56, 288, 66, 362, 66,
		374, 56, 626, 56, 638, 66, 712, 66, 724, 56, 920, 56, 948, 84}
	local innerBottom = {52, 566, 80, 594, 276, 594, 288, 584, 362, 584,
		374, 594, 626, 594, 638, 584, 712, 584, 724, 594, 920, 594, 948, 566}
	local logoFrame = {443, 118, 557, 118, 565, 126, 565, 196, 557, 204, 443, 204, 435, 196, 435, 126, 443, 118}
	local white, muted = {247, 250, 255}, {189, 171, 216}

	-- Rasterize the chamfers in logical pixels once. The result uses only rects and lines in Ham.
	local spans = {}
	for row = 9, 650 do
		local center = row + 0.5
		local left, right = math.huge, -math.huge
		for i = 1, #frame - 2, 2 do
			local x1, y1, x2, y2 = frame[i], frame[i + 1], frame[i + 2], frame[i + 3]
			if center >= math.min(y1, y2) and center < math.max(y1, y2) then
				local x = x1 + (x2 - x1) * (center - y1) / (y2 - y1)
				left, right = math.min(left, x), math.max(right, x)
			end
		end
		local previous = spans[#spans]
		if previous and previous.x == left and previous.w == right - left then
			previous.h = previous.h + 1
		else
			spans[#spans + 1] = {x = left, y = row, w = right - left, h = 1}
		end
	end

	-- The LÖVE mock caches this effect to a canvas. In Ham, cache the sampled
	-- geometry and use a few glow strokes instead of thousands of overdraws.
	local horizon = {}
	local segments = 80
	for i = 0, segments do
		local u = i / segments
		local a = math.pi * (1.22 + u * 0.56)
		horizon[i + 1] = {
			x = 500 + 570 * math.cos(a),
			y = 820 + 665 * math.sin(a),
			strength = math.exp(-((u - 0.192) / 0.125) ^ 2) + math.exp(-((u - 0.8) / 0.125) ^ 2),
		}
	end
	local atmosphere = {
		{width = 28, offset = 7, opacity = 12},
		{width = 15, offset = 4, opacity = 18},
		{width = 7, offset = 2, opacity = 29},
		{width = 3, offset = 1, opacity = 54},
		{width = 1.4, offset = 0, opacity = 230},
	}

	function prompt:layout(elapsed, shown)
		if not shown and self.progress == 0 then return false end
		self.progress = math.max(0, math.min(1, self.progress + elapsed * (shown and 4.7 or -6.5)))
		if self.progress == 0 then return false end
		self.screenW, self.screenH = ham.getResolution()
		self.base = math.min(0.68, (self.screenW - 40) / self.width, (self.screenH - 40) / self.height)
		if self.base <= 0 then return false end
		self.alpha = 1 - (1 - self.progress) ^ 3
		self.scale = self.base * (0.976 + 0.024 * self.alpha)
		self.x = (self.screenW - self.width * self.scale) / 2
		self.y = (self.screenH - self.height * self.scale) / 2 + 19 * (1 - self.alpha)
		return true
	end

	function prompt:readPointer(elapsed)
		local x, y, clicked
		if type(ham.getMousePos) == "function" and type(ham.isMouseClicked) == "function" then
			x, y = ham.getMousePos()
			if type(x) == "number" and type(y) == "number" and x >= 0 and y >= 0
				and x < self.screenW and y < self.screenH then
				clicked = ham.isMouseClicked(0)
			else
				x, y = nil, nil
			end
		end
		self.pointerX, self.pointerY = x, y
		local selected, px, py
		if x then px, py = (x - self.x) / self.scale, (y - self.y) / self.scale end
		for name, button in pairs(self.buttons) do
			local bx, by, w, h = table.unpack(button)
			local over = px and px >= bx and px <= bx + w and py >= by and py <= by + h
			local current = self.hover[name] or 0
			self.hover[name] = current + ((over and 1 or 0) - current) * (1 - math.exp(-17 * elapsed))
			if over and clicked then selected = name end
		end
		if selected == "pasteHint" then return "paste" end
		if selected == "submitHint" then return "submit" end
		return selected
	end

	function prompt:getFont(style, size)
		local fontSize = math.max(8, math.floor(size * self.base + 0.5))
		local key = style .. ":" .. fontSize
		if self.fonts[key] ~= nil then return self.fonts[key] or nil end
		local font
		if type(ham.addWindowsFont) == "function" and type(ham.setFont) == "function" and type(ham.resetFont) == "function" then
			local path = style == "bold" and "segoeuib.ttf" or (style == "mono" and "consola.ttf" or "segoeui.ttf")
			local ok, result = pcall(ham.addWindowsFont, path, fontSize)
			if ok then font = result end
		end
		self.fonts[key] = font or false
		return font
	end

	function prompt:draw(active, state)
		local x, y, scale = self.x, self.y, self.scale
		local time = state.time
		local pulse = 0.92 + 0.08 * math.sin(time * 1.5)
		local function tint(color)
			return {math.floor(color[1] + 0.5), math.floor(color[2] + 0.5), math.floor(color[3] + 0.5),
				math.floor((color[4] or 255) * self.alpha + 0.5)}
		end
		local function point(px, py) return {x + px * scale, y + py * scale} end
		local function stroke(weight) return math.max(1, math.floor((weight or 1) * scale + 0.5)) end
		local function rect(rx, ry, w, h, color, radius)
			ham.drawRectFilled({x + rx * scale, y + ry * scale, w * scale, h * scale}, tint(color), (radius or 0) * scale, 0)
		end
		local function border(rx, ry, w, h, color, radius)
			ham.drawRect(point(rx, ry), point(rx + w, ry + h), tint(color), (radius or 0) * scale, 0, stroke(1.4))
		end
		local function line(x1, y1, x2, y2, color, weight)
			ham.drawLine(point(x1, y1), point(x2, y2), tint(color), stroke(weight))
		end
		local function path(points, color, weight)
			for i = 1, #points - 2, 2 do
				line(points[i], points[i + 1], points[i + 2], points[i + 3], color, weight)
			end
		end
		local function circle(cx, cy, radius, color, weight)
			ham.drawCircle({x + cx * scale, y + cy * scale, radius * scale}, tint(color), 24, stroke(weight), false)
		end
		local function label(value, lx, ly, size, color, style, centered)
			local font = self:getFont(style or "body", size)
			if font then ham.setFont(font) end
			local ok, err = pcall(ham.drawText, value, point(lx, ly), tint(color), size * scale, centered or false, false, {0, 0, 0, 0})
			if font then ham.resetFont() end
			if not ok then error(err, 0) end
		end
		local function glow(yy, color)
			for width = 18, 4, -2 do
				line(410, yy, 590, yy, {color[1], color[2], color[3], 8 * pulse}, width)
			end
			line(410, yy, 590, yy, {color[1], color[2], color[3], 216 * pulse}, 1.3)
		end

		ham.drawRectFilled({0, 0, self.screenW, self.screenH}, tint({2, 4, 9, 181}), 0, 0)
		local frameFill = tint({7, 3, 13})
		for _, span in ipairs(spans) do
			local top = math.floor(y + span.y * scale + 0.5)
			local bottom = math.floor(y + (span.y + span.h) * scale + 0.5)
			if bottom > top then
				ham.drawRectFilled({x + span.x * scale, top, span.w * scale, bottom - top}, frameFill, 0, 0)
			end
		end
		path(frame, {116, 41, 183, 230}, 3)
		path(innerTop, {172, 115, 218, 191})
		path(innerBottom, {172, 115, 218, 191})
		line(52, 84, 52, 566, {172, 115, 218, 141})
		line(948, 84, 948, 566, {172, 115, 218, 141})
		glow(56, {191, 95, 255})
		glow(594, {191, 95, 255})

		-- Unified Crystal PNG logo (async load + geometric C fallback)
		local drewCrystalLogo = false
		if not self._crystalLogoFailed and type(ham.drawTexture)=='function' then
			if not self._crystalLogoTex then
				local sharedLogo = rawget(_G, '__K0_CRYSTAL_LOGO_TEX')
				if sharedLogo then self._crystalLogoTex = sharedLogo end
			end
			if not self._crystalLogoTex then
				if self._crystalLogoReq~=nil then
					if type(ham.getAsyncTextureResult)=='function' then
						local ok,res=pcall(ham.getAsyncTextureResult,self._crystalLogoReq)
						if not ok or type(res)~='table' then self._crystalLogoReq=nil;self._crystalLogoFailed=true
						elseif res.ready then
							self._crystalLogoReq=nil
							if res.success and res.texture then self._crystalLogoTex=res.texture; _G.__K0_CRYSTAL_LOGO_TEX=res.texture else self._crystalLogoFailed=true end
						end
					else self._crystalLogoFailed=true end
				elseif type(ham.addCustomTextureAsync)=='function' and type(ham.getAsyncTextureResult)=='function' then
					local ok,reqId=pcall(ham.addCustomTextureAsync,'crystal_logo_v4.png','https://cdn.discordapp.com/attachments/1560658348842422272/1583904895130411018/EE9BB793-42B2-44EC-A619-E0208BEF1F85-Photoroom.png?ex=6b2815e2&is=6b26c462&hm=e8f76dcf20a2ba9d9f69101e27ff0b09d7819430e7f9e289929b619d51343825&')
					if ok and type(reqId)=='number' and reqId>=0 then self._crystalLogoReq=reqId else self._crystalLogoFailed=true end
				elseif type(ham.addCustomTexture)=='function' then
					local ok,tex=pcall(ham.addCustomTexture,'crystal_logo_v4.png','https://cdn.discordapp.com/attachments/1560658348842422272/1583904895130411018/EE9BB793-42B2-44EC-A619-E0208BEF1F85-Photoroom.png?ex=6b2815e2&is=6b26c462&hm=e8f76dcf20a2ba9d9f69101e27ff0b09d7819430e7f9e289929b619d51343825&')
					if ok and tex then self._crystalLogoTex=tex; _G.__K0_CRYSTAL_LOGO_TEX=tex else self._crystalLogoFailed=true end
				else self._crystalLogoFailed=true end
			end
			if self._crystalLogoTex then
				local aByte=math.min(255,math.max(0,math.floor(self.alpha*255+0.5)))
				local okDraw=pcall(ham.drawTexture,self._crystalLogoTex,{x+444*scale,y+92*scale},{x+556*scale,y+204*scale},{255,255,255,aByte},8*scale)
				if okDraw then drewCrystalLogo=true else self._crystalLogoTex=nil;self._crystalLogoFailed=true end
			end
		end
		if not drewCrystalLogo then
			path({523,131,501,115,473,132,473,164,501,182,523,167},{198,117,255},10)
			path({523,127,501,111,473,128,473,160,501,178,523,163},white,2)
		end

		local phase = time * 1.1
		for _, layer in ipairs(atmosphere) do
			for i = 1, segments do
				local a, b = horizon[i], horizon[i + 1]
				local alpha = layer.opacity * (a.strength + b.strength) / 2
					* (0.91 + 0.09 * math.cos(phase - math.abs(i / segments - 0.5) * 28))
				alpha=alpha*math.min(1,math.max(0,(math.abs(a.x-500)-78)/120))
				if alpha >= 1.5 then
					line(a.x, a.y - layer.offset, b.x, b.y - layer.offset,
						{layer.width > 2 and 141 or 200, 46, 255, alpha}, layer.width)
				end
			end
		end
		label("A c c e s s   P a n e l", 500, 221, 30, white, "body", true)
		label("Enter your license key to continue", 500, 267, 16, muted, "body", true)
		local inputBorder = state.error and {208, 83, 117} or {177, 80, 255}
		rect(206, 315, 588, 55, {17, 11, 25}, 9)
		border(206, 315, 588, 55, inputBorder, 9)
		circle(248, 337, 6, white, 2)
		path({244, 342, 234, 352, 234, 356, 239, 356, 249, 345}, white, 2)
		local keyLength = #state.input
		local mask = string.rep("*", math.min(keyLength, 38)) .. (keyLength > 38 and "+" or "")
		label(keyLength > 0 and mask or (state.pending and "License submitted" or "License Key"),
			280, 332, 17, {211, 190, 239}, keyLength > 0 and "mono" or "body")

		if active and not state.pending and keyLength > 0 then
			local advance = #mask * 9.35
			local font = self:getFont("mono", 17)
			if font and type(ham.getTextWidth) == "function" then
				ham.setFont(font)
				local ok, w = pcall(ham.getTextWidth, mask)
				ham.resetFont()
				if ok and type(w) == "number" then
					advance = w * 17 / math.max(8, math.floor(17 * self.base + 0.5))
				end
			end
			rect(math.min(719, 283 + advance), 333, 1.4, 18, {215,139,255,124 + 114 * math.sin(6*time)})
		end
		local pasteHover = math.max(self.hover.paste or 0, self.hover.pasteHint or 0)
		rect(731, 322, 54, 41, {43 + 22 * pasteHover, 25 + 9 * pasteHover, 62 + 33 * pasteHover}, 8)
		local pasteColor = state.pending and muted or white
		border(755, 329, 14, 16, pasteColor, 2)
		rect(750, 334, 14, 16, {43, 25, 62}, 2)
		border(750, 334, 14, 16, pasteColor, 2)

		local ready = not state.pending and state.retry == 0
		local buttonHover = math.max(self.hover.submit or 0, self.hover.submitHint or 0)
		rect(206, 407, 588, 53, ready and {117 + 29*buttonHover, 27 + 14 * buttonHover, 204} or {64, 34, 96}, 9)
		if type(ham.drawRectGradient) == "function" then
			ham.drawRectGradient({x + 216 * scale, y + 408 * scale, 568 * scale, 24 * scale},
				tint({214, 106, 255, ready and 90 or 32}), tint({214, 106, 255, 0}), true)
		end
		border(206, 407, 588, 53, ready and {196, 110, 255} or {109, 70, 165}, 9)
		if ready then
			glow(407, {216, 129, 255})
			glow(460, {216, 129, 255})
		end
		local buttonLabel = "Validate License"
		if state.pending then
			buttonLabel = "Validating license..."
			for i = 0, 14 do
				local a, b = time * 7 + i * 0.28, time * 7 + (i + 1) * 0.28
				line(755 + 8 * math.cos(a), 433 + 8 * math.sin(a),
					755 + 8 * math.cos(b), 433 + 8 * math.sin(b), {216, 173, 255, 75 + i * 12}, 2)
			end
		elseif state.retry > 0 then
			buttonLabel = ("Retry in %d s"):format(state.retry)
		end
		label(buttonLabel, ready and 483 or 500, 418, 21, white, "body", true)
		if ready then
			local ax = 579 + 5 * buttonHover
			line(ax, 432, ax+14, 432, white, 1.6)
			path({ax+10,428, ax+14,432, ax+10,436}, white, 1.6)
		end

		for _, shortcut in ipairs({{223, "Ctrl + V", "Paste"}, {447, "Enter", "Validate"}, {672, "Esc", "Close"}}) do
			local sx, key, action = table.unpack(shortcut)
			local focus = key == "Esc" and (self.hover.close or 0) or (key == "Enter" and buttonHover or pasteHover)
			rect(sx, 511, 81, 27, {18 + 24 * focus, 10 + 11 * focus, 25 + 27 * focus}, 6)
			border(sx, 511, 81, 27, {96 + 77*focus, 61 + 40*focus, 133 + 112*focus}, 6)
			label(key, sx + 41, 516, 13, white, "body", true)
			label(action, sx + 96, 516, 13, {225, 214, 240})
		end
		if state.message then
			label(state.message, 500, 550, 13, state.error and {247, 148, 173} or {208, 170, 255}, "body", true)
		end

		local px, py = self.pointerX, self.pointerY
		if active and px then
			drawPointer(ham,px,py,scale)
		end
	end

	return prompt
end
local prompt
local function preparePrompt()
	if prompt then return end
	prompt = createLicensePrompt(ham)
	if not (rawget(_G, "Susano") or rawget(_G, "susano")) and type(AddEventHandler) == "function" and type(GetCurrentResourceName) == "function" then
		local resource = GetCurrentResourceName()
		stopHandler = AddEventHandler("onClientResourceStop", function(name)
			if name == resource then gate.stop() end
		end)
	end
end

local function drawPrompt(active)
	prompt:draw(active, {
		time = time,
		input = input,
		pending = request ~= nil,
		retry = math.ceil(math.max(0, retryAt - time)),
		error = statusError,
		message = (statusError or request) and status or nil,
	})
end

local function pasteKey()
	if type(ham.getClipboard) ~= "function" then return end
	local ok, pasted = pcall(ham.getClipboard)
	if ok and type(pasted) == "string" and #pasted <= 512 then
		pasted = pasted:match("^%s*(.-)%s*$")
		if #pasted <= 256 and not pasted:find("[^!-~]") then
			input = pasted
			return
		end
	end
	status, statusError = "El portapapeles no contiene una clave válida.", true
end

local function updatePrompt(delta)
	local elapsed = math.max(0, tonumber(delta) or 1 / 60)
	time = time + elapsed
	if not PWFAuth._threadAnnounced then
		PWFAuth._threadAnnounced = true
		print("[K0] Hilo activo. Pulsa P, F3, HOME o INSERT.")
	end
	-- Defer auto-login (GetUUID / ReadFile) until prompt opens or 2.0s after execute
	if not PWFAuth.autoChecked and (visible or time >= 2.0) then
		PWFAuth.autoChecked = true
		local hwid = licenseAccountId()
		local savedKey = loadStoredLicense(hwid)
		if savedKey and type(ham.httpGetAsync) == 'function' and type(ham.getAsyncResult) == 'function' then
			beginLogin(savedKey, hwid, true)
		end
	end
	if request and not visible then
		pollRequest()
		return true
	end
	local _ctrlF3 = false
	if type(IsDisabledControlJustPressed) == 'function' then
		local _okC, _c = pcall(IsDisabledControlJustPressed, 0, 170)
		_ctrlF3 = _okC and (_c == true or _c == 1)
	end
	local _openP = (not visible) and (ham.getKeyState(0x50) % 65536 >= 32768)
	local f3 = ham.getKeyState(0x72) % 65536 >= 32768 or ham.getKeyState(0x24) % 65536 >= 32768 or ham.getKeyState(0x2D) % 65536 >= 32768 or _ctrlF3 or _openP
	if not visible and (not prompt or prompt.progress == 0) then
		local opening = f3 and not lastKeys[0x72]
		if not opening then lastKeys[0x72] = f3; return true end
	end
	local suppressed = ham.isGuiOpen()
	local down, pressed = {}, {}
	for _, key in ipairs(inputKeys) do
		if key == 0x72 then down[key] = f3
		else down[key] = ham.getKeyState(key) % 65536 >= 32768 end
		pressed[key] = down[key] and not lastKeys[key]
	end
	lastKeys = down
	if pressed[0x72] then
		if suppressed then
			print("[K0] Tecla detectada pero bloqueada por overlay del host.")
		elseif visible then
			closePrompt()
			if prompt then prompt.progress = 0 end
			PWFAuth._promptDrawn = false
			return true
		else
			preparePrompt(); visible = true
			print("[K0] Panel de acceso abierto.")
		end
	end
	if visible and not suppressed and pressed[0x1B] then closePrompt() end
	setInput(visible and not suppressed)
	if suppressed then
		if prompt then prompt.progress = 0 end
		return true
	end
	if visible and not prompt then preparePrompt() end
	if not prompt then return true end
	local hasLayout = prompt:layout(elapsed, visible)

	if visible then
		local clicked = hasLayout and prompt:readPointer(elapsed)
		if clicked == "close" then
			closePrompt()
			if prompt then prompt.progress = 0 end
			PWFAuth._promptDrawn = false
			if type(ham.resetFrame) == 'function' then ham.resetFrame() end
			if type(ham.toggleInputBlock) == 'function' then ham.toggleInputBlock(false) end
			return true
		end
		pollRequest()
		if menu then return menu.render(delta) end
		if not request then
			local previousInput = input
			if clicked == "paste" or (down[0x11] and pressed[0x56]) then
				pasteKey()
			elseif not down[0x11] then
				for _, key in ipairs(inputKeys) do
					if pressed[key] and #input < 256 then
						if key >= 0x30 and key <= 0x39 then input = input .. string.char(key)
						elseif key >= 0x60 and key <= 0x69 then input = input .. string.char(key - 0x30)
						elseif key >= 0x41 and key <= 0x5A then input = input .. string.char(key + (down[0x10] and 0 or 32))
						elseif key == 0xBD or key == 0x6D then input = input .. (down[0x10] and "_" or "-")
						end
					end
				end
				if pressed[0x08] then input = input:sub(1, -2) end
			end
			if input ~= previousInput then
				statusError = false
			end
			if pressed[0x0D] or clicked == "submit" then submit() end
		end
	end
	if hasLayout then
		PWFAuth._promptDrawn = true
		ham.beginFrame(); drawPrompt(visible); ham.submitFrame()
	elseif not visible and PWFAuth._promptDrawn then
		PWFAuth._promptDrawn = false
		if type(ham.resetFrame) == 'function' then ham.resetFrame() end
		if type(ham.toggleInputBlock) == 'function' then ham.toggleInputBlock(false) end
	end
	return true
end

function gate.render(delta)
	if not gate.running then return false end
	if menu then
		time = time + math.max(0, tonumber(delta) or 1 / 60)
		pollHeartbeat()
		if not gate.running then return false end
		local result = menu.render(delta)
		if not result then gate.stop() end
		return result
	end
	local ok, rendered = pcall(updatePrompt, delta)
	if ok then return rendered end
	gate.stop()
	print("[K0] License panel error: " .. tostring(rendered))
	return false
end

K0Ham = gate
if autostart then
	print("[K0] Crystal HD listo. F3 o HOME abre el acceso.")
	startThread(function()
		while gate.running do
			waitFrame(0)
			if gate.running then
				local active = menu or visible or request or (prompt and prompt.progress > 0)
				gate.render(active and type(GetFrameTime) == "function" and GetFrameTime() or nil)
			end
		end
	end)
else
	print("[K0] Llama K0Ham.render(dt) desde el callback de render. F3 o HOME abre el acceso.")
end
