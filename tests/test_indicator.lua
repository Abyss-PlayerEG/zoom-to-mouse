-- 冒烟测试：1) 完整加载 zoom-to-mouse.lua（stub obslua）
--           2) 真实走一遍指示器窗口的 FFI 生命周期
local ffi = require("ffi")
print(string.format("LuaJIT %s, 64bit=%s", jit.version, tostring(ffi.abi("64bit"))))

-- ========== 测试 1：脚本顶层加载 ==========
obslua = {
	obs_sceneitem_crop = function() return { left = 0, top = 0, right = 0, bottom = 0 } end,
	vec2 = function() return { x = 0, y = 0 } end,
	vec4 = function() return { x = 0, y = 0, z = 0, w = 0 } end,
	LOG_INFO = 1, LOG_WARNING = 2, OBS_INVALID_HOTKEY_ID = 0,
	script_log = function() end,
	OBS_SOURCE_VIDEO = 1,
	OBS_SOURCE_CUSTOM_DRAW = 8,
}
local chunk, err = loadfile("E:/zoom-to-mouse/zoom-to-mouse.lua")
assert(chunk, "loadfile 失败: " .. tostring(err))
local ok, e = pcall(chunk)
assert(ok, "脚本顶层执行失败: " .. tostring(e))
assert(type(script_description()) == "string", "script_description 异常")
print("[1] 脚本加载 OK（含全部 FFI cdef）")

