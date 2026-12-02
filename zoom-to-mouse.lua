-- ============================================================
-- 放大追踪鼠标 (Zoom to Mouse)
--
-- 按下快捷键时把画面放大到鼠标所在位置，并持续跟随鼠标移动。
-- 支持：
--   * 自定义快捷键（在 设置 -> 键盘快捷键 里绑定）
--   * 两种触发方式：长按（按住放大、松开还原）/ 点按（按一次切换）
--   * 缓动动画（缩放过渡）与跟随平滑（防抖）
--
-- 原理：通过修改场景项的“裁剪”和“缩放”来放大，
--       放大前后画面显示区域大小保持不变，所以不会跳动。
-- ============================================================

obs   = obslua
local bit = require("bit")

-- ------------------------------------------------------------
-- FFI：读取鼠标屏幕坐标与毫秒级时间
-- ------------------------------------------------------------
local ffi_ok, ffi = pcall(require, "ffi")
local user32    = nil
local k32       = nil
local win_point = nil

if ffi_ok then
	pcall(function()
		ffi.cdef[[
			typedef struct { long x; long y; } OBS_ZOOM_POINT;
			int GetCursorPos(OBS_ZOOM_POINT *point);
		]]
		win_point = ffi.new("OBS_ZOOM_POINT[1]")
		user32 = ffi.load("user32.dll")
	end)
	pcall(function()
		ffi.cdef[[ unsigned long long GetTickCount64(void); ]]
		k32 = ffi.load("kernel32.dll")
	end)
end

-- 返回鼠标在“屏幕（虚拟桌面）”上的坐标
local function get_mouse_screen()
	if user32 ~= nil and win_point ~= nil then
		if user32.GetCursorPos(win_point) ~= 0 then
			return tonumber(win_point[0].x), tonumber(win_point[0].y)
		end
	end
	return nil, nil
end

local function now_ms()
	if k32 ~= nil then
		return tonumber(k32.GetTickCount64())
	end
	return nil
end

-- 枚举系统里所有显示器，返回 { device, left, top, width, height, primary }
-- 用于多显示器下识别鼠标原点，也用于属性面板里让用户直接指定显示器
local monitor_types_ready = false

local function get_monitors()
	local list = {}
	if user32 == nil then
		return list
	end

	if not monitor_types_ready then
		local ok = pcall(function()
			ffi.cdef[[
				typedef struct { long left, top, right, bottom; } OBS_ZOOM_RECT;
				typedef struct {
					unsigned long cbSize;
					OBS_ZOOM_RECT rcMonitor;
					OBS_ZOOM_RECT rcWork;
					unsigned long dwFlags;
					char szDevice[32];
				} OBS_ZOOM_MONINFO;
				typedef int (__stdcall *OBS_ZOOM_MONPROC)(void *, void *, void *, void *);
				int EnumDisplayMonitors(void *, void *, OBS_ZOOM_MONPROC, void *);
				int GetMonitorInfoA(void *, OBS_ZOOM_MONINFO *);
			]]
		end)
		if not ok then
			return list
		end
		monitor_types_ready = true
	end

	local proc = ffi.cast("OBS_ZOOM_MONPROC", function(hmon, hdc, rect, data)
		pcall(function()
			local mi = ffi.new("OBS_ZOOM_MONINFO")
			mi.cbSize = ffi.sizeof("OBS_ZOOM_MONINFO")
			if user32.GetMonitorInfoA(hmon, mi) ~= 0 then
				local dev = ffi.string(mi.szDevice, 32)
				dev = dev:gsub("%z.*", "")
				table.insert(list, {
					device  = dev,
					left    = tonumber(mi.rcMonitor.left),
					top     = tonumber(mi.rcMonitor.top),
					width   = tonumber(mi.rcMonitor.right - mi.rcMonitor.left),
					height  = tonumber(mi.rcMonitor.bottom - mi.rcMonitor.top),
					primary = (tonumber(mi.dwFlags) or 0) % 2 == 1,
				})
			end
		end)
		return 1
	end)

	pcall(function()
		user32.EnumDisplayMonitors(nil, nil, proc, nil)
	end)
	proc:free()

	return list
end

-- ------------------------------------------------------------
-- 悬浮状态指示器（仅 Windows）：
-- 放大期间在指定显示器上显示一个置顶小窗，提示当前缩放倍数。
--
-- 设计要点：
--   * 窗口过程直接用系统的 DefWindowProcW，不注册任何 Lua 回调 ——
--     脚本被移除后绝不会出现“回调已释放但窗口还在收消息”的崩溃
--   * 创建 / 绘制 / 销毁全部放在 on_tick 里执行，保证与创建时同一线程
--   * SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE) 让窗口不出现在
--     OBS 显示器捕获和系统截屏里，只给用户自己看（需 Windows 10 2004+）
--   * 点击穿透（WS_EX_TRANSPARENT）、不抢焦点（WS_EX_NOACTIVATE）、
--     不占任务栏（WS_EX_TOOLWINDOW）
-- ------------------------------------------------------------
local ind_cdef_ok = false
local gdi32       = nil
local dwmapi      = nil

if ffi_ok and user32 ~= nil and k32 ~= nil then
	-- WPARAM / LPARAM 是“指针大小”的整数：x64 上 8 字节、x86 上 4 字节
	local up_t = ffi.abi("64bit") and "unsigned long long" or "unsigned long"
	local wp_t = ffi.abi("64bit") and "long long" or "long"

	local ok = pcall(function()
		ffi.cdef("typedef " .. up_t .. " OBS_ZOOM_I_UP;\n"
			.. "typedef " .. wp_t .. " OBS_ZOOM_I_LP;\n" .. [[
			typedef struct { long left, top, right, bottom; } OBS_ZOOM_I_RECT;
			typedef struct {
				void *hwnd;
				unsigned int message;
				OBS_ZOOM_I_UP wParam;
				OBS_ZOOM_I_LP lParam;
				unsigned int time;
				struct { long x; long y; } pt;
			} OBS_ZOOM_I_MSG;
			typedef OBS_ZOOM_I_LP (*OBS_ZOOM_I_WNDPROC)(void *, unsigned int, OBS_ZOOM_I_UP, OBS_ZOOM_I_LP);
			typedef struct {
				unsigned int cbSize;
				unsigned int style;
				OBS_ZOOM_I_WNDPROC lpfnWndProc;
				int cbClsExtra;
				int cbWndExtra;
				void *hInstance;
				void *hIcon;
				void *hCursor;
				void *hbrBackground;
				const wchar_t *lpszMenuName;
				const wchar_t *lpszClassName;
				void *hIconSm;
			} OBS_ZOOM_I_WNDCLASSEX;

			unsigned short RegisterClassExW(const OBS_ZOOM_I_WNDCLASSEX *wc);
			void *CreateWindowExW(unsigned long ex_style, const wchar_t *cls, const wchar_t *name,
				unsigned long style, int x, int y, int w, int h,
				void *parent, void *menu, void *inst, void *param);
			OBS_ZOOM_I_LP DefWindowProcW(void *hwnd, unsigned int msg, OBS_ZOOM_I_UP wp, OBS_ZOOM_I_LP lp);
			int DestroyWindow(void *hwnd);
			int ShowWindow(void *hwnd, int cmd);
			void *GetDC(void *hwnd);
			int ReleaseDC(void *hwnd, void *dc);
			int FillRect(void *dc, const OBS_ZOOM_I_RECT *rc, void *brush);
			int DrawTextW(void *dc, const wchar_t *text, int count, OBS_ZOOM_I_RECT *rc, unsigned int fmt);
			int PeekMessageW(OBS_ZOOM_I_MSG *msg, void *hwnd, unsigned int min, unsigned int max, unsigned int flags);
			int DispatchMessageW(const OBS_ZOOM_I_MSG *msg);
			int SetWindowRgn(void *hwnd, void *rgn, int redraw);
			int SetWindowDisplayAffinity(void *hwnd, unsigned int mode);
			OBS_ZOOM_I_LP SendMessageTimeoutW(void *hwnd, unsigned int msg, OBS_ZOOM_I_UP wp,
				OBS_ZOOM_I_LP lp, unsigned int flags, unsigned int timeout, void *result);
			int PostMessageW(void *hwnd, unsigned int msg, OBS_ZOOM_I_UP wp, OBS_ZOOM_I_LP lp);
			void *LoadCursorW(void *inst, const wchar_t *name);

			void *CreateFontW(int h, int w, int esc, int ori, int weight,
				unsigned int italic, unsigned int underline, unsigned int strike,
				unsigned int charset, unsigned int outp, unsigned int clipp,
				unsigned int quality, unsigned int pitch, const wchar_t *face);
			void *SelectObject(void *dc, void *obj);
			int DeleteObject(void *obj);
			void *CreateSolidBrush(unsigned long color);
			int SetBkMode(void *dc, int mode);
			unsigned long SetTextColor(void *dc, unsigned long color);
			void *CreateRoundRectRgn(int l, int t, int r, int b, int ew, int eh);

			void *GetModuleHandleW(const wchar_t *name);
			unsigned long GetCurrentThreadId(void);
			unsigned long GetLastError(void);
			int DwmSetWindowAttribute(void *hwnd, unsigned int attr, const void *value, unsigned int size);
			int SetWindowPos(void *hwnd, void *insertAfter, int x, int y, int cx, int cy, unsigned int flags);
			void *CreateRectRgn(int l, int t, int r, int b);
			void *CreateEllipticRgn(int l, int t, int r, int b);
			int CombineRgn(void *dst, void *src1, void *src2, int mode);

			typedef struct {
				unsigned int cbSize;
				unsigned int flags;
				void *hCursor;
				struct { long x; long y; } ptScreenPos;
			} OBS_ZOOM_I_CURSORINFO;
			typedef struct {
				unsigned int fIcon;
				unsigned int xHotspot;
				unsigned int yHotspot;
				void *hbmMask;
				void *hbmColor;
			} OBS_ZOOM_I_ICONINFO;
			typedef struct {
				long bmType; long bmWidth; long bmHeight; long bmWidthBytes;
				unsigned short bmPlanes; unsigned short bmBitsPixel;
				void *bmBits;
			} OBS_ZOOM_I_BITMAP;
			typedef struct {
				unsigned int biSize;
				long biWidth; long biHeight;
				unsigned short biPlanes; unsigned short biBitCount;
				unsigned int biCompression; unsigned int biSizeImage;
				long biXPelsPerMeter; long biYPelsPerMeter;
				unsigned int biClrUsed; unsigned int biClrImportant;
			} OBS_ZOOM_I_BMIH;
			int GetCursorInfo(void *ci);
			int GetIconInfo(void *hIcon, void *iconInfo);
			short GetAsyncKeyState(int vKey);
			int GetObjectW(void *obj, int cnt, void *buf);
			int GetDIBits(void *dc, void *hbm, unsigned int start, unsigned int lines,
				void *bits, void *info, unsigned int usage);
			void *CreateFileW(const wchar_t *name, unsigned int access, unsigned int share,
				void *sec, unsigned int disp, unsigned int flags, void *tmpl);
			int WriteFile(void *h, const char *buf, unsigned int len, unsigned int *written, void *ovl);
			int CloseHandle(void *h);
			unsigned long GetTempPathW(unsigned long len, wchar_t *buf);
		]])
	end)

	if ok then
		local ok2, lib = pcall(ffi.load, "gdi32.dll")
		if ok2 then
			gdi32 = lib
			-- dwmapi 可选：用于关闭 DWM 对本窗口的非客户区渲染（阴影双保险）
			local ok3, lib3 = pcall(ffi.load, "dwmapi.dll")
			if ok3 then
				dwmapi = lib3
			end
			ind_cdef_ok = true
		end
	end
end

-- ------------------------------------------------------------
-- 用户设置（由脚本属性面板写入）
-- ------------------------------------------------------------
source_name       = ""      -- 空字符串 = 自动选择当前场景里的显示器捕获
zoom_level        = 2.5     -- 缩放倍数
trigger_mode      = 1       -- 1 = 长按，2 = 点按切换
ease_duration     = 350     -- 缓动时长（毫秒）
ease_type         = 2       -- 1 线性 2 缓入缓出 3 缓出 4 缓入
follow_smooth     = 150     -- 跟随平滑（毫秒），0 = 立即跟随
only_recording    = false   -- 仅在录制/串流时响应快捷键
advanced_mode     = false   -- 高级设置开关（简单模式下隐藏进阶选项）
origin_mode       = 0       -- 0 自动识别 1 指定显示器 2 手动输入 X/Y
monitor_index     = 0       -- 指定显示器时的下标（从 0 开始）
origin_x          = 0
origin_y          = 0
scale_filter_mode = 0       -- 0 保持原样 1 Lanczos 2 区域
-- 悬浮状态指示器（属性面板里的“状态指示器”可勾选分组）
indicator_enabled  = false   -- 是否启用
indicator_monitor  = 0       -- 显示在哪块显示器（下标，0 起）
indicator_position = 8       -- 九宫格位置 0~8，默认右下角
indicator_offx     = 0       -- 水平偏移（像素，正数向右）
indicator_offy     = 0       -- 垂直偏移（像素，正数向下）
indicator_font     = 24      -- 字号
-- 放大范围线框（属性面板里的“放大范围线框”可勾选分组）
wire_enabled = false         -- 是否启用
wire_color   = 0xFFFFFFFF   -- 边框颜色（OBS 颜色属性：0xAABBGGRR，R 在低字节）
wire_circle  = true          -- 矩形线框内是否画死区圆环（需线框开启 + 死区>0）
deadzone     = 100           -- 相机死区半径（物理像素，0=关闭）
-- 虚拟光标：0=关闭 1=仅放大期间 2=全程（真光标不进录制，由脚本虚拟光标替代）
fake_cursor  = 0
fake_cursor_size = 100          -- 虚拟光标大小（%，相对原始光标）

-- ------------------------------------------------------------
-- 运行状态
-- ------------------------------------------------------------
local STATE_NONE, STATE_IN, STATE_ON, STATE_OUT = 0, 1, 2, 3

