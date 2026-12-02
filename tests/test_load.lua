-- 结构化加载测试：stub 掉 obslua，验证脚本全生命周期回调 + 属性/默认值结构
local registered = {}

local function dummy_props()
	return { __props = true }
end

local defaults = {}
local prop_names = {}

obslua = {
	-- 顶层执行需要
	obs_sceneitem_crop = function() return { left = 0, top = 0, right = 0, bottom = 0 } end,
	vec2 = function() return { x = 0, y = 0 } end,
	vec4 = function() return { x = 0, y = 0, z = 0, w = 0 } end,
	LOG_INFO = 1, LOG_WARNING = 2, OBS_INVALID_HOTKEY_ID = 0,
	script_log = function() end,

	-- 源注册
	OBS_SOURCE_TYPE_INPUT = 0,
	OBS_SOURCE_TYPE_FILTER = 1,
	OBS_SOURCE_VIDEO = 1,
	OBS_SOURCE_CUSTOM_DRAW = 8,
	obs_register_source = function(info) table.insert(registered, info) end,

	-- script_load
	obs_hotkey_register_frontend = function(id, name, cb) return 42 end,
	obs_data_get_array = function() return {} end,
	obs_data_array_release = function() end,
	obs_hotkey_load = function() end,
	obs_frontend_add_event_callback = function() end,

	-- script_defaults / script_update
	obs_data_set_default_double = function(s, k, v) defaults[k] = v end,
	obs_data_set_default_int    = function(s, k, v) defaults[k] = v end,
	obs_data_set_default_bool   = function(s, k, v) defaults[k] = v end,
	obs_data_set_default_string = function(s, k, v) defaults[k] = v end,
	obs_data_get_string = function(s, k) return "" end,
	obs_data_get_double = function(s, k) return 1 end,
	obs_data_get_int    = function(s, k) return 0 end,
	obs_data_get_bool   = function(s, k) return false end,

	-- script_properties
	OBS_COMBO_TYPE_LIST = 1,
	OBS_COMBO_FORMAT_STRING = 2,
	OBS_COMBO_FORMAT_INT = 3,
	OBS_TEXT_INFO = 4,
	OBS_GROUP_CHECKABLE = 1,
	obs_properties_create = dummy_props,
	obs_properties_add_bool = function(p, n, d) prop_names[n] = true; return { name = n } end,
	obs_properties_add_list = function(p, n, d, t, f) prop_names[n] = true; return { name = n } end,
	obs_properties_add_int = function(p, n) prop_names[n] = true; return { name = n } end,
	obs_properties_add_int_slider = function(p, n) prop_names[n] = true; return { name = n } end,
	obs_properties_add_float_slider = function(p, n) prop_names[n] = true; return { name = n } end,
	obs_properties_add_text = function(p, n, d, t) prop_names[n] = true; return { name = n } end,
	obs_properties_add_color = function(p, n) prop_names[n] = true; return { name = n } end,
	obs_properties_add_button = function(p, n) prop_names[n] = true; return { name = n } end,
	obs_properties_add_group = function(p, n, d, t, g) prop_names[n] = true; return { name = n } end,
	obs_properties_get = function(p, n) return nil end,
	obs_property_set_visible = function() end,
	obs_property_set_modified_callback = function() end,
	obs_property_set_long_description = function(p, d) end,
	obs_property_list_add_int = function() end,
	obs_property_list_add_string = function() end,
	obs_enum_sources = function() return {} end,
	source_list_release = function() end,
}

-- ========== 1. 加载脚本 ==========
local f, err = loadfile("E:/zoom-to-mouse/zoom-to-mouse.lua")
assert(f, "loadfile 失败: " .. tostring(err))
local ok, e = pcall(f)
assert(ok, "脚本顶层执行失败: " .. tostring(e))
print("[1] 脚本加载 OK")

-- ========== 2. script_load（无损放大已回滚，不应注册任何源） ==========
script_load({})
assert(#registered == 0, "不应注册源，实际 " .. #registered)
print("[2] script_load OK（未注册任何源）")

-- ========== 3. script_defaults ==========
script_defaults({})
assert(defaults["zoom_mode"] == nil, "zoom_mode 应已移除")
assert(defaults["wire"] == false, "wire 默认值应为 false")
assert(defaults["indicator"] == false, "indicator 默认值应为 false")
assert(defaults["deadzone"] == 100, "deadzone 默认值应为 100")
assert(defaults["fake_cursor"] == 0, "fake_cursor 默认值应为 0")
assert(defaults["fake_cursor_size"] == 100, "fake_cursor_size 默认值应为 100")
assert(defaults["fake_cursor_smooth"] == true, "fake_cursor_smooth 默认值应为 true（main 手感）")
assert(defaults["wire_circle"] == true, "wire_circle 默认值应为 true")
print("[3] script_defaults OK（indicator/wire/deadzone/fake_cursor 齐全）")

-- ========== 4. script_properties ==========
local props = script_properties()
assert(props ~= nil, "script_properties 返回 nil")
for _, k in ipairs({ "advanced_mode", "zoom_level", "follow_smooth", "deadzone",
	"fake_cursor", "fake_cursor_size", "fake_cursor_smooth", "indicator", "wire",
	"wire_circle", "reset_button" }) do
	assert(prop_names[k], "属性缺少 " .. k)
end
assert(prop_names["zoom_mode"] == nil, "zoom_mode 属性应已移除")
print("[4] script_properties OK")

-- ========== 5. script_update ==========
script_update({})
-- mock 的 obs_data_get_bool 恒返回 false → 读到 false 说明接线成功（初始值为 true）
assert(fake_cursor_smooth == false, "script_update 应读取 fake_cursor_smooth")
print("[5] script_update OK")

-- ========== 6. script_description / script_unload ==========
assert(type(script_description()) == "string", "script_description 应返回字符串")
script_unload()
print("[6] script_description / script_unload OK")

print("ALL LOAD TESTS PASSED")