-- ========== 测试 2：utf16 转换（与脚本内实现一致） ==========
local function utf16(s)
	local units = {}
	local i, n = 1, #s
	while i <= n do
		local c = s:byte(i)
		local cp, len
		if c < 0x80 then
			cp, len = c, 1
		elseif c < 0xC0 then
			cp, len = 0xFFFD, 1
		elseif c < 0xE0 then
			cp, len = bit.band(c, 0x1F), 2
		elseif c < 0xF0 then
			cp, len = bit.band(c, 0x0F), 3
		else
			cp, len = bit.band(c, 0x07), 4
		end
		if i + len - 1 > n then
			cp, len = 0xFFFD, 1
		else
			for k = 2, len do
				local cc = s:byte(i + k - 1)
				if cc == nil or cc < 0x80 or cc > 0xBF then
					cp, len = 0xFFFD, 1
					break
				end
				cp = bit.lshift(cp, 6) + bit.band(cc, 0x3F)
			end
		end
		i = i + len
		if cp >= 0x10000 then
			cp = cp - 0x10000
			units[#units + 1] = 0xD800 + bit.rshift(cp, 10)
			units[#units + 1] = 0xDC00 + bit.band(cp, 0x3FF)
		else
			units[#units + 1] = cp
		end
	end
	units[#units + 1] = 0
	return ffi.new("wchar_t[?]", #units, units)
end

local w = utf16("放大 ×2.5")
assert(w[0] == 0x653E and w[1] == 0x5927, "utf16: 放/大 编码错误")
assert(w[2] == 0x20 and w[3] == 0x00D7, "utf16: 空格/× 编码错误")
assert(w[6] == 0x0035 and w[7] == 0, "utf16: '5' 或终止符错误")
local w4 = utf16("𠀀")  -- 4 字节 UTF-8 (U+20000) → 代理对 D840 DC00
assert(w4[0] == 0xD840 and w4[1] == 0xDC00, "utf16: 代理对错误")
print("[2] utf16 转换 OK")

-- ========== 测试 3：指示器 FFI 层 + 真实窗口生命周期 ==========
local user32 = ffi.load("user32.dll")
local k32    = ffi.load("kernel32.dll")
local gdi32  = ffi.load("gdi32.dll")

local up_t = ffi.abi("64bit") and "unsigned long long" or "unsigned long"
local wp_t = ffi.abi("64bit") and "long long" or "long"
-- 脚本加载时已注册全部 HUD 类型（OBS_ZOOM_I_*），验证其存在
assert(pcall(ffi.typeof, "OBS_ZOOM_I_MSG"), "脚本的 HUD cdef 未注册成功")
assert(pcall(ffi.typeof, "OBS_ZOOM_I_WNDCLASSEX"), "脚本的窗口类 cdef 未注册成功")
print("[3a] 脚本内的 HUD cdef 已成功注册")

-- 只补测试要用、脚本没有的声明
ffi.cdef[[
	void Sleep(unsigned int ms);
	unsigned long GetPixel(void *dc, int x, int y);
]]

local function utf16b(s)
	-- 即复用第2节的 utf16（正确解码 UTF-8）
	return utf16(s)
end

-- 注册类（与脚本 ensure_window_class 相同：style=0, DefWindowProcW）
local class_name = utf16b("ZoomToMouseHudTestWnd_0")
local wc = ffi.new("OBS_ZOOM_I_WNDCLASSEX")
wc.cbSize = ffi.sizeof("OBS_ZOOM_I_WNDCLASSEX")
wc.style = 0
wc.lpfnWndProc = ffi.cast("OBS_ZOOM_I_WNDPROC", user32.DefWindowProcW)
wc.hInstance = k32.GetModuleHandleW(nil)
wc.hCursor = user32.LoadCursorW(nil, ffi.cast("const wchar_t *", 32512))
wc.lpszClassName = class_name
local atom = user32.RegisterClassExW(wc)
if atom == 0 and k32.GetLastError() ~= 1410 then error("注册类失败") end

local WX, WY, WW, WH = 300, 300, 168, 50
local hwnd = user32.CreateWindowExW(0x08 + 0x80 + 0x20 + 0x08000000, class_name, nil,
	0x80000000, WX, WY, WW, WH, nil, nil, k32.GetModuleHandleW(nil), nil)
assert(hwnd ~= nil, "CreateWindowExW 失败")

-- 绘制（与脚本 service_indicator 相同顺序：显示后绘制）
user32.ShowWindow(hwnd, 5)
k32.Sleep(200)
local face = utf16b("Microsoft YaHei UI")
local font = gdi32.CreateFontW(-24, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, face)
assert(font ~= nil, "CreateFontW 失败")
local bg  = gdi32.CreateSolidBrush(0x001E1E1E)
local bar = gdi32.CreateSolidBrush(0x0020B0FF)
local hdc = user32.GetDC(hwnd)
assert(hdc ~= nil, "GetDC 失败")
local rc_bg = ffi.new("OBS_ZOOM_I_RECT", { 0, 0, WW, WH })
local rc_bar = ffi.new("OBS_ZOOM_I_RECT", { 0, 0, 5, WH })
local rc_txt = ffi.new("OBS_ZOOM_I_RECT", { 0, 0, WW, WH })
user32.FillRect(hdc, rc_bg, bg)
user32.FillRect(hdc, rc_bar, bar)
local old = gdi32.SelectObject(hdc, font)
gdi32.SetBkMode(hdc, 1)
gdi32.SetTextColor(hdc, 0x00FFFFFF)
local txt = utf16b("放大 ×2.5")
local dre = user32.DrawTextW(hdc, txt, -1, rc_txt, 0x0001 + 0x0004 + 0x0020)
assert(dre > 0, "DrawTextW 返回 " .. tostring(dre))
if old ~= nil then gdi32.SelectObject(hdc, old) end
user32.ReleaseDC(hwnd, hdc)
print("[3] 指示器窗口：类注册 / 绘制 / 文字 OK")

-- 验证文字像素位置（中心断言与 test_center 一致的逻辑）
local shdc = user32.GetDC(hwnd)
local x0, x1, y0, y1, cnt = nil, nil, nil, nil, 0
for y = 0, WH - 1 do
	for x = 6, WW - 1 do
		local c = gdi32.GetPixel(shdc, x, y)
		local r = bit.band(c, 0xFF)
		local g = bit.band(bit.rshift(c, 8), 0xFF)
		local b = bit.band(bit.rshift(c, 16), 0xFF)
		if r > 0x60 or g > 0x60 or b > 0x60 then
			cnt = cnt + 1
			if x0 == nil or x < x0 then x0 = x end
			if x1 == nil or x > x1 then x1 = x end
			if y0 == nil or y < y0 then y0 = y end
			if y1 == nil or y > y1 then y1 = y end
		end
	end
end
user32.ReleaseDC(hwnd, shdc)
assert(cnt > 0, "未扫描到文字像素")
print(string.format("[4a] 文字包围盒 x[%d..%d] y[%d..%d] 亮像素 %d", x0, x1, y0, y1, cnt))
local cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
assert(math.abs(cy - WH / 2) <= 2, string.format("文字垂直中心偏差过大: %.1f", cy - WH / 2))
assert(math.abs(cx - WW / 2) <= 4, string.format("文字水平中心偏差过大: %.1f", cx - WW / 2))
print(string.format("[4] 文字居中 OK（中心 %.1f,%.1f vs 窗口 %.1f,%.1f）", cx, cy, WW / 2, WH / 2))

user32.DestroyWindow(hwnd)
gdi32.DeleteObject(font)
gdi32.DeleteObject(bg)
gdi32.DeleteObject(bar)
print("[5] DestroyWindow + GDI 释放 OK")

print("ALL INDICATOR TESTS PASSED")