local state        = STATE_NONE
local zc           = 1                 -- 当前缩放倍数
local anim_from    = 1
local anim_to      = 1
local anim_t       = 0
local center       = { x = 0, y = 0 }  -- 当前可视区域中心（源坐标）

local held_scene   = nil               -- 放大期间持有的场景引用
local eff_name     = nil               -- 实际使用的源名称
local orig_scale   = nil
local orig_crop    = nil
local orig_filter  = nil

local base_w, base_h       = 0, 0      -- 源（滤镜之后）的尺寸
local vis_x0, vis_y0       = 0, 0      -- 原始可见区域左上角
local vis_w0, vis_h0       = 0, 0      -- 原始可见区域尺寸
local mon_x, mon_y         = 0, 0      -- 监视器原点（屏幕坐标）
local filter_dx, filter_dy = 0, 0      -- 已有裁剪滤镜的偏移

local timer_on   = false
local last_tick  = nil
local hotkey_id  = obs.OBS_INVALID_HOTKEY_ID

local TICK_MS = 16

-- 复用对象，避免每帧分配
local tmp_crop  = obs.obs_sceneitem_crop()
local tmp_scale = obs.vec2()

-- 悬浮状态指示器运行状态
local ind_hwnd      = nil     -- 窗口句柄（nil = 未显示）
local ind_wanted    = false   -- 是否应该显示
local ind_failed    = false   -- 本次放大中创建是否失败（失败后不再重试）
local ind_broken    = false   -- 绘制 / 消息处理出错（出错后停止刷新）
local ind_thread    = nil     -- 创建窗口的线程（销毁时校验）
local ind_text      = ""      -- 当前绘制的文字
local ind_redraw_at = 0       -- 上次重绘时间（定期重绘，防止被遮挡后残留）
local ind_font      = nil
local ind_brush_bg  = nil
local ind_brush_bar = nil
local ind_brush_line = nil
local ind_rc_bg, ind_rc_bar, ind_rc_txt, ind_rc_line = nil, nil, nil, nil
local ind_ww, ind_hh = 0, 0
local ind_class_ready = false
local ind_class_name  = nil   -- 常驻引用，防止 GC 后指针失效
local ind_face_name   = nil

-- 放大范围线框运行状态
local wire_wanted  = false
local wire_failed  = false
local wire_broken  = false
local wire_hwnd    = nil
local wire_thread  = nil
local wire_brush   = nil
local wire_shown   = false
local wire_rc      = nil     -- 复用的矩形对象
local wire_c_hwnd  = nil     -- 死区圆环窗口（独立窗口 + 环形区域）
local wire_c_shown = false

-- 虚拟光标运行状态
local fake_name = "虚拟光标（脚本托管）"  -- 固定名（也是场景查找键）
local fake_src = nil           -- 脚本托管的图像源
local fake_last_file = nil     -- 导出的 TGA 路径（UTF-8，给图像源用）
local fake_hot_x, fake_hot_y = 0, 0
local fake_w, fake_h = 32, 32
local fake_sx, fake_sy = nil, nil  -- 平滑中的光标位置（源坐标）
local fake_last_ms = nil
local fake_bounce_t = -1       -- >=0 表示点击弹跳进行中
local fake_btn_last = false
local fake_shown = false       -- 场景项当前可见性（避免重复 set_visible）
local fake_cap_off = {}        -- [源名] = 被关掉的 capture_cursor 原值
local cur_ox, cur_oy = 0, 0    -- 光标映射用的监视器原点（缓存）
local cur_fdx, cur_fdy = 0, 0
local cur_target_name = nil    -- 当前场景的目标显示器源名
local fake_pos_v = nil         -- 复用 vec2（位置）
local fake_scale_v = nil       -- 复用 vec2（缩放）
local fake_scene_name = nil    -- 虚拟光标项所在的场景名（用于跨场景隐藏）
local fake_origin_retry_ms = nil -- 目标源解析自愈重试计时
local fake_diag_done = false   -- 光标管线一次性诊断是否已打印
-- 前置声明（finish_zoom 在定义之前就会用到；实现见下方“虚拟光标”区）
local fake_cursor_capture_restore_all
local fake_cursor_set_shown
-- apply() 每帧写入的可视区域（源坐标），线框据此换算成屏幕位置
local out_ix, out_iy, out_vw, out_vh = 0, 0, 0, 0
local out_clamped = false       -- 本帧视图是否被压在屏幕边缘（相机无法再跟随）

local on_tick  -- 前置声明，后面再赋值

-- ------------------------------------------------------------
-- 小工具
-- ------------------------------------------------------------
local function log(msg)
	obs.script_log(obs.LOG_INFO, "[放大追踪鼠标] " .. msg)
end

local function warn(msg)
	obs.script_log(obs.LOG_WARNING, "[放大追踪鼠标] " .. msg)
end

local function clamp(lo, hi, v)
	if v < lo then return lo end
	if v > hi then return hi end
	return v
end

