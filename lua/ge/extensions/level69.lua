-- level69.lua — процедурная бесконечная дорога "level-69" для BeamNG.drive
-- Backrooms-вайб: шоссе в лесу, средний туман, время 19:00.
--
-- АРХИТЕКТУРА:
--  * Кольцевой буфер чанков: N вперёд, M назад. Проехал один → создаётся новый впереди,
--    старый позади удаляется. Максимум живых чанков ограничен (память!).
--  * При спавне дорога уже есть на 500 м в обе стороны (SPAWN_HALF_LENGTH).
--  * Движение назад НЕ вспоминает трассу: новые чанки сзади генерируются с нуля.
--  * Каждый чанк — ProceduralMesh ≤ 8192 tris. Коллизия после be:reloadCollision().
--  * Правила физики: закон бюджета торможения, лимит минимального радиуса.

local MOD_VERSION = "0.5.0"
local M = {}
M.dependencies = {"ui_imgui", "core_input"}
local im = ui_imgui

-- Клава: действие объявлено JSON-файлом
-- lua/ge/extensions/core/input/actions/level69.json -> "level69_new_route".
-- Оно появится в Настройки > Управление > Игра, где юзер сам назначит клавишу.
-- (Раньше R вообще не была привязана: в игре R = штатный ресет машины,
--  поэтому "нажал R — ничего не произошло".)
-- Действие вызывает M.regenerateByKey() через onDown.
local rKeyCooldown = 0

function M.regenerateByKey()
  -- защита от двойного срабатывания при зажатой клавише
  local now = os.clock()
  if now - rKeyCooldown < 1.0 then return end
  rKeyCooldown = now
  M.regenerate(math.random(1, 2147483646))
end

-- ============================================================
-- НАСТРОЙКИ (все настраиваются в GUI, сохраняются в SETTINGS)
-- ============================================================
local CFG = {
  seed = 69001,

  -- чанки
  minChunkLength = 50,
  maxChunkLength = 400,
  baseChunkLength = 250,
  chunksAhead = 8,
  chunksBehind = 2,
  spawnHalfLength = 500,   -- дороги в обе стороны при спавне

  -- дорога (профиль зафиксирован 1:1 по Potato Forest — 9 м асфальт)
  meshStep = 6.0,          -- шаг продольной сетки (м); 250/6 ≈ 42 сегмента
  maxGradePercent = 9.0,   -- максимальный продольный уклон
  maxUpgradePercent = 15.0,-- уклон для перестраховочного моста

  -- параметры сложности (по ТЗ юзера)
  noise = 3,               -- 0..10 частота кручения внутри чанка
  insanity = 2,            -- 0..10 скачок длины чанков
  hillHeight = 4,          -- 0..10 амплитуда холмов
  hillFrequency = 3,       -- 0..10 частота холмов

  -- мир
  treeDensity = 8,         -- 0..10 плотность деревьев у дороги
  lodDistance = 120,       -- дальше этого — билборды вместо 3D-мешей
  treeWall = true,         -- стена леса за деревьями
  fogVisibility = 500.0,   -- дальность тумана (м)
  timeOfDay = 19.0,        -- час суток по умолчанию

  -- защита
  minTurnRadius = 40.0,    -- минимальный радиус поворота (м), физически проходимый
  bridgeClearance = 9.0,   -- высота моста над нижней дорогой при пересечении
  -- покрытие СТРИМИНГА в метрах (не в чанках): при коротких чанках
  -- число чанков растёт, но дорога всегда есть под колёсами
  streamAheadMeters = 1600,
  streamBehindMeters = 500,
  maxLiveChunks = 60,
}

local SETTINGS = {}
for k,v in pairs(CFG) do SETTINGS[k] = v end

-- ============================================================
-- СОСТОЯНИЕ
-- ============================================================
local active = false
local chunks = {}            -- index -> {object, s0, s1, meshes}
local pathPoints = {}        -- упорядоченные точки центральной линии {x,y,z,s,heading,grade,bank}
local nextS = 0              -- путь, до которого уже досчитана линия (вперёд)
local prevS = 0              -- назад
local cursorF = nil          -- состояние "вперёд"
local cursorB = nil          -- состояние "назад"
local lastBuildTime = 0
local collisionDirty = false
local ALL_OBJECTS = {}   -- все созданные ProceduralMesh (для полной зачистки)
local settingsDirty = false
local settingsChangedAt = 0
local lastSettingsUiError = nil

-- ============================================================
-- УТИЛИТЫ
-- ============================================================
local function clamp(x,a,b) return math.max(a, math.min(b, x)) end
local function lerp(a,b,t) return a + (b-a)*t end
local function smooth01(t) t = clamp(t,0,1); return t*t*t*(t*(t*6-15)+10) end

local function hash(n)
  local x = math.sin((n + SETTINGS.seed*13.37) * 127.1) * 43758.5453123
  return x - math.floor(x)
end

-- псевдослучайное в диапазоне [-1..1] от индекса
local function hash2(n) return hash(n)*2-1 end

-- сглаженный шум по "расстоянию" для высот
local function smoothNoise(d, scale, salt)
  local q = d/scale + salt
  local i = math.floor(q); local t = q-i
  t = smooth01(t)
  return lerp(hash(i+salt*31)*2-1, hash(i+1+salt*31)*2-1, t)
end

-- ============================================================
-- ГЕНЕРАЦИЯ ПРОФИЛЯ: типы секций по шуму/бешенству
-- ============================================================
-- Возвращает длину следующего чанка (м) и "тип" (для поворотов/холмов).
-- Шум ↑ => внутри чанка много мелких изгибов (эффективно короче "прямые участки")
-- Бешенство ↑ => длина чанков прыгает от min к max и обратно.
local function pickChunkLength(idx, direction)
  local n = SETTINGS.noise/10        -- 0..1
  local mad = SETTINGS.insanity/10   -- 0..1
  local r = hash(idx*3.11 + direction*17.7)

  -- Базовая длина: при бешенстве 0 — стабильная ~base; при 10 — разброс от min до max
  local target = lerp(SETTINGS.baseChunkLength,
                      lerp(SETTINGS.minChunkLength, SETTINGS.maxChunkLength, r),
                      mad)

  -- При высоком шуме чанки короче (чаще "события") — но не ниже min
  target = target * lerp(1.0, 0.45, n)
  target = clamp(target, SETTINGS.minChunkLength, SETTINGS.maxChunkLength)

  -- Округляем до "красивых" значений: 15, 25, 50, 100, 200, 300, 400
  local nice = {15, 25, 50, 100, 150, 200, 250, 300, 400}
  local best = nice[1]; local bestD = math.abs(target-best)
  for _,v in ipairs(nice) do
    local d = math.abs(target-v)
    if d < bestD then bestD, best = d, v end
  end
  if mad < 0.15 and n < 0.2 then best = SETTINGS.baseChunkLength end
  return best
end

-- Тип поворота для чанка: 0=прямая, 1=левая дуга, 2=правая дуга, 3=S, 4=шпилька
local function pickTurnType(idx, length, direction)
  local n = SETTINGS.noise/10
  -- С ростом шума вероятность прямых падает, поворотов растёт
  local r = hash(idx*7.93 + direction*31.3)
  if r > lerp(0.92, 0.25, n) then
    -- особое "событие": S или шпилька
    if hash(idx*11.1) > 0.55 then return 3 end
    return 4
  end
  if r > lerp(0.55, 0.05, n) then
    return (hash(idx*5.37) > 0.5) and 1 or 2
  end
  return 0
end

-- Максимальная кривизна (рад/м) для типа и длины при данном радиусе
local function curvatureFor(turnType, length, idx)
  local maxK = 1.0 / SETTINGS.minTurnRadius
  if turnType == 0 then return 0 end
  if turnType == 1 or turnType == 2 then
    -- дуга на 20..60 градусов, но не круче minTurnRadius
    local deg = lerp(20, 60, hash(idx*2.22))
    local k = math.rad(deg)/length
    return clamp(k, -maxK*0.35, maxK*0.35) * ((turnType==1) and 1 or -1)
  elseif turnType == 3 then
    -- S: два полуповорота по половине длины
    local k = math.rad(lerp(18, 35, hash(idx*4.44)))/(length*0.5)
    return clamp(k, 0, maxK*0.6) * (hash(idx*6.66)>0.5 and 1 or -1)
  else
    -- шпилька: круто, но не круче minTurnRadius
    local k = math.rad(75)/length
    return clamp(k, 0, maxK) * (hash(idx*8.88)>0.5 and 1 or -1)
  end
end

-- ============================================================
-- ГРАНИЦЫ ЧАНКОВ
-- ============================================================
-- fwdBounds[1] = 0 (старт чанка 0). Чанк i (i>=0) занимает
-- [fwdBounds[i+1], fwdBounds[i+2]].
-- bwdBounds[1] = 0. Чанк -k (k>=1) занимает
-- [bwdBounds[k+2], bwdBounds[k+1]].
local fwdBounds = {0}
local bwdBounds = {0}

