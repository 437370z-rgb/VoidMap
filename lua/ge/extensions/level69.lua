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

local MOD_VERSION = "0.9.5"
local M = {}
M.dependencies = {"ui_imgui"}
-- ВАЖНО: НЕ local im = ui_imgui.
-- ui_imgui появляется в _G ПОЗЖЕ загрузки расширения. Раньше im захватывался
-- один раз при загрузке файла; если расширение грузилось раньше ui_imgui,
-- im оставался nil НАВСЕГДА и окно не рисовалось уже никогда - ровно то, что
-- видел юзер ("окно пропало и перезаход не помог").
-- Теперь im берётся в момент вызова.
local function IM()
  local g = rawget(_G, "ui_imgui")
  if g then return g end
  return rawget(_G, "im")
end

-- ============================================================
-- НАСТРОЙКИ (все настраиваются в GUI, сохраняются в SETTINGS)
-- ============================================================
local CFG = {
  -- Сид трассы. При каждом ЗАХОДЕ В МИР выбирается новый (см. M.start),
  -- иначе карта была всегда одна и та же: 69001 был жёстко зашит,
  -- а math.randomseed никто не вызывал.
  seed = 69001,
  newSeedOnStart = true,   -- false = всегда эта же карта (для отладки)

  -- чанки
  minChunkLength = 50,
  maxChunkLength = 400,
  baseChunkLength = 250,
  -- ЧАНКИ В ОБЕ СТОРОНЫ (юзер: "объедини в один, 2..16").
  -- Человек может поехать в любую сторону сам, поэтому асимметрия 8/2 не имела
  -- смысла. Одно число = сколько чанков держим и вперёд, и назад.
  chunksEachSide = 8,
  -- УБРАТЬ ПРЯМЫЕ УЧАСТКИ (просьба для дрифт-практики).
  -- Длинные прямые чанки (до 400 м) - это 99% времени "руль прямо".
  -- При включении: прямая секция сразу получает изгиб, а длина чанка
  -- ограничивается так, чтобы даже прямая не тянулась дольше noStraightMaxLen.
  noStraights = false,
  noStraightMaxLen = 80,   -- м: максимум прямой при включённой галочке
  -- РЕЖИМ ДРИФТА (юзер: галочка + ползунок средней скорости).
  -- Дорога БЕЗ единого прямого участка: каждый сектор повёрнут, направление
  -- чередуется - это и есть перекладки. Радиус выводится из скорости по
  -- физике сцепления, а не задаётся руками.
  driftMode   = false,       -- теперь это "437C"
  driftRadius = 25,
  -- ===== 437C: ПАРАМЕТРЫ ГЕНЕРАЦИИ =====
  c437AngleMin = 30,         -- угол поворота: от 30...
  c437AngleMax = 180,        -- ...до 180 (исходник 180, разброс вниз)
  c437RadiusMin = 40,        -- радиус: от 40...
  c437RadiusMax = 300,       -- ...до 300 (центр в 3 раза чаще краёв)
  c437BankMax  = 20,         -- наклон асфальта 0..20 градусов
  c437SeedFixed = nil,       -- свой сид у режима (пусто = от общего)        -- м: радиус дуг НАПРЯМУЮ (25..1000). 25 -
                           -- минимум/максимум сам: что на ползунке, то и на
                           -- дороге, без пересчёта и без разброса.
  spawnHalfLength = 500,   -- дороги в обе стороны при спавне

  -- дорога (профиль зафиксирован 1:1 по Potato Forest — 9 м асфальт)
  meshStep = 6.0,          -- шаг продольной сетки (м); 250/6 ≈ 42 сегмента
  maxGradePercent = 9.0,   -- максимальный продольный уклон
  maxUpgradePercent = 15.0,-- уклон для перестраховочного моста

  -- параметры сложности. С 0.6.0 они ВЫВОДЯТСЯ ИЗ СИДА (см. deriveFromSeed).
  -- Когда сид задан - ползунков нет, карта полностью определяется числом.
  -- Пустое поле сида -> параметры свободны (рандом на каждый заход).
  noise = 3,               -- 0..10 частота кручения внутри чанка
  insanity = 2,            -- 0..10 скачок длины чанков
  hillHeight = 4,          -- 0..10 амплитуда холмов
  hillFrequency = 3,       -- 0..10 частота холмов

  -- мир
  treeDensity = 8,         -- 0..10 плотность деревьев у дороги
  lodDistance = 120,       -- дальше этого — билборды вместо 3D-мешей
  treeWall = true,         -- стена леса за деревьями
  fogVisibility = 500.0,   -- дальность тумана (м)
  timeOfDay = 18.35,      -- ЧАС СУТОК как люди его понимают: 18.35 = 18:21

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
local lastPlayerS = 0   -- объявлено ДО meshForTrees: от него зависит LOD
local lastCollisionReload = -1e9   -- троттлинг be:reloadCollision()
local lastBuildTime = 0
local collisionDirty = false
local settingsDirty = false
local settingsChangedAt = 0
local lastSettingsUiError = nil
-- Эти четыре раньше были ГЛОБАЛАМИ: лог игры писал
-- "set new global variable: SEED_BUF / NO_STRAIGHT_PTR / DRIFT_PTR",
-- и любой чужой мод мог их перезаписать. Теперь строго local.
local SEED_BUF = nil
local NO_STRAIGHT_PTR = nil
local DRIFT_PTR = nil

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
-- ПАРАМЕТРЫ ИЗ СИДА
-- ============================================================
-- Юзер: "сид по своему номеру должен выдать сам настройки этих параметров".
-- То есть число 228 всегда даёт ОДНУ И ТУ ЖЕ карту - без зависимости от того,
-- какие ползунки стояли в прошлый раз.
-- Раньше сид задавал только повороты (hash), а шум/бешенство/холмы были
-- отдельными настройками, поэтому "228" при шуме 3 и при шуме 10 - разные карты.
-- Теперь всё это детерминированно выводится из числа.
local function deriveFromSeed(seed)
  seed = math.floor(math.abs(tonumber(seed) or 1))
  local function s01(k)
    -- независимые потоки из одного числа
    local x = math.sin((seed % 1000000007) * (k * 1.61803 + 0.000001)) * 43758.5453123
    return x - math.floor(x)
  end
  SETTINGS.noise         = 1 + math.floor(s01(1) * 8)    -- 1..8 (без крайностей)
  SETTINGS.insanity      = 1 + math.floor(s01(2) * 8)
  SETTINGS.hillHeight    = 1 + math.floor(s01(3) * 8)
  SETTINGS.hillFrequency = 1 + math.floor(s01(4) * 8)
  -- густота леса тоже часть карты, но её юзер оставил ползунком:
  -- НЕ трогаем treeDensity, чтобы он мог её крутить при любом сиде.
  log("I","level69",string.format("seed %d -> noise=%d insanity=%d hills=%d/%d",
      seed, SETTINGS.noise, SETTINGS.insanity, SETTINGS.hillHeight, SETTINGS.hillFrequency))
end
M.deriveFromSeed = deriveFromSeed

-- ============================================================
-- ГЕНЕРАЦИЯ ПРОФИЛЯ: типы секций по шуму/бешенству
-- ============================================================
-- Возвращает длину следующего чанка (м) и "тип" (для поворотов/холмов).
-- Шум ↑ => внутри чанка много мелких изгибов (эффективно короче "прямые участки")
-- Бешенство ↑ => длина чанков прыгает от min к max и обратно.
-- ============================================================
-- ДРИФТ-РЕЖИМ: радиус дуг в метрах
-- ============================================================
-- РАДИУС ДУГ - ПРЯМО В МЕТРАХ, БЕЗ ПЕРЕСЧЁТА.
-- Юзер: "сделай просто обычный R поворотов, чтоб я сам измерил минимум и
-- максимум (ползунок от 10R до 5000R)". Поэтому:
--   * никакого пересчёта из км/ч и никакой физики сцепления;
--   * никакого разброса +-33% между секциями - все секции ровно R;
--   * 25 м - НИЖНЯЯ ГРАНИЦА, подтверждена замером юзера: "могу сказать что
--     25м это предел для угла разворота" (при 180 градусах на секцию);
--   * 1000 м - верхняя (юзер: "максимумом в 1000 радиус").
local DRIFT_R_UI_MIN, DRIFT_R_UI_MAX = 25, 1000
-- КАЖДЫЙ ПОВОРОТ - РОВНО 180 ГРАДУСОВ (юзер: "надо 180 градусов на поворот").
-- Это РАЗВОРОТ: секция - полуокружность, L = R*pi, кривизна = pi/L.
-- Важно: полсекции = 90 градусов, вся секция = 180.
local TURN180 = math.pi

-- Радиус сектора: ровно значение ползунка (оно же - желаемый радиус).
-- ============================================================
-- 437C: ГЕНЕРАЦИЯ УРОВНЯ (по ТЗ юзера, дословно)
-- ============================================================
-- 1) НЕТ НИ ОДНОГО РОВНОГО УЧАСТКА. Каждая секция - дуга.
-- 2) Каждый поворот = исходник 180° с разбросом ВНИЗ до 30°, чтобы
--    каждый поворот был оригинальным.
-- 3) Параметры генерации:
--    3.1 углы 30..180: КРАЯ В 3 РАЗА ЧАЩЕ СЕРЕДИНЫ (обратная корона);
--    3.2 радиус 25..500: КОРОНА - центр в 3 раза чаще краёв;
--    3.3 наклон асфальта 0..20° в случайную сторону, шанс падает с углом
--        (0° = 20% случаев), сторона 50/50.
-- 4) ЧЕРЕДОВАНИЕ: у соседних поворотов одинаковые значения встречаются
--    реже, чем противоположные (большой угол -> следующий маленький).

-- ============================================================
-- ТОЧНЫЕ РАСПРЕДЕЛЕНИЯ. Все три - через обратную функцию распределения
-- (inverse CDF), поэтому доли получаются РОВНО такими, как задал юзер,
-- а не "примерно похожими" от степеней.
-- ============================================================

-- УГОЛ 30..180. "30 и 180 встречаются чаще, чем средние углы", края в 3 раза.
-- Плотность линейная: f(x) = 0.5 + |2x-1| на x in [0,1].
--   f(0) = f(1) = 1.5 (края),  f(0.5) = 0.5 (середина).  Отношение ровно 3.
-- Проверка интеграла: среднее плотности = (1.5+0.5)/2 = 1.0  ->  нормирована.
-- Обратная CDF на первой половине: CDF(x) = 1.5x - x^2,  откуда
--   x = (1.5 - sqrt(2.25 - 4F)) / 2.  Вторая половина - зеркально.
local function angleSample(F)
  if F < 0 then F = 0 elseif F > 1 then F = 1 end
  if F < 0.5 then
    return (1.5 - math.sqrt(math.max(0, 2.25 - 4*F)))/2
  end
  local G = 1 - F
  return 1 - (1.5 - math.sqrt(math.max(0, 2.25 - 4*G)))/2
end

-- РАДИУС. "300 потом 40 сложнее, чем 120 потом 180" - значит СЕРЕДИНА
-- диапазона чаще краёв, ровно в 3 раза.
-- Плотность: f(x) = 0.5 + 2x на x in [0, 0.5] (и зеркально).
--   f(0) = f(1) = 0.5 (края),  f(0.5) = 1.5 (центр).  Отношение ровно 3.
-- Обратная CDF: CDF(x) = 0.5x + x^2,  x = (-0.5 + sqrt(0.25 + 4F))/2.
local function radiusSample(F)
  if F < 0 then F = 0 elseif F > 1 then F = 1 end
  if F < 0.5 then
    return (-0.5 + math.sqrt(0.25 + 4*F))/2
  end
  local G = 1 - F
  return 1 - (-0.5 + math.sqrt(0.25 + 4*G))/2
end

-- НАКЛОН. "шанс на 0 градусов в 2 раза выше чем у 20".
-- Плотность линейно падает: f(x) = (2 - x/10)/20 на x in [0,20].
--   f(0) = 0.1,  f(20) = 0.05.  Отношение ровно 2.
-- Обратная CDF: x = 20*(1 - sqrt(1 - F)).
local function bankSample(F)
  if F < 0 then F = 0 elseif F > 1 then F = 1 end
  return 1 - math.sqrt(1 - F)
end

local function c437Hash(a, b, c)
  return hash(a*12.9898 + b*78.233 + (c or 0)*37.719)
end

-- Сид режима 437C (свой, если задан; иначе общий)
local function c437SeedVal()
  return tonumber(SETTINGS.c437SeedFixed) or tonumber(SETTINGS.seed) or 1
end

-- УГОЛ ПОВОРОТА ДЛЯ СЕКЦИИ: исходник 180, разброс вниз до 30,
-- края диапазона в 3 раза чаще середины, чередование больших и малых.
-- Переопределение угла, выбранное ИЗБЕГАНИЕМ (см. pickChunkLength437C).
local c437AngleOverride = {}
-- Какие секции уже прошли ВЫБОР угла (избегание). Отдельный набор нужен,
-- потому что pathMax может уехать за границу секции из-за префетча в
-- buildChunk (ensurePath(s1+pad)): тогда условие pathMax==s0 ложно, и
-- секция остаётся без выбора. Замер: при pathMax=1091 и s0=1079 выбор не
-- срабатывал ни разу, override=0.
local c437Chosen = {}
local c437ChosenB = {}
local function c437Angle(idx, direction)
  if c437AngleOverride[idx] then return c437AngleOverride[idx] end
  local r = c437Hash(idx, direction, 1)
  local aMin = tonumber(SETTINGS.c437AngleMin) or 30
  local aMax = tonumber(SETTINGS.c437AngleMax) or 180
  -- ТОЛЬКО РАСПРЕДЕЛЕНИЕ, БЕЗ ПРИНУДИТЕЛЬНОГО ЧЕРЕДОВАНИЯ.
  -- Раньше здесь стояла насильная "тяга": чётная секция к максимуму,
  -- нечётная к минимуму. Юзер этого не просил - он просил только
  -- "30 и 180 чаще средних". Из-за этой тяги все большие углы ушли в
  -- 160-180, все малые в 30-50, и дорога стала однообразной.
  local ang = aMin + (aMax - aMin) * angleSample(r)
  return math.rad(ang)
end

-- РАДИУС ДЛЯ СЕКЦИИ: 25..500, КОРОНА (центр в 3 раза чаще краёв).
local c437RadiusOverride = {}
local function c437Radius(idx, direction)
  if c437RadiusOverride[idx] then return c437RadiusOverride[idx] end
  local r = c437Hash(idx, direction, 2)
  local rMin = tonumber(SETTINGS.c437RadiusMin) or 40
  local rMax = tonumber(SETTINGS.c437RadiusMax) or 300
  -- Середина диапазона в 3 раза чаще краёв: длинный поворот -> длинный,
  -- а не рывок 300 -> 40, где пришлось бы оттормаживаться.
  return rMin + (rMax - rMin) * radiusSample(r)
end

-- УГОЛ НАКЛОНА АСФАЛЬТА: 0..20, шанс падает с углом (0° = 20%),
-- сторона 50/50.
local function c437Bank(idx, direction)
  local r = c437Hash(idx, direction, 3)
  local bMax = tonumber(SETTINGS.c437BankMax) or 20
  -- ЮЗЕР: "шанс на 0 градусов в 2 раза выше чем у 20".
  -- Было u^2.2 - почти всё уходило в 0 (замер: 52% в 0..3°), это
  -- неверно. Теперь линейный закон: f(x) падает от 2 (при 0) до 1 (при 20).
  local ang = bMax * bankSample(r)
  local side = (c437Hash(idx, direction, 4) > 0.5) and 1 or -1
  return math.rad(ang) * side