-- UTF-8 → UTF-16LE（Windows 宽字符接口用）
-- 返回以 0 结尾的 wchar_t 数组，可直接传给 DrawTextW / CreateWindowExW
local function utf16(s)
	local units = {}
	local i, n = 1, #s
	while i <= n do
		local c = s:byte(i)
		local cp, len
		if c < 0x80 then
			cp, len = c, 1
		elseif c < 0xC0 then
			cp, len = 0xFFFD, 1            -- 非法的延续字节
		elseif c < 0xE0 then
			cp, len = bit.band(c, 0x1F), 2
		elseif c < 0xF0 then
			cp, len = bit.band(c, 0x0F), 3
		else
			cp, len = bit.band(c, 0x07), 4
		end
		if i + len - 1 > n then
			cp, len = 0xFFFD, 1            -- 序列被截断
		else
			for k = 2, len do
				local cc = s:byte(i + k - 1)
				if cc == nil or cc < 0x80 or cc > 0xBF then
					cp, len = 0xFFFD, 1    -- 续字节非法，丢弃
					break
				end
				cp = bit.lshift(cp, 6) + bit.band(cc, 0x3F)
			end
		end
		i = i + len
		if cp >= 0x10000 then
			cp = cp - 0x10000
			units[#units + 1] = 0xD800 + bit.rshift(cp, 10)   -- 代理对
			units[#units + 1] = 0xDC00 + bit.band(cp, 0x3FF)
		else
			units[#units + 1] = cp
		end
	end
	units[#units + 1] = 0
	return ffi.new("wchar_t[?]", #units, units)
end

-- 相机死区（游戏相机式跟随）：
--   圆内（含边界）→ 目标即当前位置，相机完全不动，消除鼠标微小抖动；
--   圆外         → 目标 = 鼠标往回缩一个半径，即“鼠标正好落在圆边上”，
--                  相机移动到位后即停。配合指数平滑，收敛过程平滑无振荡。
local function deadzone_target(cx, cy, mx, my, r)
	if r <= 0 then
		return mx, my            -- 关闭死区 = 原有行为（直接追随鼠标）
	end
	local dx, dy = mx - cx, my - cy
	local dist = math.sqrt(dx * dx + dy * dy)
	if dist <= r then
		return cx, cy            -- 圆内：不移动
	end
	-- 圆外：把目标点从鼠标位置沿连线往回退 r，使鼠标落在圆边上
	return mx - dx / dist * r, my - dy / dist * r
end

-- 缓动函数：p 为 0~1 的进度
local function ease(p, kind)
	if kind == 1 then
		return p
	elseif kind == 3 then
		local q = 1 - p
		return 1 - q * q * q
	elseif kind == 4 then
		return p * p * p
	end
	-- 默认：缓入缓出（三次）
	if p < 0.5 then
		return 4 * p * p * p
	end
	local q = -2 * p + 2
	return 1 - q * q * q / 2
end

-- 兼容两种 SWIG 封装：出参风格 f(obj, out) 和返回值风格 f(obj)
local function read_struct(reader, item, ctor)
	local ok, res = pcall(reader, item)
	if ok and type(res) == "userdata" then
		return res
	end
	local out = ctor()
	local ok2 = pcall(reader, item, out)
	if ok2 then
		return out
	end
	return nil
end

local function get_item_scale(item)
	local o = read_struct(obs.obs_sceneitem_get_scale, item, obs.vec2)
	if o ~= nil and tonumber(o.x) ~= 0 and tonumber(o.y) ~= 0 then
		return { x = tonumber(o.x), y = tonumber(o.y) }
	end
	return nil
end

local function get_item_crop(item)
	local o = read_struct(obs.obs_sceneitem_get_crop, item, obs.obs_sceneitem_crop)
	if o == nil then
		return nil
	end
	local c = {
		left   = tonumber(o.left) or 0,
		top    = tonumber(o.top) or 0,
		right  = tonumber(o.right) or 0,
		bottom = tonumber(o.bottom) or 0,
	}
	if c.left < 0 or c.top < 0 or c.right < 0 or c.bottom < 0 then
		return nil
	end
	return c
end

-- 场景项位置（与 get_item_scale 同样的“出参/返回值”双风格兼容）
local function get_item_pos(item)
	local o = read_struct(obs.obs_sceneitem_get_pos, item, obs.vec2)
	if o ~= nil and tonumber(o.x) ~= nil and tonumber(o.y) ~= nil then
		return { x = tonumber(o.x), y = tonumber(o.y) }
	end
	return nil
end

-- ---- 以下两个为纯函数（逻辑与 OBS obs-scene.c 一一对应，便于单测）----

-- add_alignment 复刻（obs-scene.c）
local function add_alignment_offset(ox, oy, align, cx, cy)
	if bit.band(align, 8) ~= 0 then          -- OBS_ALIGN_RIGHT
		ox = ox + cx
	elseif bit.band(align, 4) == 0 then       -- 既非左也非右 → 水平居中
		ox = ox + math.floor(cx / 2)
	end
	if bit.band(align, 2) ~= 0 then          -- OBS_ALIGN_BOTTOM
		oy = oy + cy
	elseif bit.band(align, 1) == 0 then       -- 既非上也非下 → 垂直居中
		oy = oy + math.floor(cy / 2)
	end
	return ox, oy
end

-- calculate_bounds_data 的缩放部分复刻：场景项设置了 bounds 时，OBS 渲染会
-- 用 bounds 重算缩放，get_scale 返回值 ≠ 渲染实际值 → 虚拟光标会按比例偏移
local function bounds_effective_scale(cw, ch, sx, sy, bx, by, t)
	if t == nil or t == 0 or bx <= 0 or by <= 0 then
		return sx, sy
	end
	local width = math.abs(cw * sx)
	local height = math.abs(ch * sy)
	if t == 6 and (width > bx or height > by) then
		t = 2                                     -- MAX_ONLY → SCALE_INNER
	end
	if t == 2 or t == 3 then                     -- SCALE_INNER / SCALE_OUTER
		local use_width = (bx / by) < (width / height)
		if t == 3 then use_width = not use_width end
		local mul = use_width and (bx / width) or (by / height)
		sx, sy = sx * mul, sy * mul
	elseif t == 4 then                           -- SCALE_TO_WIDTH
		local mul = bx / width
		sx, sy = sx * mul, sy * mul
	elseif t == 5 then                           -- SCALE_TO_HEIGHT
		local mul = by / height
		sx, sy = sx * mul, sy * mul
	elseif t == 1 then                           -- STRETCH
		sx = (sx < 0) and -(bx / cw) or (bx / cw)
		sy = (sy < 0) and -(by / ch) or (by / ch)
	end
	return sx, sy
end

-- 获取场景项“渲染真实缩放 + 锚点偏移”：
--   默认（bounds=无 且 对齐=左上）→ 直接返回 get_scale 与 (0,0)，与原公式完全一致
--   否则按 OBS obs-scene.c 的 calculate_bounds_data / add_alignment 复刻
-- 返回 nil 表示读取失败（调用方回退原值）
local function get_item_render_transform(item)
	local sc = get_item_scale(item)
	local crop = get_item_crop(item)
	if sc == nil or crop == nil then
		return nil
	end
	local align = 0
	if obs.obs_sceneitem_get_alignment ~= nil then
		align = obs.obs_sceneitem_get_alignment(item) or 0
	end
	local btype = 0
	if obs.obs_sceneitem_get_bounds_type ~= nil then
		btype = obs.obs_sceneitem_get_bounds_type(item) or 0
	end
	if btype == 0 and align == 5 then            -- 默认路径（左上对齐、无边界）：零改动
		return sc.x, sc.y, 0, 0
	end

	local src = obs.obs_sceneitem_get_source(item)
	local w = obs.obs_source_get_width(src)
	local h = obs.obs_source_get_height(src)
	if w == 0 then w = obs.obs_source_get_base_width(src) end
	if h == 0 then h = obs.obs_source_get_base_height(src) end
	local cw = w - crop.left - crop.right
	local ch = h - crop.top - crop.bottom
	if cw <= 0 or ch <= 0 then
		return sc.x, sc.y, 0, 0
	end

	local sx, sy = sc.x, sc.y
	local ox, oy = 0, 0
	local fw, fh = cw * math.abs(sx), ch * math.abs(sy)
	if btype ~= 0 and obs.obs_sceneitem_get_bounds ~= nil then
		local bounds = read_struct(obs.obs_sceneitem_get_bounds, item, obs.vec2)
		if bounds ~= nil and bounds.x > 0 and bounds.y > 0 then
			sx, sy = bounds_effective_scale(cw, ch, sx, sy, bounds.x, bounds.y, btype)
			fw, fh = bounds.x, bounds.y           -- bounds 模式下显示尺寸 = bounds
			-- bounds_align 对锚点的修正（C: add_alignment(origin, bounds_align, -width_diff, -height_diff)）
			local wdiff = bounds.x - math.abs(cw * sx)
			local hdiff = bounds.y - math.abs(ch * sy)
			local balign = 0
			if obs.obs_sceneitem_get_bounds_alignment ~= nil then
				balign = obs.obs_sceneitem_get_bounds_alignment(item) or 0
			end
			ox, oy = add_alignment_offset(ox, oy, balign, -math.floor(wdiff), -math.floor(hdiff))
		end
	end
	-- 项自身对齐对锚点的修正（draw_transform: translate(-origin) → 锚点 = pos − origin）
	ox, oy = add_alignment_offset(ox, oy, align, math.floor(fw), math.floor(fh))
	return sx, sy, ox, oy
end

-- 已有的裁剪滤镜会改变画面起点，这里算出偏移量
local function get_filter_offset(src)
	local dx, dy = 0, 0
	local ok, filters = pcall(obs.obs_source_enum_filters, src)
	if ok and type(filters) == "table" then
		for _, f in ipairs(filters) do
			if obs.obs_source_get_id(f) == "crop_filter" then
				local s = obs.obs_source_get_settings(f)
				if s ~= nil then
					if not obs.obs_data_get_bool(s, "relative") then
						dx = dx + obs.obs_data_get_int(s, "left")
						dy = dy + obs.obs_data_get_int(s, "top")
					end
					obs.obs_data_release(s)
				end
			end
		end
	end
	return dx, dy
end

-- 从“显示器捕获”属性里读出 monitor_id，并解析名称中的 "@ x,y"
-- OBS 的名称格式串是 "%s: %dx%d @ %d,%d"
local function parse_display_origin(src)
	local x, y, dev = nil, nil, nil
	local props = obs.obs_source_properties(src)
	if props == nil then
		return nil, nil, nil
	end

	local prop = obs.obs_properties_get(props, "monitor_id")
	if prop == nil then
		obs.obs_properties_destroy(props)
		return nil, nil, nil
	end

	local settings = obs.obs_source_get_settings(src)
	if settings ~= nil then
		local str_val = obs.obs_data_get_string(settings, "monitor_id")
		local int_val = obs.obs_data_get_int(settings, "monitor_id")
		dev = str_val

		local count = obs.obs_property_list_item_count(prop)
		for i = 0, count do
			local name = obs.obs_property_list_item_name(prop, i)
			if name ~= nil then
				local hit = false
				if str_val ~= nil and str_val ~= "" then
					hit = (obs.obs_property_list_item_string(prop, i) == str_val)
				else
					hit = (obs.obs_property_list_item_int(prop, i) == int_val)
				end
				if hit then
					dev = obs.obs_property_list_item_string(prop, i) or dev
					local nx, ny = name:match("@%s*(-?%d+)%s*,%s*(-?%d+)")
					if nx == nil then
						nx, ny = name:match("(-?%d+)%s*,%s*(-?%d+)")
					end
					if nx ~= nil then
						x = tonumber(nx)
						y = tonumber(ny)
					end
					break
				end
			end
		end
		obs.obs_data_release(settings)
	end

	obs.obs_properties_destroy(props)
	return x, y, dev
end

-- 计算“屏幕坐标 -> 源坐标”的原点（多显示器下很关键）
local function get_monitor_origin(src)
	-- 手动输入 X/Y
	if origin_mode == 2 then
		return origin_x, origin_y
	end

	local mons = get_monitors()

	-- 指定某一台显示器
	if origin_mode == 1 then
		local m = mons[monitor_index + 1]
		if m ~= nil then
			log(string.format("使用指定显示器 %s 的原点：(%d, %d)", m.device, m.left, m.top))
			return m.left, m.top
		end
		warn("指定的显示器不存在，改用手动输入的原点")
		return origin_x, origin_y
	end

	-- 自动识别：必须是显示器捕获
	if obs.obs_source_get_unversioned_id(src) ~= "monitor_capture" then
		warn("所选源不是“显示器捕获”，请改用“指定显示器”或“手动输入”")
		return origin_x, origin_y
	end

	-- 1) 属性名称里的 "@ x,y"
	local x, y, dev = parse_display_origin(src)
	if x ~= nil then
		log(string.format("自动识别监视器原点：(%d, %d)", x, y))
		return x, y
	end

	-- 2) 用 monitor_id 匹配设备名（例如 \\.\DISPLAY2）
	if dev ~= nil and dev ~= "" then
		local dl = dev:lower()
		for _, m in ipairs(mons) do
			local md = (m.device or ""):lower()
			if md ~= "" and (md:find(dl, 1, true) or dl:find(md, 1, true)) then
				log(string.format("按设备名匹配到 %s，原点：(%d, %d)", m.device, m.left, m.top))
				return m.left, m.top
			end
		end
	end

	-- 3) 用分辨率匹配（只在唯一匹配时采用）
	local bw = obs.obs_source_get_base_width(src)
	local bh = obs.obs_source_get_base_height(src)
	local found, hits = nil, 0
	for _, m in ipairs(mons) do
		if m.width == bw and m.height == bh then
			found = m
			hits = hits + 1
		end
	end
	if hits == 1 and found ~= nil then
		log(string.format("按分辨率匹配到 %s，原点：(%d, %d)", found.device, found.left, found.top))
		return found.left, found.top
	end

	-- 4) 只有一台显示器
	if #mons == 1 then
		log(string.format("系统只有一台显示器，原点：(%d, %d)", mons[1].left, mons[1].top))
		return mons[1].left, mons[1].top
	end

	warn("无法自动识别监视器原点，请把“鼠标原点识别方式”改成“指定显示器”")
	return origin_x, origin_y
end

-- 自动选择当前场景里的显示器捕获源
local function find_auto_source(scene)
	local sources = obs.obs_enum_sources()
	if sources == nil then
		return nil
	end
	local found = nil
	for _, s in ipairs(sources) do
		if obs.obs_source_get_unversioned_id(s) == "monitor_capture" then
			local name = obs.obs_source_get_name(s)
			if obs.obs_scene_find_source(scene, name) ~= nil then
				found = name
				break
			end
		end
	end
	obs.source_list_release(sources)
	return found
end

-- 取当前放大目标的场景项（每次现取，避免持有失效指针）
local function get_item()
	if held_scene == nil or eff_name == nil then
		return nil
	end
	local scene = obs.obs_scene_from_source(held_scene)
	if scene == nil then
		return nil
	end
	return obs.obs_scene_find_source(scene, eff_name)
end

-- ------------------------------------------------------------
-- 计时器与每帧逻辑
-- ------------------------------------------------------------
local function stop_timer()
	if not timer_on then
		return
	end
	timer_on = false
	obs.timer_remove(on_tick)
	last_tick = nil
end

-- 结束放大并把画面还原
local function finish_zoom()
	if held_scene == nil and state == STATE_NONE then
		return
	end

	local item = get_item()
	if item ~= nil then
		if orig_crop ~= nil then
			tmp_crop.left   = orig_crop.left
			tmp_crop.top    = orig_crop.top
			tmp_crop.right  = orig_crop.right
			tmp_crop.bottom = orig_crop.bottom
			obs.obs_sceneitem_set_crop(item, tmp_crop)
		end
		if orig_scale ~= nil then
			tmp_scale.x = orig_scale.x
			tmp_scale.y = orig_scale.y
			obs.obs_sceneitem_set_scale(item, tmp_scale)
		end
		if orig_filter ~= nil then
			obs.obs_sceneitem_set_scale_filter(item, orig_filter)
		end
		log("已还原画面")
	else
		warn("还原时找不到源：" .. tostring(eff_name))
	end

	if held_scene ~= nil then
		obs.obs_source_release(held_scene)
		held_scene = nil
	end

	-- 虚拟光标（仅放大期间）：恢复真光标捕获、隐藏虚拟光标
	if fake_cursor ==1 then
		fake_cursor_capture_restore_all()
		fake_cursor_set_shown(false)
	end

	eff_name    = nil
	orig_scale  = nil
	orig_crop   = nil
	orig_filter = nil
	state       = STATE_NONE
	ind_wanted  = false
	wire_wanted = false
	-- 悬浮窗口若还在、或全程虚拟光标常驻 → 交给 on_tick 处理后再停表
	if ind_hwnd == nil and wire_hwnd == nil and fake_cursor ~=2 then
		stop_timer()
	end
end

-- 把当前状态写到场景项上
local function apply()
	local item = get_item()
	if item == nil then
		return false
	end

	local vis_w = math.floor(vis_w0 / zc + 0.5)
	local vis_h = math.floor(vis_h0 / zc + 0.5)
	if vis_w < 1 then vis_w = 1 end
	if vis_h < 1 then vis_h = 1 end

	local ix = math.floor(center.x - vis_w / 2 + 0.5)
	local iy = math.floor(center.y - vis_h / 2 + 0.5)
	local ux, uy = ix, iy

	-- 不超出原始可见区域（这样不会露出被裁掉的内容）
	local max_ix = vis_x0 + vis_w0 - vis_w
	local max_iy = vis_y0 + vis_h0 - vis_h
	if max_ix < vis_x0 then max_ix = vis_x0 end
	if max_iy < vis_y0 then max_iy = vis_y0 end
	ix = clamp(vis_x0, max_ix, ix)
	iy = clamp(vis_y0, max_iy, iy)

	-- 视图是否被压在屏幕边缘（相机想跟但被边界挡住）
	out_clamped = (ix ~= ux) or (iy ~= uy)

	-- 记录本帧可视区域（供放大范围线框换算屏幕位置）
	out_ix, out_iy, out_vw, out_vh = ix, iy, vis_w, vis_h

	tmp_crop.left   = ix
	tmp_crop.top    = iy
	tmp_crop.right  = base_w - ix - vis_w
	tmp_crop.bottom = base_h - iy - vis_h

	-- 显示区域大小 = vis_w * scale，与放大前保持一致
	tmp_scale.x = orig_scale.x * zc
	tmp_scale.y = orig_scale.y * zc

	obs.obs_sceneitem_set_crop(item, tmp_crop)
	obs.obs_sceneitem_set_scale(item, tmp_scale)
	return true
end

-- ------------------------------------------------------------
-- 悬浮 HUD 窗口：指示器与放大线框共用的样式与窗口类
-- （创建 / 绘制 / 销毁只在 on_tick 里调用，保证与窗口同一线程）
-- ------------------------------------------------------------
local WS_HUD_STYLE = 0x80000000              -- WS_POPUP
local WS_HUD_EX    = 0x00000008 + 0x00000080 -- WS_EX_TOPMOST + WS_EX_TOOLWINDOW
	+ 0x00000020 + 0x08000000                 -- WS_EX_TRANSPARENT + WS_EX_NOACTIVATE（点击穿透、不抢焦点）

-- 注册悬浮窗口类（指示器与线框共用，只注册一次）
local function ensure_window_class()
	if ind_class_ready then
		return
	end
	local wc = ffi.new("OBS_ZOOM_I_WNDCLASSEX")
	wc.cbSize        = ffi.sizeof("OBS_ZOOM_I_WNDCLASSEX")
	-- 不设 CS_DROPSHADOW：系统阴影画在窗口表面之外，不受
	-- WDA_EXCLUDEFROMCAPTURE 保护，会漏进录制画面（窗口被排除、阴影却录得到）。
	-- 边缘定义改用窗口内自绘的 1px 描边（属于窗口内容，同样不会被录到）。
	wc.style         = 0
	-- 类名拼上 style：窗口类在进程内一旦注册，样式就改不了了。重载脚本
	-- 不会重启 OBS，旧版样式的同名类还在进程里，同名注册会失败（1410）
	-- 却被当成“已存在”接受，旧的阴影样式就一直生效（GetClassInfoA 可实证）。
	-- 把 style 拼进类名，样式一变就自动注册新类，无需重启 OBS。
	ind_class_name = utf16(string.format("ZoomToMouseIndicatorWnd_%x", wc.style))
	wc.hInstance     = k32.GetModuleHandleW(nil)
	wc.hCursor       = user32.LoadCursorW(nil, ffi.cast("const wchar_t *", 32512))  -- IDC_ARROW
	wc.lpszClassName = ind_class_name
	-- 窗口过程用系统的 DefWindowProcW：不注册 Lua 回调，卸载绝无崩溃风险
	local okw, wnd = pcall(ffi.cast, "OBS_ZOOM_I_WNDPROC", user32.DefWindowProcW)
	if okw then
		wc.lpfnWndProc = wnd
	else
		wc.lpfnWndProc = user32.DefWindowProcW
	end
	local atom = user32.RegisterClassExW(wc)
	if atom == 0 and k32.GetLastError() ~= 1410 then          -- 1410 = 类已存在
		error("RegisterClassExW 失败，错误码 " .. k32.GetLastError())
	end
	ind_class_ready = true
end

-- ------------------------------------------------------------
-- 悬浮状态指示器：实现
-- ------------------------------------------------------------
local function build_indicator_text()
	if state == STATE_OUT then
		return string.format("还原 ×%.1f", zc)
	end
	return string.format("放大 ×%.1f", zc)
end

local function release_indicator_gdi()
	if ind_font ~= nil then
		gdi32.DeleteObject(ind_font)
		ind_font = nil
	end
	if ind_brush_bg ~= nil then
		gdi32.DeleteObject(ind_brush_bg)
		ind_brush_bg = nil
	end
	if ind_brush_bar ~= nil then
		gdi32.DeleteObject(ind_brush_bar)
		ind_brush_bar = nil
	end
	if ind_brush_line ~= nil then
		gdi32.DeleteObject(ind_brush_line)
		ind_brush_line = nil
	end
end

-- 重绘窗口内容 + 泵掉本窗口队列里的消息（只取自己的 hwnd，不碰 OBS 主线程事件）
local function service_indicator(need_draw)
	if not need_draw then
		-- 即使不重绘也要泵消息，保证窗口是“好公民”
		local msg = ffi.new("OBS_ZOOM_I_MSG")
		local n = 0
		while n < 16 and user32.PeekMessageW(msg, ind_hwnd, 0, 0, 1) ~= 0 do
			user32.DispatchMessageW(msg)
			n = n + 1
		end
		return
	end

	if ind_rc_bg == nil then
		ind_rc_bg  = ffi.new("OBS_ZOOM_I_RECT")
		ind_rc_bar = ffi.new("OBS_ZOOM_I_RECT")
		ind_rc_txt = ffi.new("OBS_ZOOM_I_RECT")
		ind_rc_line = ffi.new("OBS_ZOOM_I_RECT")
	end
	ind_rc_bg.left, ind_rc_bg.top, ind_rc_bg.right, ind_rc_bg.bottom = 0, 0, ind_ww, ind_hh
	ind_rc_bar.left, ind_rc_bar.top, ind_rc_bar.right, ind_rc_bar.bottom = 0, 0, 5, ind_hh
	ind_rc_txt.left, ind_rc_txt.top, ind_rc_txt.right, ind_rc_txt.bottom = 0, 0, ind_ww, ind_hh

	local hdc = user32.GetDC(ind_hwnd)
	if hdc == nil then
		return
	end

	user32.FillRect(hdc, ind_rc_bg, ind_brush_bg)               -- 深灰底
	-- 1px 自绘描边（上 / 下 / 右；左边由琥珀色条充当）。
	-- 画在窗口内 = 属于窗口内容，同样被排除出捕获，不会像系统阴影那样漏录
	ind_rc_line.left, ind_rc_line.top, ind_rc_line.right, ind_rc_line.bottom = 0, 0, ind_ww, 1
	user32.FillRect(hdc, ind_rc_line, ind_brush_line)
	ind_rc_line.left, ind_rc_line.top, ind_rc_line.right, ind_rc_line.bottom = 0, ind_hh - 1, ind_ww, ind_hh
	user32.FillRect(hdc, ind_rc_line, ind_brush_line)
	ind_rc_line.left, ind_rc_line.top, ind_rc_line.right, ind_rc_line.bottom = ind_ww - 1, 0, ind_ww, ind_hh
	user32.FillRect(hdc, ind_rc_line, ind_brush_line)
	user32.FillRect(hdc, ind_rc_bar, ind_brush_bar)             -- 左侧琥珀色条
	if ind_font ~= nil then
		local old = gdi32.SelectObject(hdc, ind_font)
		gdi32.SetBkMode(hdc, 1)                                 -- TRANSPARENT：文字不带底色
		gdi32.SetTextColor(hdc, 0x00FFFFFF)                     -- 白色（COLORREF = 0x00BBGGRR）
		local wtxt = utf16(ind_text)
		-- DT_CENTER | DT_VCENTER | DT_SINGLELINE
		-- 注意：DT_SINGLELINE = 0x0020（0x2000 是 DT_EDITCONTROL！），
		-- DT_VCENTER 只在 DT_SINGLELINE 下才生效，写错会导致文字顶对齐
		user32.DrawTextW(hdc, wtxt, -1, ind_rc_txt, 0x0001 + 0x0004 + 0x0020)
		if old ~= nil then
			gdi32.SelectObject(hdc, old)
		end
	end
	user32.ReleaseDC(ind_hwnd, hdc)
	ind_redraw_at = now_ms() or 0
end

local function create_indicator()
	if not ind_cdef_ok then
		error("系统 FFI 不可用")
	end

	release_indicator_gdi()

	local mons = get_monitors()
	local m = mons[indicator_monitor + 1] or mons[1]
	if m == nil then
		error("没有检测到任何显示器")
	end

	-- 窗口类（指示器与线框共用）
	ensure_window_class()

	-- 窗口尺寸与位置（九宫格 + 偏移）
	local ww = math.max(120, indicator_font * 7)
	local hh = indicator_font + 26
	local pos = clamp(0, 8, indicator_position)
	local col = pos % 3
	local row = math.floor(pos / 3)

	local x = m.left
	if col == 1 then x = m.left + math.floor((m.width - ww) / 2)
	elseif col == 2 then x = m.left + m.width - ww end
	local y = m.top
	if row == 1 then y = m.top + math.floor((m.height - hh) / 2)
	elseif row == 2 then y = m.top + m.height - hh end
	x = x + indicator_offx
	y = y + indicator_offy

	local hwnd = user32.CreateWindowExW(WS_HUD_EX, ind_class_name, nil, WS_HUD_STYLE,
		x, y, ww, hh, nil, nil, k32.GetModuleHandleW(nil), nil)
	if hwnd == nil then
		error("CreateWindowExW 失败，错误码 " .. k32.GetLastError())
	end
	ind_hwnd       = hwnd
	ind_thread     = k32.GetCurrentThreadId()
	ind_ww, ind_hh = ww, hh
	ind_broken     = false

	-- 圆角（窗口区域归窗口所有，成功后不要再 DeleteObject）
	local rgn = gdi32.CreateRoundRectRgn(0, 0, ww + 1, hh + 1, 16, 16)
	if rgn ~= nil then
		if user32.SetWindowRgn(hwnd, rgn, 1) == 0 then
			gdi32.DeleteObject(rgn)
		end
	end

	-- 不进录制画面：WDA_EXCLUDEFROMCAPTURE（Windows 10 2004+）
	if user32.SetWindowDisplayAffinity(hwnd, 0x11) == 0 then
		warn("系统不支持把指示器排除出捕获画面，它会出现在录制里")
	end

	-- 双保险：关闭 DWM 对本窗口的非客户区渲染。若系统给无边框窗口
	-- 自动补一圈阴影，它和 CS_DROPSHADOW 一样画在窗口表面之外，
	-- 同样不受 WDA_EXCLUDEFROMCAPTURE 保护、会漏进录制
	if dwmapi ~= nil then
		local nc_off = ffi.new("int[1]", 0)                 -- DWMNCRP_DISABLED = 0
		dwmapi.DwmSetWindowAttribute(hwnd, 2, nc_off, 4)    -- DWMWA_NCRENDERING_POLICY = 2
	end

	-- GDI 资源
	if ind_face_name == nil then
		ind_face_name = utf16("Microsoft YaHei UI")
	end
	ind_font       = gdi32.CreateFontW(-indicator_font, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, ind_face_name)
	ind_brush_bg   = gdi32.CreateSolidBrush(0x001E1E1E)           -- #1E1E1E 深灰
	ind_brush_bar  = gdi32.CreateSolidBrush(0x0020B0FF)           -- #FFB020 琥珀（BGR）
	ind_brush_line = gdi32.CreateSolidBrush(0x00505050)           -- #505050 描边

	-- 隐藏窗口没有有效绘制表面（实测像素全为无效），所以显示前后各画一次：
	-- 显示前画（若生效则零闪烁），显示后再画一次（保证一定生效）
	ind_text = build_indicator_text()
	service_indicator(true)
	user32.ShowWindow(hwnd, 5)                                    -- SW_SHOW
	service_indicator(true)
end

local function destroy_indicator()
	if ind_hwnd == nil then
		return
	end
	user32.DestroyWindow(ind_hwnd)     -- 在 on_tick 里调用，必然与创建同线程
	ind_hwnd   = nil
	ind_thread = nil
	release_indicator_gdi()
end

-- 脚本卸载时兜底销毁（可能与创建不在同一线程）
local function destroy_indicator_force()
	if ind_hwnd == nil or not ind_cdef_ok then
		ind_hwnd = nil
		return
	end
	local hwnd      = ind_hwnd
	local owner     = ind_thread
	ind_hwnd   = nil
	ind_thread = nil
	release_indicator_gdi()

	if owner ~= nil and k32.GetCurrentThreadId() == owner then
		user32.DestroyWindow(hwnd)       -- 同线程：直接销毁
	else
		-- 跨线程：有界等待对方消息循环处理 WM_CLOSE（200ms 上限，不会卡死）。
		-- WM_CLOSE 由系统窗口过程处理，不涉及任何 Lua 回调，之后销毁也安全。
		local res = ffi.new("size_t[1]")
		if user32.SendMessageTimeoutW(hwnd, 0x0010, 0, 0, 0x0002, 200, res) == 0 then
			user32.PostMessageW(hwnd, 0x0010, 0, 0)   -- 异步兜底，对方以后泵到就销毁
		end
	end
end

-- 每拍同步一次：按需创建 / 销毁 / 重绘 / 泵消息
local function sync_indicator()
	if not ind_cdef_ok then
		return
	end

	if ind_wanted and ind_hwnd == nil and not ind_failed then
		local ok, err = pcall(create_indicator)
		if not ok then
			warn("创建状态指示器失败：" .. tostring(err))
			if ind_hwnd ~= nil then
				pcall(function() user32.DestroyWindow(ind_hwnd) end)
				ind_hwnd = nil
			end
			release_indicator_gdi()
			ind_failed = true
		end
	elseif not ind_wanted and ind_hwnd ~= nil then
		destroy_indicator()
	end

	if ind_hwnd == nil or ind_broken then
		return
	end

	-- 文字随缩放变化；变化时立即重绘，否则每 500ms 兜底重绘一次
	local txt = build_indicator_text()
	local need = (txt ~= ind_text)
	local t = now_ms()
	if not need and t ~= nil and t - ind_redraw_at >= 500 then
		need = true
	end
	if need then
		ind_text = txt
	end

	local ok, err = pcall(service_indicator, need)
	if not ok then
		ind_broken = true
		warn("状态指示器刷新出错，已停止刷新：" .. tostring(err))
	end
end

-- ------------------------------------------------------------
-- 放大范围线框：实现
-- 矩形框 = 当前正在被放大的源区域（可视区域）。显示器捕获下
-- 源坐标与物理屏幕坐标一一对应，换算到屏幕后就是“桌面上此刻
-- 被放大显示的那块地方”，随缩放中心跟随鼠标移动。
-- 窗口区域做成“回”字形（外框减内框），内部完全镂空透出桌面；
-- 同样用 WDA_EXCLUDEFROMCAPTURE 排除出录制。
-- ------------------------------------------------------------
local function create_wire()
	if not ind_cdef_ok then
		error("系统 FFI 不可用")
	end
	if wire_brush ~= nil then
		gdi32.DeleteObject(wire_brush)
		wire_brush = nil
	end
	ensure_window_class()

	-- OBS 颜色属性存储为 0xAABBGGRR（R 在低字节），与 GDI COLORREF
	-- 0x00BBGGRR 的低 3 字节完全一致，直接掩码即可
	wire_brush = gdi32.CreateSolidBrush(bit.band(wire_color, 0x00FFFFFF))

	local hwnd = user32.CreateWindowExW(WS_HUD_EX, ind_class_name, nil, WS_HUD_STYLE,
		0, 0, 16, 16, nil, nil, k32.GetModuleHandleW(nil), nil)
	if hwnd == nil then
		error("CreateWindowExW 失败，错误码 " .. k32.GetLastError())
	end
	wire_hwnd    = hwnd
	wire_thread  = k32.GetCurrentThreadId()
	wire_broken  = false
	wire_shown   = false
	wire_rc      = ffi.new("OBS_ZOOM_I_RECT")

	-- 不进录制画面：WDA_EXCLUDEFROMCAPTURE（Windows 10 2004+）
	if user32.SetWindowDisplayAffinity(hwnd, 0x11) == 0 then
		warn("系统不支持把放大线框排除出捕获画面，它会出现在录制里")
	end
	-- 双保险：关闭 DWM 对本窗口的非客户区渲染
	if dwmapi ~= nil then
		local nc_off = ffi.new("int[1]", 0)
		dwmapi.DwmSetWindowAttribute(hwnd, 2, nc_off, 4)
	end

	-- 死区圆环：独立窗口（需勾选“显示死区圆环”且死区>0），同色、同样不进录制
	if deadzone > 0 and wire_circle then
		local d = deadzone * 2
		local ch = user32.CreateWindowExW(WS_HUD_EX, ind_class_name, nil, WS_HUD_STYLE,
			0, 0, d, d, nil, nil, k32.GetModuleHandleW(nil), nil)
		if ch == nil then
			warn("创建死区圆环失败（不影响矩形线框）")
		else
			wire_c_hwnd  = ch
			wire_c_shown = false
			if user32.SetWindowDisplayAffinity(ch, 0x11) == 0 then
				warn("系统不支持把死区圆环排除出捕获画面，它会出现在录制里")
			end
			if dwmapi ~= nil then
				local nc_off = ffi.new("int[1]", 0)
				dwmapi.DwmSetWindowAttribute(ch, 2, nc_off, 4)
			end
		end
	end
end

local function destroy_wire()
	if wire_c_hwnd ~= nil then
		user32.DestroyWindow(wire_c_hwnd)
		wire_c_hwnd  = nil
		wire_c_shown = false
	end
	if wire_hwnd == nil then
		return
	end
	user32.DestroyWindow(wire_hwnd)     -- 在 on_tick 里调用，必然与创建同线程
	wire_hwnd   = nil
	wire_thread = nil
	wire_shown  = false
	wire_rc     = nil
	if wire_brush ~= nil then
		gdi32.DeleteObject(wire_brush)
		wire_brush = nil
	end
end

-- 脚本卸载时兜底销毁（可能与创建不在同一线程）
local function destroy_wire_force()
	-- 死区圆环与矩形同线程创建，用相同策略处理
	if wire_c_hwnd ~= nil then
		if not ind_cdef_ok then
			wire_c_hwnd = nil
		else
			local ch = wire_c_hwnd
			local owner = wire_thread
			wire_c_hwnd  = nil
			wire_c_shown = false
			if owner ~= nil and k32.GetCurrentThreadId() == owner then
				user32.DestroyWindow(ch)
			else
				local res = ffi.new("size_t[1]")
				if user32.SendMessageTimeoutW(ch, 0x0010, 0, 0, 0x0002, 200, res) == 0 then
					user32.PostMessageW(ch, 0x0010, 0, 0)
				end
			end
		end
	end
	if wire_hwnd == nil or not ind_cdef_ok then
		wire_hwnd = nil
		return
	end
	local hwnd  = wire_hwnd
	local owner = wire_thread
	wire_hwnd   = nil
	wire_thread = nil
	if wire_brush ~= nil then
		gdi32.DeleteObject(wire_brush)
		wire_brush = nil
	end
	if owner ~= nil and k32.GetCurrentThreadId() == owner then
		user32.DestroyWindow(hwnd)       -- 同线程：直接销毁
	else
		-- 跨线程：有界等待对方消息循环处理 WM_CLOSE（走系统窗口过程，无 Lua 回调）
		local res = ffi.new("size_t[1]")
		if user32.SendMessageTimeoutW(hwnd, 0x0010, 0, 0, 0x0002, 200, res) == 0 then
			user32.PostMessageW(hwnd, 0x0010, 0, 0)
		end
	end
end

-- 每拍同步：按需创建 / 销毁
local function sync_wire()
	if not ind_cdef_ok then
		return
	end
	if wire_wanted and wire_hwnd == nil and not wire_failed then
		local ok, err = pcall(create_wire)
		if not ok then
			warn("创建放大线框失败：" .. tostring(err))
			if wire_c_hwnd ~= nil then
				pcall(function() user32.DestroyWindow(wire_c_hwnd) end)
				wire_c_hwnd  = nil
				wire_c_shown = false
			end
			if wire_hwnd ~= nil then
				pcall(function() user32.DestroyWindow(wire_hwnd) end)
				wire_hwnd = nil
			end
			if wire_brush ~= nil then
				gdi32.DeleteObject(wire_brush)
				wire_brush = nil
			end
			wire_failed = true
		end
	elseif not wire_wanted and wire_hwnd ~= nil then
		destroy_wire()
	end
end

-- 死区圆环：以可视区域中心为圆心、死区半径为半径的环形窗口
local function update_wire_circle()
	if wire_c_hwnd == nil or not ind_cdef_ok or wire_rc == nil then
		return
	end
	local r = deadzone
	if r < 2 then
		return
	end
	local d = r * 2
	-- 圆心 = 可视区域（相机）中心的屏幕坐标
	local cx = out_ix + out_vw / 2 + mon_x + filter_dx
	local cy = out_iy + out_vh / 2 + mon_y + filter_dy
	local x = math.floor(cx - r)
	local y = math.floor(cy - r)

	user32.SetWindowPos(wire_c_hwnd, nil, x, y, d, d,
		0x0004 + 0x0008 + 0x0010)   -- SWP_NOZORDER | SWP_NOREDRAW | SWP_NOACTIVATE

	-- 环形区域：外圆 - 内圆（同心圆 → 环宽均匀）
	local t = 3                      -- 环宽（像素）
	if d <= t * 2 + 2 then
		t = 1
	end
	local outer = gdi32.CreateEllipticRgn(0, 0, d, d)
	local inner = gdi32.CreateEllipticRgn(t, t, d - t, d - t)
	gdi32.CombineRgn(outer, outer, inner, 4)   -- RGN_DIFF
	gdi32.DeleteObject(inner)
	if user32.SetWindowRgn(wire_c_hwnd, outer, 0) == 0 then
		gdi32.DeleteObject(outer)
	end

	-- 首帧先显示再绘制（隐藏窗口没有有效绘制表面）
	if not wire_c_shown then
		user32.ShowWindow(wire_c_hwnd, 5)
		wire_c_shown = true
	end

	local hdc = user32.GetDC(wire_c_hwnd)
	if hdc ~= nil then
		wire_rc.left, wire_rc.top, wire_rc.right, wire_rc.bottom = 0, 0, d, d
		user32.FillRect(hdc, wire_rc, wire_brush)
		user32.ReleaseDC(wire_c_hwnd, hdc)
	end

	local msg = ffi.new("OBS_ZOOM_I_MSG")
	local n = 0
	while n < 16 and user32.PeekMessageW(msg, wire_c_hwnd, 0, 0, 1) ~= 0 do
		user32.DispatchMessageW(msg)
		n = n + 1
	end
end

-- 每帧更新线框位置 / 尺寸 / 颜色（窗口本身即线框：区域镂空）
local function update_wire()
	if wire_hwnd == nil or not ind_cdef_ok or wire_broken or wire_rc == nil then
		return
	end

	-- 死区圆环（独立容错：圆环出错只隐藏它自己，不影响矩形线框）
	if wire_c_hwnd ~= nil then
		local okc, errc = pcall(update_wire_circle)
		if not okc then
			warn("死区圆环刷新出错，已隐藏：" .. tostring(errc))
			pcall(function() user32.DestroyWindow(wire_c_hwnd) end)
			wire_c_hwnd  = nil
			wire_c_shown = false
		end
	end

	local w, h = out_vw, out_vh
	if w < 8 or h < 8 then
		return
	end
	local x = out_ix + mon_x + filter_dx
	local y = out_iy + mon_y + filter_dy

	local ok, err = pcall(function()
		-- 移动 + 改尺寸（NOREDRAW：内容由我们自己画，避免闪烁）
		user32.SetWindowPos(wire_hwnd, nil, x, y, w, h,
			0x0004 + 0x0008 + 0x0010)   -- SWP_NOZORDER | SWP_NOREDRAW | SWP_NOACTIVATE

		-- “回”字形区域：外框 - 内框 → 内部完全镂空，桌面直接透出
		local t = 3                      -- 边框厚度（像素）
		if w <= t * 2 or h <= t * 2 then
			t = 1
		end
		local outer = gdi32.CreateRectRgn(0, 0, w, h)
		local inner = gdi32.CreateRectRgn(t, t, w - t, h - t)
		gdi32.CombineRgn(outer, outer, inner, 4)   -- RGN_DIFF：外框减内框
		gdi32.DeleteObject(inner)
		if user32.SetWindowRgn(wire_hwnd, outer, 0) == 0 then
			gdi32.DeleteObject(outer)
		end

		-- 首帧先显示再绘制：隐藏窗口没有有效绘制表面，画了也白画
		if not wire_shown then
			user32.ShowWindow(wire_hwnd, 5)   -- SW_SHOW
			wire_shown = true
		end

		-- 填色（区域裁剪后只有边框像素可见）
		local hdc = user32.GetDC(wire_hwnd)
		if hdc ~= nil then
			wire_rc.left, wire_rc.top, wire_rc.right, wire_rc.bottom = 0, 0, w, h
			user32.FillRect(hdc, wire_rc, wire_brush)
			user32.ReleaseDC(wire_hwnd, hdc)
		end

		-- 泵本窗口消息（只取自己的 hwnd，不碰 OBS 主线程事件）
		local msg = ffi.new("OBS_ZOOM_I_MSG")
		local n = 0
		while n < 16 and user32.PeekMessageW(msg, wire_hwnd, 0, 0, 1) ~= 0 do
			user32.DispatchMessageW(msg)
			n = n + 1
		end
	end)
	if not ok then
		wire_broken = true
		warn("放大线框刷新出错，已停止：" .. tostring(err))
	end
end

-- ============================================================
-- 虚拟光标：真光标不进录制（capture_cursor 关闭），由脚本生成的虚拟光标替代
--
-- 位置规则：
--   1. 目标 = 真光标经“场景项变换 pos + (src−crop)×scale”映射到画布的位置，
--      放大期间用 follow_smooth 平滑收敛过去（最终停在真实位置）
--   2. 放大期间目标钳制在“可视区域中心 ± 死区半径”的圆内
--      （与放大线框画的死区圆环是同一个圆）；非放大时不钳制
--   3. 形态/显隐实时取自 GetCursorInfo（指针、手形等任意形态自动跟随）
--   4. 点击（左/右键按下沿）触发 260ms 的 Q 弹跳动（复用 ease 曲线）
-- ============================================================

-- 关闭 / 恢复某源的“捕获鼠标”（记录原值，恢复时写回）
local function fake_cursor_capture_set(src, off)
	if src == nil then
		return
	end
	local name = obs.obs_source_get_name(src)
	if name == nil then
		return
	end
	if off then
		if fake_cap_off[name] ~= nil then
			return                      -- 已记录过（保留最早的原值）
		end
		local s = obs.obs_source_get_settings(src)
		if s == nil then
			return
		end
		local orig = obs.obs_data_get_bool(s, "capture_cursor")
		obs.obs_data_release(s)
		fake_cap_off[name] = orig
		local d = obs.obs_data_create()
		obs.obs_data_set_bool(d, "capture_cursor", false)
		obs.obs_source_update(src, d)
		obs.obs_data_release(d)
	end
end

-- 恢复所有被本脚本关掉的 capture_cursor
fake_cursor_capture_restore_all = function()
	for name, orig in pairs(fake_cap_off) do
		local s = obs.obs_get_source_by_name(name)
		if s ~= nil then
			local d = obs.obs_data_create()
			obs.obs_data_set_bool(d, "capture_cursor", orig)
			obs.obs_source_update(s, d)
			obs.obs_data_release(d)
			obs.obs_source_release(s)
		end
	end
	fake_cap_off = {}
end

-- 解析并缓存光标映射所需的监视器原点与目标源名
-- （脚本设置变化、场景切换时刷新；放大开始时直接赋值）
local function refresh_cursor_origin(capture_off)
	local scene_src = obs.obs_frontend_get_current_scene()
	if scene_src == nil then
		return
	end
	local scene = obs.obs_scene_from_source(scene_src)
	local name = source_name
	local item = nil
	if scene ~= nil then
		if name == nil or name == "" then
			name = find_auto_source(scene)
		end
		if name ~= nil and name ~= "" then
			item = obs.obs_scene_find_source(scene, name)
		end
	end
	if item ~= nil then
		local src = obs.obs_sceneitem_get_source(item)
		cur_ox, cur_oy = get_monitor_origin(src)
		cur_fdx, cur_fdy = get_filter_offset(src)
		cur_target_name = name
		if capture_off then
			fake_cursor_capture_set(src, true)
		end
	end
	obs.obs_source_release(scene_src)
end

-- ---------- 光标图标导出（GetIconInfo → 位图合成 → TGA） ----------

-- 临时目录（宽字符路径，兼容非 ASCII 用户名）
local fake_temp_w, fake_temp_len = nil, 0
local function fake_temp_dir_w()
	if fake_temp_w ~= nil then
		return fake_temp_w
	end
	local buf = ffi.new("wchar_t[?]", 512)
	local n = tonumber(k32.GetTempPathW(512, buf)) or 0
	if n <=0 or n >=512 then
		return nil
	end
	fake_temp_w = buf
	fake_temp_len = n          -- 含结尾反斜杠
	return fake_temp_w
end

-- 宽字符 → UTF-8（给 obs_data 的 file 设置用）
local function from_utf16(w)
	local bytes = {}
	local i =0
	while i <512 do
		local c = tonumber(w[i])
		if c == nil or c ==0 then break end
		if c <0x80 then
			bytes[#bytes +1] = string.char(c)
		elseif c <0x800 then
			bytes[#bytes +1] = string.char(0xC0 + math.floor(c /0x40),0x80 + c %0x40)
		elseif c <0xD800 or c >=0xE000 then
			bytes[#bytes +1] = string.char(0xE0 + math.floor(c /0x1000),
				0x80 + math.floor(c /0x40) %0x40,0x80 + c %0x40)
		else
			local c2 = tonumber(w[i +1]) or 0
			i = i +1
			local cp =0x10000 + (c -0xD800) *0x400 + (c2 -0xDC00)
			bytes[#bytes +1] = string.char(0xF0 + math.floor(cp /0x40000),
				0x80 + math.floor(cp /0x1000) %0x40,
				0x80 + math.floor(cp /0x40) %0x40,0x80 + cp %0x40)
		end
		i = i +1
	end
	return table.concat(bytes)
end

-- 双文件交替写入（文件名变化才能强制图像源重新加载）
local function fake_cursor_file_w()
	local dir = fake_temp_dir_w()
	if dir == nil then return nil, nil end
	local name = "ztm_cursor.tga"
	local out = ffi.new("wchar_t[?]", fake_temp_len + #name +1)
	for i =0, fake_temp_len -1 do
		out[i] = dir[i]
	end
	for i =1, #name do
		out[fake_temp_len + i -1] = name:byte(i)
	end
	out[fake_temp_len + #name] =0
	return out, from_utf16(out)
end

local INVALID_HANDLE = ffi.cast("void *", -1)
local function write_file_w(path_w, data)
	local h = k32.CreateFileW(path_w,0x40000000,0, nil,2,0, nil)  -- GENERIC_WRITE, CREATE_ALWAYS
	if h == nil or h == INVALID_HANDLE then
		return false
	end
	local written = ffi.new("unsigned int[1]")
	local ok = k32.WriteFile(h, data, #data, written, nil) ~=0
	k32.CloseHandle(h)
	return ok and tonumber(written[0]) == #data
end

-- 读位图为“顶部向下、32bpp”缓冲（GetDIBits 会做格式转换）
local function fake_read_bits(hbm, rw, rh)
	local hdc = user32.GetDC(nil)
	if hdc == nil then return nil end
	local info = ffi.new("unsigned char[64]")
	local ih = ffi.cast("OBS_ZOOM_I_BMIH *", info)
	ih.biSize = ffi.sizeof("OBS_ZOOM_I_BMIH")
	ih.biWidth = rw
	ih.biHeight = -rh              -- 负数 = 顶部向下
	ih.biPlanes =1
	ih.biBitCount =32
	ih.biCompression =0
	local buf = ffi.new("unsigned char[?]", rw * rh *4)
	local r = gdi32.GetDIBits(hdc, hbm,0, rh, buf, info,0)
	user32.ReleaseDC(nil, hdc)
	if r ==0 then return nil end
	return buf
end

-- 导出核心（不含位图释放，由外层统一释放）
local function fake_cursor_export_inner(icon)
	local w, h, mono =0,0,false
	local color_bpp = nil
	local bmp = ffi.new("OBS_ZOOM_I_BITMAP")
	if icon.hbmColor ~= nil then
		gdi32.GetObjectW(icon.hbmColor, ffi.sizeof("OBS_ZOOM_I_BITMAP"), bmp)
		w, h = tonumber(bmp.bmWidth), tonumber(bmp.bmHeight)
		color_bpp = tonumber(bmp.bmBitsPixel)
	else
		gdi32.GetObjectW(icon.hbmMask, ffi.sizeof("OBS_ZOOM_I_BITMAP"), bmp)
		w = tonumber(bmp.bmWidth)
		h = math.floor((tonumber(bmp.bmHeight) or 0) /2)
		mono = true
	end
	if w == nil or h == nil or w <1 or h <1 or w >256 or h >256 then
		return false
	end

	local color_buf, mask_buf
	if not mono then
		color_buf = fake_read_bits(icon.hbmColor, w, h)
		mask_buf = fake_read_bits(icon.hbmMask, w, h)
	else
		mask_buf = fake_read_bits(icon.hbmMask, w, h *2)  -- 上半=XOR 色，下半=AND
	end
	if (not mono and color_buf == nil) or mask_buf == nil then
		return false
	end

	-- 合成 BGRA（alpha：彩色光标用其 alpha 通道，再叠加 AND 掩码的透明）
	local out = ffi.new("unsigned char[?]", w * h *4)
	local use_color_alpha = (not mono) and color_bpp ~= nil and color_bpp >=32
	for y =0, h -1 do
		for x =0, w -1 do
			local o = (y * w + x) *4
			local b, g, r, a =0,0,0,255
			if not mono then
				if color_buf ~= nil then
					b = color_buf[o]
					g = color_buf[o +1]
					r = color_buf[o +2]
					if use_color_alpha then
						a = color_buf[o +3]
					end
				end
				-- AND 掩码转成黑白后：白 = 透明
				if mask_buf ~= nil and mask_buf[o] >128 then
					a =0
				end
			else
				local xo = (y * w + x) *4                 -- 上半：XOR（定义黑白）
				local ao = ((h + y) * w + x) *4           -- 下半：AND（定义透明）
				if mask_buf[ao] >128 then
					a =0
				elseif mask_buf[xo] >128 then
					r, g, b =255,255,255
				end
			end
			out[o] = b
			out[o +1] = g
			out[o +2] = r
			out[o +3] = a
		end
	end

	-- 写 TGA（未压缩32位真彩、左上原点；固定单文件，之后不再重载）
	local path_w, path_u8 = fake_cursor_file_w()
	if path_w == nil then
		return false
	end
	local hdr = string.char(
		0,0,2,0,0,0,0,0,0,0,0,0,
		bit.band(w,0xFF), bit.band(bit.rshift(w,8),0xFF),
		bit.band(h,0xFF), bit.band(bit.rshift(h,8),0xFF),
		32,0x28)
	if not write_file_w(path_w, hdr .. ffi.string(out, w * h *4)) then
		return false
	end

	fake_hot_x = tonumber(icon.xHotspot) or 0
	fake_hot_y = tonumber(icon.yHotspot) or 0
	fake_w, fake_h = w, h
	fake_last_file = path_u8
	return true
end

-- 导出当前光标图标 → TGA（双文件交替）
local function fake_cursor_export(hcursor)
	local icon = ffi.new("OBS_ZOOM_I_ICONINFO")
	if user32.GetIconInfo(hcursor, icon) ==0 then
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

-- ---------- 点击 Q 弹跳动（复用 ease 曲线） ----------
local function bounce_scale(p)
	if p <0.25 then
		return 1 + (0.70 -1) * ease(p /0.25,4)                       -- 压扁
	elseif p <0.6 then
		return 0.70 + (1.18 -0.70) * ease((p -0.25) /0.35,3)         -- 回弹过冲
	else
		return 1.18 + (1.0 -1.18) * ease((p -0.6) /0.4,3)            -- 回落
	end
end

local function bounce_hop(p)
	return -0.22 * math.sin(math.pi * math.min(p /0.7,1))
end

-- 查找虚拟光标场景项（优先记录的场景，兜底当前场景）
local function fake_cursor_find_item()
	if fake_src == nil then
		return nil
	end
	local s2 = nil
	if obs.obs_frontend_get_scene_by_name ~= nil and fake_scene_name ~= nil then
		s2 = obs.obs_frontend_get_scene_by_name(fake_scene_name)
	end
	local scene = nil
	if s2 ~= nil then
		scene = obs.obs_scene_from_source(s2)
	end
	local item = nil
	if scene ~= nil then
		item = obs.obs_scene_find_source(scene, fake_name)
	end
	if item == nil and s2 == nil then
		s2 = obs.obs_frontend_get_current_scene()
		if s2 ~= nil then
			scene = obs.obs_scene_from_source(s2)
			if scene ~= nil then
				item = obs.obs_scene_find_source(scene, fake_name)
			end
		end
	end
	if s2 ~= nil then
		obs.obs_source_release(s2)
	end
	return item
end

-- 设置虚拟光标项可见性（带防抖；未给 item 时自行查找）
fake_cursor_set_shown = function(v, item)
	if fake_shown == v then
		return
	end
	fake_shown = v
	if fake_src == nil then
		return
	end
	if item == nil then
		item = fake_cursor_find_item()
	end
	if item ~= nil then
		obs.obs_sceneitem_set_visible(item, v)
	end
end

-- 虚拟光标死区钳制：
--   视图被压在屏幕边缘（相机无法再跟随）→ 直接用真实光标位置，否则光标
--   会永远卡在圆边上出不来；否则钳制到“中心 ± 半径”的圆内（与相机死区一致）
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

-- 每帧更新虚拟光标（on_tick 调用）
local function update_fake_cursor()
	if fake_cursor ==0 then
		return
	end

	-- 自己的时间步（弹跳 / 平滑用）
	local now = now_ms()
	local dt = TICK_MS
	if fake_last_ms ~= nil and now ~= nil then
		dt = now - fake_last_ms
		if dt <1 then dt =1 end
		if dt >100 then dt =100 end
	end
	fake_last_ms = now

	-- 1) 真光标状态：显隐 + 形态 + 屏幕位置
	local ci = ffi.new("OBS_ZOOM_I_CURSORINFO")
	ci.cbSize = ffi.sizeof("OBS_ZOOM_I_CURSORINFO")
	local okc = user32.GetCursorInfo(ci) ~=0
	if not okc or bit.band(ci.flags,0x1) ==0 then     -- CURSOR_SHOWING =1
		fake_cursor_set_shown(false)
		return
	end
	if ci.hCursor == nil then
		fake_cursor_set_shown(false)
		return
	end

	-- 2) 源不存在时：导出一次“默认箭头”光标并创建图像源。
	--    固定形态、之后永不重载 —— 消除换图空帧与热点切换造成的抖动
	if fake_src == nil then
		local arrow = user32.LoadCursorW(nil, ffi.cast("const wchar_t *",32512))  -- IDC_ARROW
		if arrow == nil or not fake_cursor_export(arrow) then
			return                                   -- 导出失败，下帧重试
		end
		local s = obs.obs_data_create()
		obs.obs_data_set_string(s, "file", fake_last_file)
		fake_src = obs.obs_source_create("image_source", fake_name, s, nil)
		obs.obs_data_release(s)
		if fake_src == nil then
			warn("虚拟光标：创建图像源失败")
			return
		end
	end

	-- 目标源尚未解析（如启动时场景未就绪）→ 每秒自愈重试一次
	if cur_target_name == nil then
		if fake_origin_retry_ms == nil or now == nil or now - fake_origin_retry_ms >1000 then
			fake_origin_retry_ms = now
			refresh_cursor_origin(true)
		end
	end

	-- 3) 当前场景：目标显示器项（取变换）+ 虚拟光标项（摆放）
	local scene_src = obs.obs_frontend_get_current_scene()
	if scene_src == nil then
		return
	end
	local scene = obs.obs_scene_from_source(scene_src)
	local mitem = nil
	if scene ~= nil and cur_target_name ~= nil then
		mitem = obs.obs_scene_find_source(scene, cur_target_name)
	end
	local fitem = nil
	if scene ~= nil then
		fitem = obs.obs_scene_find_source(scene, fake_name)
		if fitem == nil then
			fitem = obs.obs_scene_add(scene, fake_src)
			fake_scene_name = obs.obs_source_get_name(scene_src)
		end
	end
	obs.obs_source_release(scene_src)

	if mitem == nil or fitem == nil then
		fake_cursor_set_shown(false)
		return
	end

	local mp = get_item_pos(mitem)
	local ms = get_item_scale(mitem)
	local mc = get_item_crop(mitem)
	if mp == nil or ms == nil or mc == nil then
		fake_cursor_set_shown(false)
		return
	end

	-- 4) 真光标屏幕坐标 → 源坐标
	local sx = tonumber(ci.ptScreenPos.x) - cur_ox - cur_fdx
	local sy = tonumber(ci.ptScreenPos.y) - cur_oy - cur_fdy

	-- 多显示器：光标不在被捕获的显示器内 → 录制里本来就没有它
	local msrc = obs.obs_sceneitem_get_source(mitem)
	local bw = obs.obs_source_get_width(msrc)
	local bh = obs.obs_source_get_height(msrc)
	if bw >0 and bh >0 and (sx <0 or sy <0 or sx > bw or sy > bh) then
		fake_cursor_set_shown(false)
		return
	end

	-- 5) 死区钳制（仅放大中；圆心 = 当前可视区域中心，与线框圆环一致）。
	--    视图被压在屏幕边缘（相机无法再跟随）时不钳制，改用真实光标位置，
	--    否则光标会永远卡在圆边上出不来。
	--    out_vw>0 守卫：首帧 out_* 还是初始值，避免死区圆心错在 (0,0)
	if state ~= STATE_NONE and deadzone >0 and out_vw >0 then
		local ccx = out_ix + out_vw /2
		local ccy = out_iy + out_vh /2
		sx, sy = fake_cursor_clamp(sx, sy, ccx, ccy, deadzone, out_clamped)
	end

	-- 6) 平滑收敛（放大中用 follow_smooth；平时直接到位）
	if state ~= STATE_NONE and follow_smooth >0 then
		if fake_sx == nil then
			fake_sx, fake_sy = sx, sy
		end
		local a =1 - math.exp(-dt / follow_smooth)
		fake_sx = fake_sx + (sx - fake_sx) * a
		fake_sy = fake_sy + (sy - fake_sy) * a
	else
		fake_sx, fake_sy = sx, sy
	end

	-- 7) 点击检测（左/右键按下沿）→ 启动 Q 弹跳动
	local btn = user32.GetAsyncKeyState(1) <0 or user32.GetAsyncKeyState(2) <0
	if btn and not fake_btn_last then
		fake_bounce_t =0
	end
	fake_btn_last = btn

	local s, hop =1,0
	if fake_bounce_t >=0 then
		fake_bounce_t = fake_bounce_t + dt
		local p = fake_bounce_t /260
		if p >=1 then
			fake_bounce_t = -1
		else
			s = bounce_scale(p)
			hop = bounce_hop(p)
		end
	end

	-- 8) 源坐标 → 画布坐标：canvas = pos − 锚点偏移 + (src − crop) × 渲染真实缩放
	--    bounds≠无 或 对齐≠左上时 OBS 渲染会重算缩放/锚点 → 按源码复刻取真实值
	local esx, esy, eox, eoy = get_item_render_transform(mitem)
	if esx == nil then
		esx, esy, eox, eoy = ms.x, ms.y, 0, 0     -- 读取失败回退原值
	end
	local cx = mp.x - eox + (fake_sx - mc.left) * esx
	local cy = mp.y - eoy + (fake_sy - mc.top) * esy

	if fake_pos_v == nil then
		fake_pos_v = obs.vec2()
		fake_scale_v = obs.vec2()
	end
	-- 大小自定义（%）× 弹跳缩放；热点与跳动同步缩放
	local sz = fake_cursor_size /100
	local sc = s * sz
	fake_pos_v.x = cx - fake_hot_x * sc
	fake_pos_v.y = cy - fake_hot_y * sc + hop * fake_h * sz
	fake_scale_v.x = sc
	fake_scale_v.y = sc
	obs.obs_sceneitem_set_pos(fitem, fake_pos_v)
	obs.obs_sceneitem_set_scale(fitem, fake_scale_v)
	fake_cursor_set_shown(true, fitem)

	-- 光标管线一次性诊断（每次放大首帧打一次）：逐环对比，定位偏差出在哪一环
	--   info_pt vs GetCursorPos 不一致 → 系统坐标层问题
	--   源坐标不对 → 原点/滤镜偏移问题
	--   设定 vs 读回差 >1 → 场景项坐标往返（SWIG 绑定/坐标模式）问题
	if not fake_diag_done then
		fake_diag_done = true
		local gx, gy = get_mouse_screen()
		local back = get_item_pos(fitem)
		local rsx = tonumber(ci.ptScreenPos.x) - cur_ox - cur_fdx
		local rsy = tonumber(ci.ptScreenPos.y) - cur_oy - cur_fdy
		log(string.format(
			"光标管线: info_pt=(%d,%d) cursorpos=(%s,%s) 源坐标=(%.1f,%.1f) 平滑后=(%.1f,%.1f) 设定=(%.1f,%.1f) 读回=(%.1f,%.1f) | deadzone=%d smooth=%d size=%d%% clamped=%s zc=%.2f",
			tonumber(ci.ptScreenPos.x), tonumber(ci.ptScreenPos.y),
			gx ~= nil and tostring(gx) or "?", gy ~= nil and tostring(gy) or "?",
			rsx, rsy,
			fake_sx or -1, fake_sy or -1,
			fake_pos_v.x, fake_pos_v.y,
			back and back.x or -1, back and back.y or -1,
			deadzone, follow_smooth, fake_cursor_size,
			tostring(out_clamped), zc))
	end
