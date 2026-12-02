-- 死区数学验证（函数体与脚本内 deadzone_target 完全一致）
local function deadzone_target(cx, cy, mx, my, r)
	if r <= 0 then
		return mx, my
	end
	local dx, dy = mx - cx, my - cy
	local dist = math.sqrt(dx * dx + dy * dy)
	if dist <= r then
		return cx, cy
	end
	return mx - dx / dist * r, my - dy / dist * r
end

local function dist2(ax, ay, bx, by)
	return math.sqrt((ax - bx) * (ax - bx) + (ay - by) * (ay - by))
end

-- 1) r=0 → 关闭死区 = 原有行为（直接追随鼠标）
local x, y = deadzone_target(100, 100, 250, 180, 0)
assert(x == 250 and y == 180, "r=0 应直接返回鼠标位置")
print("[1] r=0 直接追随鼠标（原行为）✓")

-- 2) 圆内 → 相机完全不动
x, y = deadzone_target(100, 100, 150, 130, 100)   -- dist ≈ 58.3 < 100
assert(x == 100 and y == 100, "圆内应返回原中心")
print("[2] 圆内相机不动 ✓")

-- 3) 恰好在圆上 → 不动（边界稳定，不来回抖）
x, y = deadzone_target(0, 0, 100, 0, 100)
assert(x == 0 and y == 0, "圆上应返回原中心")
print("[3] 圆上边界不动 ✓")

-- 4) 圆外 → 目标点使鼠标正好落在圆边上
x, y = deadzone_target(0, 0, 200, 0, 100)
assert(math.abs(x - 100) < 1e-9 and math.abs(y) < 1e-9,
	string.format("圆外目标应为 (100,0)，实为 (%s,%s)", tostring(x), tostring(y)))
assert(math.abs(dist2(x, y, 200, 0) - 100) < 1e-9, "鼠标到目标距离应 = r")
print("[4] 圆外目标 = 鼠标回退一个半径（鼠标落圆边）✓")

-- 5) 对角线方向同样成立
x, y = deadzone_target(0, 0, 100, 100, 50)
local d = dist2(x, y, 100, 100)
assert(math.abs(d - 50) < 1e-6, string.format("对角线距离应=50，实为 %.4f", d))
assert(x > 0 and x < 100 and y > 0 and y < 100, "目标应在中心与鼠标之间")
print("[5] 对角线方向 ✓")

-- 6) 鼠标在正中心 → 无除零，不动
x, y = deadzone_target(50, 50, 50, 50, 80)
assert(x == 50 and y == 50, "正中心应不动")
print("[6] 无除零 ✓")

-- 7) 收敛稳定性：相机移动到目标后，鼠标恰在圆边 → 下一帧不再移动
local cx, cy = 0, 0
local mx, my = 300, 0
local tx, ty = deadzone_target(cx, cy, mx, my, 120)
cx, cy = tx, ty                                  -- follow_smooth=0 的极限：瞬移到位
local tx2, ty2 = deadzone_target(cx, cy, mx, my, 120)
assert(tx2 == cx and ty2 == cy, "到位后应不再移动")
assert(math.abs(dist2(cx, cy, mx, my) - 120) < 1e-9, "到位后鼠标应在圆边上")
print("[7] 到位即停、不产生振荡 ✓")

-- 8) 圆内往返模拟：鼠标小幅抖动，相机位置始终不变
cx, cy = 100, 100
local moved = false
for _, m in ipairs({ { 140, 100 }, { 100, 160 }, { 60, 100 }, { 100, 40 }, { 130, 130 } }) do
	local tx3, ty3 = deadzone_target(cx, cy, m[1], m[2], 100)
	if tx3 ~= cx or ty3 ~= cy then moved = true end
end
assert(not moved, "圆内抖动不应引起相机移动")
print("[8] 圆内抖动零移动 ✓")

print("ALL DEADZONE TESTS PASSED")
