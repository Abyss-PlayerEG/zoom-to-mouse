-- 线框机制验证：
-- A. 回字形窗口区域：外框减内框 → 边框可见、内部完全镂空
-- B. OBS 颜色解码：0xAABBGGRR 掩码成 GDI COLORREF
-- C. SetWindowPos 每帧移动后位置与内容正确
-- E. 死区圆环（椭圆环形区域）
local ffi = require("ffi")
local user32 = ffi.load("user32.dll")
local k32    = ffi.load("kernel32.dll")
local gdi32  = ffi.load("gdi32.dll")

local up_t = ffi.abi("64bit") and "unsigned long long" or "unsigned long"
local wp_t = ffi.abi("64bit") and "long long" or "long"
ffi.cdef("typedef " .. up_t .. " W_UP;\ntypedef " .. wp_t .. " W_LP;\n" .. [[
	typedef struct { long left, top, right, bottom; } W_RECT;
	typedef W_LP (*W_WNDPROC)(void *, unsigned int, W_UP, W_LP);
	typedef struct {
		unsigned int cbSize, style;
		W_WNDPROC lpfnWndProc;
		int cbClsExtra, cbWndExtra;
		void *hInstance, *hIcon, *hCursor, *hbrBackground;
		const wchar_t *lpszMenuName, *lpszClassName;
		void *hIconSm;
	} W_WNDCLASSEX;
	unsigned short RegisterClassExW(const W_WNDCLASSEX *wc);
	void *CreateWindowExW(unsigned long ex, const wchar_t *cls, const wchar_t *name,
		unsigned long st, int x, int y, int w, int h, void *p, void *m, void *i, void *d);
	W_LP DefWindowProcW(void *h, unsigned int msg, W_UP wp, W_LP lp);
	int DestroyWindow(void *h);
	int ShowWindow(void *h, int cmd);
	int SetWindowPos(void *h, void *after, int x, int y, int cx, int cy, unsigned int flags);
	int SetWindowRgn(void *h, void *rgn, int redraw);
	void *GetDC(void *h);
	int ReleaseDC(void *h, void *dc);
	int FillRect(void *dc, const W_RECT *rc, void *brush);
	unsigned long GetPixel(void *dc, int x, int y);
	void *CreateSolidBrush(unsigned long c);
	void *CreateRectRgn(int l, int t, int r, int b);
	void *CreateEllipticRgn(int l, int t, int r, int b);
	int CombineRgn(void *dst, void *s1, void *s2, int mode);
	int DeleteObject(void *o);
	void *LoadCursorW(void *i, const wchar_t *n);
	void *GetModuleHandleW(const wchar_t *n);
	unsigned long GetLastError(void);
	void Sleep(unsigned int ms);
]])