end

-- 彻底清理：恢复真光标、移除所有场景里的虚拟光标项、释放托管源
local function fake_cursor_cleanup()
	fake_cursor_capture_restore_all()
	if fake_src ~= nil then
		local scenes = obs.obs_frontend_get_scenes()
		if scenes ~= nil then
			for _, s in ipairs(scenes) do
				local scene = obs.obs_scene_from_source(s)
				if scene ~= nil then
					local item = obs.obs_scene_find_source(scene, fake_name)
					if item ~= nil then
						obs.obs_sceneitem_remove(item)
					end
				end
			end
			obs.source_list_release(scenes)
		end
		obs.obs_source_release(fake_src)
		fake_src = nil
	end
	fake_shown = false
end

on_tick = function()
	-- 0) 悬浮 HUD：创建 / 重绘 / 销毁只在这里做，保证与窗口同一线程
	sync_indicator()
	sync_wire()

	-- 虚拟光标（仅放大期间=放大中；全程=常驻）
	if fake_cursor ~=0 and (fake_cursor ==2 or state ~= STATE_NONE) then
		update_fake_cursor()
	end

	if state == STATE_NONE then
		-- 放大已结束：悬浮窗口销毁完、且非全程虚拟光标时停表
		if ind_hwnd == nil and wire_hwnd == nil and fake_cursor ~=2 then
			stop_timer()
		end
		return
	end

	local t = now_ms()
	local dt = TICK_MS
	if t ~= nil then
		if last_tick ~= nil then
			dt = t - last_tick
		end
		last_tick = t
	end
	if dt < 1 then dt = 1 end
	if dt > 100 then dt = 100 end

	-- 1) 缩放过渡（缓动）
	if state == STATE_IN or state == STATE_OUT then
		anim_t = anim_t + dt
		local p = 1
		if ease_duration > 0 then
			p = anim_t / ease_duration
		end
		if p > 1 then p = 1 end
		zc = anim_from + (anim_to - anim_from) * ease(p, ease_type)
		if p >= 1 then
			if state == STATE_OUT then
				finish_zoom()
				return
			end
			state = STATE_ON
			zc = anim_to
		end
	end

	-- 2) 目标中心（带相机死区）
	local tx, ty = nil, nil
	if state == STATE_OUT then
		tx = vis_x0 + vis_w0 / 2
		ty = vis_y0 + vis_h0 / 2
	else
		local sx, sy = get_mouse_screen()
		if sx ~= nil then
			tx = sx - mon_x - filter_dx
			ty = sy - mon_y - filter_dy
			-- 死区整形目标点：圆内不动，圆外移到圆边
			tx, ty = deadzone_target(center.x, center.y, tx, ty, deadzone)
		end
	end

	if tx ~= nil then
		local alpha = 1
		if follow_smooth > 0 then
			alpha = 1 - math.exp(-dt / follow_smooth)
		end
		center.x = center.x + (tx - center.x) * alpha
		center.y = center.y + (ty - center.y) * alpha
	end

	-- 3) 应用
	if not apply() then
		warn("找不到源，已停止放大")
		finish_zoom()
	else
		update_wire()      -- 用本帧的可视区域更新放大线框
	end
