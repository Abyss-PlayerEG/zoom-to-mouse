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

	eff_name    = nil
	orig_scale  = nil
	orig_crop   = nil
	orig_filter = nil
	state       = STATE_NONE
	stop_timer()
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

	-- 不超出原始可见区域（这样不会露出被裁掉的内容）
	local max_ix = vis_x0 + vis_w0 - vis_w
	local max_iy = vis_y0 + vis_h0 - vis_h
	if max_ix < vis_x0 then max_ix = vis_x0 end
	if max_iy < vis_y0 then max_iy = vis_y0 end
	ix = clamp(vis_x0, max_ix, ix)
	iy = clamp(vis_y0, max_iy, iy)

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

on_tick = function()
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

	-- 2) 目标中心
	local tx, ty = nil, nil
	if state == STATE_OUT then
		tx = vis_x0 + vis_w0 / 2
		ty = vis_y0 + vis_h0 / 2
	else
		local sx, sy = get_mouse_screen()
		if sx ~= nil then
			tx = sx - mon_x - filter_dx
			ty = sy - mon_y - filter_dy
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

	zc        = 1
	anim_from = 1
	anim_to   = math.max(1, zoom_level)
	anim_t    = 0
	state     = STATE_IN
	start_timer()

	log(string.format("开始放大 %.1f 倍（源：%s）", anim_to, eff_name))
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
	local lines = {
		"<b>放大追踪鼠标（Zoom to Mouse）</b>",
		"",
		"按快捷键把画面放大到鼠标位置并持续跟随移动，适合录屏时强调某个操作区域。",
		"",
		"使用方法：",
		"1. 默认留空即可：自动使用当前场景的“显示器捕获”（要手动选源请勾选“高级设置”）",
		"2. 到 设置 → 键盘快捷键 里给“放大追踪鼠标”绑定一个按键",
		"3. 支持长按（按住放大、松开还原）和点按（按一次切换）两种方式",
		"4. 缓动时长控制放大/还原的过渡动画，跟随平滑控制移动时的防抖程度",
		"5. 多显示器下如果鼠标位置对不上：勾选“高级设置”，把“鼠标原点识别方式”改成“指定显示器”",
		"",
		"注意：需要系统为 LuaJIT（OBS 自带），并且要用“显示器捕获”源才能自动定位鼠标。",
		"",
		"作者：PlayerEG",
		'Bilibili：<a href="https://space.bilibili.com/520500365">https://space.bilibili.com/520500365</a>',
		'GitHub：<a href="https://github.com/Abyss-PlayerEG">https://github.com/Abyss-PlayerEG</a>',
	}
	return table.concat(lines, "<br>")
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

	-- 其它选项
	obs.obs_properties_add_bool(props, "only_recording", "仅在录制/串流时响应快捷键")

	-- 鼠标原点（多显示器关键，高级）
	local om = obs.obs_properties_add_list(props, "origin_mode", "鼠标原点识别方式",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	obs.obs_property_list_add_int(om, "自动识别（推荐）", 0)
	obs.obs_property_list_add_int(om, "指定显示器（多显示器推荐）", 1)
	obs.obs_property_list_add_int(om, "手动输入 X / Y", 2)
	obs.obs_property_set_modified_callback(om, on_option_changed)

	local ml = obs.obs_properties_add_list(props, "monitor_index", "选择显示器（“指定显示器”时生效）",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	local mons = get_monitors()
	if #mons == 0 then
		obs.obs_property_list_add_int(ml, "（未检测到显示器）", 0)
	else
		for i, m in ipairs(mons) do
			local label = string.format("显示器%d：%s %dx%d @ (%d,%d)%s",
				i, tostring(m.device), m.width, m.height, m.left, m.top,
				m.primary and "  主显示器" or "")
			obs.obs_property_list_add_int(ml, label, i - 1)
		end
	end

	obs.obs_properties_add_int(props, "origin_x", "原点 X（“手动输入”时生效）", -20000, 20000, 1)
	obs.obs_properties_add_int(props, "origin_y", "原点 Y（“手动输入”时生效）", -20000, 20000, 1)

	local sf = obs.obs_properties_add_list(props, "scale_filter_mode", "放大画质",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
	obs.obs_property_list_add_int(sf, "保持原样", 0)
	obs.obs_property_list_add_int(sf, "Lanczos（更清晰）", 1)
	obs.obs_property_list_add_int(sf, "区域（更快）", 2)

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
	obs.obs_data_set_default_int(settings, "scale_filter_mode", 0)
	obs.obs_data_set_default_int(settings, "origin_x", 0)
	obs.obs_data_set_default_int(settings, "origin_y", 0)
	obs.obs_data_set_default_int(settings, "origin_mode", 0)
	obs.obs_data_set_default_int(settings, "monitor_index", 0)
	obs.obs_data_set_default_bool(settings, "only_recording", false)
	obs.obs_data_set_default_bool(settings, "advanced_mode", false)
	obs.obs_data_set_default_string(settings, "source", "")
end

function script_update(settings)
	-- 设置变化时先还原，避免状态和参数对不上
	if state ~= STATE_NONE then
		finish_zoom()
	end

	source_name       = obs.obs_data_get_string(settings, "source")
	zoom_level        = obs.obs_data_get_double(settings, "zoom_level")
	trigger_mode      = obs.obs_data_get_int(settings, "trigger_mode")
	ease_duration     = obs.obs_data_get_int(settings, "ease_duration")
	ease_type         = obs.obs_data_get_int(settings, "ease_type")
	follow_smooth     = obs.obs_data_get_int(settings, "follow_smooth")
	only_recording    = obs.obs_data_get_bool(settings, "only_recording")
	advanced_mode     = obs.obs_data_get_bool(settings, "advanced_mode")
	origin_mode       = obs.obs_data_get_int(settings, "origin_mode")
	monitor_index     = obs.obs_data_get_int(settings, "monitor_index")
	origin_x          = obs.obs_data_get_int(settings, "origin_x")
	origin_y          = obs.obs_data_get_int(settings, "origin_y")
	scale_filter_mode = obs.obs_data_get_int(settings, "scale_filter_mode")

	if zoom_level == nil or zoom_level < 1 then
		zoom_level = 1
	end
end

function script_load(settings)
	if not ffi_ok then
		warn("无法加载 ffi，取不到鼠标坐标（OBS 需要使用 LuaJIT）")
	end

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
end
