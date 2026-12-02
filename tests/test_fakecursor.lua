-- 虚拟光标测试：
-- 1) TGA 导出管线（真实光标 → 导出 → 读回文件解析 → alpha 断言）
-- 2) 位置映射数学（源坐标 → 画布坐标）
-- 3) 死区钳制
-- 4) 点击 Q 弹跳曲线
local ffi = require("ffi")
local bit = require("bit")
local user32 = ffi.load("user32.dll")
local k32 = ffi.load("kernel32.dll")
local gdi32 = ffi.load("gdi32.dll")

-- ===== cdef（与脚本一致） =====
local up_t = ffi.abi("64bit") and "unsigned long long" or "unsigned long"
local wp_t = ffi.abi("64bit") and "long long" or "long"
ffi.cdef("typedef " .. up_t .. " W_UP;\ntypedef " .. wp_t .. " W_LP;\n" .. [[
	typedef struct { long left, top, right, bottom; } W_RECT;
	typedef struct {
		unsigned int cbSize;
		unsigned int flags;
		void *hCursor;
		struct { long x; long y; } ptScreenPos;
	} W_CURSORINFO;
	typedef struct {
		unsigned int fIcon;
		unsigned int xHotspot;
		unsigned int yHotspot;
		void *hbmMask;
		void *hbmColor;
	} W_ICONINFO;
	typedef struct {
		long bmType; long bmWidth; long bmHeight; long bmWidthBytes;
		unsigned short bmPlanes; unsigned short bmBitsPixel;
		void *bmBits;
	} W_BITMAP;
	typedef struct {
		unsigned int biSize;
		long biWidth; long biHeight;
		unsigned short biPlanes; unsigned short biBitCount;
		unsigned int biCompression; unsigned int biSizeImage;
		long biXPelsPerMeter; long biYPelsPerMeter;
		unsigned int biClrUsed; unsigned int biClrImportant;
	} W_BMIH;
	int GetCursorInfo(void *ci);
	int GetIconInfo(void *hIcon, void *iconInfo);
	int GetObjectW(void *obj, int cnt, void *buf);
	void *LoadCursorW(void *i, const wchar_t *n);
	int GetDIBits(void *dc, void *hbm, unsigned int start, unsigned int lines,
		void *bits, void *info, unsigned int usage);
	void *CreateFileW(const wchar_t *name, unsigned int access, unsigned int share,
		void *sec, unsigned int disp, unsigned int flags, void *tmpl);
	int WriteFile(void *h, const char *buf, unsigned int len, unsigned int *written, void *ovl);
	int CloseHandle(void *h);
	unsigned long GetTempPathW(unsigned long len, wchar_t *buf);
	void *GetDC(void *h);
	int ReleaseDC(void *h, void *dc);
	int DeleteObject(void *o);
]])

-- ===== 导出管线（与脚本逐行一致） =====
local fake_hot_x, fake_hot_y = 0, 0
local fake_w, fake_h = 32, 32
local fake_last_file = nil

local fake_temp_w, fake_temp_len = nil, 0
local function fake_temp_dir_w()
	if fake_temp_w ~= nil then
		return fake_temp_w
	end
	local buf = ffi.new("wchar_t[?]", 512)
	local n = tonumber(k32.GetTempPathW(512, buf)) or 0
	if n <= 0 or n >= 512 then
		return nil
	end
	fake_temp_w = buf
	fake_temp_len = n
	return fake_temp_w
end