end

local function start_timer()
	if timer_on then
		return
	end
	timer_on  = true
	last_tick = now_ms()
	obs.timer_add(on_tick, TICK_MS)
end

-- ------------------------------------------------------------
-- 触发逻辑
-- ------------------------------------------------------------
local function can_trigger()
	if only_recording and not obs.obs_frontend_recording_active() then
		return false
	end
	return true
end

local function request_zoom_in()
	if state == STATE_IN or state == STATE_ON then
		return
	end

	-- 正在收回时又按下 → 继续放大
	if state == STATE_OUT then
		anim_from = zc
		anim_to   = math.max(1, zoom_level)
		anim_t    = 0
		state     = STATE_IN
		start_timer()
		return
	end

	if not can_trigger() then
		return
	end

	local scene_src = obs.obs_frontend_get_current_scene()
	if scene_src == nil then
		warn("获取当前场景失败")
		return
	end

	local scene = obs.obs_scene_from_source(scene_src)
	local name  = source_name
	local item  = nil
	if scene ~= nil then
		if name == nil or name == "" then
			name = find_auto_source(scene)
		end
		if name ~= nil and name ~= "" then
			item = obs.obs_scene_find_source(scene, name)
		end
	end

	if item == nil then
		warn("当前场景里找不到要放大的源")
		obs.obs_source_release(scene_src)
		return
	end

	local src = obs.obs_sceneitem_get_source(item)

	-- 源尺寸（滤镜之后）
	local w = obs.obs_source_get_width(src)
	local h = obs.obs_source_get_height(src)
	if w == 0 or h == 0 then
		w = obs.obs_source_get_base_width(src)
		h = obs.obs_source_get_base_height(src)
	end
	if w == 0 or h == 0 then
		warn("读取不到源的尺寸")
		obs.obs_source_release(scene_src)
		return
	end

	local sc = get_item_scale(item)
	if sc == nil then
		warn("读取不到场景项的缩放信息")
		obs.obs_source_release(scene_src)
		return
	end
	local cp = get_item_crop(item)
	if cp == nil then
		warn("读取不到场景项的裁剪信息")
		obs.obs_source_release(scene_src)
		return
	end

	base_w   = w
	base_h   = h
	orig_scale = sc
	orig_crop  = cp
	eff_name   = name
	held_scene = scene_src

	filter_dx, filter_dy = get_filter_offset(src)
	mon_x, mon_y = get_monitor_origin(src)

	-- 原始可见区域
	vis_x0 = cp.left
	vis_y0 = cp.top
	vis_w0 = base_w - cp.left - cp.right
	vis_h0 = base_h - cp.top - cp.bottom
	if vis_w0 <= 0 or vis_h0 <= 0 then
		warn("源的可见区域无效")
		finish_zoom()
		return
	end

	-- 起始中心：优先用鼠标位置
	local sx, sy = get_mouse_screen()
	if sx ~= nil then
		center.x = sx - mon_x - filter_dx
		center.y = sy - mon_y - filter_dy
	else
		center.x = vis_x0 + vis_w0 / 2
		center.y = vis_y0 + vis_h0 / 2
	end

	-- 可选：提高放大画质
	orig_filter = nil
	if scale_filter_mode > 0 then
		orig_filter = obs.obs_sceneitem_get_scale_filter(item)
		if scale_filter_mode == 1 then
			obs.obs_sceneitem_set_scale_filter(item, obs.OBS_SCALE_LANCZOS)
		elseif scale_filter_mode == 2 then
			obs.obs_sceneitem_set_scale_filter(item, obs.OBS_SCALE_AREA)
		end
	end

	-- 悬浮状态指示器 / 放大范围线框：本次放大期间显示
	ind_failed  = false
	ind_wanted  = indicator_enabled
	wire_failed = false
	wire_wanted = wire_enabled

	-- 虚拟光标：缓存映射原点/目标源；仅放大期间模式顺手关掉真光标
	if fake_cursor ==1 then
		fake_cursor_capture_set(src, true)
	end
	cur_ox, cur_oy = mon_x, mon_y
	cur_fdx, cur_fdy = filter_dx, filter_dy
	cur_target_name = eff_name
	fake_sx, fake_sy = nil, nil     -- 平滑状态复位，避免从上次位置滑过来
	fake_diag_done = false          -- 重新打一次光标管线诊断

	zc        = 1
	anim_from = 1
	anim_to   = math.max(1, zoom_level)
	anim_t    = 0
	state     = STATE_IN
	start_timer()

	log(string.format("开始放大 %.1f 倍（源：%s）", anim_to, eff_name))

	-- 变换诊断（排查虚拟光标偏移：把公式依赖的输入全打出来）
	local dp = get_item_pos(item)
	local ds = get_item_scale(item)
	local dc = get_item_crop(item)
	local dalign = -1
	if obs.obs_sceneitem_get_alignment ~= nil then
		dalign = obs.obs_sceneitem_get_alignment(item) or -1
	end
	local drot = 0
	if obs.obs_sceneitem_get_rot ~= nil then
		drot = obs.obs_sceneitem_get_rot(item) or 0
	end
	log(string.format(
		"变换诊断: pos=(%.1f,%.1f) scale=(%.3f,%.3f) crop=(%d,%d,%d,%d) origin=(%d,%d) filter_off=(%d,%d) align=%s rot=%.2f",
		dp and dp.x or -9999, dp and dp.y or -9999,
		ds and ds.x or -9999, ds and ds.y or -9999,
		dc and dc.left or -1, dc and dc.top or -1, dc and dc.right or -1, dc and dc.bottom or -1,
		mon_x, mon_y, filter_dx, filter_dy,
		tostring(dalign), drot))

	-- 变换诊断2：源尺寸 + bounds（bounds≠无 会让 OBS 重算 scale，是光标偏移的头号嫌疑）
	local dbounds = "n/a"
	if obs.obs_sceneitem_get_bounds_type ~= nil then
		local bt = obs.obs_sceneitem_get_bounds_type(item)
		local bv = nil
		if obs.obs_sceneitem_get_bounds ~= nil then
			bv = read_struct(obs.obs_sceneitem_get_bounds, item, obs.vec2)
		end
		dbounds = string.format("bounds_type=%s bounds=(%s,%s)", tostring(bt),
			bv and string.format("%.0f", bv.x) or "?",
			bv and string.format("%.0f", bv.y) or "?")
	end
	log(string.format("变换诊断2: 源尺寸=%dx%d base=%dx%d %s",
		obs.obs_source_get_width(src), obs.obs_source_get_height(src),
		obs.obs_source_get_base_width(src), obs.obs_source_get_base_height(src), dbounds))

	-- 变换诊断3：画布/场景尺寸（源尺寸×scale = 显示尺寸，与画布对照可判断 scale=1.333 的来源）
	local cw, ch = -1, -1
	pcall(function()
		if obs.obs_video_info ~= nil and obs.obs_get_video_info ~= nil then
			local vi = obs.obs_video_info()
			if vi ~= nil and obs.obs_get_video_info(vi) then
				cw = tonumber(vi.base_width) or -1
				ch = tonumber(vi.base_height) or -1
			end
		end
	end)
	local sw, sh = -1, -1
	if obs.obs_scene_get_width ~= nil and scene ~= nil then
		sw = obs.obs_scene_get_width(scene) or -1
		sh = obs.obs_scene_get_height(scene) or -1
	end
	log(string.format("变换诊断3: 画布=%dx%d 场景=%dx%d", cw, ch, sw, sh))