local function utf16(s)
	local u = {}
	for i = 1, #s do u[i] = s:byte(i) end
	u[#s + 1] = 0
	return ffi.new("wchar_t[?]", #s + 1, u)
end

local function rgb(c)
	return bit.band(c, 0xFF), bit.band(bit.rshift(c, 8), 0xFF), bit.band(bit.rshift(c, 16), 0xFF)
end

-- 注册类（style=0, DefWindowProcW）
local class_name = utf16("WireTestWnd_0")
local wc = ffi.new("W_WNDCLASSEX")
wc.cbSize = ffi.sizeof("W_WNDCLASSEX")
wc.style = 0
wc.lpfnWndProc = ffi.cast("W_WNDPROC", user32.DefWindowProcW)
wc.hInstance = k32.GetModuleHandleW(nil)
wc.hCursor = user32.LoadCursorW(nil, ffi.cast("const wchar_t *", 32512))
wc.lpszClassName = class_name
local atom = user32.RegisterClassExW(wc)
if atom == 0 and k32.GetLastError() ~= 1410 then error("注册类失败") end

local WX, WY, WW, WH = 300, 300, 200, 150
local T = 3  -- 边框厚度

-- 创建（隐藏）→ 与 update_wire 相同的顺序
local hwnd = user32.CreateWindowExW(0x08 + 0x80 + 0x20 + 0x08000000, class_name, nil,
	0x80000000, WX, WY, WW, WH, nil, nil, k32.GetModuleHandleW(nil), nil)
assert(hwnd ~= nil, "CreateWindowExW 失败")

-- B: OBS 红色 0xFF0000FF（R 在 bits0-7）→ 掩码 → COLORREF 0x000000FF = GDI 红
local obs_red = 0xFF0000FF
local brush_color = bit.band(obs_red, 0x00FFFFFF)
assert(brush_color == 0x000000FF, "颜色掩码错误: " .. string.format("%#x", brush_color))
local brush = gdi32.CreateSolidBrush(brush_color)
assert(brush ~= nil, "CreateSolidBrush 失败")

-- 移动到目标位置 + 回字形区域 + 填色
user32.SetWindowPos(hwnd, nil, WX, WY, WW, WH, 0x0004 + 0x0008 + 0x0010)
local outer = gdi32.CreateRectRgn(0, 0, WW, WH)
local inner = gdi32.CreateRectRgn(T, T, WW - T, WH - T)
local cm = gdi32.CombineRgn(outer, outer, inner, 4)  -- RGN_DIFF
assert(cm ~= 0, "CombineRgn 失败")
gdi32.DeleteObject(inner)
assert(user32.SetWindowRgn(hwnd, outer, 0) ~= 0, "SetWindowRgn 失败")
user32.ShowWindow(hwnd, 5)               -- 先显示（隐藏窗口没有有效绘制表面）
k32.Sleep(200)
local hdc = user32.GetDC(hwnd)
assert(hdc ~= nil, "GetDC 失败")
local rc = ffi.new("W_RECT", { 0, 0, WW, WH })
assert(user32.FillRect(hdc, rc, brush) ~= 0, "FillRect 失败")
user32.ReleaseDC(hwnd, hdc)
k32.Sleep(200)

-- A: 用窗口 DC 读像素
hdc = user32.GetDC(hwnd)
local function px(x, y) return gdi32.GetPixel(hdc, x, y) end

local fr, fg, fb = rgb(px(1, 1))
assert(fr == 255 and fg == 0 and fb == 0,
	string.format("边框像素应为红色，实为 (%d,%d,%d)", fr, fg, fb))
print(string.format("[A1] 边框 (1,1) = RGB(%d,%d,%d) 红色 ✓", fr, fg, fb))

-- 厚度验证：t=3 → (2,2) 在框内，(4,4) 已是镂空区
local ir = px(4, 4)
assert(ir == 0xFFFFFFFF, string.format("内部应为镂空(CLR_INVALID)，实为 %#x", ir))
print("[A2] 内部 (4,4) = CLR_INVALID 镂空 ✓")

local fr2, fg2, fb2 = rgb(px(2, WH - 2))
assert(fr2 == 255 and fg2 == 0 and fb2 == 0, "底边框像素应为红色")
print(string.format("[A3] 底边框 (2,%d) = RGB(%d,%d,%d) ✓", WH - 2, fr2, fg2, fb2))

-- C: 移动窗口后，GetWindowRect + 窗口内容随动
ffi.cdef[[ int GetWindowRect(void *h, W_RECT *rc); ]]
user32.SetWindowPos(hwnd, nil, 600, 400, WW, WH, 0x0004 + 0x0008 + 0x0010)
k32.Sleep(200)
local wr = ffi.new("W_RECT")
assert(user32.GetWindowRect(hwnd, wr) ~= 0, "GetWindowRect 失败")
assert(wr.left == 600 and wr.top == 400 and wr.right == 600 + WW and wr.bottom == 400 + WH,
	string.format("窗口位置错误: (%d,%d)-(%d,%d)", wr.left, wr.top, wr.right, wr.bottom))
print(string.format("[C1] SetWindowPos 后 GetWindowRect = (%d,%d)-(%d,%d) 位置正确 ✓",
	wr.left, wr.top, wr.right, wr.bottom))

local whdc = user32.GetDC(hwnd)
local w1 = gdi32.GetPixel(whdc, 1, 1)
user32.ReleaseDC(hwnd, whdc)
local w1r, w1g, w1b = rgb(w1)
assert(w1r == 255 and w1g == 0 and w1b == 0,
	string.format("移动后窗口内容应仍是红框，实为 (%d,%d,%d)", w1r, w1g, w1b))
print(string.format("[C2] 移动后窗口DC(1,1) = RGB(%d,%d,%d) 内容随窗口移动 ✓", w1r, w1g, w1b))

-- B: 绿/蓝解码
local gmask = bit.band(0xFF00FF00, 0x00FFFFFF)
assert(gmask == 0x0000FF00, "绿色掩码错误")
print(string.format("[B1] OBS 绿 0xFF00FF00 → %#x = GDI 绿 ✓", gmask))
local bmask = bit.band(0xFFFF0000, 0x00FFFFFF)
assert(bmask == 0x00FF0000, "蓝色掩码错误")
print(string.format("[B2] OBS 蓝 0xFFFF0000 → %#x = GDI 蓝 ✓", bmask))

-- E: 死区圆环（椭圆环形区域：外圆 - 内圆）
local cwin = user32.CreateWindowExW(0x08 + 0x80 + 0x20 + 0x08000000, class_name, nil,
	0x80000000, 100, 100, 100, 100, nil, nil, k32.GetModuleHandleW(nil), nil)
assert(cwin ~= nil, "圆环窗口创建失败")
-- 测试用 6px 环带（外圆 r=50，内圆 r=44），取点远离边界以避开光栅化舍入
local eo = gdi32.CreateEllipticRgn(0, 0, 100, 100)
local ei = gdi32.CreateEllipticRgn(6, 6, 94, 94)
assert(gdi32.CombineRgn(eo, eo, ei, 4) ~= 0, "圆环 CombineRgn 失败")
gdi32.DeleteObject(ei)
assert(user32.SetWindowRgn(cwin, eo, 0) ~= 0, "圆环 SetWindowRgn 失败")
user32.ShowWindow(cwin, 5)               -- 先显示再绘制
k32.Sleep(200)
local chdc = user32.GetDC(cwin)
assert(chdc ~= nil, "圆环 GetDC 失败")
assert(user32.FillRect(chdc, ffi.new("W_RECT", { 0, 0, 100, 100 }), brush) ~= 0, "圆环 FillRect 失败")
user32.ReleaseDC(cwin, chdc)
k32.Sleep(100)
chdc = user32.GetDC(cwin)

-- 中心镂空（环内是空的）
assert(gdi32.GetPixel(chdc, 50, 50) == 0xFFFFFFFF, "圆环中心应镂空")
-- 圆外角落：矩形环这里会有像素，圆形必须是空的（证明是圆不是方）
assert(gdi32.GetPixel(chdc, 2, 2) == 0xFFFFFFFF, "圆外角落应镂空（证明是圆形而非矩形）")
-- 45° 环带中部 r≈46.7 ∈ (44,50)（矩形环此点在内部镂空区，圆环必须是红的）
local r84 = gdi32.GetPixel(chdc, 83, 83)
local q1, q2, q3 = rgb(r84)
assert(q1 == 255 and q2 == 0 and q3 == 0,
	string.format("45° 环带应为红色，实为 (%d,%d,%d)", q1, q2, q3))
-- 顶部环带中部 r=47 ∈ (44,50)
local rt = gdi32.GetPixel(chdc, 50, 3)
local t1, t2, t3 = rgb(rt)
assert(t1 == 255 and t2 == 0 and t3 == 0,
	string.format("顶部环带应为红色，实为 (%d,%d,%d)", t1, t2, t3))
user32.ReleaseDC(cwin, chdc)
user32.DestroyWindow(cwin)
print("[E] 死区圆环：中心镂空 / 圆外角落镂空 / 45°与顶部环带红色 ✓")

user32.DestroyWindow(hwnd)
gdi32.DeleteObject(brush)
print("ALL WIRE TESTS PASSED")