local function from_utf16(w)
	local bytes = {}
	local i = 0
	while i < 512 do
		local c = tonumber(w[i])
		if c == nil or c == 0 then break end
		if c < 0x80 then
			bytes[#bytes + 1] = string.char(c)
		elseif c < 0x800 then
			bytes[#bytes + 1] = string.char(0xC0 + math.floor(c / 0x40), 0x80 + c % 0x40)
		elseif c < 0xD800 or c >= 0xE000 then
			bytes[#bytes + 1] = string.char(0xE0 + math.floor(c / 0x1000),
				0x80 + math.floor(c / 0x40) % 0x40, 0x80 + c % 0x40)
		else
			local c2 = tonumber(w[i + 1]) or 0
			i = i + 1
			local cp = 0x10000 + (c - 0xD800) * 0x400 + (c2 - 0xDC00)
			bytes[#bytes + 1] = string.char(0xF0 + math.floor(cp / 0x40000),
				0x80 + math.floor(cp / 0x1000) % 0x40,
				0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
		end
		i = i + 1
	end
	return table.concat(bytes)
end

local function fake_cursor_file_w()
	local dir = fake_temp_dir_w()
	if dir == nil then return nil, nil end
	local name = "ztm_cursor.tga"
	local out = ffi.new("wchar_t[?]", fake_temp_len + #name + 1)
	for i = 0, fake_temp_len - 1 do
		out[i] = dir[i]
	end
	for i = 1, #name do
		out[fake_temp_len + i - 1] = name:byte(i)
	end
	out[fake_temp_len + #name] = 0
	return out, from_utf16(out)
end

local INVALID_HANDLE = ffi.cast("void *", -1)
local function write_file_w(path_w, data)
	local h = k32.CreateFileW(path_w, 0x40000000, 0, nil, 2, 0, nil)
	if h == nil or h == INVALID_HANDLE then
		return false
	end
	local written = ffi.new("unsigned int[1]")
	local ok = k32.WriteFile(h, data, #data, written, nil) ~= 0
	k32.CloseHandle(h)
	return ok and tonumber(written[0]) == #data
end

local function fake_read_bits(hbm, rw, rh)
	local hdc = user32.GetDC(nil)
	if hdc == nil then return nil end
	local info = ffi.new("unsigned char[64]")
	local ih = ffi.cast("W_BMIH *", info)
	ih.biSize = ffi.sizeof("W_BMIH")
	ih.biWidth = rw
	ih.biHeight = -rh
	ih.biPlanes = 1
	ih.biBitCount = 32
	ih.biCompression = 0
	local buf = ffi.new("unsigned char[?]", rw * rh * 4)
	local r = gdi32.GetDIBits(hdc, hbm, 0, rh, buf, info, 0)
	user32.ReleaseDC(nil, hdc)
	if r == 0 then return nil end
	return buf
end

local function fake_cursor_export_inner(icon)
	local w, h, mono = 0, 0, false
	local color_bpp = nil
	local bmp = ffi.new("W_BITMAP")
	if icon.hbmColor ~= nil then
		gdi32.GetObjectW(icon.hbmColor, ffi.sizeof("W_BITMAP"), bmp)
		w, h = tonumber(bmp.bmWidth), tonumber(bmp.bmHeight)
		color_bpp = tonumber(bmp.bmBitsPixel)
	else
		gdi32.GetObjectW(icon.hbmMask, ffi.sizeof("W_BITMAP"), bmp)
		w = tonumber(bmp.bmWidth)
		h = math.floor((tonumber(bmp.bmHeight) or 0) / 2)
		mono = true
	end
	if w == nil or h == nil or w < 1 or h < 1 or w > 256 or h > 256 then
		return false
	end

	local color_buf, mask_buf
	if not mono then
		color_buf = fake_read_bits(icon.hbmColor, w, h)
		mask_buf = fake_read_bits(icon.hbmMask, w, h)
	else
		mask_buf = fake_read_bits(icon.hbmMask, w, h * 2)
	end
	if (not mono and color_buf == nil) or mask_buf == nil then
		return false
	end

	local out = ffi.new("unsigned char[?]", w * h * 4)
	local use_color_alpha = (not mono) and color_bpp ~= nil and color_bpp >= 32
	for y = 0, h - 1 do
		for x = 0, w - 1 do
			local o = (y * w + x) * 4
			local b, g, r, a = 0, 0, 0, 255
			if not mono then
				if color_buf ~= nil then
					b = color_buf[o]
					g = color_buf[o + 1]
					r = color_buf[o + 2]
					if use_color_alpha then
						a = color_buf[o + 3]
					end
				end
				if mask_buf ~= nil and mask_buf[o] > 128 then
					a = 0
				end
			else
				local xo = (y * w + x) * 4
				local ao = ((h + y) * w + x) * 4
				if mask_buf[ao] > 128 then
					a = 0
				elseif mask_buf[xo] > 128 then
					r, g, b = 255, 255, 255
				end
			end
			out[o] = b
			out[o + 1] = g
			out[o + 2] = r
			out[o + 3] = a
		end
	end

	-- 写 TGA（固定单文件，之后不再重载）
	local path_w, path_u8 = fake_cursor_file_w()
	if path_w == nil then
		return false
	end
	local hdr = string.char(
		0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0,
		bit.band(w, 0xFF), bit.band(bit.rshift(w, 8), 0xFF),
		bit.band(h, 0xFF), bit.band(bit.rshift(h, 8), 0xFF),
		32, 0x28)
	if not write_file_w(path_w, hdr .. ffi.string(out, w * h * 4)) then
		return false
	end

	fake_hot_x = tonumber(icon.xHotspot) or 0
	fake_hot_y = tonumber(icon.yHotspot) or 0
	fake_w, fake_h = w, h
	fake_last_file = path_u8
	return true
end

local function fake_cursor_export(hcursor)
	local icon = ffi.new("W_ICONINFO")
	if user32.GetIconInfo(hcursor, icon) == 0 then
		return false
	end
	local ok = fake_cursor_export_inner(icon)
	if icon.hbmMask ~= nil then
		gdi32.DeleteObject(icon.hbmMask)
	end
	if icon.hbmColor ~= nil then
		gdi32.DeleteObject(icon.hbmColor)
	end
	return ok
end

-- ===== 测试1：默认箭头导出 → 读回解析 =====
local arrow = user32.LoadCursorW(nil, ffi.cast("const wchar_t *", 32512))  -- IDC_ARROW
assert(arrow ~= nil, "LoadCursor(IDC_ARROW) 失败")
assert(fake_cursor_export(arrow), "默认箭头导出失败")
assert(fake_last_file ~= nil and fake_last_file:find("ztm_cursor.tga", 1, true),
	"导出路径异常: " .. tostring(fake_last_file))

	local f = io.open(fake_last_file, "rb")
	assert(f, "无法读回 TGA: " .. tostring(fake_last_file))
	local data = f:read("*a")
	f:close()

	assert(data:byte(3) == 2, "TGA 图像类型应为2（未压缩真彩）")
	local w = data:byte(13) + data:byte(14) * 256
	local h = data:byte(15) + data:byte(16) * 256
	assert(w == fake_w and h == fake_h,
		string.format("尺寸不一致: header %dx%d vs 导出 %dx%d", w, h, fake_w, fake_h))
	assert(data:byte(17) == 32, "bpp 应为32")
	assert(bit.band(data:byte(18), 0x20) ~= 0, "应为左上原点（descriptor bit5）")
	assert(#data == 18 + w * h * 4,
		string.format("数据长度不符: %d 应为 %d", #data, 18 + w * h * 4))

	local opaque, transparent = 0, 0
	for i = 19, #data - 3, 4 do
		local a = data:byte(i + 3)
		if a == 255 then opaque = opaque + 1
		elseif a == 0 then transparent = transparent + 1 end
	end
	local total = w * h
	assert(transparent > 0, "应有透明像素（光标外轮廓）")
	assert(opaque > 0, "应有不透明像素（光标本体）")
	local ratio = opaque / total
	assert(ratio > 0.02 and ratio < 0.98,
		string.format("不透明比例异常: %.3f（可能整块不透明/全透明）", ratio))
	assert(fake_hot_x >= 0 and fake_hot_x < w and fake_hot_y >= 0 and fake_hot_y < h,
		string.format("热点越界: (%d,%d) 尺寸 %dx%d", fake_hot_x, fake_hot_y, w, h))

	print(string.format("[1] 默认箭头导出管线 OK（%dx%d，透明 %d / 不透明 %d，热点 %d,%d）",
		w, h, transparent, opaque, fake_hot_x, fake_hot_y))

-- ===== 测试2：位置映射（源坐标 → 画布坐标） =====
local function map(sx, sy, pos_x, pos_y, crop_l, crop_t, scale_x, scale_y)
	return pos_x + (sx - crop_l) * scale_x, pos_y + (sy - crop_t) * scale_y
end
-- 放大中：可视区域中心必然映射到显示矩形中心
local x, y = map(960, 540, 0, 0, 640, 360, 2.5, 2.5)
assert(x == 800 and y == 450, string.format("放大映射错误: (%s,%s)", tostring(x), tostring(y)))
-- 空闲：普通偏移
x, y = map(60, 40, 100, 200, 50, 30, 1, 1)
assert(x == 110 and y == 210, "空闲映射错误")
print("[2] 位置映射数学 OK")

-- ===== 测试3：死区钳制（与脚本 fake_cursor_clamp 完全一致） =====
local function fake_cursor_clamp(sx, sy, ccx, ccy, r, view_clamped)
	if view_clamped or r <= 0 then
		return sx, sy
	end
	local dx, dy = sx - ccx, sy - ccy
	local d = math.sqrt(dx * dx + dy * dy)
	if d > r then
		return ccx + dx / d * r, ccy + dy / d * r
	end
	return sx, sy
end
-- 圆内不动
x, y = fake_cursor_clamp(110, 105, 100, 100, 50, false)
assert(x == 110 and y == 105, "圆内不应被钳制")
-- 圆外钳到边上（距离 = r）
x, y = fake_cursor_clamp(400, 100, 100, 100, 50, false)
assert(math.abs(x - 150) < 1e-9 and math.abs(y - 100) < 1e-9, "钳制点错误")
local dd = math.sqrt((x - 100) ^ 2 + (y - 100) ^ 2)
assert(math.abs(dd - 50) < 1e-9, "钳制后距离应等于半径")
-- 正中心（无除零）
x, y = fake_cursor_clamp(100, 100, 100, 100, 50, false)
assert(x == 100 and y == 100, "中心点错误")
-- ★ 视图被压在屏幕边缘：即使超出圆也直接用真实位置（本轮修复）
x, y = fake_cursor_clamp(400, 100, 100, 100, 50, true)
assert(x == 400 and y == 100,
	string.format("视图压边时应使用真实光标位置，实为 (%s,%s)", tostring(x), tostring(y)))
-- 压边 + 圆内：同样原样
x, y = fake_cursor_clamp(110, 105, 100, 100, 50, true)
assert(x == 110 and y == 105, "压边且圆内应原样")
-- r=0 关闭死区：原样
x, y = fake_cursor_clamp(999, 999, 100, 100, 0, false)
assert(x == 999 and y == 999, "r=0 应原样")
print("[3] 死区钳制 + 视图压边改用真实位置 OK")

-- ===== 测试4：点击 Q 弹跳曲线（与脚本一致） =====
local function ease(p, kind)
	if kind == 1 then return p
	elseif kind == 3 then
		local q = 1 - p
		return 1 - q * q * q
	elseif kind == 4 then
		return p * p * p
	end
	if p < 0.5 then return 4 * p * p * p end
	local q = -2 * p + 2
	return 1 - q * q * q / 2
end
local function bounce_scale(p)
	if p < 0.25 then
		return 1 + (0.70 - 1) * ease(p / 0.25, 4)
	elseif p < 0.6 then
		return 0.70 + (1.18 - 0.70) * ease((p - 0.25) / 0.35, 3)
	else
		return 1.18 + (1.0 - 1.18) * ease((p - 0.6) / 0.4, 3)
	end
end
local function bounce_hop(p)
	return -0.22 * math.sin(math.pi * math.min(p / 0.7, 1))
end

local function near(a, b, eps) return math.abs(a - b) < (eps or 1e-6) end
assert(near(bounce_scale(0), 1), "起点应为1")
assert(near(bounce_scale(0.25), 0.70), "压扁终点应为0.70")
assert(near(bounce_scale(0.6), 1.18), "过冲峰值应为1.18")
assert(near(bounce_scale(1), 1), "终点应回到1")
-- 边界连续
assert(near(bounce_scale(0.2499), bounce_scale(0.2501), 1e-3), "0.25 处不连续")
assert(near(bounce_scale(0.5999), bounce_scale(0.6001), 1e-3), "0.6 处不连续")
-- 跳动：起点/中点/终点
assert(near(bounce_hop(0), 0), "跳动起点应为0")
assert(near(bounce_hop(0.7), 0, 1e-9), "跳动在0.7应回到0")
assert(bounce_hop(0.35) < -0.2, "跳动中点应明显向上（负值）")
print("[4] 点击弹跳曲线 OK（起点1 → 压扁0.70 → 过冲1.18 → 回1，跳动0→-0.22→0）")

-- ===== 测试5：虚拟光标大小（%）缩放 =====
local function cursor_scale(bounce_s, size_pct)
	return bounce_s * size_pct / 100
end
assert(cursor_scale(1, 100) == 1, "100% 应为原始大小")
assert(cursor_scale(1, 200) == 2, "200% 应为两倍")
assert(math.abs(cursor_scale(0.7, 150) - 1.05) < 1e-9, "弹跳×大小应相乘")
assert(cursor_scale(1.18, 50) > 0.5 and cursor_scale(1.18, 50) < 0.6, "50% 应减半")
print("[5] 虚拟光标大小缩放 OK")

-- ===== 测试6：bounds 渲染缩放复刻（与脚本 bounds_effective_scale 一致） =====
local function bounds_effective_scale(cw, ch, sx, sy, bx, by, t)
	if t == nil or t == 0 or bx <= 0 or by <= 0 then
		return sx, sy
	end
	local width = math.abs(cw * sx)
	local height = math.abs(ch * sy)
	if t == 6 and (width > bx or height > by) then
		t = 2
	end
	if t == 2 or t == 3 then
		local use_width = (bx / by) < (width / height)
		if t == 3 then use_width = not use_width end
		local mul = use_width and (bx / width) or (by / height)
		sx, sy = sx * mul, sy * mul
	elseif t == 4 then
		local mul = bx / width
		sx, sy = sx * mul, sy * mul
	elseif t == 5 then
		local mul = by / height
		sx, sy = sx * mul, sy * mul
	elseif t == 1 then
		sx = (sx < 0) and -(bx / cw) or (bx / cw)
		sy = (sy < 0) and -(by / ch) or (by / ch)
	end
	return sx, sy
end
local function add_alignment_offset(ox, oy, align, cx, cy)
	if bit.band(align, 8) ~= 0 then
		ox = ox + cx
	elseif bit.band(align, 4) == 0 then
		ox = ox + math.floor(cx / 2)
	end
	if bit.band(align, 2) ~= 0 then
		oy = oy + cy
	elseif bit.band(align, 1) == 0 then
		oy = oy + math.floor(cy / 2)
	end
	return ox, oy
end

-- 朋友的真实数据：源2560×1440、stored scale=1.333、bounds=(2560,1440)、type=2(SCALE_INNER)
local rx, ry = bounds_effective_scale(2560, 1440, 1.3333, 1.3333, 2560, 1440, 2)
assert(math.abs(rx - 1.0) < 1e-3 and math.abs(ry - 1.0) < 1e-3,
	string.format("朋友场景渲染缩放应≈1.0，实为 %.4f,%.4f", rx, ry))
-- type0（无 bounds）→ 原样
local ax, ay = bounds_effective_scale(2560, 1440, 1.333, 1.333, 2560, 1440, 0)
assert(ax == 1.333 and ay == 1.333, "type0 应原样")
-- 1080p 源适配 1440p bounds（同宽高比）→ ×1.3333
local bx2 = bounds_effective_scale(1920, 1080, 1.0, 1.0, 2560, 1440, 2)
assert(math.abs(bx2 - 1.3333) < 1e-3, string.format("1080p→1440p 应≈1.3333，实为 %.4f", bx2))
-- STRETCH / SCALE_TO_WIDTH
local sx3, sy3 = bounds_effective_scale(2560, 1440, 1.0, 1.0, 1920, 1080, 1)
assert(math.abs(sx3 - 0.75) < 1e-9 and math.abs(sy3 - 0.75) < 1e-9, "STRETCH 应为 0.75")
local tx = bounds_effective_scale(2560, 1440, 1.0, 1.0, 1920, 1440, 4)
assert(math.abs(tx - 0.75) < 1e-9, "TO_WIDTH 应为 0.75")
print("[6] bounds 渲染缩放复刻 OK（朋友场景 1.333 → 1.0 ✓）")

-- ===== 测试7：对齐锚点复刻 =====
local o1x, o1y = add_alignment_offset(0, 0, 5, 2560, 1440)     -- 左上(TOP|LEFT)
assert(o1x == 0 and o1y == 0, "左上对齐应无偏移")
local o2x, o2y = add_alignment_offset(0, 0, 0, 2560, 1440)      -- 居中(CENTER=0)
assert(o2x == 1280 and o2y == 720, "居中对齐应加一半")
local o3x, o3y = add_alignment_offset(0, 0, 9, 2560, 1440)      -- 右|上 = 8|1
assert(o3x == 2560 and o3y == 0, "右上对齐应加全宽、不加高")
print("[7] 对齐锚点复刻 OK")

-- ===== 测试8：端到端公式（用朋友日志数据验证根因与修复） =====
-- 修复后: canvas = pos − origin + (src − crop) × 渲染缩放 = 6 − 0 + 2190 × 1.0 = 2196
local fx = 6 - 0 + (2190 - 0) * rx
local fy = 0 - 0 + (758 - 0) * ry
assert(math.abs(fx - 2196) < 1 and math.abs(fy - 758) < 1,
	string.format("修复后应≈(2196,758)，实为(%s,%s)", tostring(fx), tostring(fy)))
-- 旧公式（错用 get_scale=1.3333）= 2926 —— 与朋友日志完全一致，根因坐实
local wrong = 6 + 2190 * 1.3333
assert(math.abs(wrong - 2926) < 1, "旧公式应复现朋友日志的 2926")
print(string.format("[8] 端到端验证 OK：修复后 %.0f vs 旧公式 %.0f（=朋友日志值，根因坐实）", fx, wrong))

print("ALL FAKE CURSOR TESTS PASSED")