end

local function request_zoom_out()
	if state ~= STATE_IN and state ~= STATE_ON then
		return
	end
	anim_from = zc
	anim_to   = 1
	anim_t    = 0
	state     = STATE_OUT
	start_timer()
end

-- 快捷键回调
local function on_hotkey(pressed)
	if trigger_mode == 1 then
		-- 长按：按住放大，松开还原
		if pressed then
			request_zoom_in()
		else
			request_zoom_out()
		end
	else
		-- 点按：按一次放大，再按一次还原
		if pressed then
			if state == STATE_IN or state == STATE_ON then
				request_zoom_out()
			else
				request_zoom_in()
			end
		end
	end
end

-- ------------------------------------------------------------
-- 前端事件
-- ------------------------------------------------------------
local function on_frontend_event(event)
	if event == obs.OBS_FRONTEND_EVENT_SCENE_CHANGED then
		if state ~= STATE_NONE then
			log("场景已切换，自动还原画面")
			finish_zoom()
		elseif fake_cursor ==2 then
			-- 虚拟光标全程模式：接管新场景（刷新原点并确保真光标关闭，
			-- 虚拟光标项由每帧更新自动在新场景里创建）
			refresh_cursor_origin(true)
		end
	elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPED then
		if state ~= STATE_NONE and only_recording then
			log("录制已停止，自动还原画面")
			finish_zoom()
		end
	elseif event == obs.OBS_FRONTEND_EVENT_SCRIPTING_SHUTDOWN
		or event == obs.OBS_FRONTEND_EVENT_EXIT then
		finish_zoom()
	end