local function ensureFwdChunk(i)
  while #fwdBounds < i + 2 do
    local idx = #fwdBounds - 1          -- 0-based номер следующего чанка
    local len = pickChunkLength(idx, 1)
    fwdBounds[#fwdBounds + 1] = fwdBounds[#fwdBounds] + len
  end
end

local function ensureBwdChunk(k)        -- k >= 0: сколько чанков назад нужно
  while #bwdBounds < k + 2 do
    local idx = #bwdBounds - 1
    local len = pickChunkLength(idx, -1)
    bwdBounds[#bwdBounds + 1] = bwdBounds[#bwdBounds] - len
  end
end

-- ============================================================
-- ТРАЕКТОРИЯ
-- ============================================================
local pathX, pathY, pathZ, pathH, pathG = {}, {}, {}, {}, {}
local pathMin, pathMax = 0, 0          -- диапазон s, для которого есть точки
local cursorF = nil                    -- вперёд: s = 0,1,2,...
local cursorB = nil                    -- назад:  собственный курс, смотрит в -y

local ROAD_BASE_Z = 15.0   -- выше невидимого ground plane движка (z=0)
local ROAD_MIN_Z  = 5.0    -- дорога НИКОГДА не уходит под пол

local function newCursor(heading)
  return {x=0, y=0, z=ROAD_BASE_Z, heading=heading, grade=0, s=0}
end

-- Кривизна (рад/м) на текущем участке. turnType: 0 прямо, 1 лево, 2 право, 3 S, 4 шпилька
-- Длина зоны сглаживания на стыках чанков (м).
-- Раньше кривизна на границе менялась скачком (k -> 0 или k -> -k),
-- из-за чего стык чанков выглядел как резкий угол.
local BOUNDARY_BLEND = 30.0

local function curvatureAt(turnType, chunkLen, idx, sInside)
  local maxK = 1.0 / SETTINGS.minTurnRadius
  if turnType == 0 then return 0 end
  local k = 0
  if turnType == 1 or turnType == 2 then
    local deg = lerp(20, 60, hash(idx*2.22))
    k = math.rad(deg) / chunkLen
    k = math.min(k, maxK*0.5)
    if turnType == 2 then k = -k end
  elseif turnType == 3 then
    -- S: первый полуучасток влево, второй вправо
    local deg = lerp(18, 40, hash(idx*4.44))
    k = math.rad(deg) / (chunkLen*0.5)
    k = math.min(k, maxK*0.7)
    if sInside > chunkLen*0.5 then k = -k end
    if hash(idx*6.66) > 0.5 then k = -k end
  else
    -- шпилька: до 75°, но радиус не ниже minTurnRadius
    local deg = lerp(60, 75, hash(idx*8.88))
    k = math.rad(deg) / chunkLen
    k = math.min(k, maxK)
    if hash(idx*8.88) > 0.5 then k = -k end
  end
  -- СГЛАЖИВАНИЕ СТЫКОВ: кривизна плавно нарастает от 0 в начале чанка и
  -- плавно уходит в 0 в конце. На границе с соседним чанком k = 0 с обеих
  -- сторон -> стык без излома, дорога не "ломается" углом.
  local bl = math.min(BOUNDARY_BLEND, chunkLen*0.35)
  if bl > 0.5 then
    local wIn  = smooth01(clamp(sInside / bl, 0, 1))
    local wOut = smooth01(clamp((chunkLen - sInside) / bl, 0, 1))
    k = k * wIn * wOut
  end
  return k
end

-- Продвинуть курсор на ds (всегда вперёд в его собственной системе).
-- dirSign = 1 для переднего пути, -1 для заднего (хранится знак s).
local function advanceCursor(cursor, ds, dirSign, idx, chunkLen, sInside, turnType)
  local k = curvatureAt(turnType, chunkLen, idx, sInside)
  cursor.heading = cursor.heading + k*ds

  -- Жёсткое «без разворота»: курс не уходит от своего старта больше ±75°.
  -- Это гарантирует, что дорога не замыкается в петлю и не идёт поперёк себя.
  local dev = cursor.heading - (dirSign > 0 and 0 or math.pi)
  local maxDev = math.rad(75)
  if dev > maxDev then cursor.heading = math.pi*(dirSign>0 and 0 or 1) + maxDev end
  if dev < -maxDev then cursor.heading = math.pi*(dirSign>0 and 0 or 1) - maxDev end

  -- высота: два шума
  local amp = lerp(0.0, 45.0, SETTINGS.hillHeight/10)
  local freqScale = lerp(1200.0, 260.0, SETTINGS.hillFrequency/10)
  local desiredZ = ROAD_BASE_Z
    + amp*smoothNoise(cursor.s, freqScale, 3)
    + amp*0.35*smoothNoise(cursor.s, freqScale*0.6, 7)

  local maxGrade = SETTINGS.maxGradePercent/100
  local rawGrade = (desiredZ - cursor.z)/math.max(ds,0.001)
  rawGrade = clamp(rawGrade, -maxGrade, maxGrade)
  local maxDelta = math.max(0.0004, maxGrade*ds/150)
  cursor.grade = clamp(rawGrade, cursor.grade-maxDelta, cursor.grade+maxDelta)
  cursor.grade = clamp(cursor.grade, -maxGrade, maxGrade)
  cursor.z = cursor.z + cursor.grade*ds
  if cursor.z < ROAD_MIN_Z then cursor.z = ROAD_MIN_Z end

  cursor.x = cursor.x + math.sin(cursor.heading)*ds
  cursor.y = cursor.y + math.cos(cursor.heading)*ds
  cursor.s = cursor.s + ds
end

-- Достроить точки пути вперёд до s = upTo (upTo > 0)
local function ensurePath(upTo)
  if not cursorF then return end
  while pathMax < upTo do
    local sNew = pathMax + 1
    local k = 0
    while true do
      ensureFwdChunk(k)
      if sNew < fwdBounds[k+2] then break end
      k = k + 1
    end
    local s0, s1 = fwdBounds[k+1], fwdBounds[k+2]
    local chunkLen = s1 - s0
    local tt = pickTurnType(k, chunkLen, 1)
    advanceCursor(cursorF, 1.0, 1, k, chunkLen, sNew - s0, tt)
    pathMax = sNew
    pathX[sNew],pathY[sNew],pathZ[sNew],pathH[sNew],pathG[sNew] =
      cursorF.x, cursorF.y, cursorF.z, cursorF.heading, cursorF.grade
  end
end

-- Достроить точки пути назад до s = upTo (upTo < 0)
local function ensurePathBack(upTo)
  if not cursorB then return end
  while pathMin > upTo do
    local sNew = pathMin - 1
    local k = 0
    while true do
      ensureBwdChunk(k)
      if sNew > bwdBounds[k+2] then break end
      k = k + 1
    end
    local sNeg, sPos = bwdBounds[k+2], bwdBounds[k+1]
    local chunkLen = sPos - sNeg
    local tt = pickTurnType(k, chunkLen, -1)
    advanceCursor(cursorB, 1.0, -1, k, chunkLen, sPos - sNew, tt)
    pathMin = sNew
    -- КУРС В ТОЧКАХ ЗАДНЕГО ПУТИ РАНЬШЕ БЫЛ ПЕРЕВЁРНУТ.
    -- cursorB.heading — направление ДВИЖЕНИЯ курсора (назад, т.е. ~pi).
    -- А pathH должен хранить тангент кривой в направлении +s — он
    -- противоположный (heading + pi). Из-за этого вокруг спавна рамка
    -- сечения разворачивалась на 180 градусов, и лента газона/стены уходила
    -- гигантским клином (баг со скринов юзера).
    -- zigzag сглаживания на границе — знак тангента от этого не меняется.
    -- Также: grade инвертируется, т.к. при движении в -s высота меняется
    -- в обратную сторону.
    local tangent = cursorB.heading + math.pi
    pathX[sNew],pathY[sNew],pathZ[sNew],pathH[sNew],pathG[sNew] =
      cursorB.x, cursorB.y, cursorB.z, tangent, -cursorB.grade
  end
end

-- ============================================================
-- МЕШИ
-- ============================================================
local function newMesh(material)
  return {verts={}, uvs={}, normals={}, faces={}, material=material}
end

local function addVertex(mesh, p, u, v, n)
  -- Индексы в faces 0-based (проверено по рабочему коду BeamNG.Earth):
  -- данные лежат в verts[idx+1] (Lua-массивы 1-based), а face.v = idx.
  local idx0 = #mesh.verts
  local k = idx0 + 1
  mesh.verts[k]   = {x=p.x, y=p.y, z=p.z}
  mesh.uvs[k]     = {u=u, v=v}
  mesh.normals[k] = {x=n.x, y=n.y, z=n.z}
  return idx0
end

local function tri(mesh, a,b,c)
  local n = #mesh.faces
  mesh.faces[n+1] = {v=a,u=a,n=a}
  mesh.faces[n+2] = {v=b,u=b,n=b}
  mesh.faces[n+3] = {v=c,u=c,n=c}
end

-- Фрейм сечения: right/up в точке
local function frameAt(p)
  local h = p.heading or 0
  local fx, fy, fz = math.sin(h), math.cos(h), p.grade or 0
  local fl = math.sqrt(fx*fx+fy*fy+fz*fz); if fl < 1e-4 then fl = 1 end
  fx, fy, fz = fx/fl, fy/fl, fz/fl
  local horiz = math.sqrt(fx*fx+fy*fy); if horiz < 1e-4 then horiz = 1 end
  local rx, ry = fy/horiz, -fx/horiz
  local ux, uy, uz = ry*fz, -rx*fz, horiz
  local ul = math.sqrt(ux*ux+uy*uy+uz*uz); if ul < 1e-4 then ul = 1 end
  ux,uy,uz = ux/ul, uy/ul, uz/ul
  local bank = p.bank or 0
  local cb, sb = math.cos(bank), math.sin(bank)
  local right = {x=rx*cb+ux*sb, y=ry*cb+uy*sb, z=uz*sb}
  local up    = {x=ux*cb-rx*sb, y=uy*cb-ry*sb, z=uz*cb}
  return right, up
end

local function offsetPoint(p, right, up, off, lift)
  return {
    x = p.x + right.x*off + up.x*(lift or 0),
    y = p.y + right.y*off + up.y*(lift or 0),
    z = p.z + right.z*off + up.z*(lift or 0),
  }
end

-- ПРОФИЛЬ ДОРОГИ (по Potato Forest, но с полноценной обочиной):
--   асфальт  4.5 + 4.5 = 9 м, корона 6 см
--   обочина  2.5 м с падением 0.30 м  (машина может встать целиком)
--   трава    плоская 20 м до стены леса
local PROFILE = {
  asphaltHalf  = 4.5,
  shoulderW    = 2.5,     -- по ТЗ: 2.5 м с каждой стороны
  shoulderDrop = 0.30,
  crownRise    = 0.06,
  flatGrassW   = 20.0,
}

-- Правильный winding: в BeamNG лицевая сторона — CW при взгляде СВЕРХУ (nz<0).
local function triUp(mesh, a, b, c)
  local va, vb, vc = mesh.verts[a+1], mesh.verts[b+1], mesh.verts[c+1]
  local ux, uy = vb.x-va.x, vb.y-va.y
  local vx, vy = vc.x-va.x, vc.y-va.y
  local nz = ux*vy - uy*vx
  if nz <= 0 then
    mesh.faces[#mesh.faces+1] = {v=a,u=a,n=a}
    mesh.faces[#mesh.faces+1] = {v=b,u=b,n=b}
    mesh.faces[#mesh.faces+1] = {v=c,u=c,n=c}
  else
    mesh.faces[#mesh.faces+1] = {v=a,u=a,n=a}
    mesh.faces[#mesh.faces+1] = {v=c,u=c,n=c}
    mesh.faces[#mesh.faces+1] = {v=b,u=b,n=b}
  end
end

-- Единый мировой фрейм сечения: тангент из соседних точек, right = (ty,-tx).
-- Не зависит от heading, поэтому вперёд и назад строятся одинаково.
local function makeFrameFn(samples)
  local n = #samples
  return function(i)
    -- центральная разность; на торцах работают сэмплы-фантомы (см. samplePath),
    -- поэтому тангент у края такой же точный, как в середине
    local a = samples[math.max(1, i-1)]
    local b = samples[math.min(n, i+1)]
    local tx, ty = b.x - a.x, b.y - a.y
    local l = math.sqrt(tx*tx + ty*ty)
    if l < 1e-6 then tx, ty, l = 0, 1, 1 end
    tx, ty = tx/l, ty/l
    local rx, ry = ty, -tx
    local grade = (b.z - a.z) / math.max(l, 1e-6)
    local ux, uy, uz = -tx*grade, -ty*grade, 1
    local ul = math.sqrt(ux*ux + uy*uy + uz*uz)
    return {x=rx, y=ry, z=0}, {x=ux/ul, y=uy/ul, z=uz/ul}
  end
end

-- Лента по профилю. uMode:
--   "strip"    — U идёт ПОПЕРЁК (0..1 по ширине профиля)
--   "along"    — U вдоль дороги (тайлы), V поперёк
local function buildRibbon(samples, offsets, material, uMode, samplesFull)
  local mesh = newMesh(material)
  -- тангенты считаем по ПОЛНОМУ массиву (с фантомами), чтобы торцы совпадали
  local frameSrc = samplesFull or samples
  -- карта: индекс настоящего сэмпла -> индекс во фрейм-массиве
  local frame = makeFrameFn(frameSrc)
  local frameIdx = {}
  do
    local j = 1
    for i, p in ipairs(frameSrc) do
      if not p.phantom then frameIdx[j] = i; j = j + 1 end
    end
  end
  local rows = {}
  for i, p in ipairs(samples) do
    local right, up = frame(frameIdx[i] or i)
    local pts = {}
    local okRow = true
    for j, o in ipairs(offsets) do
      local q = offsetPoint(p, right, up, o.off, o.dz)
      -- вырожденная точка (NaN/бесконечность) -> ряд не годится
      if q.x ~= q.x or q.y ~= q.y or q.z ~= q.z
         or math.abs(q.x) == math.huge or math.abs(q.y) == math.huge
         or math.abs(q.z) == math.huge then
        okRow = false
      end
      pts[j] = q
    end
    rows[i] = okRow and { pts = pts, n = up, s = p.s } or nil
  end
  -- выбрасываем дырявые ряды, но не даём индексам разъехаться
  local clean = {}
  for i = 1, #samples do
    clean[i] = rows[i]
  end
  for i = 1, #clean-1 do
    if clean[i] and clean[i+1] then
    local A, B = clean[i], clean[i+1]
    for j = 1, #offsets-1 do
      local i0, i1, i2, i3
      if uMode == "along" then
        -- U вдоль дороги, V поперёк (для масок, у которых переход по вертикали картинки)
        local uA, uB = A.s/9.7, B.s/9.7
        local v0, v1 = offsets[j].u, offsets[j+1].u
        i0 = addVertex(mesh, A.pts[j],   uA, v0, A.n)
        i1 = addVertex(mesh, A.pts[j+1], uA, v1, A.n)
        i2 = addVertex(mesh, B.pts[j+1], uB, v1, B.n)
        i3 = addVertex(mesh, B.pts[j],   uB, v0, B.n)
      else
        local u0, u1 = offsets[j].u, offsets[j+1].u
        i0 = addVertex(mesh, A.pts[j],   u0, A.s/10, A.n)
        i1 = addVertex(mesh, A.pts[j+1], u1, A.s/10, A.n)
        i2 = addVertex(mesh, B.pts[j+1], u1, B.s/10, B.n)
        i3 = addVertex(mesh, B.pts[j],   u0, B.s/10, B.n)
      end
      triUp(mesh, i0, i2, i1)
      triUp(mesh, i0, i3, i2)
    end
    end
  end
  return mesh
end

-- АСФАЛЬТ: 9 м = ДВЕ ПОЛОСЫ ПО 4.5 м, 1:1 КАК В POTATO FOREST.
-- В road_mask.png линии лежат на u=0.0157 / 0.3894 (пунктир) / 0.7632 (сплошная),
-- а в PF полоса натянута ровно на 0.3894..0.7632 (замерено: это 4.5 м в мире).
-- Значит КАЖДАЯ полоса имеет: ПУНКТИР на внутреннем крае (осевая),
-- СПЛОШНУЮ на внешнем (кромка). Левая полоса = зеркально.
-- Раньше тянули одну UV на все 9 м -> правая сплошная уезжала на 76% ширины
-- вместо кромки, и справа дорога казалась «без линии».
local ROAD_U_IN  = 0.3894   -- пунктир (осевая линия)
local ROAD_U_OUT = 0.7632   -- сплошная (кромка асфальта)
local function meshForRoad(samples, material, sAll)
  local h = PROFILE.asphaltHalf
  local meshes = {}
  for lane = -1, 1, 2 do
    local offs = {}
    for j = 0, 6 do
      local t = j/6
      local off = lane*h*t            -- от 0 (ось) до lane*h (кромка)
      local dz = PROFILE.crownRise * (1 - t)   -- корона: к центру выше
      -- левая полоса зеркальна: у оси пунктир, у кромки сплошная
      local uu = ROAD_U_IN + (ROAD_U_OUT - ROAD_U_IN)*t
      offs[#offs+1] = { off = off, dz = dz, u = uu }
    end
    meshes[#meshes+1] = buildRibbon(samples, offs, material, "strip", sAll)
  end
  -- склеиваем две полосы в один сабмеш
  local merged = newMesh(material)
  local base = 0
  for _, m in ipairs(meshes) do
    for k = 1, #m.verts do
      merged.verts[#merged.verts+1]   = m.verts[k]
      merged.uvs[#merged.uvs+1]       = m.uvs[k]
      merged.normals[#merged.normals+1] = m.normals[k]
    end
    for _, f in ipairs(m.faces) do
      merged.faces[#merged.faces+1] = {v=f.v+base, u=f.u+base, n=f.n+base}
    end
    base = base + #m.verts
  end
  return merged
end

-- ОБОЧИНА: 2.5 м, падение 0.30 м.
-- 1:1 ПО ЭТАЛОНУ PF (Road_Edge из potato.dae, замерено по 14 904 вершинам):
--   V идёт ПОПЕРЁК: V=0.01 у асфальта (земля/гравий, чёрная зона маски)
--                    V=1.0 у травы (белая зона)
--   U идёт ВДОЛЬ дороги тайлами ~9.7 м (маска повторяется, не растягивается)
local function meshForShoulder(samples, side, material, sAll)
  local h = PROFILE.asphaltHalf
  local w = PROFILE.shoulderW
  -- ВАЖНО: V=0.02 в маске edge_mask — это ВЕРХ картинки = тёмная зона = ЗЕМЛЯ/гравий.
  -- (в маске alpha растёт сверху вниз: y=0 чёрный -> y=1 белый; материал с opacityMap
  -- берёт белое как «показать слой», значит белое = трава, чёрное = земля)
  -- Ставили V=0.01 у асфальта и получали ТРАВУ у асфальта — цвет был перевёрнут.
  local offs = {
    { off = side*h,           dz = 0.0,                      u = 0.98 },  -- у асфальта: ЗЕМЛЯ/гравий
    { off = side*(h + w*0.5), dz = -PROFILE.shoulderDrop*0.5, u = 0.50 },
    { off = side*(h + w),     dz = -PROFILE.shoulderDrop,      u = 0.02 },  -- наружу: ТРАВА
  }
  -- uMode="along": U = s/tile, V = offsets[].u  (та же раскладка, что в PF)
  return buildRibbon(samples, offs, material, "along", sAll)
end

-- ПЛОСКАЯ ТРАВА: 20 м, потом "юбка" вниз далеко за лесом
local function meshForGrass(samples, side, material, sAll)
  local h = PROFILE.asphaltHalf
  local o0 = h + PROFILE.shoulderW
  local offs = {
    { off = side*o0,                             dz = -PROFILE.shoulderDrop, u = 0.0 },
    { off = side*(o0 + PROFILE.flatGrassW*0.5),  dz = -PROFILE.shoulderDrop, u = 0.5 },
    { off = side*(o0 + PROFILE.flatGrassW),      dz = -PROFILE.shoulderDrop, u = 1.0 },
    { off = side*(o0 + PROFILE.flatGrassW + 25), dz = -PROFILE.shoulderDrop - 8, u = 1.5 },
  }
  return buildRibbon(samples, offs, material, "strip", sAll)
end

-- ДЕРЕВО POTATO FOREST — ЭТАЛОННАЯ ГЕОМЕТРИЯ (не тронута, 1:1 из DAE).
-- Один PF-сорт: X-крест из ДВУХ плоскостей (4 треугольника), ширина 0.517H,
-- высота эталона 21.94 м. Стойки строго вертикальны (отклонение 0.8%).
-- Координаты нормированы: (x/H, y/H, z/H), база = центр X.
local PF_TREE = {
  H = 21.94,
  tris = {
    { {p={-0.28866, -0.08992, 0.99453}, uv={1, 1}},
      {p={ 0.18529,  0.12870, 0.00546}, uv={0, 0}},
      {p={-0.28652, -0.08226, 0.00000}, uv={1, 0}} },
    { {p={-0.28866, -0.08992, 0.99453}, uv={1, 1}},
      {p={ 0.18293,  0.12114, 1.00000}, uv={0, 1}},
      {p={ 0.18529,  0.12870, 0.00546}, uv={0, 0}} },
    { {p={-0.15190,  0.26297, 0.99554}, uv={0, 1}},
      {p={ 0.03795, -0.22058, 0.00488}, uv={1, 0}},
      {p={ 0.04541, -0.22291, 0.99950}, uv={1, 1}} },
    { {p={-0.15190,  0.26297, 0.99554}, uv={0, 1}},
      {p={-0.15918,  0.26511, 0.00088}, uv={0, 0}},
      {p={ 0.03795, -0.22058, 0.00488}, uv={1, 0}} },
  },
}

-- БИЛБОРД ДЕРЕВА для дальнего LOD.
-- ВАЖНО: раньше эта функция ВЫЗЫВАЛАСЬ в meshForTrees, но НЕ БЫЛА ОПРЕДЕЛЕНА.
-- Это была мина: любое дерево дальше lodDistance роняло построение чанка.
-- Две скрещённые плоскости с текстурой PF-дерева, 4 треугольника вместо 36.
local function addTreeBillboard(mesh, base, yaw, hgt, wgt, upv)
  local hw = wgt * 0.5
  local cy, sy = math.cos(yaw), math.sin(yaw)
  -- две перпендикулярные плоскости (крест) — не выглядит плоским с любого угла
  local planes = { {cy, sy}, {-sy, cy} }
  for _, d in ipairs(planes) do
    local dx, dy = d[1]*hw, d[2]*hw
    local a = addVertex(mesh, {x=base.x-dx, y=base.y-dy, z=base.z},     0.0, 1.0, upv)
    local b = addVertex(mesh, {x=base.x+dx, y=base.y+dy, z=base.z},     1.0, 1.0, upv)
    local c = addVertex(mesh, {x=base.x+dx, y=base.y+dy, z=base.z+hgt}, 1.0, 0.0, upv)
    local e = addVertex(mesh, {x=base.x-dx, y=base.y-dy, z=base.z+hgt}, 0.0, 0.0, upv)
    mesh.faces[#mesh.faces+1] = {v=a,u=a,n=a}
    mesh.faces[#mesh.faces+1] = {v=b,u=b,n=b}
    mesh.faces[#mesh.faces+1] = {v=c,u=c,n=c}
    mesh.faces[#mesh.faces+1] = {v=a,u=a,n=a}
    mesh.faces[#mesh.faces+1] = {v=c,u=c,n=c}
    mesh.faces[#mesh.faces+1] = {v=e,u=e,n=e}
  end
end

-- Одно дерево: base (мир), yaw, ВЫСОТА в метрах. Стойки всегда вертикальны —
-- XY поворачиваем только вокруг Z, высоту масштабируем отдельно.
local function addPFTree(mesh, base, yaw, hgt, upv)
  local sc = hgt / PF_TREE.H
  local ch, sh = math.cos(yaw), math.sin(yaw)
  for _, t in ipairs(PF_TREE.tris) do
    local ids = {}
    for ci, corner in ipairs(t) do
      -- X/Y масштабируются по высоте (дерево остаётся пропорциональным)
      local px, py = corner.p[1]*hgt, corner.p[2]*hgt
      local rx = px*ch - py*sh
      local ry = px*sh + py*ch
      local wp = { x = base.x + rx, y = base.y + ry, z = base.z + corner.p[3]*hgt }
      -- DAE: верх v=1; BeamNG рисует v=0 сверху -> флип
      ids[ci] = addVertex(mesh, wp, corner.uv[1], 1.0 - corner.uv[2], upv)
    end
    mesh.faces[#mesh.faces+1] = {v=ids[1],u=ids[1],n=ids[1]}
    mesh.faces[#mesh.faces+1] = {v=ids[2],u=ids[2],n=ids[2]}
    mesh.faces[#mesh.faces+1] = {v=ids[3],u=ids[3],n=ids[3]}
  end
end

-- ДЕРЕВЬЯ С LOD:
--   близко (< lodDistance) — настоящий PF-меш (4 tri)
--   далеко — билборд-крест (4 tri)
-- ПРАВИЛА:
--   * от кромки асфальта (4.5 м) — трава минимум 3 м, деревья с 7.5 м
--   * кромка кроны не залезает на обочину: радиус кроны ~0.2*h
--   * чем ближе дерево к дороге, тем оно МЕНЬШЕ (5–14 м)
--   * у стены — гиганты (15–30 м)
local function meshForTrees(samples, side, density, idx)
  if density <= 0 then return nil end
  local mesh = newMesh("level69_tree")
  local frame = makeFrameFn(samples)
  local treeline = PROFILE.asphaltHalf + PROFILE.shoulderW   -- 7.0
  local spacerBase = lerp(6.0, 1.5, density/10)
  local target = lerp(0.15, 1.0, density/10)
  local lodDist = SETTINGS.lodDistance or 120

  local s = samples[1].s
  local sEnd = samples[#samples].s
  while s < sEnd do
    if hash(idx*97.3 + s*0.77 + side*13.1) < target then
      local wi = 1
      for k = 1, #samples do if samples[k].s <= s then wi = k end end
      local P = samples[wi]
      local right, up = frame(wi)

      -- ряд 0..4: 9, 12, 15, 18, 21 м от оси (обочина кончается на 7.0)
      -- Юзер заметил, что деревья ушли вглубь — подтягиваем лес к дороге:
      -- 2 м травы за обочиной (было 3), шаг между рядами 3 м (было 4).
      local row = math.floor(hash(idx*3.3+s+side)*5)
      local rowT = row/4
      local distFromRoad = treeline + 2.0 + row*3.0
      -- ТРЕБОВАНИЕ: ближе к дороге — мельче. Крона (0.16H) не должна
      -- доставать до обочины: distFromRoad - 0.16*h >= treeline + 0.5
      local maxH = (distFromRoad - treeline - 0.4) / 0.16
      local hgt = lerp(5.0 + hash(idx*5.1+s)*9.0,     -- 5..14 у дороги
                       15.0 + hash(idx*5.1+s)*15.0,   -- 15..30 у стены
                       rowT)
      if hgt > maxH then hgt = math.max(5.0, maxH) end
      local off = side*distFromRoad

      local base = offsetPoint(P, right, up, off, -PROFILE.shoulderDrop)
      local yaw = hash(idx*9.9+s)*6.2831

      -- LOD по РЕАЛЬНОМУ расстоянию от машины (раньше camS всегда был nil,
      -- и вся ветка билбордов была мертва). Если машины нет — всё PF-мешами.
      local camDist = 0
      local cx, cy = SETTINGS._camPosX, SETTINGS._camPosY
      if cx then
        local ddx, ddy = base.x - cx, base.y - cy
        camDist = math.sqrt(ddx*ddx + ddy*ddy)
      end
      if camDist < lodDist then
        addPFTree(mesh, base, yaw, hgt, up)
      else
        addTreeBillboard(mesh, base, yaw, hgt, hgt*0.42, up)
      end
    end
    s = s + spacerBase * (0.6 + hash(idx*13.7+s)*0.8)
  end
  if #mesh.verts == 0 then return nil end
  return mesh
end

-- Сэмплируем участок пути [s0, s1] с шагом SETTINGS.meshStep
-- ГЛАВНЫЙ ФИКС ШВОВ: pathX/pathY/pathZ индексируются ЦЕЛЫМИ s.
-- Раньше сэмпл брал pathX[s] при дробном s (s0=37, шаг 6 -> s=43,49...)
-- и Lua молча округлял ключ: pathX[42.99999] = nil либо брал чужую точку.
-- Теперь интерполируем между двумя целыми s — последний сэмпл чанка и первый
-- сэмпл следующего встают в ОДНУ точку, шва нет.
local function pathAt(st)
  local s0 = math.floor(st); local s1 = s0 + 1

  -- БАГ 1: если второй точки нет - раньше молча возвращалась ПЕРВАЯ, и
  -- сэмпл «залипал» в чужой точке. На торце чанка это давало клин:
  -- ряд вершин схлопывался в одну точку, треугольник растягивался в иглу
  -- (юзер видел острый клин газона и висящую стену леса).
  -- Теперь: нет данных -> честно говорим об этом вызывающему.
  if pathX[s0] == nil then return nil end
  if pathX[s1] == nil then return pathX[s0], pathY[s0], pathZ[s0], pathH[s0], pathG[s0] end

  local t = st - s0
  -- БАГ 2: углы (heading) нельзя интерполировать напрямую.
  -- В заднем направлении курс стартует с pi, и на переходе 3.14 -> -3.13
  -- прямая интерполяция проскакивает через НОЛЬ, поворачивая кадр сечения
  -- на 180 градусов. Рамка сечения разворачивалась, и лента земли уходила
  -- в сторону гигантским клином. Интерполируем по КРАТЧАЙШЕЙ дуге.
  local h0, h1 = pathH[s0], pathH[s1]
  local dh = h1 - h0
  -- нормализуем разницу в (-pi, pi]: берём КРАТЧАЙШУЮ дугу.
  -- Без этого переход через +-pi давал разворот рамки сечения на 180 град.
  while dh >  math.pi do dh = dh - 2*math.pi end
  while dh <= -math.pi do dh = dh + 2*math.pi end
  local hh = h0 + dh * t
  -- отдаём угол в нормальном диапазоне (-pi, pi]
  while hh >  math.pi do hh = hh - 2*math.pi end
  while hh <= -math.pi do hh = hh + 2*math.pi end

  return lerp(pathX[s0], pathX[s1], t),
         lerp(pathY[s0], pathY[s1], t),
         lerp(pathZ[s0], pathZ[s1], t),
         hh,
         lerp(pathG[s0], pathG[s1], t)
end

-- Возвращает СЕТКУ чанка + по одному сэмплу-«фантому» за каждой границей.
-- Фантомы нужны ТОЛЬКО для расчёта тангентов на торцах: без них нормаль
-- крайнего ряда считалась по односторонней разности, у соседнего чанка —
-- по другой, и на стыке появлялся светлый шов.
local function samplePath(s0, s1)
  local out = {}
  local step = SETTINGS.meshStep
  local nseg = math.max(1, math.ceil((s1 - s0) / step - 0.001))
  local ds = (s1 - s0) / nseg

  -- ВАЖНО: если точки пути для какого-то s НЕТ (pathAt вернул nil), мы
  -- ПРОПУСКАЕМ этот ряд, а не подставляем чужую точку. Раньше подстановка
  -- схлопывала ряд вершин в одну точку -> треугольник-игла (клин газона
  -- и рваный низ стены леса на скрине юзера).
  local function push(st, phantom)
    local x, y, z, h, gd = pathAt(st)
    if not x then return false end
    -- защита от мусора: координаты должны быть конечными числами
    if x ~= x or y ~= y or z ~= z then return false end
    out[#out+1] = { s = st, x = x, y = y, z = z, heading = h or 0,
                    grade = gd or 0, phantom = phantom or false }
    return true
  end

  push(clamp(s0 - ds, pathMin, pathMax), true)
  for k = 0, nseg do
    push(s0 + ds * k, false)
  end
  push(clamp(s1 + ds, pathMin, pathMax), true)
  return out
end

-- СТЕНА ЛЕСА (treewall): вертикальный занавес.
-- UV: U вдоль дороги (тайл 18 м), V по высоте.
-- ВАЖНО: верх стены уходит ВЫШЕ текстуры (V слегка < 0), чтобы не было
-- видно резкую горизонтальную линию — текстура сверху "растворяется".
local function meshForTreeWall(samples, side)
  local mesh = newMesh("level69_treewall")
  local h = PROFILE.asphaltHalf
  local wallOff = h + PROFILE.shoulderW + PROFILE.flatGrassW - 2.0
  local wallH = 20.0
  local tileLen = 18.0

  local rows = {}
  for i, p in ipairs(samples) do
    local a = samples[math.max(1, i-1)]
    local b = samples[math.min(#samples, i+1)]
    local tx, ty = b.x-a.x, b.y-a.y
    local l = math.sqrt(tx*tx+ty*ty); if l < 1e-6 then tx,ty,l = 0,1,1 end
    tx, ty = tx/l, ty/l
    local rx, ry = ty, -tx
    local off = side*wallOff
    -- стена висела в воздухе рваными кусками из-за вырожденных рядов
    if rx ~= rx or ry ~= ry or p.x ~= p.x or p.z ~= p.z then rows[i] = nil else
    rows[i] = {
      bx = p.x + rx*off, by = p.y + ry*off,
      bz = p.z - PROFILE.shoulderDrop - 3.0,
      s = p.s,
      nx = -side*rx, ny = -side*ry,
    }
    end
  end

  for i = 1, #samples-1 do
    local A, B = rows[i], rows[i+1]
    if A and B then
    local n = {x=A.nx, y=A.ny, z=0}
    local uA, uB = A.s/tileLen, B.s/tileLen
    local a0 = addVertex(mesh, {x=A.bx,y=A.by,z=A.bz},           uA, 1.00, n)
    local a1 = addVertex(mesh, {x=A.bx,y=A.by,z=A.bz+wallH+10.0}, uA, 0.02, n)
    local b1 = addVertex(mesh, {x=B.bx,y=B.by,z=B.bz+wallH+10.0}, uB, 0.02, n)
    local b0 = addVertex(mesh, {x=B.bx,y=B.by,z=B.bz},           uB, 1.00, n)
    tri(mesh, a0, b1, a1)
    tri(mesh, a0, b0, b1)
    end
  end
  if #mesh.verts == 0 then return nil end
  return mesh
end

-- ============================================================
-- ЧАНКИ
-- ============================================================
-- Поколение: при каждом R имена получают новый суффикс.
-- Без этого второй R регистрировал те же имена (level69_chunk_0) -> движок
-- либо отказывал в регистрации, либо оставлял старый объект жить в дереве,
-- и на карте копился мусор (баг юзера: "R наплодила кучу мусора").
local GENERATION = 0

local function spawnObject(name)
  local obj = createObject("ProceduralMesh")
  obj:setPosition(vec3(0,0,0))
  obj.canSave = false
  local uname = "level69_g"..tostring(GENERATION).."_"..name
  obj:registerObject(uname)
  pcall(function() scenetree.MissionGroup:add(obj.obj) end)
  ALL_OBJECTS[#ALL_OBJECTS+1] = obj
  return obj
end

-- Удалить объект.
-- ВАЖНО: только ОДИН вызов delete(). Раньше было obj:delete() + obj.obj:delete() -
-- второй бил по уже освобождённому SceneObject, а движок может отдать этот
-- адрес новому объекту -> удалялся ЧУЖОЙ только что созданный чанк
-- (дорога пропадала кусками). Один delete() - как в рабочем BeamNG.Earth.
local function destroyObject(obj)
  if not obj then return end
  if obj.__deleted then return end
  obj.__deleted = true
  pcall(function() obj:delete() end)
end

-- Аварийная зачистка: перебрать дерево миссии и снести ВСЁ с префиксом level69_.
-- Спасает, если объект потерялся (Lua-ошибка посреди buildChunk) и его ссылка
-- не попала ни в chunks, ни в ALL_OBJECTS.
local function purgeSceneTree()
  if not scenetree or not scenetree.MissionGroup then return 0 end
  local victims = {}
  local ok = pcall(function()
    for _, o in ipairs(scenetree.MissionGroup:getObjectArray()) do
      local nm = nil
      pcall(function() nm = o:getName() end)
      if nm and string.sub(tostring(nm), 1, 8) == "level69_" then
        victims[#victims+1] = o
      end
    end
  end)
  for _, o in ipairs(victims) do pcall(function() o:delete() end) end
  return #victims
end



-- ============================================================
-- СОЗДАНИЕ/УДАЛЕНИЕ ЧАНКОВ
-- ============================================================
local function buildChunk(index, s0, s1)
  if chunks[index] then return end
  -- запас за границы: соседние сэмплы для нормалей торцов должны существовать,
  -- иначе нормаль последнего ряда одного чанка и первого ряда соседнего
  -- считаются по-разному -> светлый шов на стыке
  local pad = SETTINGS.meshStep * 2
  ensurePath(s1 + pad)
  ensurePathBack(s0 - pad)
  local samplesAll = samplePath(s0, s1)
  if #samplesAll < 2 then return end
  -- в меш идут только настоящие ряды; фантомы остаются для расчёта тангентов
  local samples = {}
  for _, sp in ipairs(samplesAll) do
    if not sp.phantom then samples[#samples+1] = sp end
  end
  if #samples < 2 then return end

  -- АТОМАРНО. Раньше объект спавнился ДО построения мешей: если построение
  -- падало (например addTreeBillboard = nil), объект оставался в сцене
  -- навсегда ("зомби": белый wireframe и фиолетовые клетки на скрине юзера),
  -- а chunks[index] не выставлялся -> стриминг пытался строить снова и снова
  -- и плодил копии. Теперь сначала считаем ВСЕ меши, потом создаём объекты.
  local meshes = {}

  -- профиль Potato Forest: асфальт 9м + обочины 2.2м + трава 9м с двух сторон
  meshes[#meshes+1] = meshForRoad(samples, "level69_road", samplesAll)
  meshes[#meshes+1] = meshForShoulder(samples, -1, "level69_edge", samplesAll)
  meshes[#meshes+1] = meshForShoulder(samples,  1, "level69_edge", samplesAll)
  meshes[#meshes+1] = meshForGrass(samples, -1, "level69_terrain", samplesAll)
  meshes[#meshes+1] = meshForGrass(samples,  1, "level69_terrain", samplesAll)

  -- ВИЗУАЛ БЕЗ КОЛЛИЗИИ: деревья и стена — отдельный объект.
  -- Причина: двусторонние плоскости в одном коллизионном меше с дорогой
  -- превращались в "чёрную дыру" — машину засасывало в дерево.
  local vismeshes = {}
  if SETTINGS.treeWall ~= false then
    vismeshes[#vismeshes+1] = meshForTreeWall(samples, -1)
    vismeshes[#vismeshes+1] = meshForTreeWall(samples,  1)
  end
  if SETTINGS.treeDensity > 0 then
    vismeshes[#vismeshes+1] = meshForTrees(samples, -1, SETTINGS.treeDensity, index)
    vismeshes[#vismeshes+1] = meshForTrees(samples,  1, SETTINGS.treeDensity, index)
  end
  local vm = {}
  for _,x in ipairs(vismeshes) do if x then vm[#vm+1]=x end end

  -- ---- только теперь создаём объекты (всё посчитано, падать уже нечему) ----
  local obj = spawnObject("level69_chunk_"..tostring(index))
  local okMesh, errMesh = pcall(function() obj:createMesh({ meshes }) end)
  if not okMesh then
    -- не оставляем полу-объект в сцене
    destroyObject(obj)
    for i = #ALL_OBJECTS, 1, -1 do
      if ALL_OBJECTS[i] == obj then table.remove(ALL_OBJECTS, i) end
    end
    error(errMesh)
  end
  chunks[index] = { object = obj, s0 = s0, s1 = s1 }

  -- запомним, строился ли визуал издалека (все деревья - билборды).
  -- Когда машина подъедет ближе lodDistance, визуал пересоберётся в PF-меши.
  local lo, hi = SETTINGS.lodDistance or 120, nil
  do
    local mx = (s0 + s1) * 0.5
    local d = mx - (lastPlayerS or 0)
    if d < 0 then d = -d end
    chunks[index].visFar = d > lo
  end

  if #vm > 0 then
    local vo = spawnObject("level69_vis_"..tostring(index))
    local okVis, errVis = pcall(function() vo:createMesh({ vm }) end)
    if okVis then
      chunks[index].visObject = vo
    else
      -- лес не построился — дорога всё равно есть, просто без деревьев в этом чанке
      destroyObject(vo)
      for i = #ALL_OBJECTS, 1, -1 do
        if ALL_OBJECTS[i] == vo then table.remove(ALL_OBJECTS, i) end
      end
      log("W","level69","vis mesh failed for chunk "..tostring(index)..": "..tostring(errVis or "?"))
    end
  end
  collisionDirty = true
end

-- Пересобрать ТОЛЬКО визуал чанка (деревья/стена), дорогу не трогаем.
-- Нужно для LOD: чанк, построенный издалека, ставит билборды; подъехали —
-- меняем на нормальные PF-меши. Дорога при этом не пересоздаётся,
-- машина не проваливается.
local function rebuildVis(index)
  local c = chunks[index]
  if not c then return end
  local s0, s1 = c.s0, c.s1
  local pad = SETTINGS.meshStep * 2
  ensurePath(s1 + pad)
  ensurePathBack(s0 - pad)
  local samplesAll = samplePath(s0, s1)
  local samples = {}
  for _, sp in ipairs(samplesAll) do
    if not sp.phantom then samples[#samples+1] = sp end
  end
  if #samples < 2 then return end

  local vismeshes = {}
  if SETTINGS.treeWall ~= false then
    vismeshes[#vismeshes+1] = meshForTreeWall(samples, -1)
    vismeshes[#vismeshes+1] = meshForTreeWall(samples,  1)
  end
  if SETTINGS.treeDensity > 0 then
    vismeshes[#vismeshes+1] = meshForTrees(samples, -1, SETTINGS.treeDensity, index)
    vismeshes[#vismeshes+1] = meshForTrees(samples,  1, SETTINGS.treeDensity, index)
  end
  local vm = {}
  for _,x in ipairs(vismeshes) do if x then vm[#vm+1] = x end end

  destroyObject(c.visObject)
  c.visObject = nil
  if #vm > 0 then
    local vo = spawnObject("level69_vis_hi_"..tostring(index))
    local okVis, errVis = pcall(function() vo:createMesh({ vm }) end)
    if okVis then
      c.visObject = vo
    else
      destroyObject(vo)
      for i = #ALL_OBJECTS, 1, -1 do
        if ALL_OBJECTS[i] == vo then table.remove(ALL_OBJECTS, i) end
      end
      log("W","level69","relod failed for chunk "..tostring(index)..": "..tostring(errVis))
    end
  end
  c.visFar = false
end

local function deleteChunk(index)
  local c = chunks[index]
  if not c then return end
  destroyObject(c.object)
  destroyObject(c.visObject)
  chunks[index] = nil
  collisionDirty = true
end

-- ============================================================
-- ПОТОКОВАЯ ГЕНЕРАЦИЯ
-- ============================================================
local lastPlayerS = 0
local function playerS()
  local veh = be and be:getPlayerVehicle(0)
  if not veh then return lastPlayerS end
  local pos = veh:getPosition()

  -- МАШИНА УЕХАЛА ДАЛЬШЕ ПОСТРОЕННОГО ПУТИ (телепорт, большой прыжок):
  -- достраиваем путь до её Y, иначе playerS прилипает к pathMax и стриминг
  -- считает wantHi от устаревшей точки -> дорога никогда не догоняет машину
  -- (юзер видел обрыв ровно там, где стоял).
  do
    local aheadF  = pos.y - (pathY[pathMax] or 0)
    local behindB = (pathY[pathMin] or 0) - pos.y
    if aheadF > 400 then
      ensurePath(math.floor(pos.y) + 1200)
    elseif behindB > 400 then
      ensurePathBack(math.floor(pos.y) - 1200)
    end
  end
  -- Без глобальной обрезки: ищем вокруг ПРОШЛОЙ позиции (±600 м), а не [±3000].
  -- Раньше clamp на ±3000 останавливал генерацию после 3 км — дорога кончалась.
  local best, bestD = lastPlayerS or 0, math.huge
  local function scanRange(from, to, step)
    local sv = math.floor(from)
    while sv <= to do
      local px, py, pz = pathX[sv], pathY[sv], pathZ[sv]
      if px then   -- точки на каждом целом s есть, но проверяем на всякий случай
        local dx, dy, dz = pos.x - px, pos.y - py, (pos.z - pz)*0.2
        local d = dx*dx + dy*dy + dz*dz
        if d < bestD then bestD, best = d, sv end
      end
      sv = sv + step
    end
  end
  -- Ищем ВОКРУГ прошлой точки, а не глобальный минимум по всему пути:
  -- дорога петляет и может проходить близко к себе же, тогда глобальный
  -- минимум «прыгает» на чужой участок -> стриминг уезжает вперёд
  -- и настоящая дорога под машиной остаётся без чанков (обрыв).
  local last = lastPlayerS or 0
  local lo = math.max(pathMin, last - 600)
  local hi = math.min(pathMax, last + 600)
  scanRange(lo, hi, 1)
  -- Если рядом ничего не нашли — расширяем, но НЕ дальше +-2500 от прошлой точки
  if bestD > 300*300 then
    scanRange(math.max(pathMin, last - 2500), math.min(pathMax, last + 2500), 2)
  end
  lastPlayerS = best
  return best
end

-- Найти чанк по s (индекс: >=0 вперёд, <0 назад)
local function chunkIndexAt(sv)
  if sv >= 0 then
    local k = 0
    while true do
      ensureFwdChunk(k)
      if sv < fwdBounds[k+2] then return k end
      k = k + 1
    end
  else
    local k = 0
    while true do
      ensureBwdChunk(k)
      if sv > bwdBounds[k+2] then return -k-1 end
      k = k + 1
    end
  end
end

local function chunkRange(i)
  if i >= 0 then
    ensureFwdChunk(i)
    return fwdBounds[i+1], fwdBounds[i+2]
  else
    local k = -i-1
    ensureBwdChunk(k)
    return bwdBounds[k+2], bwdBounds[k+1]
  end
end

local function streamAndTrim()
  local s = playerS()

  -- Слайдеры «Чанков вперёд/назад» раньше вообще не читались (висели мёртвыми),
  -- стриминг шёл по метрам. Теперь считаем метры ОТ ЧИСЛА ЧАНКОВ:
  -- юзер ставит 8 вперёд — значит держим минимум 8 чанков впереди.
  local aheadChunks  = math.max(2, SETTINGS.chunksAhead or 8)
  local behindChunks = math.max(0, SETTINGS.chunksBehind or 2)
  local avgChunk = SETTINGS.baseChunkLength or 250
  local wantHi = s + math.max(SETTINGS.streamAheadMeters or 0, aheadChunks * avgChunk)
  local wantLo = s - math.max(SETTINGS.streamBehindMeters or 0, behindChunks * avgChunk)

  -- строим ДО 3 недостающих чанков за тик.
  -- ВАЖНО: каждый buildChunk в pcall. Раньше ошибка построения убивала весь
  -- update() -> renderSettings() ниже не вызывался (ImGui ПРОПАДАЛ),
  -- а стриминг вставал навсегда (дорога обрывалась). Это и видел юзер.
  -- Если под машиной или впереди есть дырка, строим БОЛЬШЕ за тик (до 6),
  -- иначе на быстрой езде дорога не успевает и появляется обрыв.
  local urgent = 0
  do
    local ci = chunkIndexAt(s)
    for k = ci, ci + 6 do
      if not chunks[k] then urgent = urgent + 1 end
    end
  end
  local maxPerTick = urgent > 0 and 6 or 3

  local built = 0
  local i = chunkIndexAt(wantLo)
  while built < maxPerTick do
    local s0, s1 = chunkRange(i)
    if s0 > wantHi then break end
    if not chunks[i] and s1 > wantLo - SETTINGS.baseChunkLength and s0 <= wantHi then
      local okB, errB = pcall(buildChunk, i, s0, s1)
      if okB then
        built = built + 1
      else
        log("E","level69","buildChunk("..tostring(i)..") failed: "..tostring(errB))
      end
    end
    i = i + 1
    if i > 400 then break end
  end
  -- LOD: чанки, построенные издалека, при приближении получают PF-меши.
  -- Не больше одного за тик, чтобы не было рывка.
  do
    local lodD = SETTINGS.lodDistance or 120
    local best, bestD = nil, nil
    for i, c in pairs(chunks) do
      if c.visFar then
        local mid = (c.s0 + c.s1) * 0.5
        local d = mid - s
        if d < 0 then d = -d end
        if d <= lodD + 150 and (not bestD or d < bestD) then best, bestD = i, d end
      end
    end
    if best then pcall(rebuildVis, best) end
  end

  if built > 0 then pcall(function() if be and be.reloadCollision ~= nil then be:reloadCollision() end end) end

  -- Удаляем только когда впереди УЖЕ есть запас.
  -- Раньше чанки удалялись сразу, даже если новые ещё не построились ->
  -- на быстрой езде дорога на секунду исчезала (тот самый обрыв).
  local aheadCount = 0
  local ci = chunkIndexAt(s)
  for k = ci, ci + aheadChunks do
    if chunks[k] then aheadCount = aheadCount + 1 end
  end
  local canTrim = aheadCount >= math.min(aheadChunks, 4)

  for i, c in pairs(chunks) do
    if canTrim then
      local s0, s1 = chunkRange(i)
      if s1 < wantLo - avgChunk or s0 > wantHi + avgChunk then
        deleteChunk(i)
      end
    end
  end
end

-- ============================================================
-- СТАРТ
-- ============================================================
local function rebuild()
  -- зачищаем ВСЁ, что создали (дорогу И лес/стену), иначе после R
  -- остаются висящие объекты и на карте растёт мусорный веер
  for i = #ALL_OBJECTS, 1, -1 do
    destroyObject(ALL_OBJECTS[i])
    ALL_OBJECTS[i] = nil
  end
  -- добиваем всё, что каким-то образом осталось в дереве под нашими именами
  local purged = purgeSceneTree()
  if purged > 0 then log("I","level69","rebuild: purge removed "..purged.." stale objects") end
  GENERATION = GENERATION + 1
  for _, c in pairs(chunks) do
    destroyObject(c.object)
    destroyObject(c.visObject)
  end
  chunks = {}
  pathX, pathY, pathZ, pathH, pathG = {}, {}, {}, {}, {}
  fwdBounds = {0}; bwdBounds = {0}
  pathMin, pathMax = 0, 0
  cursorF = newCursor(0)
  cursorB = newCursor(math.pi)
  -- s=0 — точка стыка ПЕРЕДНЕГО и ЗАДНЕГО пути.
  -- Раньше heading здесь был 0, а задний путь начинается с pi ->
  -- на s=0 скачок ровно 180 градусов: рамка сечения разворачивалась,
  -- и лента земли около спавна уходила гигантским клином (баг со скринов).
  -- Берём heading, согласованный с задним направлением (0 +/- pi).
  pathX[0],pathY[0],pathZ[0],pathH[0],pathG[0] = 0,0,ROAD_BASE_Z,0,0
  active = true

  local half = SETTINGS.spawnHalfLength
  ensurePath(half)
  ensurePathBack(-half)

  -- Сборка в защищённом блоке: если один чанк упадёт, остальные всё равно
  -- построятся, и в лог попадёт причина. Раньше ошибка посреди rebuild
  -- оставляла сцену пустой ("дорога пропала, лес остался").
  local okBuild, buildErr = pcall(function()
    -- чанки вперёд
    local k = 0
    while true do
      ensureFwdChunk(k)
      local s0, s1 = fwdBounds[k+1], fwdBounds[k+2]
      if s0 >= half then break end
      buildChunk(k, s0, s1)
      k = k + 1
    end
    -- чанки назад
    k = 0
    while true do
      ensureBwdChunk(k)
      local s0, s1 = bwdBounds[k+2], bwdBounds[k+1]
      if s1 <= -half then break end
      buildChunk(-k-1, s0, s1)
      k = k + 1
    end
  end)
  if not okBuild then
    log("E","level69","rebuild failed: "..tostring(buildErr))
  end
  pcall(function() if be and be.reloadCollision ~= nil then be:reloadCollision() end end)
  collisionDirty = false

  local n = 0; for _ in pairs(chunks) do n = n + 1 end
  log("I","level69","rebuild done: gen="..GENERATION.." chunks="..n..(okBuild and "" or " (WITH ERRORS)"))
end

-- DEBUG STATE (для тестов, не мешает игре)
-- ============================================================
-- GUI
-- ============================================================
local function sliderFloat(key, label, minV, maxV)
  local ptr = im.FloatPtr(SETTINGS[key])
  local changed = im.SliderFloat(label, ptr, minV, maxV)
  if changed then
    applySlider(key, clamp(tonumber(ptr[0]) or SETTINGS[key], minV, maxV))
  end
end

-- Какие настройки требуют ПЕРЕгенерации, а какие применяются на лету.
-- Раньше ЛЮБОЙ слайдер (даже «Время суток») вызывал полный rebuild:
-- подёргал ползунок — вся трасса пересоздалась, и на карте копились куски.
local NEEDS_REBUILD = {
  noise = true, insanity = true, hillHeight = true, hillFrequency = true,
  chunksAhead = true, chunksBehind = true,
}
local LIVE_ENV = { fogVisibility = true, timeOfDay = true }
local function applySlider(key, value)
  SETTINGS[key] = value
  if NEEDS_REBUILD[key] then
    settingsDirty = true; settingsChangedAt = os.clock()
  elseif LIVE_ENV[key] then
    -- туман и время суток — применяем сразу, без пересборки трассы
    pcall(M.setupEnvironment)
  end
end

local function sliderInt(key, label, minV, maxV)
  local ptr = im.IntPtr(SETTINGS[key])
  local changed = im.SliderInt(label, ptr, minV, maxV)
  if changed then
    applySlider(key, math.floor(clamp(tonumber(ptr[0]) or SETTINGS[key], minV, maxV)+0.5))
  end
end

local function renderSettingsContents()
  im.Text("level-69: бесконечная дорога. Жми R — новая трасса.")
  im.Separator()
  im.Text("СЛОЖНОСТЬ")
  sliderInt("noise", "Шум (0..10)", 0, 10)
  sliderInt("insanity", "Бешенство (0..10)", 0, 10)
  sliderInt("hillHeight", "Высота холмов (0..10)", 0, 10)
  sliderInt("hillFrequency", "Частота холмов (0..10)", 0, 10)
  im.Separator()
  im.Text("ДОРОГА")
  im.Text("Профиль как в Potato Forest (9 м + обочина 2.5 м с каждой стороны)")
  im.Separator()
  im.Text("МИР")
  sliderInt("treeDensity", "Плотность деревьев (0..10)", 0, 10)
  sliderFloat("lodDistance", "LOD деревьев (м)", 30, 400)
  sliderFloat("fogVisibility", "Туман: видимость (м)", 100, 2000)
  sliderFloat("timeOfDay", "Время суток (час)", 0, 24)
  im.Separator()
  im.Text("ПОТОК")
  sliderInt("chunksAhead", "Чанков вперёд", 2, 16)
  sliderInt("chunksBehind", "Чанков назад", 0, 8)
  if im.Button("Новая трасса (R)") then M.regenerate(math.random(1,2147483646)) end
end

local function renderSettings()
  if not im then return end -- offline/headless safety
  im.SetNextWindowSize(im.ImVec2(380, 520), im.Cond_FirstUseEver)
  im.Begin("level-69 — настройки", nil, im.WindowFlags_AlwaysAutoResize)
  local ok, err = pcall(renderSettingsContents)
  im.End()
  if not ok and err ~= lastSettingsUiError then
    lastSettingsUiError = err
    log("E","level69UI",tostring(err))
  elseif ok then
    lastSettingsUiError = nil
  end
end

-- ============================================================
-- ЖИЗНЕННЫЙ ЦИКЛ
-- ============================================================
local autoStartTried = false
local function update(dtReal, dtSim, dtRaw)
  if not active then
    -- страховка: если хуки миссии не сработали, но мы на своём уровне — стартуем
    if not autoStartTried then
      autoStartTried = true
      local ok, name = pcall(function() return getMissionFilename and getMissionFilename() or "" end)
      if ok and type(name) == "string" and string.find(string.lower(name), "level_69", 1, true) then
        M.start()
      end
    end
    return
  end
  local now = os.clock()
  -- позиция машины в мире: нужна meshForTrees для LOD деревьев.
  -- Без этого ВСЯ ветка билбордов не работала (слайдер "LOD" был мёртвым).
  pcall(function()
    local veh = be and be:getPlayerVehicle(0)
    if veh then
      local pos = veh:getPosition()
      SETTINGS._camPosX, SETTINGS._camPosY = pos.x, pos.y
    end
  end)
  if now - lastBuildTime >= 0.15 then
    lastBuildTime = now
    local okS, errS = pcall(streamAndTrim)
    if not okS then log("E","level69","streamAndTrim failed: "..tostring(errS)) end
  end
  if settingsDirty and now - settingsChangedAt >= 0.6 then
    settingsDirty = false
    local okR, errR = pcall(rebuild)
    if not okR then log("E","level69","rebuild failed: "..tostring(errR)) end
  end
  -- GUI рисуем ВСЕГДА, даже если выше что-то упало:
  -- пропавший ImGui = юзер не может вернуть трассу
  local okUi, errUi = pcall(renderSettings)
  if not okUi then log("E","level69","renderSettings failed: "..tostring(errUi)) end
end

function M.onExtensionLoaded()
  log("I","level69","GE extension loaded v"..MOD_VERSION)
end

function M.setupEnvironment()
  -- время суток и туман — попытка через scenetree
  local tod = scenetree.findObject("tod")
  if tod then
    tod.startTime = SETTINGS.timeOfDay/24
    tod.time = SETTINGS.timeOfDay/24
  end
  local li = scenetree.findObject("theLevelInfo")
  if li then
    -- видимость из ползунка: exp2-туман, при котором объекты за N метров
    -- почти полностью растворяются: density ≈ 1.8/N
    local vis = math.max(SETTINGS.fogVisibility, 50)
    li.fogDensity = 1.8/vis
    li.visibleDistance = math.max(vis*3, 1500)
  end
end

function M.start()
  -- страховка: если материалы не загрузились, меши будут невидимы.
  -- Причина почти всегда — несколько версий мода в mods одновременно.
  local missing = {}
  for _, name in ipairs({"level69_road","level69_edge","level69_terrain","level69_tree"}) do
    if not scenetree.findObject(name) then missing[#missing+1] = name end
  end
  if #missing > 0 then
    log("W","level69","ВНИМАНИЕ: нет материалов: "..table.concat(missing,", ")..
      " — в mods лежат СТАРЫЕ версии level-69. Удали все кроме последней и перезапусти игру!")
  end
  if active and next(chunks) then return true end
  if not scenetree or not scenetree.MissionGroup then
    log("E","level69","MissionGroup not found")
    return false
  end
  M.setupEnvironment()
  rebuild()
  local n = 0; for _ in pairs(chunks) do n = n + 1 end
  log("I","level69","started v"..MOD_VERSION.."; chunks="..tostring(n))
  return true
end

function M.stop()
  active = false
  for i = #ALL_OBJECTS, 1, -1 do
    destroyObject(ALL_OBJECTS[i])
    ALL_OBJECTS[i] = nil
  end
  for _, c in pairs(chunks) do
    destroyObject(c.object)
    destroyObject(c.visObject)
  end
  chunks = {}
  if be and be.reloadCollision and be.reloadCollision ~= nil then be:reloadCollision() end
end

function M.regenerate(seed)
  if type(seed) == "number" then SETTINGS.seed = math.floor(seed) end
  if active then rebuild() end
end

function M.getSettings()
  local out = {}
  for k,v in pairs(SETTINGS) do out[k]=v end
  return out
end

function M.onClientPostStartMission(levelPath)
  if levelPath and string.find(string.lower(levelPath), "level_69", 1, true) then
    M.start()
  end
end

function M.onVehicleResetted(vehicleId)
  -- НЕ перегенерируем: раньше ресет (после падения) строил НОВУЮ трассу
  -- под машиной — она оказывалась в воздухе над незнакомой дорогой.
  -- Вместо этого просто убеждаемся, что чанки вокруг есть.
  if active and not next(chunks) then rebuild() end
end

function M.onVehicleSpawned(vehicleId)
  if active and not next(chunks) then rebuild() end
end

function M.onClientEndMission() M.stop() end

M.onUpdate = update
return M