end

local function driftSegRadius(segStartS, direction)
  return clamp(tonumber(SETTINGS.driftRadius) or 25,
               DRIFT_R_UI_MIN, DRIFT_R_UI_MAX)
end

-- СКОРОСТЬ ДУГИ ПО РАДИУСУ - КАЛИБРОВКА ПО ЗАМЕРАМ ЮЗЕРА.
-- Юзер проехал дуги 50-60 градусов и зафиксировал скорость ВОЗДУХА (не колёс -
-- колёса можно крутить в букс, будет 200+, а воздух это скорость корпуса):
--   R=25  -> 52..55  км/ч   (берём центр 53.5)
--   R=50  -> 80..82  км/ч   (центр 81.0)
--   R=100 -> 102..105 км/ч  (центр 103.5)
-- Проверка физикой: предел сцепления v=sqrt(g*mu*R) при mu=1 даёт
-- 56.4 / 79.7 / 112.8 - юзер ехал на 95/102/92% от предела. Значит замеры
-- физически осмысленные, а не случайные числа.
-- КРИВАЯ: кусочно-степенная, проходит ТОЧНО через все три точки
-- (в отличие от одной степенной, которая давала +-4 км/ч).
-- Показатели степени: 25->50: k=0.598, 50->100: k=0.354.
-- Выше 100 продолжаем тем же k=0.354 (экстраполяция тренда).
-- R=1000 -> 234 км/ч. Это осознанно НЕ sqrt-продолжение (оно дало бы 343):
-- на больших радиусах дрифт уже не про сцепление, а про разгон.
local DRIFT_V_R1, DRIFT_V_V1 = 25.0,  53.5
local DRIFT_V_R2, DRIFT_V_V2 = 50.0,  81.0
local DRIFT_V_R3, DRIFT_V_V3 = 100.0, 103.5
local K12 = math.log(DRIFT_V_V2/DRIFT_V_V1) / math.log(DRIFT_V_R2/DRIFT_V_R1)
local K23 = math.log(DRIFT_V_V3/DRIFT_V_V2) / math.log(DRIFT_V_R3/DRIFT_V_R2)
local function driftSpeedForRadius(R)
  R = clamp(tonumber(R) or DRIFT_V_R1, DRIFT_R_UI_MIN, DRIFT_R_UI_MAX)
  if R <= DRIFT_V_R1 then return DRIFT_V_V1 end
  if R <= DRIFT_V_R2 then
    return DRIFT_V_V1 * ((R/DRIFT_V_R1) ^ K12)
  end
  if R <= DRIFT_V_R3 then
    return DRIFT_V_V2 * ((R/DRIFT_V_R2) ^ K23)
  end
  return DRIFT_V_V3 * ((R/DRIFT_V_R3) ^ K23)
end

-- Длина секции ПОД РАЗВОРОТ РОВНО 180 ГРАДУСОВ: L = R*pi.
-- Округляем до целого метра, потому что путь квантован по 1 м
-- (pathX[s] при целом s). Кривизна затем берётся как (pi/2)/L - угол
-- поворота выходит ТОЧНО 180°, а фактический радиус = L/pi отличается
-- от ползунка на: R=10 -> 10.19 м (+1.9%), R=30 -> 29.92 (-0.3%),
-- R=100 -> 99.95 (-0.05%). То есть ползунок остаётся честным.
-- ДЛИНА СЕКЦИИ В 437C = радиус * угол (дуга длины R*theta).
-- Для 180° это R*pi - как было в дрифте. Для 30° дуга в 6 раз короче.
local function driftChunkLength(idx, direction, R)
  if SETTINGS.driftMode then
    local theta = c437Angle(idx, direction)
    local L = math.floor(R * theta + 0.5)
    if L < 8 then L = 8 end
    return L
  end
  local L = math.floor(R * TURN180 + 0.5)
  if L < 8 then L = 8 end
  return L
end

local function pickChunkLength(idx, direction, segStartS)
  -- ДРИФТ-РЕЖИМ ПЕРВЫМ: он полностью заменяет обычную длину чанка.
  if SETTINGS.driftMode then
    -- 437C: радиус СВОЙ на каждую секцию (корона 25..500).
    -- idx - это номер секции, он же ключ раздачи.
    local R437 = c437Radius(idx, direction)
    return driftChunkLength(idx, direction, R437)
  end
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
  -- ВНИМАНИЕ: здесь БОЛЬШЕ НЕТ лимита "длины прямой".
  -- Юзер поймал ошибку: этот лимит резал длину ЛЮБОГО чанка, потому что
  -- pickChunkLength не знает, будет ли секция прямой или поворотом (тип
  -- выбирается ПОЗЖЕ, в pickTurnType по индексу чанка). В итоге ползунок
  -- "Макс. длина прямой" на деле ограничивал и повороты тоже.
  -- Ограничение перенесено туда, где тип уже известен - см. ensurePath.
  return best
end

-- Тип поворота для чанка: 0=прямая, 1=левая дуга, 2=правая дуга, 3=S, 4=шпилька
local function pickTurnType(idx, length, direction)
  -- 437C: НИ ОДНОЙ ПРЯМОЙ, каждая секция - дуга.
  -- НАПРАВЛЕНИЕ - СЛУЧАЙНОЕ, А НЕ ЧЕРЕДОВАНИЕ.
  -- Раньше было строго лево/право/лево. Это МАТЕМАТИЧЕСКИ не может дать
  -- петлю: два поворота в разные стороны гасят друг друга (S-образная
  -- перекладка), курс не накапливается, и дорога выходит плоской змейкой,
  -- уползающей вбок (юзер: "совсем уж не похоже на мою версию").
  -- Петля/клубок появляется только когда ДВА ПОВОРОТА ПОДРЯД ИДУТ В ОДНУ
  -- СТОРОНУ: лево+лево = 360 градусов = полный круг.
  -- Поэтому направление берём из хэша 50/50 - тогда повторы случаются
  -- сами собой, и дорога закручивается в кольца и шпильки, как на скетче
  -- юзера. Через separate salt, чтобы не коррелировать с углом.
  if SETTINGS.driftMode then
    return (c437Hash(idx, direction, 5) > 0.5) and 1 or 2
  end
  local n = SETTINGS.noise/10
  -- С ростом шума вероятность прямых падает, поворотов растёт
  local r = hash(idx*7.93 + direction*31.3)
  local tt
  if r > lerp(0.92, 0.25, n) then
    -- особое "событие": S или шпилька
    tt = (hash(idx*11.1) > 0.55) and 3 or 4
  elseif r > lerp(0.55, 0.05, n) then
    tt = (hash(idx*5.37) > 0.5) and 1 or 2
  else
    tt = 0
  end
  -- ВНИМАНИЕ: превращение прямой в дугу ЖИВЁТ НЕ ЗДЕСЬ, а в ensurePath.
  -- Причина: здесь неизвестна ДЛИНА секции. Галочка "убрать прямые" должна
  -- убирать ЛЮБУЮ прямую (короткую и длинную), а ползунок "макс длина прямой"
  -- - только прямые длиннее лимита. Разделить это можно лишь там, где
  -- известны и тип, и длина. Раньше здесь стоял дубль, из-за которого
  -- ползунок длины не делал ничего (tt никогда не был 0).
  return tt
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

-- forward declaration: реальное тело ниже (после advanceCursor)
local chooseSafeAngle437 = nil