end

local function reset_clicked(props, prop)
	if state ~= STATE_NONE then
		finish_zoom()
	end
	return false
end

-- ============================================================
-- 脚本接口
-- ============================================================

-- ------------------------------------------------------------
-- 简单 / 高级模式：默认隐藏“放大源”和“鼠标原点”这组基本不用动的选项
-- ------------------------------------------------------------
local function apply_visibility(props, advanced, mode)
	local function set_vis(name, visible)
		local p = obs.obs_properties_get(props, name)
		if p ~= nil then
			obs.obs_property_set_visible(p, visible)
		end
	end

	set_vis("source", advanced)
	set_vis("origin_mode", advanced)
	set_vis("monitor_index", advanced and mode == 1)
	set_vis("origin_x", advanced and mode == 2)
	set_vis("origin_y", advanced and mode == 2)
end

-- “高级设置”或“鼠标原点识别方式”变化时刷新显示
local function on_option_changed(props, prop, settings)
	advanced_mode = obs.obs_data_get_bool(settings, "advanced_mode")
	origin_mode   = obs.obs_data_get_int(settings, "origin_mode")
	apply_visibility(props, advanced_mode, origin_mode)
	return true
end

function script_description()
	-- 说明用 HTML 格式：OBS 的脚本说明框支持 <a> 链接（点击后用默认浏览器打开）
	-- 注意：HTML 模式下换行必须写 <br>，且开头要用标签包裹，确保被识别为富文本
	-- 使用方法等详细说明已移到 README，这里保留基本说明、作者与链接
	local lines = {
		"<b>放大追踪鼠标（Zoom to Mouse）</b>",
		"",
		"按快捷键把画面放大到鼠标位置并持续跟随移动，适合录屏时强调某个操作区域。",
		"详细使用方法与配置说明见 GitHub 仓库的 README。",
		"",
		"作者：PlayerEG",
		'Bilibili：<a href="https://space.bilibili.com/520500365">https://space.bilibili.com/520500365</a>',
		'GitHub：<a href="https://github.com/Abyss-PlayerEG/zoom-to-mouse">https://github.com/Abyss-PlayerEG/zoom-to-mouse</a>',
	}
	return table.concat(lines, "<br>")
end

-- 生成“显示器下拉列表”（鼠标原点识别与状态指示器共用）
local function add_monitor_list(props, key, label)
	local ml = obs.obs_properties_add_list(props, key, label,
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	local mons = get_monitors()
	if #mons == 0 then
		obs.obs_property_list_add_int(ml, "（未检测到显示器）", 0)
	else
		for i, m in ipairs(mons) do
			obs.obs_property_list_add_int(ml, string.format("显示器%d：%s %dx%d @ (%d,%d)%s",
				i, tostring(m.device), m.width, m.height, m.left, m.top,
				m.primary and "  主显示器" or ""), i - 1)
		end
	end
	return ml
end

function script_properties()
	local props = obs.obs_properties_create()

	-- 简单 / 高级模式开关（放在最上面）
	local adv = obs.obs_properties_add_bool(props, "advanced_mode",
		"高级设置（显示“要放大的源”“鼠标原点”等进阶选项）")
	obs.obs_property_set_modified_callback(adv, on_option_changed)

	-- 要放大的源（高级）
	local p = obs.obs_properties_add_list(props, "source", "要放大的源",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_STRING)
	obs.obs_property_list_add_string(p, "自动（当前场景的显示器捕获）", "")
	local sources = obs.obs_enum_sources()
	if sources ~= nil then
		for _, s in ipairs(sources) do
			if bit.band(obs.obs_source_get_output_flags(s), obs.OBS_SOURCE_VIDEO) ~= 0 then
				local name = obs.obs_source_get_name(s)
				obs.obs_property_list_add_string(p, name, name)
			end
		end
		obs.source_list_release(sources)
	end

	obs.obs_properties_add_float_slider(props, "zoom_level", "缩放倍数", 1.5, 8, 0.1)

	-- 触发方式
	local m = obs.obs_properties_add_list(props, "trigger_mode", "触发方式",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	obs.obs_property_list_add_int(m, "长按：按住放大，松开还原", 1)
	obs.obs_property_list_add_int(m, "点按：按一次放大，再按一次还原", 2)

	-- 缓动
	obs.obs_properties_add_int(props, "ease_duration", "缓动时长（毫秒，0=瞬间）", 0, 2000, 10)

	local e = obs.obs_properties_add_list(props, "ease_type", "缓动曲线",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	obs.obs_property_list_add_int(e, "线性", 1)
	obs.obs_property_list_add_int(e, "缓入缓出（推荐）", 2)
	obs.obs_property_list_add_int(e, "缓出（启动快、收尾慢）", 3)
	obs.obs_property_list_add_int(e, "缓入（启动慢、收尾快）", 4)

	obs.obs_properties_add_int(props, "follow_smooth", "跟随平滑（毫秒，0=立即跟随）", 0, 1000, 10)

	local dz = obs.obs_properties_add_int(props, "deadzone",
		"相机死区半径（像素，0=关闭）", 0, 1000, 10)
	if obs.obs_property_set_long_description ~= nil then
		obs.obs_property_set_long_description(dz,
			"游戏相机式死区：鼠标在相机中心的圆形范围内时相机完全不动；超出后相机只移动到鼠标正好落在圆边上为止。数值越大越稳定（越迟钝），0 = 恢复紧跟随。")
	end

	local fc = obs.obs_properties_add_list(props, "fake_cursor", "虚拟光标（真光标不进录制）",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	obs.obs_property_list_add_int(fc, "关闭", 0)
	obs.obs_property_list_add_int(fc, "仅放大期间", 1)
	obs.obs_property_list_add_int(fc, "全程", 2)
	if obs.obs_property_set_long_description ~= nil then
		obs.obs_property_set_long_description(fc,
			"关闭显示器捕获的真光标，改用脚本生成的虚拟光标：固定使用默认箭头形态（一次导出、之后不再重载，无换图闪烁），位置实时跟随真实位置（放大时经平滑与死区收敛），点击时有 Q 弹跳动效果。“全程”模式需要常驻运行。")
	end

	local fcs = obs.obs_properties_add_int_slider(props, "fake_cursor_size",
		"虚拟光标大小（%，相对原始光标）", 25, 400, 5)
	-- 仅在虚拟光标开启时显示大小设置
	obs.obs_property_set_visible(fcs, fake_cursor ~= 0)
	obs.obs_property_set_modified_callback(fc, function(p, pr, st)
		local q = obs.obs_properties_get(p, "fake_cursor_size")
		if q ~= nil then
			obs.obs_property_set_visible(q, obs.obs_data_get_int(st, "fake_cursor") ~= 0)
		end
		return true
	end)

	-- 其它选项
	obs.obs_properties_add_bool(props, "only_recording", "仅在录制/串流时响应快捷键")

	-- 鼠标原点（多显示器关键，高级）
	local om = obs.obs_properties_add_list(props, "origin_mode", "鼠标原点识别方式",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	obs.obs_property_list_add_int(om, "自动识别（推荐）", 0)
	obs.obs_property_list_add_int(om, "指定显示器（多显示器推荐）", 1)
	obs.obs_property_list_add_int(om, "手动输入 X / Y", 2)
	obs.obs_property_set_modified_callback(om, on_option_changed)

	add_monitor_list(props, "monitor_index", "选择显示器（“指定显示器”时生效）")

	obs.obs_properties_add_int(props, "origin_x", "原点 X（“手动输入”时生效）", -20000, 20000, 1)
	obs.obs_properties_add_int(props, "origin_y", "原点 Y（“手动输入”时生效）", -20000, 20000, 1)

	local sf = obs.obs_properties_add_list(props, "scale_filter_mode", "放大画质",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	obs.obs_property_list_add_int(sf, "保持原样", 0)
	obs.obs_property_list_add_int(sf, "Lanczos（更清晰）", 1)
	obs.obs_property_list_add_int(sf, "区域（更快）", 2)

	-- 悬浮状态指示器（可勾选分组：勾上才显示子项）
	local ind_grp = obs.obs_properties_create()
	add_monitor_list(ind_grp, "indicator_monitor", "显示在哪个显示器")

	local ip = obs.obs_properties_add_list(ind_grp, "indicator_position", "显示位置",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	local pos_names = { "左上角", "顶部居中", "右上角", "左侧居中", "正中央",
		"右侧居中", "左下角", "底部居中", "右下角" }
	for i, name in ipairs(pos_names) do
		obs.obs_property_list_add_int(ip, name, i - 1)
	end

	obs.obs_properties_add_int(ind_grp, "indicator_offx", "水平偏移（像素，正数向右）", -5000, 5000, 10)
	obs.obs_properties_add_int(ind_grp, "indicator_offy", "垂直偏移（像素，正数向下）", -5000, 5000, 10)
	obs.obs_properties_add_int_slider(ind_grp, "indicator_font", "字号", 12, 48, 1)

	obs.obs_properties_add_group(props, "indicator",
		"状态指示器（放大时在指定显示器上显示当前倍数，不进录制画面）",
		obs.OBS_GROUP_CHECKABLE or 1, ind_grp)

	-- 放大范围线框（可勾选分组：勾上才显示子项）
	local wire_grp = obs.obs_properties_create()
	obs.obs_properties_add_color(wire_grp, "wire_color", "边框颜色")
	obs.obs_properties_add_bool(wire_grp, "wire_circle", "显示死区圆环（需“相机死区半径”> 0）")
	obs.obs_properties_add_group(props, "wire",
		"放大范围线框（放大时框出当前显示的源区域，跟随鼠标，不进录制画面）",
		obs.OBS_GROUP_CHECKABLE or 1, wire_grp)

	obs.obs_properties_add_button(props, "reset_button", "立即还原画面", reset_clicked)

	-- 按当前模式设置初始可见性
	apply_visibility(props, advanced_mode, origin_mode)

	return props
end

function script_defaults(settings)
	obs.obs_data_set_default_double(settings, "zoom_level", 2.5)
	obs.obs_data_set_default_int(settings, "trigger_mode", 1)
	obs.obs_data_set_default_int(settings, "ease_duration", 350)
	obs.obs_data_set_default_int(settings, "ease_type", 2)
	obs.obs_data_set_default_int(settings, "follow_smooth", 150)
	obs.obs_data_set_default_int(settings, "deadzone", 100)
	obs.obs_data_set_default_int(settings, "fake_cursor", 0)
	obs.obs_data_set_default_int(settings, "fake_cursor_size", 100)
	obs.obs_data_set_default_int(settings, "scale_filter_mode", 0)
	obs.obs_data_set_default_int(settings, "origin_x", 0)
	obs.obs_data_set_default_int(settings, "origin_y", 0)
	obs.obs_data_set_default_int(settings, "origin_mode", 0)
	obs.obs_data_set_default_int(settings, "monitor_index", 0)
	obs.obs_data_set_default_bool(settings, "only_recording", false)
	obs.obs_data_set_default_bool(settings, "advanced_mode", false)
	obs.obs_data_set_default_string(settings, "source", "")
	obs.obs_data_set_default_bool(settings, "indicator", false)
	obs.obs_data_set_default_int(settings, "indicator_monitor", 0)
	obs.obs_data_set_default_int(settings, "indicator_position", 8)
	obs.obs_data_set_default_int(settings, "indicator_offx", 0)
	obs.obs_data_set_default_int(settings, "indicator_offy", 0)
	obs.obs_data_set_default_int(settings, "indicator_font", 24)
	obs.obs_data_set_default_bool(settings, "wire", false)
	obs.obs_data_set_default_int(settings, "wire_color", 0xFFFFFFFF)
	obs.obs_data_set_default_bool(settings, "wire_circle", true)
end

function script_update(settings)
	-- 设置变化时先还原，避免状态和参数对不上
	if state ~= STATE_NONE then
		finish_zoom()
	end

	local old_fake_cursor = fake_cursor
	local old_source_name = source_name
	source_name       = obs.obs_data_get_string(settings, "source")
	zoom_level        = obs.obs_data_get_double(settings, "zoom_level")
	trigger_mode      = obs.obs_data_get_int(settings, "trigger_mode")
	ease_duration     = obs.obs_data_get_int(settings, "ease_duration")
	ease_type         = obs.obs_data_get_int(settings, "ease_type")
	follow_smooth     = obs.obs_data_get_int(settings, "follow_smooth")
	deadzone          = obs.obs_data_get_int(settings, "deadzone")
	if deadzone == nil or deadzone < 0 then
		deadzone = 0
	end
	fake_cursor       = obs.obs_data_get_int(settings, "fake_cursor")
	if fake_cursor ~= 0 and fake_cursor ~= 1 and fake_cursor ~= 2 then
		fake_cursor = 0
	end
	fake_cursor_size  = obs.obs_data_get_int(settings, "fake_cursor_size")
	if fake_cursor_size == nil or fake_cursor_size < 25 then
		fake_cursor_size = 100
	elseif fake_cursor_size > 400 then
		fake_cursor_size = 400
	end
	only_recording    = obs.obs_data_get_bool(settings, "only_recording")
	advanced_mode     = obs.obs_data_get_bool(settings, "advanced_mode")
	origin_mode       = obs.obs_data_get_int(settings, "origin_mode")
	monitor_index     = obs.obs_data_get_int(settings, "monitor_index")
	origin_x          = obs.obs_data_get_int(settings, "origin_x")
	origin_y          = obs.obs_data_get_int(settings, "origin_y")
	scale_filter_mode = obs.obs_data_get_int(settings, "scale_filter_mode")
	indicator_enabled  = obs.obs_data_get_bool(settings, "indicator")
	indicator_monitor  = obs.obs_data_get_int(settings, "indicator_monitor")
	indicator_position = obs.obs_data_get_int(settings, "indicator_position")
	indicator_offx     = obs.obs_data_get_int(settings, "indicator_offx")
	indicator_offy     = obs.obs_data_get_int(settings, "indicator_offy")
	indicator_font     = obs.obs_data_get_int(settings, "indicator_font")
	wire_enabled       = obs.obs_data_get_bool(settings, "wire")
	wire_color         = obs.obs_data_get_int(settings, "wire_color")
	wire_circle        = obs.obs_data_get_bool(settings, "wire_circle")

	if zoom_level == nil or zoom_level < 1 then
		zoom_level = 1
	end
	if indicator_font == nil or indicator_font < 12 then
		indicator_font = 12
	elseif indicator_font > 48 then
		indicator_font = 48
	end

	-- 虚拟光标模式切换
	if old_fake_cursor ~= fake_cursor then
		if fake_cursor ==2 then
			refresh_cursor_origin(true)   -- 刷新原点 + 关闭当前目标的真光标
			start_timer()                 -- 全程模式：常驻
		else
			fake_cursor_capture_restore_all()
			fake_cursor_set_shown(false)
		end
	elseif fake_cursor ==2 and old_source_name ~= source_name then
		refresh_cursor_origin(true)
	end
end

function script_load(settings)
	if not ffi_ok then
		warn("无法加载 ffi，取不到鼠标坐标（OBS 需要使用 LuaJIT）")
	end

	-- 诊断：OBS 版本（排查两台机器版本差异 / SWIG 绑定行为差异）
	local ver = "unknown"
	if obs.obs_get_version_string ~= nil then
		local okv, vv = pcall(obs.obs_get_version_string)
		if okv and vv ~= nil then
			ver = tostring(vv)
		end
	end
	log("OBS 版本: " .. ver)

	hotkey_id = obs.obs_hotkey_register_frontend("zoom_to_mouse.trigger", "放大追踪鼠标", on_hotkey)
	local arr = obs.obs_data_get_array(settings, "zoom_to_mouse.trigger")
	obs.obs_hotkey_load(hotkey_id, arr)
	obs.obs_data_array_release(arr)

	obs.obs_frontend_add_event_callback(on_frontend_event)
	log("脚本已加载")
end

function script_save(settings)
	local arr = obs.obs_hotkey_save(hotkey_id)
	obs.obs_data_set_array(settings, "zoom_to_mouse.trigger", arr)
	obs.obs_data_array_release(arr)
end

function script_unload()
	finish_zoom()
	fake_cursor_cleanup()
	destroy_indicator_force()
	destroy_wire_force()
	if timer_on then
		stop_timer()
	end
end