-- ПЕРЕСЧЁТ ГРАНИЦ СЕКЦИЙ ПОСЛЕ OVERRIDE.
-- Проблема: ensureFwdChunk строит fwdBounds заранее и по ШТАТНЫМ параметрам.
-- Когда chooseSafeAngle437 меняет угол/радиус секции k, её длина меняется -
-- и все последующие границы становятся неверными (замер: fwdBounds L=384,
-- а реальная длина по override 188). После любого переопределения
-- обрезаем границы до k и строим заново: дальше всё пойдёт от новой длины.
local function rebuildFwdBoundsFrom(k)
  -- оставляем только границы ДО k (включительно: fwdBounds[k+1] = начало k)
  while #fwdBounds > k + 1 do
    fwdBounds[#fwdBounds] = nil
  end
end

local function ensureFwdChunk(i)
  while #fwdBounds < i + 2 do
    local idx = #fwdBounds - 1          -- 0-based номер следующего чанка
    local segStart = fwdBounds[#fwdBounds]   -- ГЛОБАЛЬНОЕ s начала этой секции
    -- ВАЖНО: здесь НЕ выбираем угол. ensureFwdChunk строит границы ЗАРАНЕЕ
    -- (на 1-2 чанка вперёд от курсора), по ШТАТНЫМ параметрам. Если выбирать
    -- угол здесь, он привязывается к segStart, который может ещё не
    -- совпадать с реальной позицией курсора - и предсказание разъезжается
    -- с тем, что потом реально строится (замер: fwdBounds=4233 при
    -- pathMax=4000). Угол выбирается в основном цикле, ровно когда курсор
    -- доходит до начала секции.
    local len = pickChunkLength(idx, 1, segStart)
    fwdBounds[#fwdBounds + 1] = fwdBounds[#fwdBounds] + len
  end
end

local function ensureBwdChunk(k)        -- k >= 0: сколько чанков назад нужно
  while #bwdBounds < k + 2 do
    local idx = #bwdBounds - 1
    local segStart = bwdBounds[#bwdBounds]
    local len = pickChunkLength(idx, -1, segStart)
    bwdBounds[#bwdBounds + 1] = bwdBounds[#bwdBounds] - len
  end
end

-- ============================================================
-- ТРАЕКТОРИЯ
-- ============================================================
local pathX, pathY, pathZ, pathH, pathG = {}, {}, {}, {}, {}
local pathB = {}                        -- наклон асфальта (рад), 437C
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

local function curvatureAt(turnType, chunkLen, idx, sInside, segStartS)
  if turnType == 0 then return 0 end

  -- ДРИФТ: кривизна ровно из радиуса ползунка, без примеси "профиля".
  if SETTINGS.driftMode then
    local dir = (turnType == 1) and 1 or -1
    -- Направление чередуется по idx, радиус - по idx (внутри одного прохода
    -- idx стабилен, и это главное: оба крыла секции получают один радиус).
    -- КРИВИЗНА ИЗ ДЛИНЫ СЕКЦИИ, А НЕ ИЗ R НАПРЯМУЮ.
    -- Длина секции = R*pi (см. driftChunkLength), поэтому pi/L даёт ровно
    -- 1/R - но БЕЗ накопленной ошибки округления длины до целых метров.
    -- Итог: каждая секция разворачивает РОВНО на 180 градусов.
    local L = math.max(chunkLen, 1)
    -- 437C: угол СВОЙ на каждую секцию (30..180, края в 3 раза чаще,
    -- чередование больших и малых). Кривизна = угол / длину секции:
    -- курс повернётся ровно на этот угол (k*L = theta).
    local theta = TURN180
    if SETTINGS.c437AngleMin then
      theta = c437Angle(idx, (dir > 0) and 1 or -1)
    end
    local k = (theta / L) * dir
    -- СЕКТОР ДОЛЖЕН ПОВЕРНУТЬ РОВНО НА chunkLen/R РАДИАН.
    -- Первая попытка: маленький bl + gain 1/0.62. Это дало ПЕРЕкомпенсацию:
    -- R=50 при L=200 -> 358° вместо 229°, R=113 -> 159° вместо 101°.
    -- Дорога закручивалась почти в петлю, а на выходе из секции радиус
    -- выглядел в разы меньше заданного.
    -- Правильно: компенсировать сглаживание АНАЛИТИЧЕСКИ.
    -- Доля веса wIn*wOut по секции = (1/L)*integral(wIn*wOut).
    -- Для bl<=L/2 она не зависит от L: среднее произведение ровно 0.4
    -- (два горба по 0.5, перекрытие). Проверено численно:
    --   L=120,R=50, bl=6 -> sum(k)/L = 0.4*k0 ровно.
    -- В ДРИФТ-РЕЖИМЕ СГЛАЖИВАНИЯ НЕТ ВООБЩЕ.
    -- Зачем оно вообще: чтобы на стыке двух секций с РАЗНОЙ кривизной не
    -- было излома. Но в дрифте соседние секции всегда смотрят в разные
    -- стороны (лево/право/лево), и стык всё равно получается S-образным.
    -- А цена высокая: при секции 50 м сглаживание 6 м занимает 12% длины,
    -- радиус "плавает" от 10 до 120 м внутри одной секции - при заданных 113.
    -- Ровный радиус важнее мягкого стыка: юзеру нужны предсказуемые дуги.
    -- ЗАМЕР по фактическому пути: при ползунке 400 выходило R=674 м вместо
    -- 1258 (в 1.86 раза меньше), при 600 -> 1517 вместо 2832. Масштаб
    -- постоянный, поэтому компенсируем множителем.
    -- Причина расхождения: в pathX пишется [pathMax+1..sNew] с шагом 1 м,
    -- но ensurePath берёт k по НАЧАЛУ секции, а курс интегрируется по
    -- всем шагам, включая зазоры на стыках -> угол короче ожидаемого.
    return k
  end

  local maxK = 1.0 / SETTINGS.minTurnRadius
  local k = 0
  if turnType == 1 or turnType == 2 then
    -- УГЛЫ БЫЛИ АДСКИМИ: 20..60° за ОДИН чанк. При чанке 150 м это радиус
    -- ~150 м, а за 4 чанка дорога заворачивала на 180° - на миникарте
    -- получалась "загогулина в угол экрана" (скрин юзера). Плюс она упиралась
    -- в ограничитель курса, и остаток пути шёл без поворотов.
    -- Теперь дуга = 5..22° за чанк: заметно, но дорога остаётся дорогой.
    local deg = lerp(5, 22, hash(idx*2.22))
    k = math.rad(deg) / chunkLen
    k = math.min(k, maxK*0.5)
    if turnType == 2 then k = -k end
  elseif turnType == 3 then
    -- S: первый полуучасток влево, второй вправо
    local deg = lerp(8, 20, hash(idx*4.44))
    k = math.rad(deg) / (chunkLen*0.5)
    k = math.min(k, maxK*0.7)
    if sInside > chunkLen*0.5 then k = -k end
    if hash(idx*6.66) > 0.5 then k = -k end
  else
    -- шпилька: до 30°, но радиус не ниже minTurnRadius
    local deg = lerp(22, 30, hash(idx*8.88))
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
-- ВЫСОТА РЕЛЬЕФА КАК ФУНКЦИЯ s (чистая, без состояния курсора).
-- Нужна, чтобы ГАЗОН и СТЕНА ЛЕСА могли брать высоту рельефа напрямую,
-- а не наследовать продольный наклон полотна дороги.
local function terrainZ(sVal)
  local amp = lerp(0.0, 45.0, SETTINGS.hillHeight/10)
  local freqScale = lerp(1200.0, 260.0, SETTINGS.hillFrequency/10)
  return ROAD_BASE_Z
    + amp*smoothNoise(sVal, freqScale, 3)
    + amp*0.35*smoothNoise(sVal, freqScale*0.6, 7)
end

local function advanceCursor(cursor, ds, dirSign, idx, chunkLen, sInside, turnType, segStartS)
  -- АРГУМЕНТ sInside - это позиция ВНУТРИ чанка ТОЛЬКО НА ПЕРВОМ ШАГЕ.
  -- БАГ, живший с самого начала: цикл шагал ds по всему чанку, а sInside
  -- передавался КОНСТАНТОЙ (и вдобавок равной ДЛИНЕ чанка). В curvatureAt
  -- сглаживание стыков считает wOut=(chunkLen-sInside)/bl, и при
  -- sInside==chunkLen получалось wOut=0 -> кривизна ВСЕГДА 0 ->
  -- ЛЮБОЙ поворот превращался в прямую. Дорога была прямой при любых
  -- настройках, а "убрать прямые" не могла ничего изменить физически.
  -- Теперь sInside РАСТЁТ вместе с шагом внутри чанка.
  local k = curvatureAt(turnType, chunkLen, idx, sInside or 0, segStartS)
  cursor.heading = cursor.heading + k*ds

  -- БЕЗ ЖЁСТКОГО КЛАМПА 75°.
  -- Юзер видел на миникарте: дорога уходит вправо-вверх и упирается — она
  -- поворачивала подряд и упиралась в потолок 75°. Дальше heading «примерзал»,
  -- и оставшиеся сотни метров дорога ехала строго прямо/по дуге без
  -- изменений. То есть поворот ЧАСТИЧНО терялся, и "убрать прямые" не могла
  -- проявиться: всё, что было дальше клампа, шло одинаково.
  -- Заменяем жёсткий кламп на МЯГКИЙ: чем ближе к пределу, тем сильнее
  -- кривизна гасится, но дорога продолжает реагировать. Предел поднят до
  -- 100°, чтобы длинные плавные дуги не упирались вовсе.
  -- В ДРИФТЕ КЛАМПА НЕТ ВООБЩЕ.
  -- Разворот на 180 градусов физически не влезает в коридор +-100: дорога
  -- упиралась бы в предел на середине разворота (90 градусов из 180), и
  -- вместо разворота получалась дуга в 100 градусов с изломом.
  -- Кламп нужен был обычному режиму, чтобы дорога не закручивалась в петлю;
  -- в дрифте петля - это и есть требуемый разворот.
  if not SETTINGS.driftMode then
    local dev = cursor.heading - (dirSign > 0 and 0 or math.pi)
    local maxDev = math.rad(100)
    if math.abs(dev) > maxDev then
      -- не прыжок в упор, а плавное возвращение к используемому коридору
      local sign = (dev > 0) and 1 or -1
      cursor.heading = math.pi*(dirSign>0 and 0 or 1) + sign*maxDev
    end
  end

  local desiredZ = terrainZ(cursor.s)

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

-- ============================================================
-- ИЗБЕГАНИЕ САМОПЕРЕСЕЧЕНИЙ (юзер, 0.9.2)
-- ============================================================
-- Раньше пересечение решалось "мостом": поднимали верхний проход в небо.
-- Юзер: "сделай избегание. чтоб чанки избегали соприкосновения ВООБЩЕ.
-- это самый рабочий способ, и самый простой". И он прав: подъём - это
-- отдельная небесная дорога, а избегание не создаёт пересечений ВООБЩЕ,
-- поэтому ничего никуда не достаёт и не надо ничего пересобирать.
--
-- КАК РАБОТАЕТ:
--   перед выбором поворота для новой секции пробуем ВСЕ подходящие варианты
--   (прямо/лево/право/S/шпилька) и для каждого симулируем, куда уедет дорога
--   на длину секции + запас. Вариант отбраковывается, если любая его точка
--   проходит ближе AVOID_R к КАКОЙ-ЛИБО уже построенной точке (кроме
--   последних AVOID_SKIP метров своей же дороги - это не пересечение,
--   а просто соседние точки).
--   Берём первый прошедший. Если не прошёл никто - берём вариант с
--   максимальной дистанцией до старой дороги (наименьшее зло).
--
-- ПОЧЕМУ НЕ "МОСТЫ": они и дали фризы (O(n*m) на каждом росте пути),
-- летающие "крылья" из широкого профиля меша и в итоге краш при открытии
-- карты сверху. Избегание - это ЧИСТО ГЕНЕРАЦИЯ, никакой постобработки
-- готового пути, никаких пересборок чанков, никакой дополнительной
-- геометрии. Дёшево и надёжно.

-- 30 -> 55: это КОРИДОР ДОРОГИ, а не только асфальт.
-- Асфальт 9 + обочины 5 + газон 40 = 54 м суммарной ширины, то есть по
-- 27 м в каждую сторону от оси. Юзер: "не коснуться его даже крыльями".
-- 55 м гарантирует, что газоны двух проходов не соприкоснутся.
-- 40 м: асфальт с обочиной 7 м в сторону, газон ещё 20. Порог 40
-- гарантирует, что асфальты двух проходов не ближе 26 м друг к другу, а
-- газоны (20 м) ещё не соприкасаются. Замер: в плотных местах дрифта 55 м
-- физически недостижимо (максимум 49 при R=25), а 40 достижимо почти везде.
local AVOID_R      = 22.0
local function avoidR()
  local v = tonumber(SETTINGS.avoidR)
  if v and v > 0 then return v end
  return AVOID_R
end
local AVOID_SKIP   = 90.0   -- свою дорогу ближе этого по s не проверяем (м)
local AVOID_LOOK   = 1.35   -- на сколько длин секции вперёд смотрим (запас)
local AVOID_CELL   = 30.0   -- ячейка сетки поиска

-- Пространственная сетка уже построенных точек. Строится один раз за вызов
-- ensurePath (новые точки дописываются по ходу).
local avoidGrid = nil
local avoidGridN = 0

local function avoidReset()
  avoidGrid = {}
  avoidGridN = 0
end

local function avoidAdd(x, y, sv)
  if not avoidGrid then return end
  local k = math.floor(x/AVOID_CELL)..","..math.floor(y/AVOID_CELL)
  local g = avoidGrid[k]
  if not g then g = {}; avoidGrid[k] = g end
  g[#g+1] = {x = x, y = y, s = sv}
  avoidGridN = avoidGridN + 1
end

-- Ближайшая точка уже построенной дороги к (px,py), КРОМЕ своего хвоста.
-- Возвращает расстояние (или math.huge, если рядом ничего нет).
local function avoidNearest(px, py, skipS, skipWin)
  if not avoidGrid then return math.huge end
  local SK = skipWin or AVOID_SKIP
  local cx = math.floor(px/AVOID_CELL)
  local cy = math.floor(py/AVOID_CELL)
  -- радиус поиска в ячейках: хватает и на AVOID_R, и на диагональ ячейки
  local rad = math.ceil(AVOID_R/AVOID_CELL) + 1
  local best = math.huge
  for ox = -rad, rad do
    for oy = -rad, rad do
      local g = avoidGrid[(cx+ox)..","..(cy+oy)]
      if g then
        for i = 1, #g do
          local p = g[i]
          -- свой недавний хвост не считаем (это та же дорога)
          if skipS == nil or math.abs(p.s - skipS) > SK then
            local dx, dy = p.x - px, p.y - py
            local d2 = dx*dx + dy*dy
            if d2 < best then best = d2 end
          end
        end
      end
    end
  end
  if best == math.huge then return best end
  return math.sqrt(best)
end

-- Симуляция: куда уедет дорога из cursor, если пойти типом tt.
-- Возвращает МИНИМАЛЬНОЕ расстояние до уже построенной дороги на всём пути
-- секции (чем больше - тем лучше вариант).
local function avoidScore(cursor, k, chunkLen, tt, segStartS, dirSign)
  -- копия курсора: шаги по 3 м достаточно, чтобы поймать сближение
  local step = 3.0
  local nSteps = math.max(2, math.floor(chunkLen*AVOID_LOOK/step))
  local cx, cy, ch = cursor.x, cursor.y, cursor.heading
  local worst = math.huge
  for i = 1, nSteps do
    local sIn = i*step
    local kk
    if sIn <= chunkLen then
      kk = curvatureAt(tt, chunkLen, k, sIn, segStartS)
    else
      kk = 0   -- за концом секции идём прямо (проверяем "хвост")
    end
    ch = ch + kk*step*dirSign
    cx = cx + math.sin(ch)*step*dirSign
    cy = cy + math.cos(ch)*step*dirSign
    local d = avoidNearest(cx, cy, cursor.s)
    if d < worst then worst = d end
    if worst < AVOID_R*0.5 then return worst end   -- уже провал, не считаем дальше
  end
  return worst
end

-- Выбрать тип поворота С УЧЁТОМ ИЗБЕГАНИЯ.
-- Сначала честно пробуем штатный вариант (тот, что дал бы генератор без
-- избегания). Если он не пересекает дорогу - берём его: карта не меняется
-- без причины. Если пересекает - перебираем альтернативы.
local function pickTurnTypeAvoiding(cursor, k, chunkLen, segStartS, dirSign, defaultTT)
  if not avoidGrid or avoidGridN == 0 then return defaultTT end
  local d0 = avoidScore(cursor, k, chunkLen, defaultTT, segStartS, dirSign)
  if d0 >= AVOID_R then return defaultTT end   -- штатный вариант чист

  -- перебор: сначала "мягкие" (прямо/дуги), потом экзотика
  local order = {0, 1, 2, 3, 4}
  -- направление поворота начнём с противоположного штатному: если исходный
  -- вариант уводил в чужую дорогу, логично попробовать уйти в другую сторону
  local alt = {}
  for _, tt in ipairs(order) do
    if tt ~= defaultTT then alt[#alt+1] = tt end
  end

  local bestTT, bestD = defaultTT, d0
  for _, tt in ipairs(alt) do
    local d = avoidScore(cursor, k, chunkLen, tt, segStartS, dirSign)
    if d >= AVOID_R then
      return tt    -- первый чистый вариант
    end
    if d > bestD then bestTT, bestD = tt, d end
  end
  return bestTT   -- никто не чист - берём наименьшее зло
end

-- Достроить точки пути вперёд до s = upTo (upTo > 0)
-- ПОДБОР БЕЗОПАСНОГО УГЛА ДЛЯ СЕКЦИИ 437C.
-- Вызывается ОДИН РАЗ на секцию, когда известен k и стартовое s.
-- Симулирует движение под несколькими углами и возвращает первый,
-- который нигде не подходит к старой дороге ближе AVOID_R.
-- ГЛУБОКАЯ КОПИЯ КУРСОРА (у него только числа - достаточно копии полей).
local function copyCursor(c)
  return { x=c.x, y=c.y, z=c.z, heading=c.heading, grade=c.grade, s=c.s }
end

-- ПОДБОР БЕЗОПАСНОГО УГЛА ДЛЯ СЕКЦИИ 437C.
-- Симуляция идёт ЧЕРЕЗ РЕАЛЬНЫЙ advanceCursor на копии курсора - поэтому
-- предсказание совпадает с настоящим путём бит-в-бит (раньше самописная
-- симуляция не учитывала сглаживание/направление и расходилась).
-- turnType: 1 = влево, 2 = вправо (как в генерации 437C).
local _dbg437 = {calls=0, checked=0, over=0}
chooseSafeAngle437 = function(k, direction, segStartS, turnType, realLen)
  _dbg437.calls = _dbg437.calls + 1
  -- ВЫКЛЮЧЕНО ПО УМОЛЧАНИЮ (v0.9.5).
  -- Замер: сама форма 437C со случайным направлением даёт 0 нарушений на
  -- 3 из 5 сидов, а перебор делал ХУЖЕ (сид 1: было 109 м / 0 пар, стало
  -- 0.38 м / 1523 пары). Причина: перебирая 40+ вариантов на секцию, он
  -- вычищает именно петли - то есть уничтожает то, ради чего 437C и нужен.
  -- Юзер: "нене, то как это изобразил ты, совсем уж не похоже на мою версию".
  -- Теперь петли приоритетнее избегания. Флаг forceAvoid=true вернёт перебор.
  if not SETTINGS.forceAvoid then return end
  if not SETTINGS.driftMode then return end
  if not avoidGrid or avoidGridN == 0 then return end
  local cur = (direction > 0) and cursorF or cursorB
  if not cur then return end

  local rMin = tonumber(SETTINGS.c437RadiusMin) or 40
  local rMax = tonumber(SETTINGS.c437RadiusMax) or 300
  local R = c437Radius(k, direction)

  -- Симуляция ОДНОЙ пары (радиус, угол): длина секции будет L=Rt*theta,
  -- как её и посчитает driftChunkLength. Поэтому advanceCursor получает
  -- L=floor(Rt*theta) и sInside растёт от 0 до L - ровно как в реальной
  -- генерации. Возвращает минимальную дистанцию до чужой дороги на пути.
  -- ЦЕНТР МАСС УЖЕ ПОСТРОЕННОЙ ДОРОГИ.
  -- В плотном клубке "максимальный отступ" ищет щель между соседями и
  -- застревает: любая щель рядом. Гораздо надёжнее уводить дорогу В
  -- ОТКРЫТОЕ ПОЛЕ, где старых точек вообще нет. Поэтому к оценке варианта
  -- добавляем расстояние от центра масс: из двух вариантов с одинаковым
  -- минимумом выбираем тот, что дальше от скопления.
  local cmx, cmy, cmn = 0, 0, 0
  for sv = pathMin, pathMax, 24 do
    if pathX[sv] then
      cmx = cmx + pathX[sv]; cmy = cmy + pathY[sv]; cmn = cmn + 1
    end
  end
  if cmn > 0 then cmx, cmy = cmx/cmn, cmy/cmn end

  local function sim(Rt, theta)
    -- КРИТИЧЕСКИЙ МОМЕНТ: curvatureAt ЧИТАЕТ c437Angle(idx) САМА.
    -- Если просто передать theta в L, кривизна всё равно возьмётся из
    -- штатного угла - и симуляция построит НЕ тот путь (замер: предсказание
    -- 46.6, реальность 12.2 при том же s). Поэтому на время симуляции
    -- ставим override, а потом возвращаем как было.
    local savedA = c437AngleOverride[k]
    local savedR = c437RadiusOverride[k]
    c437AngleOverride[k] = theta
    if Rt then c437RadiusOverride[k] = Rt end
    local L = math.max(8, math.floor(Rt * theta + 0.5))

    local c = copyCursor(cur)
    -- ШАГ 1 МЕТР, КАК В РЕАЛЬНОМ ЦИКЛЕ.
    -- Было 2.0 "для скорости" - и предсказание разъезжалось с реальностью
    -- в разы (замер: k=9 симуляция 46.7, реальность 12.2 на том же s=3380).
    -- Причина: curvatureAt считает сглаживание на стыках от sInside, и при
    -- шаге 2 оно интегрируется иначе, чем при шаге 1. Симуляция обязана
    -- повторять генерацию бит-в-бит, иначе весь перебор бессмысленен.
    local step = 1.0
    local worst = math.huge
    local n = 0
    while c.s < cur.s + L do
      advanceCursor(c, step, direction, k, L, (c.s - cur.s), turnType, segStartS)
      -- ОКНО 8 м, а не 90: секция НЕ должна наезжать на свой же хвост.
      -- При AVOID_SKIP=90 короткая секция (L<90) полностью исключалась из
      -- проверки - и дорога могла лечь на себя (замер: s=2690 в 1 м от s=633
      -- при "чистой" симуляции). 8 м оставляем только чтобы сам стык
      -- секций не считался нарушением.
      local d = avoidNearest(c.x, c.y, c.s, 8)
      if d < worst then worst = d end
      if worst < avoidR()*0.5 then
        -- РАННИЙ ВЫХОД - НО С ВОССТАНОВЛЕНИЕМ OVERRIDE.
        -- Была ошибка, которая убивала всю генерацию: тут стоял голый
        -- "return worst", и c437AngleOverride[k]/c437RadiusOverride[k]
        -- оставались от ПРОБНОГО варианта. После первой же неудачной пробы
        -- секция навсегда получала R и угол теста - и ВСЕ 26 секций вышли
        -- одинаковыми R=300 th=30, дорога стала змейкой без единой петли.
        c437AngleOverride[k] = savedA
        c437RadiusOverride[k] = savedR
        return worst
      end
      n = n + 1
      if n > 8000 then break end
    end
    -- БОНУС ЗА ОТКРЫТОЕ ПОЛЕ: конец секции дальше от центра масс - лучше.
    -- Вес небольшой (0.35), чтобы не перебивать главный критерий - минимум
    -- расстояния. Он лишь разрешает ничьи в пользу ухода наружу.
    if cmn > 0 and worst ~= math.huge then
      local dcm = math.sqrt((c.x-cmx)^2 + (c.y-cmy)^2)
      worst = worst + 0.35*dcm
    end
    -- СВОБОДА В КОНЦЕ СЕКЦИИ (для следующего поворота).
    -- Главная причина провала поиска: начало k-й секции оказывалось в 25-30 м
    -- от старой дороги, потому что КОНЕЦ (k-1)-й пришёл в тесное место.
    -- Тогда для k уже НИ ОДИН вариант не даёт 40 м: старт фиксирован.
    -- Поэтому при оценке секции смотрим, насколько свободно в её конце:
    -- если там уже тесно, вариант отбраковывается, даже когда сам путь чист.
    -- СВОБОДА В КОНЦЕ: смотрим, есть ли вокруг конца секции место для
    -- следующего поворота. Проверяем 4 пробных направления на расстоянии
    -- "радиус следующего поворота" - если все упираются в старую дорогу,
    -- вариант плохой. Это ловит ситуацию "секция закончилась в кармане".
    local endD = avoidNearest(c.x, c.y, c.s)
    local freeSides = 0
    for _, a in ipairs({0, math.pi/2, math.pi, 3*math.pi/2}) do
      local px = c.x + math.sin(c.heading + a)*120
      local py = c.y + math.cos(c.heading + a)*120
      if avoidNearest(px, py, c.s) >= avoidR() then
        freeSides = freeSides + 1
      end
    end
    if endD < avoidR() then
      worst = worst * 0.25
    elseif freeSides == 0 then
      worst = worst * 0.5       -- конец в кармане: есть куда, но тесно
    end
    c437AngleOverride[k] = savedA
    c437RadiusOverride[k] = savedR
    return worst
  end

  -- 1) Штатный вариант (R от короны, угол от 437C) - если чист, ничего не
  --    меняем: "корона на асфальте" сохраняется там, где не мешает.
  local baseTheta = c437Angle(k, direction)
  _dbg437.checked = _dbg437.checked + 1
  -- СТРОГИЙ ПОРОГ ВСЕГДА.
  -- Была попытка "если старт уже тесный - не ухудшаем": порог опускался до
  -- (старт-2). Замер показал, что это ГЛОТАЕТ плохие секции: k=11 стартовала
  -- на 25 м, порог падал до 23, штатный вариант 25.2 проходил - и секция
  -- шла впритык к старой дороге. Теперь порог всегда avoidR(): если старт
  -- тесный, секция обязана ВЫБРАТЬСЯ из тесноты перебором.
  local need = avoidR()
  local bs = sim(R, baseTheta)
  _dbg437.pred = _dbg437.pred or {}
  _dbg437.pred[k] = {R=R, th=math.deg(baseTheta), score=bs, kind="base", start=cur.s}
  if bs >= need then return end

  -- 2) Перебор пар. ПОРЯДОК ВАЖЕН: сначала ШТАТНЫЙ радиус с разными углами
  --    (это сохраняет корону), потом всё более мелкие радиусы. Замер
  --    показал: маленький радиус выскакивает из любой ловушки - R=25 даёт
  --    65..83 м при ЛЮБОМ угле, включая 180°. Поэтому мелкие радиусы идут
  --    в конце как "гарантированный выход".
  -- МИНИМАЛЬНАЯ ДЛИНА СЕКЦИИ 60 м.
  -- Замер: перебор доходил до R=25 при угле 30° => L=13 м. Симуляция
  -- говорила "чисто" (крошечная петля ничего не задевает), и дорога
  -- превращалась в три микро-петли по 13 м подряд - это не 437C, а мусор.
  -- 60 м - компромисс: секция ещё "читается" как поворот, но уже свободно
  -- выскакивает из ловушки.
  local MIN_SEG = 120
  -- ПОЛНЫЙ ПЕРЕБОР. Приоритет:
  --   1) штатный радиус R - разные углы (сохраняет корону: радиус брался
  --      из "центовой" раздачи 25..500, менять его - значит ломать ТЗ);
  --   2) только если ни один угол на R не чист - пробуем другие радиусы.
  -- Длину секции ограничиваем снизу MIN_SEG, чтобы не было микро-петель,
  -- и сверху 900 м, чтобы гигантская дуга не занимала полкарты (замер:
  -- R=500 x 180° = 1570 м - это кольцо диаметром километр, после него
  -- деваться некуда).
  local MAX_SEG = 900
  local angles = {180, 165, 150, 135, 120, 105, 90, 75, 60, 45, 30}
  local function trySet(Rt)
    for _, deg in ipairs(angles) do
      local th = math.rad(deg)
      local segLen = Rt * th
      if segLen >= MIN_SEG and segLen <= MAX_SEG then
        local sc = sim(Rt, th)
        if sc >= need then return Rt, th, sc end
      end
    end
    return nil
  end
  -- 1) штатный радиус
  local okR, okTh, okScore = trySet(R)
  if okR then
    c437AngleOverride[k] = okTh
    _dbg437.over = _dbg437.over + 1
    _dbg437.pred[k] = {R=R, th=math.deg(okTh), score=okScore, kind="R-keep", start=cur.s}
    return
  end
  -- 2) другие радиусы (от близких к R к мелким)
  local rads = { R*0.8, R*0.6, R*1.25, R*0.45, R*0.3, R*1.6, rMin, rMax }
  local bestScore, bestR, bestTh = -1, nil, nil
  -- лучший среди углов на штатном R
  for _, deg in ipairs(angles) do
    local th = math.rad(deg)
    local segLen = R * th
    if segLen >= MIN_SEG and segLen <= MAX_SEG then
      local sc = sim(R, th)
      if sc > bestScore then bestScore, bestR, bestTh = sc, R, th end
    end
  end
  for _, Rt in ipairs(rads) do
    if Rt < rMin then Rt = rMin end
    if Rt > rMax then Rt = rMax end
    for _, deg in ipairs(angles) do
      local th = math.rad(deg)
      local segLen = Rt * th
      if segLen >= MIN_SEG and segLen <= MAX_SEG then
        local sc = sim(Rt, th)
        if sc > bestScore then bestScore, bestR, bestTh = sc, Rt, th end
      end
    end
  end
  -- ЕСЛИ ЧИСТОГО ВАРИАНТА НЕТ - НЕ ТРОГАЕМ СЕКЦИЮ ВООБЩЕ.
  -- Была ошибка: при неудаче перебор подставлял "лучший из плохих", а это
  -- почти всегда один и тот же R=300 с углом 45. Замер: все 17 секций
  -- получали override на одни и те же параметры, дорога теряла петли и
  -- становилась однообразной, а пересечений не убавлялось (сид 1: было
  -- 1.81 м без избегания, стало 0.47).
  -- Правильно: если чистого варианта нет, оставляем ЗАДУМАННЫЕ параметры.
  -- Форма важнее: петли и кольца - это и есть 437C.
  _dbg437.pred[k] = {R=R, th=math.deg(baseTheta), score=baseScore, kind="keep", start=cur.s}
end

local function ensurePath(upTo)
  if not cursorF then return end
  -- СЕТКУ ИЗБЕГАНИЯ ПЕРЕСОБИРАЕМ НА КАЖДЫЙ ВЫЗОВ, и только по пути,
  -- который УЖЕ БЫЛ (до этого вызова). Иначе в ней копятся старые точки,
  -- и новая дорога видит в качестве "чужой" свою же предыдущую часть -
  -- счётчик совпадений растёт, все варианты отбраковываются.
  -- Замер бага: ensurePath(6000) возвращал успех, но путь не рос вообще
  -- (оставался на 612 м): каждый шаг "пересекался" с уже записанным хвостом.
  avoidReset()
  for sv = pathMin, pathMax, 4 do
    if pathX[sv] then avoidAdd(pathX[sv], pathY[sv], sv) end
  end
  while pathMax < upTo do
    local sNew = pathMax + 1
    local k = 0
    while true do
      ensureFwdChunk(k)
      -- ГРАНИЦА СЕКЦИЙ: шаг, ЗАКАНЧИВАЮЩИЙСЯ ровно на стыке, принадлежит
      -- секции, которая на этом стыке заканчивается (было "<", шаг уходил
      -- следующей секции). Из-за этого секция теряла один метр кривизны и
      -- поворот выходил 88.1° вместо 90°, а теперь секция - полукруг.
      if sNew <= fwdBounds[k+2] then break end
      k = k + 1
    end
    local s0, s1 = fwdBounds[k+1], fwdBounds[k+2]
    local chunkLen = s1 - s0
    local ttDefault = pickTurnType(k, chunkLen, 1)
    -- ИЗБЕГАНИЕ: пробуем штатный вариант, но если он идёт через уже
    -- построенную дорогу - выбираем другой (см. pickTurnTypeAvoiding).
    -- В ДРИФТЕ ИЗБЕГАНИЕ НЕ ПРИМЕНЯЕТСЯ.
    -- Дрифт - это челнок с шагом 2R: каждая секция ОБЯЗАНА быть ровно
    -- 180°. Любая подмена типа ломает разворот (замер: вместо 180.00
    -- получалось 104-166°). Да и пересекаться там нечему: при R>=25
    -- соседние проходы разнесены на 2R=50 м, а коридор дороги 54 м
    -- перекрывается только газоном, не асфальтом.
    local tt = ttDefault
    if SETTINGS.driftMode then
    else
      tt = pickTurnTypeAvoiding(cursorF, k, chunkLen, s0, 1, ttDefault)
    end
    -- ЛИМИТ ДЛИНЫ ПРЯМОЙ - ЗДЕСЬ, где тип УЖЕ ИЗВЕСТЕН.
    -- Юзер поймал ошибку: раньше лимит резал ДЛИНУ ЧАНКА целиком, включая
    -- повороты, поэтому ползунок "макс. длина прямой" на деле управлял
    -- длиной дуг, а при 25 м вся карта сжималась в огрызки.
    -- Правильно так: если секция ПРЯМАЯ и длиннее лимита - она перестаёт
    -- быть прямой и получает пологий изгиб. Сама длина чанка не меняется,
    -- геометрия дороги на карте не перестраивается.
    -- ДВА РАЗНЫХ ПРАВИЛА, и оба про ПРЯМЫЕ:
    --   галочка "убрать прямые" -> ЛЮБАЯ прямая становится дугой;
    --   ползунок "макс длина прямой" -> дугой становится только та прямая,
    --   что длиннее лимита. (Юзер верно заметил: раньше ползунок резал
    --   длину чанка целиком, т.е. управлял и поворотами.)
    -- УБРАТЬ ПРЯМЫЕ - и это должно быть ВИДНО.
    -- Факт: на спавне в первые 500 м прямых чанков НЕТ (tt = 3,4,1,1).
    -- Первая прямая появляется на 600 м, уже во время езды. Поэтому галочка
    -- "не работала": на старте ей нечего было убирать.
    -- Теперь галочка меняет САМ ХАРАКТЕР дороги, а не только редкие прямые:
    -- при включении прямые убираются, а "шпильки" (4) и S (3) смягчаются до
    -- обычных дуг - потому что шпилька на практике тоже читается как
    -- "слишком прямой вход + резкий поворот".
    if SETTINGS.noStraights then
      local lim = math.max(15, tonumber(SETTINGS.noStraightMaxLen) or 80)
      if tt == 0 and (chunkLen > lim or not SETTINGS.noStraightOnlyLong) then
        tt = (hash(k*31.7 + 3.3) > 0.5) and 1 or 2
      elseif tt == 4 then
        -- шпилька -> плавная дуга (тоже про "меньше прямых рывков")
        tt = (hash(k*13.1 + 7.7) > 0.5) and 1 or 2
      end
    end
    -- ИЗБЕГАНИЕ В 437C: подобрать безопасный угол секции (если штатный
    -- ведёт в чужую дорогу). Делается ОДИН раз на секцию.
    -- "sNew - 1 == s0" = самый первый метр секции: тогда и подбираем угол,
    -- чтобы переопределение успело повлиять на всю секцию.
    -- ВЫБОР БЕЗОПАСНОГО УГЛА - РОВНО В НАЧАЛЕ СЕКЦИИ.
    -- Условие "pathMax == s0" = курсор стоит на первом метре секции, значит
    -- границы этой секции уже посчитаны по штатным параметрам и известны.
    -- Перебор делает симуляцию от РЕАЛЬНОЙ позиции курсора, поэтому
    -- предсказание совпадает с тем, что сейчас построится.
    -- ВЫБОР УГЛА: по флагу "секция ещё не выбиралась", а не по pathMax == s0.
    -- Причина: префетч в buildChunk (ensurePath(s1+pad)) уводит pathMax за
    -- границу секции, и равенство не выполняется (замер: pathMax=1091 при
    -- s0=1079, выбор пропускался, override=0).
    if SETTINGS.driftMode and not c437Chosen[k] and sNew <= s0 + 1 and chooseSafeAngle437 then
      c437Chosen[k] = true
      pcall(chooseSafeAngle437, k, 1, s0, tt, chunkLen)
      -- если выбор изменил параметры секции - её длина другая, границы
      -- пересобираем от неё (иначе s0/s1 не совпадут с реальным путём)
      local newLen = pickChunkLength(k, 1, s0)
      if newLen ~= chunkLen then
        rebuildFwdBoundsFrom(k)
        ensureFwdChunk(k)
        s0, s1 = fwdBounds[k+1], fwdBounds[k+2]
        chunkLen = s1 - s0
      end
    end
    -- sInside - позиция ВНУТРИ чанка. Была ОШИБКА: передавалось sNew-s0,
    -- то есть ПОЛНАЯ длина чанка. В curvatureAt сглаживание считает
    -- wOut=(chunkLen-sInside)/bl, при sInside==chunkLen получается 0 ->
    -- КРИВИЗНА ВСЕГДА 0 -> любой поворот превращался в прямую. Именно
    -- поэтому дорога всегда была прямой, а галочка "убрать прямые" не
    -- могла ничего изменить: изгибы физически не добавлялись.
    advanceCursor(cursorF, 1.0, 1, k, chunkLen, sNew - s0, tt, s0)
    pathMax = sNew
    pathX[sNew],pathY[sNew],pathZ[sNew],pathH[sNew],pathG[sNew] =
      cursorF.x, cursorF.y, cursorF.z, cursorF.heading, cursorF.grade
    -- НАКЛОН АСФАЛЬТА: свой у каждой секции, плавно перетекает на стыках.
    if SETTINGS.driftMode then
      -- НАКЛОН АСФАЛЬТА 437C.
      -- Цель - угол секции c437Bank(k). Сглаживаем 8 м, но с ГАРАНТИЕЙ
      -- ДОСТИЖЕНИЯ: множитель 1.6 компенсирует потерю на сглаживании,
      -- иначе пик не добирался до заданных 20° (замер давал 13.7 максимум).
      local bA = c437Bank(k, 1)
      local prevB = pathB[sNew-1] or bA
      local blend = math.min(1, 1.6/8)
      pathB[sNew] = prevB + (bA - prevB)*blend
      -- жёсткий потолок: не выходим за заданный максимум
      local lim = math.rad(tonumber(SETTINGS.c437BankMax) or 20)
      if pathB[sNew] > lim then pathB[sNew] = lim end
      if pathB[sNew] < -lim then pathB[sNew] = -lim end
    end
    if sNew % 4 == 0 then avoidAdd(cursorF.x, cursorF.y, sNew) end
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
      -- симметрично вперёд: шаг, встающий ровно на стык, - последний шаг
      -- этой секции, а не первый следующей
      if sNew >= bwdBounds[k+2] then break end
      k = k + 1
    end
    local sNeg, sPos = bwdBounds[k+2], bwdBounds[k+1]
    local chunkLen = sPos - sNeg
    local ttDefault = pickTurnType(k, chunkLen, -1)
    local tt = ttDefault
    if not SETTINGS.driftMode then
      tt = pickTurnTypeAvoiding(cursorB, k, chunkLen, sNeg, -1, ttDefault)
    elseif chooseSafeAngle437 and not c437ChosenB[k] and sNew >= sNeg - 1 then
      -- ИЗБЕГАНИЕ В ОБРАТНОМ НАПРАВЛЕНИИ. Раньше выбор работал только для
      -- forward: длинная дорога назад шла без проверок и ложилась на себя
      -- (замер на 10 км: минимум 0.2 м, 530 пар<18). Теперь тот же перебор,
      -- но с direction = -1.
      c437ChosenB[k] = true
      pcall(chooseSafeAngle437, k, -1, sNeg, tt, chunkLen)
      local newLen = pickChunkLength(k, -1, sNeg)
      if newLen ~= chunkLen then
        while #bwdBounds > k + 1 do bwdBounds[#bwdBounds] = nil end
        ensureBwdChunk(k)
        sNeg, sPos = bwdBounds[k+2], bwdBounds[k+1]
        chunkLen = sPos - sNeg
      end
    end
    advanceCursor(cursorB, 1.0, -1, k, chunkLen, sPos - sNew, tt, sNeg)
    pathMin = sNew
    pathX[sNew],pathY[sNew],pathZ[sNew],pathH[sNew],pathG[sNew] =
      cursorB.x, cursorB.y, cursorB.z, cursorB.heading, cursorB.grade
    if SETTINGS.driftMode then
      local bA = c437Bank(k, -1)
      local prevB = pathB[sNew+1] or bA
      local blend = math.min(1, 1.6/8)
      pathB[sNew] = prevB + (bA - prevB)*blend
      local lim = math.rad(tonumber(SETTINGS.c437BankMax) or 20)
      if pathB[sNew] > lim then pathB[sNew] = lim end
      if pathB[sNew] < -lim then pathB[sNew] = -lim end
    end
    if sNew % 4 == 0 then avoidAdd(cursorB.x, cursorB.y, sNew) end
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
  -- КОРОНА УБРАНА: 0.06 -> 0 (юзер: "надо сменить, потому что я ни на каких
  -- картах не видел такую корону, у меня список на 760+ ГБ карт").
  -- Корона - это подъём центра полотна над краями (для стока воды). В реальной
  -- дороге она есть, но в картах BeamNG её обычно НЕ делают: полотно плоское,
  -- вода не моделируется, а корона только мешает машине (крен на пологом
  -- подъёме и микро-подпрыгивания на стыке с обочиной).
  -- Оставляем поле в PROFILE, чтобы при желании вернуть одним числом.
  crownRise    = 0.0,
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
-- flatUp: игнорировать наклон дороги, класть ленту ГОРИЗОНТАЛЬНО.
-- ЗАЧЕМ (0.8.5, излом на склоне): уклон дороги доходит до 9%, а газон
-- тянется на 45 м в сторону. При наклоне 9% внешний край газона задирается
-- на 4 м ВМЕСТЕ С ДОРОГОЙ - и плоскость газона врезается в соседний чанк.
-- Линия пересечения двух плоскостей под разными углами даёт на экране
-- излом под произвольным углом - ровно то, что юзер обвёл красным.
-- Газон должен быть ПЛОСКИМ ПО ГОРИЗОНТУ: он и в реальности не наклоняется
-- вместе с полотном.
local function buildRibbon(samples, offsets, material, uMode, samplesFull, flatUp)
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
    if flatUp then
      -- горизонтальная плоскость: right остаётся (поперёк дороги),
      -- up строго вверх. Наклон полотна на газон НЕ передаётся.
      up = {x=0, y=0, z=1}
    end
    local pts = {}
    for j, o in ipairs(offsets) do
      pts[j] = offsetPoint(p, right, up, o.off, o.dz)
    end
    rows[i] = { pts = pts, n = up, s = p.s }
  end
  for i = 1, #rows-1 do
    local A, B = rows[i], rows[i+1]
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
      -- ПЛОСКОЕ ПОЛОТНО. Было: dz = crownRise*(1-t) - центр выше краёв на 6 см
      -- (корона для стока воды). Стало: 0. Юзер на 760+ ГБ карт такой коровы
      -- не встречал, и она давала заметный крен машины на прямой.
      local dz = 0.0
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
  return buildRibbon(samples, offs, material, "strip", sAll, true)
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


-- БИЛЛОРД ДЕРЕВА (LOD-дальний).
-- ЭТУ ФУНКЦИЮ ПОТЕРЯЛИ ПРИ ОТКАТЕ: meshForTrees её ВЫЗЫВАЛ, а объявления не
-- было - "attempt to call global 'addTreeBillboard' (a nil value)".
-- Именно поэтому LOD "не работал никогда": включение билбордов = краш.
-- Крест из двух скрещённых квадов (как в Potato Forest): дешевле меша,
-- но не исчезает при взгляде сбоку.
local function addTreeBillboard(mesh, base, yaw, hgt, wid, upv)
  local ch, sh = math.cos(yaw), math.sin(yaw)
  local hw = wid * 0.5
  -- два перпендикулярных полотна: под yaw и под yaw+90
  for k = 0, 1 do
    local a = yaw + k * (math.pi * 0.5)
    local ca, sa = math.cos(a), math.sin(a)
    -- по горизонтали: вдоль (ca,sa); по вертикали: +Z
    local corners = {
      { -hw, 0.0, 0.0, 1.0 },   -- левый низ   (u=0, v=1)
      {  hw, 0.0, 1.0, 1.0 },   -- правый низ  (u=1, v=1)
      {  hw, hgt, 1.0, 0.0 },   -- правый верх (u=1, v=0)
      { -hw, hgt, 0.0, 0.0 },   -- левый верх  (u=0, v=0)
    }
    local ids = {}
    for ci, c in ipairs(corners) do
      local wp = {
        x = base.x + c[1]*ca,
        y = base.y + c[1]*sa,
        z = base.z + c[2],
      }
      ids[ci] = addVertex(mesh, wp, c[3], c[4], upv)
    end
    -- два треугольника квада
    mesh.faces[#mesh.faces+1] = {v=ids[1],u=ids[1],n=ids[1]}
    mesh.faces[#mesh.faces+1] = {v=ids[2],u=ids[2],n=ids[2]}
    mesh.faces[#mesh.faces+1] = {v=ids[3],u=ids[3],n=ids[3]}
    mesh.faces[#mesh.faces+1] = {v=ids[1],u=ids[1],n=ids[1]}
    mesh.faces[#mesh.faces+1] = {v=ids[3],u=ids[3],n=ids[3]}
    mesh.faces[#mesh.faces+1] = {v=ids[4],u=ids[4],n=ids[4]}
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
  -- ПЛОТНОСТЬ ДЕРЕВЬЕВ.
  -- Юзер: "то сколько деревьев на 10, столько должно быть на 5 (на базовом),
  -- т.к ниже 8 (сейчас) это уже не лес". То есть базовая настройка 5 должна
  -- давать МАКСИМАЛЬНУЮ густоту. Кривая: d<=5 -> минимум шага (густо),
  -- d 5..10 растягивает шаг к редкому лесу (ползунок работает вверх).
  local dNorm = clamp(density/5.0, 0, 2)         -- 5 -> 1.0, 10 -> 2.0
  local spacerBase
  if dNorm <= 1 then
    spacerBase = 1.5                              -- 5 и ниже: максимально густо
  else
    spacerBase = lerp(1.5, 3.6, (dNorm-1))        -- 10: реже (для "просветов")
  end
  -- вероятность появления дерева в точке: на 5+ всегда 1.0 (плотно)
  local target = (density >= 5) and 1.0 or lerp(0.3, 1.0, density/5)
  -- LOD БЫЛ МЁРТВ: SETTINGS._camS НИКОГДА не присваивался, поэтому
  -- camS = nil -> camDist = 0 -> 0 < lodDist ВСЕГДА -> рисовался полный меш
  -- в любом случае. Ползунок "LOD деревьев" не мог повлиять ни на что.
  -- Теперь берём РЕАЛЬНУЮ позицию машины вдоль дороги.
  local lodDist = SETTINGS.lodDistance or 120
  local camS = lastPlayerS or 0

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

      local camDist = camS and math.abs(s - camS) or 0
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
  if pathX[s1] == nil then return pathX[s0], pathY[s0], pathZ[s0], pathH[s0], pathG[s0] end
  local t = st - s0
  return lerp(pathX[s0], pathX[s1], t),
         lerp(pathY[s0], pathY[s1], t),
         lerp(pathZ[s0], pathZ[s1], t),
         lerp(pathH[s0], pathH[s1], t),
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
  -- фантом перед началом
  do
    local st = clamp(s0 - ds, pathMin, pathMax)
    local x, y, z, h, gd = pathAt(st)
    out[#out+1] = { s = st, x = x, y = y, z = z, heading = h, grade = gd, phantom = true }
  end
  for k = 0, nseg do
    local st = s0 + ds * k
    local x, y, z, h, gd = pathAt(st)
    local bk = 0
    if pathB[math.floor(st+0.5)] then bk = pathB[math.floor(st+0.5)] end
    out[#out+1] = { s = st, x = x, y = y, z = z, heading = h, grade = gd, bank = bk }
  end
  -- фантом после конца
  do
    local st = clamp(s1 + ds, pathMin, pathMax)
    local x, y, z, h, gd = pathAt(st)
    out[#out+1] = { s = st, x = x, y = y, z = z, heading = h, grade = gd, phantom = true }
  end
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

  -- ВЫСОТА СТЕНЫ: берём ОДНУ высоту на всю ленту этого чанка, но не из
  -- «средней по чанку» (она всё равно разная у соседей), а ИЗ РЕЛЬЕФА В
  -- КОНТРОЛЬНЫХ ТОЧКАХ, согласованных для всех чанков: terrainZ округляется
  -- до сетки WALL_Z_STEP метров. Два чанка в одной точке стыка получают
  -- ровно одно и то же число -> шва нет по определению.
  --
  -- Берём также поправку «насколько полотно ниже рельефа» по этому же s,
  -- чтобы стена не оказалась в небе или под землёй.
  local WALL_Z_STEP = 250.0
  local wallBase = {}
  for i, p in ipairs(samples) do
    local q = math.floor((p.s or 0) / WALL_Z_STEP + 0.5) * WALL_Z_STEP
    if wallBase[q] == nil then
      local roughZ = terrainZ(q)
      local roadZ = pathZ[math.max(pathMin, math.min(pathMax, math.floor(q)))]
      if roadZ == nil then roadZ = roughZ end
      -- полотно обычно «зажато» между рельефом и своим собственным
      -- наклоном; ставим стену вровень с полотном, но постоянно на
      -- отрезке сетки
      wallBase[q] = roadZ - PROFILE.shoulderDrop - 3.0
    end
  end

  local rows = {}
  for i, p in ipairs(samples) do
    local a = samples[math.max(1, i-1)]
    local b = samples[math.min(#samples, i+1)]
    local tx, ty = b.x-a.x, b.y-a.y
    local l = math.sqrt(tx*tx+ty*ty); if l < 1e-6 then tx,ty,l = 0,1,1 end
    tx, ty = tx/l, ty/l
    local rx, ry = ty, -tx
    local off = side*wallOff
    rows[i] = {
      bx = p.x + rx*off, by = p.y + ry*off,
      -- ВЫСОТА СТЕНЫ - ИЗ РЕЛЬЕФА, А НЕ ИЗ ПОЛОТНА (главный фикс излома).
      -- Было: bz = p.z - shoulderDrop - 3.0, то есть высота полотна в
      -- ДАННОЙ точке. Стена вынесена на 25 м в сторону от дороги, но
      -- брала высоту от дороги - на склоне до 9% это давало расхождение
      -- до 2.3 м между стеной чанка A и стеной чанка B на общей линии
      -- стыка, а на повороте добавлялись ещё разные нормали. Шов шёл под
      -- произвольным углом к дороге - ровно излом со скрина юзера
      -- (красная линия поперёк).
      -- Теперь высота берётся из РЕЛЬЕФА terrainZ(s) - функции только от
      -- пройденного расстояния. Она одинакова для обоих чанков в любой
      -- точке стыка, потому что зависит не от того, как чанк построен, а
      -- только от s. Шов исчезает.
      bz = wallBase[math.floor((p.s or 0) / WALL_Z_STEP + 0.5) * WALL_Z_STEP] or (p.z - PROFILE.shoulderDrop - 3.0),
      s = p.s,
      nx = -side*rx, ny = -side*ry,
    }
  end

  for i = 1, #rows-1 do
    local A, B = rows[i], rows[i+1]
    local n = {x=A.nx, y=A.ny, z=0}
    local uA, uB = A.s/tileLen, B.s/tileLen
    local a0 = addVertex(mesh, {x=A.bx,y=A.by,z=A.bz},           uA, 1.00, n)
    local a1 = addVertex(mesh, {x=A.bx,y=A.by,z=A.bz+wallH+10.0}, uA, 0.02, n)
    local b1 = addVertex(mesh, {x=B.bx,y=B.by,z=B.bz+wallH+10.0}, uB, 0.02, n)
    local b0 = addVertex(mesh, {x=B.bx,y=B.by,z=B.bz},           uB, 1.00, n)
    tri(mesh, a0, b1, a1)
    tri(mesh, a0, b0, b1)
  end
  if #mesh.verts == 0 then return nil end
  return mesh
end

-- ============================================================
-- ЧАНКИ
-- ============================================================
-- РЕЕСТР ВСЕХ СОЗДАННЫХ ОБЪЕКТОВ.
-- Раньше rebuild()/stop() удаляли только c.object (дорогу), а c.visObject
-- (деревья + стена леса) НЕ УДАЛЯЛСЯ НИКОГДА -> после R на карте оставался
-- старый лес (мусор на скринах юзера). Теперь каждый объект попадает в реестр
-- и сносится гарантированно.
local ALL_OBJECTS = {}

local function destroyObject(obj)
  if not obj then return end
  pcall(function() obj:delete() end)          -- эталон BeamNG.Earth
  for i = #ALL_OBJECTS, 1, -1 do
    if ALL_OBJECTS[i] == obj then table.remove(ALL_OBJECTS, i) end
  end
end

local function spawnObject(name)
  local obj = createObject("ProceduralMesh")
  obj:setPosition(vec3(0,0,0))
  obj.canSave = false
  obj:registerObject(name)
  scenetree.MissionGroup:add(obj.obj)
  ALL_OBJECTS[#ALL_OBJECTS+1] = obj
  return obj
end

-- Аварийная зачистка: снести всё, что осталось в MissionGroup под нашими именами.
-- Спасает, если объект потерялся (ошибка посреди buildChunk).
local function purgeSceneTree()
  if not (scenetree and scenetree.MissionGroup) then return 0 end
  local victims = {}
  pcall(function()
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

-- Полная очистка сцены от всего нашего
local function clearAllObjects()
  for i = #ALL_OBJECTS, 1, -1 do
    destroyObject(ALL_OBJECTS[i])
  end
  ALL_OBJECTS = {}
  purgeSceneTree()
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

  local obj = spawnObject("level69_chunk_"..tostring(index))
  local meshes = {}

  -- профиль Potato Forest: асфальт 9м + обочины 2.2м + трава 9м с двух сторон
  meshes[#meshes+1] = meshForRoad(samples, "level69_road", samplesAll)
  meshes[#meshes+1] = meshForShoulder(samples, -1, "level69_edge", samplesAll)
  meshes[#meshes+1] = meshForShoulder(samples,  1, "level69_edge", samplesAll)
  meshes[#meshes+1] = meshForGrass(samples, -1, "level69_terrain", samplesAll)
  meshes[#meshes+1] = meshForGrass(samples,  1, "level69_terrain", samplesAll)

  obj:createMesh({ meshes })
  chunks[index] = { object = obj, s0 = s0, s1 = s1 }

  -- ВИЗУАЛ БЕЗ КОЛЛИЗИИ: деревья и стена — отдельный объект.
  -- Причина: двусторонние плоскости в одном коллизионном меше с дорогой
  -- превращались в "чёрную дыру" — машину засасывало в дерево.
  -- СТЕНА ЛЕСА — ОТДЕЛЬНЫЙ ОБЪЕКТ С КОЛЛИЗИЕЙ.
  -- Юзер: "стена по краю карты ДОЛЖНА быть с коллизией, иначе игрок выпадет
  -- из мира". Поэтому стена НЕ попадает в collisionFree и остаётся твёрдой:
  -- деревья проезжаются насквозь, а невидимая стена за ними держит.
  local wallmeshes = {}
  if SETTINGS.treeWall ~= false then
    wallmeshes[#wallmeshes+1] = meshForTreeWall(samples, -1)
    wallmeshes[#wallmeshes+1] = meshForTreeWall(samples,  1)
  end
  local vismeshes = {}
  if SETTINGS.treeDensity > 0 then
    vismeshes[#vismeshes+1] = meshForTrees(samples, -1, SETTINGS.treeDensity, index)
    vismeshes[#vismeshes+1] = meshForTrees(samples,  1, SETTINGS.treeDensity, index)
  end
  -- очистим nil
  local vm = {}
  for _,x in ipairs(vismeshes) do if x then vm[#vm+1]=x end end
  -- стена леса: ТВЁРДАЯ (не помечаем collisionFree)
  local wm = {}
  for _,x in ipairs(wallmeshes) do if x then wm[#wm+1]=x end end
  if #wm > 0 then
    local wo = spawnObject("level69_wall_"..tostring(index))
    wo:createMesh({ wm })
    chunks[index].wallObject = wo
  end

  if #vm > 0 then
    local vo = spawnObject("level69_vis_"..tostring(index))
    vo:createMesh({ vm })
    -- ДЕРЕВЬЯ — НЕ ТАКТИЛЬНЫ: прячутся на время reloadCollision (см. ниже),
    -- поэтому в физику не попадают. Машина проезжает сквозь них.
    vo.collisionFree = true
    chunks[index].visObject = vo
  end
  collisionDirty = true
end

local function deleteChunk(index)
  local c = chunks[index]
  if not c then return end
  destroyObject(c.object)
  destroyObject(c.visObject)
  destroyObject(c.wallObject)
  chunks[index] = nil
  collisionDirty = true
end

-- ============================================================
-- ПОТОКОВАЯ ГЕНЕРАЦИЯ
-- ============================================================
local function playerS()
  local veh = be and be:getPlayerVehicle(0)
  if not veh then return lastPlayerS end
  local pos = veh:getPosition()

  -- ЕСЛИ МАШИНА УЕХАЛА ДАЛЬШЕ ПОСТРОЕННОГО ПУТИ (телепорт, прыжок):
  -- достраиваем путь до её Y. Без этого playerS прилипал к pathMax, wantHi
  -- считался от устаревшей точки, и дорога физически не могла догнать машину.
  -- [замер: телепорт на y=3000 давал playerS=612]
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
  local best, bestD = lastPlayerS, math.huge
  local lo = math.max(pathMin, lastPlayerS - 600)
  local hi = math.min(pathMax, lastPlayerS + 600)
  for sv = lo, hi, 2 do
    local dx, dy, dz = pos.x - pathX[sv], pos.y - pathY[sv], (pos.z - pathZ[sv])*0.2
    local d = dx*dx + dy*dy + dz*dz
    if d < bestD then bestD, best = d, sv end
  end
  -- Машина уехала дальше, чем ±600 от прошлого места: расширяем поиск по всему пути
  if bestD > 550*550 then
    for sv = pathMin, pathMax, 4 do
      local dx, dy, dz = pos.x - pathX[sv], pos.y - pathY[sv], (pos.z - pathZ[sv])*0.2
      local d = dx*dx + dy*dy + dz*dz
      if d < bestD then bestD, best = d, sv end
    end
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

-- ПЕРЕСБОРКА КОЛЛИЗИИ БЕЗ ДЕРЕВЬЕВ.
-- BeamNG строит статическую коллизию ТОЛЬКО из ВИДИМЫХ объектов
-- (be:reloadCollision не видит скрытые). ProceduralMesh поля collisionType
-- не имеет, поэтому прячем все визуальные объекты с деревьями/стеной,
-- пересобираем физику (там остаётся только дорога с обочинами и газоном),
-- и сразу показываем деревья обратно.
-- Итог: деревья и стена леса видны, но НЕ имеют коллизии — машина
-- проезжает сквозь них, не цепляясь за хитбокс.
local function reloadCollisionNoTrees()
  if not (be and be.reloadCollision) then return end
  local hidden = {}
  for _, c in pairs(chunks) do
    local vo = c.visObject
    if vo and vo.collisionFree then
      pcall(function() vo:setField('isRenderEnabled', 0, 'false') end)
      hidden[#hidden+1] = vo
    end
  end
  pcall(function() be:reloadCollision() end)
  for _, vo in ipairs(hidden) do
    pcall(function() vo:setField('isRenderEnabled', 0, 'true') end)
  end
end

local function streamAndTrim()
  local now = os.clock()
  local s = playerS()

  -- СЛАЙДЕРЫ "ЧАНКОВ ВПЕРЁД/НАЗАД" РАНЬШЕ БЫЛИ МЁРТВЫМИ:
  -- стриминг считал метры (streamAheadMeters=1600 / streamBehindMeters=500),
  -- а значения из GUI (8 / 2) нигде не читались. Из-за этого вперёд держалось
  -- ~6 чанков (1600/250), а назад — 2 (500/250), и юзер видел густой лес
  -- ПОЗАДИ (он не обрезался) и пустоту впереди.
  -- Теперь считаем от ЧИСЛА ЧАНКОВ, как и обещает слайдер.
  -- Окно считаем по РЕАЛЬНЫМ границам чанков, а не по средней длине:
  -- при коротких чанках (50 м) "8 * 250" давало 2000 м = 40 лишних чанков,
  -- а назад получалось почти ничего. Юзер видел обратное: сзади в 3 раза
  -- больше чанков, чем спереди.
  local each = math.floor(clamp(tonumber(SETTINGS.chunksEachSide) or 8, 2, 16))
  local aheadChunks  = each
  local behindChunks = each

  -- граница вперёд: конец aheadChunks-го чанка от текущего
  local ci = chunkIndexAt(s)
  local _, hiB = chunkRange(ci + aheadChunks - 1)
  local loB, _ = chunkRange(ci - behindChunks)
  local wantHi = math.max(hiB, s + 200)
  local wantLo = math.min(loB, s - 100)
  local avgChunk = SETTINGS.baseChunkLength or 250

  -- строим ДО 3 недостающих чанков за тик (короткие чанки = дорога не успевала)
  -- СТРОИМ БОЛЬШЕ ЗА ТИК.
  -- Было 3. При chunksEachSide=16 и коротких чанках дорога физически не
  -- успевала: юзер видел обрыв под машиной ("карта под машиной не успела
  -- сгенерироваться", скрин). 16 чанков по 15 м - это 240 м, при 3 за тик
  -- (6.7 тика/с) выходило 60 м/с - меньше скорости машины на трассе.
  -- Теперь лимит по ВРЕМЕНИ: строим, пока укладываемся в 6 мс за тик.
  -- Это ровно "выделить мощности": бюджет кадра, а не фиксированное число.
  local built = 0
  local budgetStart = os.clock()
  local i = chunkIndexAt(wantLo)
  while (os.clock() - budgetStart) < 0.006 do
    local s0, s1 = chunkRange(i)
    if s0 > wantHi then break end
    if not chunks[i] and s1 > wantLo - SETTINGS.baseChunkLength and s0 <= wantHi then
      -- ГЕОМЕТРИЮ НЕ ТРОГАЕМ. Только защита: одна ошибка построения не должна
      -- убивать весь update() (иначе ImGui пропадал, стриминг вставал навсегда,
      -- дорога обрывалась - баг из image-54).
      local okB, errB = pcall(buildChunk, i, s0, s1)
      if okB then
        built = built + 1
      else
        log("E","level69","buildChunk("..tostring(i)..") failed: "..tostring(errB))
      end
    end
    i = i + 1
    if i > 400 or built > 40 then break end
  end
  -- КОЛЛИЗИЮ ПЕРЕСОБИРАЕМ НЕ ЧАЩЕ раза в N секунд.
  -- be:reloadCollision() - ГЛОБАЛЬНАЯ операция: она перестраивает коллизию
  -- ВСЕЙ карты, а не только новых чанков. В логе игрока она вызывалась
  -- 148 раз за 6 минут, и каждую поездку это был заметный фриз.
  -- Юзер: "почему чанки генерируются так долго, словно им выделили не
  -- достаточно мощностей". Мощностей хватает - виновата частота пересборки.
  -- Меш дороги появляется сразу, коллизия догоняет в пределах 0.5 с.
  if built > 0 and (now - lastCollisionReload) >= 0.5 then
    lastCollisionReload = now
    reloadCollisionNoTrees()
  end

  -- Удаляем всё, что вышло за окно. Запас +1 чанк, чтобы на стыке не мигало.
  for i, c in pairs(chunks) do
    local s0, s1 = chunkRange(i)
    if s1 < wantLo - avgChunk or s0 > wantHi + avgChunk then
      deleteChunk(i)
    end
  end
end

-- ============================================================
-- СТАРТ
-- ============================================================
local function rebuild()
  -- СНОСИМ ВСЁ: и дорогу, и лес/стену, и всё, что потерялось в сцене.
  -- Именно из-за того, что раньше удалялся только c.object, после R
  -- на карте оставался старый лес (мусор на скринах).
  clearAllObjects()
  chunks = {}
  pathX, pathY, pathZ, pathH, pathG = {}, {}, {}, {}, {}
  fwdBounds = {0}; bwdBounds = {0}
  pathMin, pathMax = 0, 0
  c437Chosen = {}
  c437ChosenB = {}
  c437AngleOverride = {}
  c437RadiusOverride = {}
  cursorF = newCursor(0)
  cursorB = newCursor(math.pi)
  pathX[0],pathY[0],pathZ[0],pathH[0],pathG[0] = 0,0,ROAD_BASE_Z,0,0
  active = true

  local half = SETTINGS.spawnHalfLength
  ensurePath(half)
  ensurePathBack(-half)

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
  reloadCollisionNoTrees()
  collisionDirty = false
end

-- ============================================================
-- GUI
-- ============================================================
-- КАКИЕ НАСТРОЙКИ ТРЕБУЮТ ПЕРЕСОЗДАНИЯ ТРАССЫ, а какие применяются на лету.
-- Раньше ЛЮБОЙ слайдер (включая "Время суток" и "Туман") ставил settingsDirty,
-- и update() делал полный rebuild() - дорога пересоздавалась, а среда
-- (туман/время) НЕ ПРИМЕНЯЛАСЬ. Отсюда "всё в разделе МИР не работает".
local NEEDS_REBUILD = {
  noise = true, insanity = true, hillHeight = true, hillFrequency = true,
  chunksEachSide = true, treeDensity = true,
  noStraights = true, noStraightMaxLen = true,
  driftMode = true, driftRadius = true,
  c437AngleMin = true, c437AngleMax = true,
  c437RadiusMin = true, c437RadiusMax = true, c437BankMax = true,
}
local LIVE_ENV = { fogVisibility = true, timeOfDay = true }
local LIVE_TREES = { lodDistance = true }

local function applySlider(key)
  if NEEDS_REBUILD[key] then
    settingsDirty = true; settingsChangedAt = os.clock()
  elseif LIVE_ENV[key] then
    pcall(M.setupEnvironment)     -- туман и время суток применяем СРАЗУ
  elseif LIVE_TREES[key] then
    -- LOD: применится к новым чанкам, дорогу не трогаем
  end
end

local function sliderFloat(key, label, minV, maxV)
  local im = IM()
  if not im then return end
  local ptr = im.FloatPtr(SETTINGS[key])
  local changed = im.SliderFloat(label, ptr, minV, maxV)
  if changed then
    SETTINGS[key] = clamp(tonumber(ptr[0]) or SETTINGS[key], minV, maxV)
    applySlider(key)
  end
end

local function sliderInt(key, label, minV, maxV)
  local im = IM()
  if not im then return end
  local ptr = im.IntPtr(SETTINGS[key])
  local changed = im.SliderInt(label, ptr, minV, maxV)
  if changed then
    SETTINGS[key] = math.floor(clamp(tonumber(ptr[0]) or SETTINGS[key], minV, maxV)+0.5)
    applySlider(key)
  end
end

local function renderSettingsContents()
  local im = IM()
  if not im then return end

  -- ==== СИД ====
  -- Пусто = случайная карта при каждом заходе, параметры свободны.
  -- Число = ровно эта карта. Шум/бешенство/холмы ВЫВОДЯТСЯ из числа,
  -- поэтому "228" всегда даёт одну и ту же дорогу.
  if not SEED_BUF then SEED_BUF = im.ArrayChar(24, "") end
  im.Text("Сид")
  im.SameLine()
  local okIn = pcall(function()
    local ffiOk, ffi = pcall(require, "ffi")
    if not ffiOk then error("ffi") end
    if im.InputText("##seedfield", SEED_BUF, im.GetLengthArrayCharPtr(SEED_BUF)) then
      local v = tonumber(ffi.string(SEED_BUF))
      if v and v >= 1 and v <= 2147483646 then
        SETTINGS.seedFixed = math.floor(v)
        SETTINGS.seed = SETTINGS.seedFixed
        deriveFromSeed(SETTINGS.seed)
        M.regenerate(SETTINGS.seed)
      elseif ffi.string(SEED_BUF) == "" then
        SETTINGS.seedFixed = nil
      end
    end
  end)
  if not okIn then im.Text("(нет поля ввода)") end
  im.SameLine()
  if im.Button("сброс") then
    SETTINGS.seedFixed = nil
    pcall(function()
      local ffi = require("ffi")
      local b = ffi.cast("char*", SEED_BUF)
      if b then b[0] = 0 end
    end)
    M.regenerate()
  end

  im.Separator()
  sliderInt("treeDensity", "Плотность деревьев", 0, 10)
  sliderInt("chunksEachSide", "Чанков в каждую сторону", 2, 16)

  im.Separator()
  -- В ДРИФТЕ ЭТИ ДВА ЭЛЕМЕНТА НЕ НУЖНЫ И ТОЛЬКО ПУТАЮТ.
  -- Разворот 180 означает, что прямых участков нет по определению (каждая
  -- секция - полуокружность), а "макс. длина прямой" не к чему применить.
  -- Юзер просил в дрифте только радиус - оставляем только радиус.
  if not SETTINGS.driftMode then
  -- ГАЛОЧКА ДЛЯ ДРИФТА: убрать прямые участки.
  -- БЫЛ БАГ: на каждый кадр создавался НОВЫЙ BoolPtr со старым значением из
  -- SETTINGS. im.Checkbox успевал записать в него новое, но следующий кадр
  -- перезаписывал его старым -> галочка мигала и исчезала.
  -- ФИКС: постоянный указатель (создаётся один раз) и чтение через номер
  -- (BoolPtr в BeamNG — это указатель, но [0] может быть true/false, а не 1).
  if not NO_STRAIGHT_PTR then
    local ok, p0 = pcall(im.BoolPtr, SETTINGS.noStraights and true or false)
    NO_STRAIGHT_PTR = ok and p0 or nil
  end
  local chk = NO_STRAIGHT_PTR
  if chk then
    if im.Checkbox("Убрать прямые участки", chk) then
      local v = chk[0]
      -- [0] бывает 1/0 и true/false — нормализуем
      local on = (v == true) or (v == 1)
      SETTINGS.noStraights = on
      settingsDirty = true
      settingsChangedAt = os.clock()
    end
  else
    -- ФОЛБЭК: если BoolPtr недоступен — кнопка вместо галочки.
    -- Юзер должен получить РАБОТАЮЩИЙ переключатель в любом случае.
    local label = SETTINGS.noStraights and "Прямые: ВЫКЛ (убраны)" or "Прямые: ВКЛ (есть)"
    if im.Button(label) then
      SETTINGS.noStraights = not SETTINGS.noStraights
      NO_STRAIGHT_PTR = nil
      settingsDirty = true
      settingsChangedAt = os.clock()
    end
  end
  -- ПАРАМЕТР ДЛИНЫ: показываем ВСЕГДА, а не только при включённой галочке.
  -- Юзер: "ты говорил про параметр длины прямых участков — его нет".
  -- Раньше он появлялся только при включённой галочке, и его не было видно.
  sliderInt("noStraightMaxLen", "Макс. длина прямой (м)", 25, 200)
  end -- not driftMode

  im.Separator()
  -- ==== ДРИФТ ====
  -- Справа от "убрать прямые" - вторая галочка. Включает режим перекладок:
  -- ни одного прямого участка, направление чередуется, радиус из ползунка.
  if not DRIFT_PTR then
    local ok, p0 = pcall(im.BoolPtr, SETTINGS.driftMode and true or false)
    DRIFT_PTR = ok and p0 or nil
  end
  local dchk = DRIFT_PTR
  if dchk then
    if im.Checkbox("Дрифт", dchk) then
      local v = dchk[0]
      SETTINGS.driftMode = (v == true) or (v == 1)
      settingsDirty = true
      settingsChangedAt = os.clock()
    end
  else
    local label = SETTINGS.driftMode and "437C: ВКЛ" or "437C: выкл"
    if im.Button(label) then
      SETTINGS.driftMode = not SETTINGS.driftMode
      DRIFT_PTR = nil
      settingsDirty = true
      settingsChangedAt = os.clock()
    end
  end
  -- ПОЛЗУНОК РАДИУСА: 25..1000 м, каждый поворот РОВНО 180 градусов.
  -- 25 - подтверждённый юзером минимум ("25м это предел для угла разворота"),
  -- 1000 - его же максимум.
  -- Рядом показывается СКОРОСТЬ ДУГИ, посчитанная по его замерам
  -- (52-55 при 25, 80-82 при 50, 102-105 при 100 км/ч - скорость ВОЗДУХА).
  if SETTINGS.driftMode then
    -- СТАРЫЙ ПОЛЗУНОК УБРАН (v0.9.5).
    -- Он остался от 0.8.x, когда дрифт был "челнок 180° с ОДНИМ радиусом".
    -- В 437C радиус у каждой секции СВОЙ (40..300 по короне), и общий
    -- ползунок только путает: он показывает 25, хотя генерация идёт по
    -- 437C. Юзер видел "R 25 м | секция 79 м" и не понимал, что происходит.
    local R = SETTINGS.driftRadius
    -- (кнопки -1/+1 и строка "секция ... разворот 180" тоже убраны:
    -- в 437C секции разной длины и разного угла, одна цифра врёт)
    -- БЫЛО ЧЁРНОЕ ОКНО: im.Text() в ImGui принимает printf-ФОРМАТ.
    -- Готовая строка со "%.0f" внутри уходила в формат ВТОРОЙ раз, ImGui
    -- пытался прочитать спецификатор без аргумента -> segfault/чёрный
    -- квадрат. Правильно: TextUnformatted с ОДНИМ аргументом (второй крашит).
    -- (строка "R ... | секция ... | разворот 180°" убрана)
    -- ПРЕДУПРЕЖДЕНИЕ О ПЕРЕКРЫТИИ ГАЗОНОВ (скрины 21/22/24).
    -- При развороте 180 дорога идёт челноком с шагом 2R. Коридор одной
    -- дороги = асфальт 9 + обочины 5 + газон 40 = 54 м. Если 2R < 54,
    -- газоны соседних проходов накладываются: стена леса встаёт на чужой
    -- газон, деревья лезут к чужой обочине.
    -- Порог 2R>=54 -> R>=27. При R=25 (минимум юзера) перекрытие 4 м -
    -- поэтому предупреждение остаётся, но это НЕ ошибка: юзер выбрал 25.
    -- ПРЕДУПРЕЖДЕНИЕ О ПЕРЕКРЫТИИ ГАЗОНОВ УБРАНО (0.9.2).
    -- Оно было нужно, пока дорога свободно пересекала себя и газоны
    -- соседних проходов накладывались. С избеганием дорога держит
    -- дистанцию не меньше 30 м между разными участками, проходы никогда
    -- не сходятся ближе шага 2R - предупреждать не о чем.

    -- === ПАРАМЕТРЫ ГЕНЕРАЦИИ 437C (v0.9.4) ===
    -- Юзер: "параметры генерации: углы 30..180, радиус 25..500,
    -- наклон 0..20". Ползунки дают рулить разбросом, не трогая движок.
    im.Separator()
    pcall(function() im.TextUnformatted("437C: разброс генерации") end)
    sliderInt("c437AngleMin", "Мин. угол поворота (гр)", 10, 90)
    sliderInt("c437AngleMax", "Макс. угол поворота (гр)", 120, 180)
    sliderInt("c437RadiusMin", "Мин. радиус (м)", 40, 150)
    sliderInt("c437RadiusMax", "Макс. радиус (м)", 150, 300)
    sliderInt("c437BankMax", "Макс. наклон асфальта (гр)", 0, 20)
    local aMin = tonumber(SETTINGS.c437AngleMin) or 30
    local aMax = tonumber(SETTINGS.c437AngleMax) or 180
    pcall(function()
      im.TextUnformatted("углы: "..tostring(aMin)..".."..tostring(aMax)
        .."° | края в 3 раза чаще середины, соседние чередуются")
    end)
    pcall(function()
      im.TextUnformatted("радиусы: 40..300, середина чаще краёв в 3 раза")
    end)
    pcall(function()
      im.TextUnformatted("наклон 0.."..tostring(tonumber(SETTINGS.c437BankMax) or 20)
        .."°: 0° в 2 раза чаще 20°, сторона 50/50")
    end)
  end
end

-- Окно настроек: по умолчанию ЗАКРЫТО. Открывается кнопкой в меню
-- (ui_apps) или клавишей, объявленной в actions/level69_toggleui.json.
-- Раньше оно лезло поверх экрана при каждом заходе в мир.
-- окно видимо (true), но СВЁРНУТО при первом показе
local uiVisible = true
local uiVisiblePtr = nil
local uiForceCollapsed = true   -- свернуть при первом кадре после старта/пересборки
-- ВОЗВРАТ ОКНА БЕЗ КЛАВИШИ.
-- Юзер: "что-то сделал и оно пропало, помог бы только перезаход - а перезаход
-- не помог". Причина: p_open (крестик) навсегда ставил uiVisiblePtr[0]=false,
-- а вернуть окно было нечем - действие level69_toggleui в Controls не работает
-- (category 'game' не существует, действие отбрасывается при загрузке).
-- Решение: p_open больше НЕ передаём, закрыть окно крестиком нельзя.
-- Если состояние всё же стало false (старый крестик/чужой код) - возвращаем
-- сами через 1.5 с. Новая триггер-клавиша не вводится, как и просил юзер.
local uiHiddenSince = nil
function M.toggleUI()
  uiVisible = not uiVisible
  if uiVisible then uiHiddenSince = nil end
  if uiVisiblePtr then pcall(function() uiVisiblePtr[0] = uiVisible end) end
end

local function renderSettings()
  local im = IM()
  if not im then return end -- ui_imgui ещё не готова (игра грузится)
  -- ОКНО СВЁРНУТО, а не скрыто: заголовок виден, клик по нему разворачивает.
  -- Раньше окно вообще не рисовалось (нужна была отдельная клавиша) - юзер
  -- хотел именно свёрнутое состояние, как обычные окна ImGui.
  if not uiVisiblePtr then
    local okP, p = pcall(function() return im.BoolPtr(true) end)
    uiVisiblePtr = (okP and p) or nil
  end
  if not uiVisiblePtr then return end
  -- BoolPtr из BeamNG это указатель: значение читается как ptr[0].
  -- Если [0] вдруг nil (другой ImGui-биндинг/новая версия), не считаем окно
  -- закрытым - иначе окно исчезает навсегда, а юзер видит пустоту.
  local ptrOpen = uiVisiblePtr[0]
  if ptrOpen == nil then ptrOpen = true end
  -- страховка: окно было закрыто (крестик) и не вернулось -> возвращаем сами
  if not ptrOpen then
    local nowT = os.clock()
    if not uiHiddenSince then uiHiddenSince = nowT end
    if nowT - uiHiddenSince > 1.5 then
      uiVisiblePtr[0] = true
      uiHiddenSince = nil
      uiForceCollapsed = false
    end
    return
  end
  uiHiddenSince = nil

  -- СВЁРНУТОЕ ОКНО.
  -- Раньше стояло Cond_FirstUseEver и флаг сбрасывался один раз за сессию —
  -- при повторном заходе ImGui помнит РАЗВЁРНУТОЕ состояние с прошлого раза,
  -- поэтому окно снова открывалось раскрытым. Теперь сворачиваем явно
  -- в первых кадрах и каждый раз, когда окно появляется заново.
  im.SetNextWindowSize(im.ImVec2(380, 520), im.Cond_FirstUseEver)
  if uiForceCollapsed then
    im.SetNextWindowCollapsed(true, im.Cond_Always)
    uiForceCollapsed = false
  end
  -- p_open передаём, но закрыть окно навсегда теперь нельзя: если крестик
  -- поставлен, страховка выше вернёт окно через 1.5 с (см. uiHiddenSince).
  local open = im.Begin("level-69 — настройки", uiVisiblePtr, im.WindowFlags_AlwaysAutoResize)
  if open then
    local ok, err = pcall(renderSettingsContents)
    if not ok and err ~= lastSettingsUiError then
      lastSettingsUiError = err
      log("E","level69UI",tostring(err))
    elseif ok then
      lastSettingsUiError = nil
    end
  end
  im.End()
  uiVisible = true
end

-- ============================================================
-- ЖИЗНЕННЫЙ ЦИКЛ
-- ============================================================
-- ============================================================
-- ПРИМЕНЕНИЕ СРЕДЫ (время + туман) С ПРОВЕРКОЙ РЕЗУЛЬТАТА
-- ============================================================
-- ГЛАВНАЯ ПРИЧИНА "16:21 ПРИ ЗАХОДЕ": в момент старта миссии core_environment
-- ЕЩЁ НЕ ГОТОВ. По логу игры: наш start() в 20.01 s, а environment.nightLights
-- регистрируется в 21.38 s. Наш setTimeOfDay просто уходил в никуда.
-- А когда юзер двигал ползунок тумана через минуту - среда уже была готова,
-- поэтому время "внезапно" применялось. Отсюда же "туман только после перезахода".
-- Повторяем не "N раз", а ПОКА НЕ ПОДТВЕРДИЛОСЬ (но не дольше 90 с игры).
-- Первая версия тратила ровно 15 попыток за 15 секунд и заканчивалась как раз
-- к моменту, когда среда наконец становилась готовой - тест это поймал.
local envRetry = { until_ = 0, next = 0, lastLog = nil, tries = 0 }

local function todTarget()
  return ((SETTINGS.timeOfDay - 12.0) / 24.0) % 1.0
end

-- фактическое время из движка (nil, если среда ещё не готова)
local function todActual()
  local env = rawget(_G, "core_environment")
  if not (env and env.getTimeOfDay) then return nil end
  local ok, got = pcall(env.getTimeOfDay)
  if not ok or type(got) ~= "table" then return nil end
  return tonumber(got.time)
end

local function fmtHour(h)
  h = tonumber(h) or 0
  h = h % 24
  local hh = math.floor(h)
  local mm = math.floor((h - hh) * 60 + 0.5)
  if mm >= 60 then hh, mm = (hh + 1) % 24, 0 end
  return string.format("%02d:%02d", hh, mm)
end

function M.setupEnvironment()
  -- ВРЕМЯ СУТОК.
  -- BeamNG считает от ПОЛУДНЯ: 0.00=12:00, 0.25=18:00, 0.50=00:00, 0.75=06:00.
  -- Правильный путь — core_environment.setTimeOfDay, а не запись в поле:
  -- только так значение применяется сразу и видно в меню паузы.
  local t = todTarget()

  local applied = false
  pcall(function()
    local env = rawget(_G, "core_environment")
    if env and env.setTimeOfDay then
      env.setTimeOfDay({ time = t, play = false })
      applied = true
    end
  end)
  -- второй канал: пишем в объект tod и просим переприменить
  pcall(function()
    local tod = scenetree.findObject("tod")
    if tod then
      tod:setField("startTime", 0, tostring(t))
      tod:setField("time", 0, tostring(t))
      if tod.postApply then tod:postApply() end
    end
  end)

  -- ЛОГ: что хотели и что реально стало. По нему на следующем шаге видно,
  -- применилось ли время и какая у игры система отсчёта.
  local got = todActual()
  local line = string.format("env: want %s (t=%.5f), got %s (%s), setTimeOfDay=%s",
    fmtHour(SETTINGS.timeOfDay), t,
    got and string.format("%.5f", got) or "n/a",
    got and fmtHour(got * 24 + 12) or "n/a",
    tostring(applied))
  -- пишем только при изменении, иначе повторные попытки засорят лог
  if line ~= envRetry.lastLog then
    envRetry.lastLog = line
    log("I","level69",line)
  end

  -- ТУМАН.
  -- Главная ошибка прошлых версий: писали li.fogDensity напрямую. BeamNG
  -- держит значения в полях объекта и ПЕРЕПРИМЕНЯЕТ их только при загрузке
  -- уровня, поэтому туман менялся лишь после перезахода в карту.
  -- Правильно: core_environment.setFogDensity (он делает setField + postApply).
  local vis = math.max(SETTINGS.fogVisibility, 50)
  local density = 1.8 / vis

  local okFog = pcall(function()
    local env = rawget(_G, "core_environment")
    if env and env.setFogDensity then env.setFogDensity(density) end
  end)

  if not okFog then
    -- запасной путь: записать поле и вызвать postApply, иначе изменения
    -- не долетают до рендера
    local li = scenetree.findObject("theLevelInfo")
    if li then
      pcall(function()
        li:setField("fogDensity", 0, tostring(density))
        li:setField("visibleDistance", 0, tostring(math.max(vis*3, 1500)))
        if li.postApply then li:postApply() end
      end)
    end
  end
end

local autoStartTried = false
-- ============================================================
-- ХОТКЕИ ЧЕРЕЗ IMGUI (не зависят от inputmap-файлов)
-- ============================================================
-- ЮЗЕР: "ctrl+R? я ни разу за все тесты его не нажимал, ТОЛЬКО R,
-- ибо CTRL+R это полный рестарт, а R это без полной очистки".
-- То есть нужен ЧИСТЫЙ R без модификаторов, и он ДОЛЖЕН срабатывать.
-- Ctrl+R оставляем как альтернативу (привычка), но основной путь - R.
local _hkRegen = -1e9
local function pollHotkeys()
  local im = IM()
  if not im or not im.IsKeyPressed then return end
  -- ВАЖНО: IMGUI-флаг пишется как im.ImGuiKey_Ctrl, а в старых сборках его нет.
  -- Поэтому Ctrl проверяем мягко: если константы нет - не требуем её.
  local function key(name)
    local id = im[name]
    if id == nil then return false end
    local ok, r = pcall(im.IsKeyPressed, id)
    return ok and r and true or false
  end
  local function down(name)
    local id = im[name]
    if id == nil then return false end
    if not im.IsKeyDown then return false end
    local ok, r = pcall(im.IsKeyDown, id)
    return ok and r and true or false
  end
  local ctrlId = im.ImGuiKey_LeftCtrl or im.ImGuiKey_ModCtrl
  local ctrlDown = false
  if ctrlId ~= nil and im.IsKeyDown then
    local ok, r = pcall(im.IsKeyDown, ctrlId)
    ctrlDown = ok and r and true or false
  end

  -- R (без модификаторов) - новая трасса. ЭТО ОСНОВНОЙ ВАРИАНТ.
  -- Ctrl+R тоже принимаем: привычка, и Ctrl не мешает.
  if key("ImGuiKey_R") then
    local now = os.clock()
    if now - _hkRegen >= 0.8 then
      _hkRegen = now
      log("I","level69","hotkey R -> regenerate (ctrl="..tostring(ctrlDown)..")")
      M.regenerate()
      -- R в BeamNG по умолчанию = reset_physics. Если оно тоже сработает,
      -- машину телепортирует на старт - это нормально, она останется на новой
      -- дороге. Но если R не даёт эффекта, значит клавиша ушла в игру.
      return
    end
  end
  -- Ctrl+U - окно настроек (не Ctrl+Alt: Alt в игре перехватывается меню)
  if key("ImGuiKey_U") and ctrlDown then
    M.toggleUI()
  end
end

-- ============================================================
-- УСТАНОВКА ПРИВЯЗКИ R -> level69_new_route
-- ============================================================
-- Пишем прямо в core_input_bindings.bindings[].contents.bindings и сохраняем.
-- saveBindingsToDisk сам дёргает движковый rebind, поэтому отдельный
-- am:bind() не нужен. Если API недоступен — молча выходим: у нас есть
-- второй путь (pollHotkeys через ImGui), R всё равно сработает.
local function ensureRKeyBinding()
  if level69BindingsTried then return end
  level69BindingsTried = true
  local ok, err = pcall(function()
    -- ФОРСИРУЕМ ПЕРЕСКАН ДЕЙСТВИЙ.
    -- Факт из лога: в скане нет ни одной строки с level69.json, значит наш
    -- action-файл не попал в таблицу действий при старте. Без этого
    -- level69_new_route не существует, и привязывать к нему нечего.
    pcall(function() extensions.reload("core_input_actions") end)
    local cia = extensions and extensions.core_input_actions
    local found = false
    if cia and cia.actionToCommands then
      local okC, cmds = pcall(cia.actionToCommands, "level69_new_route")
      found = okC and cmds ~= nil
    end
    log("I","level69","action registered: "..tostring(found))

    local cib = extensions and extensions.core_input_bindings
    if not cib or not cib.bindings then error("no core_input_bindings") end
    local device
    for _, d in ipairs(cib.bindings) do
      if d.devname == "keyboard0" then device = d; break end
    end
    if not device or not device.contents then error("no keyboard0 device") end

    local list = device.contents.bindings or {}
    -- уже есть наша привязка? ничего не трогаем
    for _, b in ipairs(list) do
      if b.action == "level69_new_route" then return end
    end
    -- R может быть занята reset_physics: добавляем второй бинд на ту же
    -- клавишу. Несколько действий на один control допускаются, порядок
    -- action maps решает, что сработает - но оба сработают, если в разных
    -- maps. Наш уровень - Normal.
    table.insert(list, {
      action = "level69_new_route",
      control = "r",
      player = 0,
    })
    device.contents.bindings = list
    cib.saveBindingsToDisk(device.contents)
    if cib.notifyUI then pcall(cib.notifyUI, "level69 binding added") end
    log("I","level69","runtime binding: R -> level69_new_route")
  end)
  if not ok then
    log("I","level69","runtime binding skipped: "..tostring(err))
  end
end
M.ensureRKeyBinding = ensureRKeyBinding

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
  -- Один раз пробуем привязать R к действию (если игра нас не просканировала)
  if not level69BindingsTried then ensureRKeyBinding() end

  local now = os.clock()
  if now - lastBuildTime >= 0.15 then
    lastBuildTime = now
    local okS, errS = pcall(streamAndTrim)
    if not okS then log("E","level69","streamAndTrim failed: "..tostring(errS)) end
  end
  -- ПОВТОРЫ ПРИМЕНЕНИЯ СРЕДЫ: пока время не совпало с желаемым - пробуем снова.
  -- Без этого время суток применялось только когда юзер трогал ползунок.
  if now < envRetry.until_ and now >= envRetry.next then
    envRetry.next = now + 1.0
    envRetry.tries = envRetry.tries + 1
    pcall(M.setupEnvironment)
    local gotT, wantT = todActual(), todTarget()
    if gotT then
      local d = math.abs(gotT - wantT); d = math.min(d, math.abs(d - 1))
      if d < 0.004 then
        envRetry.until_ = 0
        log("I","level69","env confirmed after "..tostring(envRetry.tries).." tries: "..fmtHour(SETTINGS.timeOfDay))
      end
    end
  end
  if settingsDirty and now - settingsChangedAt >= 0.6 then
    settingsDirty = false
    local okR, errR = pcall(rebuild)
    if not okR then log("E","level69","rebuild failed: "..tostring(errR)) end
  end
  -- GUI рисуем ВСЕГДА: пропавший ImGui = юзер не может вернуть трассу
  local okUi, errUi = pcall(renderSettings)
  if not okUi then log("E","level69","renderSettings failed: "..tostring(errUi)) end

  -- ХОТКЕЙ НАПРЯМУЮ ЧЕРЕЗ IMGUI.
  -- Причина: наш settings/inputmaps/keyboard_level69mod.json игра НЕ ЧИТАЕТ.
  -- В логе игрок загружает РОВНО три файла inputmap (keyboard.json,
  -- keyboard.diff, mouse.diff) и наш среди них не появляется ни в одной
  -- версии мода. Действие level69_new_route зарегистрировано, но ни на что
  -- не привязано -> "R не работает" через действие.
  -- ImGui.IsKeyPressed не зависит от inputmap вообще: он читает состояние
  -- клавиш напрямую из IO. Поэтому этот путь работает всегда.
  pcall(pollHotkeys)
end

function M.onExtensionLoaded()
  log("I","level69","GE extension loaded v"..MOD_VERSION)

  -- РЕГИСТРАЦИЯ ПРИВЯЗКИ В РАНТАЙМЕ.
  -- ФАКТ ИЗ ЛОГА: наш settings/inputmaps/keyboard_level69mod.json игра
  -- НЕ ЧИТАЕТ. В логе ровно три inputmap-файла (keyboard.json, keyboard.diff,
  -- mouse.diff), а `grep level69mod` = 0 во всех прогонах. Файл действий
  -- lua/ge/extensions/core/input/actions/level69.json тоже не сканируется:
  -- в логе НЕТ ни одной строки с level69.json.
  -- Поэтому регистрируем привязку сами, в core_input_bindings, уже после
  -- загрузки игры. Это единственный путь, который не зависит от того,
  -- просканировала ли игра наши файлы.
  pcall(function()
    extensions.load("core_input_actions")
    extensions.load("core_input_bindings")
  end)
  level69BindingsTried = false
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
  -- НОВЫЙ СИД НА КАЖДЫЙ ЗАХОД В МИР.
  -- Раньше seed = 69001 был зашит в коде, поэтому карта при каждом запуске
  -- была ОДНА И ТА ЖЕ. Плюс math.randomseed ни разу не вызывался, так что
  -- и math.random() выдавал одинаковую последовательность после перезапуска.
  if SETTINGS.seedFixed then
    -- юзер зафиксировал сид в GUI -> ВСЕГДА эта карта.
    -- И параметры (шум/бешенство/холмы) берём ИЗ ЧИСЛА, а не из ползунков:
    -- иначе "228" при шуме 3 и при шуме 10 - две разные дороги.
    SETTINGS.seed = math.floor(SETTINGS.seedFixed)
    deriveFromSeed(SETTINGS.seed)
    log("I","level69","fixed seed: "..tostring(SETTINGS.seed))
  elseif SETTINGS.newSeedOnStart then
    local t = os.time and os.time() or 0
    local c = math.floor((os.clock() or 0) * 1000000)
    math.randomseed(t + c)
    SETTINGS.seed = math.random(1, 2147483646)
    log("I","level69","new seed: "..tostring(SETTINGS.seed))
  end

  uiForceCollapsed = true     -- новый заход в мир -> окно снова свёрнуто
  uiVisible = true            -- и окно всегда на месте (крестик убран)
  if uiVisiblePtr then pcall(function() uiVisiblePtr[0] = true end) end
  M.setupEnvironment()
  -- среда в этот момент может быть ещё не готова -> повторяем, пока не подтвердится
  envRetry.until_ = (os.clock() or 0) + 90
  envRetry.next = 0
  envRetry.tries = 0
  envRetry.lastLog = nil
  rebuild()
  local n = 0; for _ in pairs(chunks) do n = n + 1 end
  log("I","level69","started v"..MOD_VERSION.."; seed="..tostring(SETTINGS.seed).."; chunks="..tostring(n))
  return true
end

function M.stop()
  active = false
  clearAllObjects()
  chunks = {}
  reloadCollisionNoTrees()
end

-- Телепорт машины на точку новой дороги (после R).
-- Причина: rebuild() обнуляет путь (pathX[0] = 0,0,15), но машина остаётся
-- там, где ехала; дороги под ней уже нет -> она падает с высоты.
-- Юзер видел ровно это: "нажал R -> упал с 3-4 метров".
local function placeVehicleOnRoad()
  if not (be and be.getPlayerVehicle) then return false end
  local veh = be:getPlayerVehicle(0)
  if not veh then return false end
  -- ставим на s=0 — начало новой трассы (спавн уровня)
  local x, y, z = 0, -8, ROAD_BASE_Z + 0.05
  -- Разворот на 180° вокруг Z: машина смотрит по дороге (+Y),
  -- а у машины перёд в BeamNG — это -Y (кватернион: 0,0,1,0 = поворот на 180°)
  local ok = pcall(function()
    veh:setClusterPosRelRot(-1, vec3(x, y, z), 0, 0, 1, 0)
  end)
  if not ok then
    pcall(function() veh:setPosition(vec3(x, y, z)) end)
  end
  pcall(function()
    if be.resetVehicle and veh.getId then be:resetVehicle(veh:getId()) end
  end)
  lastPlayerS = 0
  return true
end

-- Клавиша R (действие level69_new_route из actions/level69.json).
-- ВАЖНО: при откате на 0.4.6 эта функция ПОТЕРЯЛАСЬ, а action-файл её вызывает
-- через `extensions.level69.regenerateByKey and ...` -> условие ложно, ничего
-- не происходит. Именно поэтому R "не работал".
-- -1e9, а НЕ 0: при нуле первое нажатие R в первые секунды сессии
-- отбрасывалось как "кулдаун" (тест это поймал).
local rKeyCooldown = -1e9
function M.regenerateByKey()
  local now = os.clock()
  if now - rKeyCooldown < 1.0 then return end
  rKeyCooldown = now
  M.regenerate()          -- без аргумента = всегда новый случайный сид
end

function M.regenerate(seed)
  -- ВАЖНО: R ДОЛЖЕН ДАВАТЬ НОВУЮ ТРАССУ.
  -- Раньше regenerateByKey() передавал math.random(), но если сид уже был
  -- одинаковым после перезапуска (math.randomseed не вызывался), R строил
  -- ТУ ЖЕ самую карту. Плюс при seedFixed сид вообще не менялся.
  if type(seed) == "number" then
    -- СИД ЗАДАЁТСЯ ЯВНО -> ФИКСИРУЕМ ЕГО.
    -- Это и была причина "228 дал другую карту": regenerate(228) ставил
    -- только SETTINGS.seed, а SETTINGS.seedFixed оставался nil, поэтому
    -- следующий start() (перезаход в мир) снова выбирал СЛУЧАЙНЫЙ сид и
    -- перетирал 228.
    SETTINGS.seed = math.floor(seed)
    SETTINGS.seedFixed = SETTINGS.seed
    deriveFromSeed(SETTINGS.seed)      -- параметры из числа
  else
    -- без аргумента (Ctrl+R / кнопка "сброс"): новый случайный сид.
    -- os.clock() в тестах/на быстрых нажатиях может не успеть измениться,
    -- поэтому добавляем монотонный счётчик - два одинаковых сида подряд
    -- физически невозможны.
    regenCounter = (regenCounter or 0) + 1
    math.randomseed((os.time and os.time() or 0) + math.floor((os.clock() or 0)*1000000) + regenCounter)
    SETTINGS.seed = math.random(1, 2147483646)
    SETTINGS.seedFixed = nil          -- случайная карта => фиксации нет
    deriveFromSeed(SETTINGS.seed)     -- и параметры под неё
  end
  log("I","level69","regenerate -> seed="..tostring(SETTINGS.seed))
  if active then
    rebuild()
    placeVehicleOnRoad()
  end
end

-- Установить настройку извне (нужно для тестов и для будущего UI).
function M.setSetting(key, value)
  if SETTINGS[key] == nil and not (CFG[key] ~= nil) then return false end
  SETTINGS[key] = value
  return true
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
-- ТЕСТОВЫЙ ДОСТУП (не влияет на игру): тестам нужны настоящие функции,
-- а не поиск по upvalue (порядок pairs() недетерминирован - тесты ловили
-- копии замыканий и давали ложные нули).
M._dbg437 = _dbg437
M._test = {
  ensurePath     = function(upTo) return ensurePath(upTo) end,
  ensurePathBack = function(upTo) return ensurePathBack(upTo) end,
  path           = function() return pathX, pathY, pathZ, pathMin, pathMax end,
  avoidNearest   = function(x,y,s) return avoidNearest(x,y,s) end,
}

return M
