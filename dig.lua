--------------------------------------------------------------------------------
-- dig.lua — автоматическая проходка шахты для черепахи (CC: Tweaked / Lua 5.1)
--
-- Возможности
--   * проходка ВВЕРХ / ВНИЗ / ВЛЕВО /ВПРАВО на заданное число блоков;
--   * расчёт необходимого объёма топлива ещё до начала работ (с учётом
--     будущих рейсов на выгрузку) и автодозаправка из инвентаря;
--   * контроль заполнения инвентаря: при переполнении черепаха возвращается
--     на контрольную точку, выгружает породу, дозаправляется и продолжает
--     работу ровно с места останова;
--   * сохранение прогресса в файл — работу можно продолжить после краша
--     или перезапуска черепахи.
--
-- Запуск (программу назвать dig):
--   dig                  — параметры берутся из SETTINGS ниже
--   dig up 24            — пробить 24 блока вверх
--   dig down 12          — 12 блоков вниз
--   dig left 8           — 8 блоков влево (боковой приставной шаг)
--   dig right 8          — 8 блоков вправо
--   dig up 24 reset      — начать заново, удалить сохранённый прогресс
--
-- Что должно быть на КОНТРОЛЬНОЙ ТОЧКЕ (место запуска программы):
--   * если unloadMode = "down"    — сундук/хранилище ПОД черепахой;
--   * если unloadMode = "forward" — сундук ПЕРЕД черепахой (со стороны,
--     куда она смотрит в момент запуска);
--   * в инвентаре лежит топливо из таблицы FUEL_ITEMS.
--
-- Ориентация черепахи на контрольной точке произвольная: боковые ходы
-- (left/right) всегда сохраняют исходную ориентацию корпуса.
--------------------------------------------------------------------------------

--------------------------------------------
-- НАСТРОЙКИ
--------------------------------------------
local SETTINGS = {
    direction   = "up",     -- "up" | "down" | "left" | "right"
    distance    = 16,       -- сколько блоков прокопать

    unloadMode  = "down",   -- куда сыпать породу на базе: "down" | "forward"
    unloadFallback = true,  -- если основное направление занято, попробовать другие
    keepFuelInInventory = true, -- не высыпать топливо в хранилище

    minFreeCapacity = 16,   -- порог свободных мест (в предметах): меньше -> рейс на базу
    avgItemsPerBlock = 1,   -- средний выход предметов из одного блока (для расчёта рейсов)

    fuelReserve  = 20,      -- неприкосновенный запас топлива, ед.
    safetyMargin = 1.15,    -- запас прочности расчёта топлива
    returnFactor = 0.75,    -- средняя дальность рейса на базу (доля длины шахты)

    returnHomeWhenDone = false, -- после завершения вернуться на базу и выгрузиться
    saveStateFile = "dig.state",
    verbose = true,
}

-- Топливо и его ценность в единицах топления. Значения по умолчанию — для
-- ванилы CC:Tweaked; при других модах/конфигах правьте таблицу сами.
local FUEL_ITEMS = {
    ["minecraft:coal"]              = 8,
    ["minecraft:charcoal"]          = 8,
    ["minecraft:coal_block"]        = 80,
    ["minecraft:dried_kelp_block"]  = 20,
    ["minecraft:blaze_rod"]         = 12,
    ["minecraft:oak_log"]           = 15,
    ["minecraft:spruce_log"]        = 15,
    ["minecraft:planks"]            = 15,
    ["minecraft:lava_bucket"]       = 1000,
}

-- Преходящие причины отказа — их имеет смысл повторить
local TRANSIENT = {
    ["Movement obstructed"] = true,   -- в ячейке моб/предмет
    ["Locational conflict"] = true,   -- кто-то занял целевую клетку
}

--------------------------------------------
-- СОСТОЯНИЕ
--------------------------------------------
local dir = SETTINGS.direction
local SIDE = { left = -1, right = 1 }   -- знак бокового шага
local pos = 0            -- смещение от контрольной точки (сколько блоков пройдено)
local trips = 0          -- сколько рейсов на базу выполнено
local itemsUnloaded = 0  -- сколько предметов выгружено
local fuelAtStart = 0
local RESET = false
local AIR = "No block to dig"

--------------------------------------------
-- СЛУЖЕБНОЕ
--------------------------------------------
local function log(msg)
    if SETTINGS.verbose then print("[dig] " .. tostring(msg)) end
end

local function warn(msg)
    print("[dig!] " .. tostring(msg))
end

local function slotCount()
    if turtle.inventorySize then return turtle.inventorySize() end
    return 16
end

local function unlimitedFuel()
    return type(turtle.getFuelLevel()) == "string"   -- "unlimited" у творческого тира
end

local function fuelLevel()
    local f = turtle.getFuelLevel()
    if type(f) == "string" then return math.huge end
    return f
end

local function fuelLimit()
    local l = turtle.getFuelLimit()
    if type(l) == "string" then return math.huge end
    if type(l) ~= "number" then return 20000 end   -- старый API: подстраховка
    return l
end

local function fmtFuel(v)
    if v == math.huge then return "нет лимита" end
    return string.format("%d", math.floor(v))
end

--------------------------------------------
-- ИНВЕНТАРЬ
--------------------------------------------
local function isFuelSlot(i)
    local d = turtle.getItemDetail(i)
    return d ~= nil and FUEL_ITEMS[d.name] ~= nil
end

-- Сколько предметов ещё влезет в инвентарь (грубая, но безопасная оценка)
local function freeCapacity()
    local free = 0
    for i = 1, slotCount() do
        local d = turtle.getItemDetail(i)
        local max = (d and d.maxSize) or 64
        if not d then
            free = free + max
        elseif max > d.count then
            free = free + (max - d.count)
        end
    end
    return free
end

-- Вместимость инвентаря под груз: считаем по свободным местам, потому что
-- слоты с топливом освобождаются по мере его сжигания. Триггер рейса в цикле
-- (ensureLogistics) смотрит на ту же величину — оценка остаётся согласованной.
local function cargoCapacity()
    return freeCapacity()
end

local function cargoCount()
    local n = 0
    for i = 1, slotCount() do
        local d = turtle.getItemDetail(i)
        if d and not isFuelSlot(i) then n = n + d.count end
    end
    return n
end

--------------------------------------------
-- ТОПЛИВО
--------------------------------------------
-- Сжигает топливо из инвентаря, пока уровень не станет >= target
local function refuelTo(target)
    if unlimitedFuel() then return true end
    local limit = fuelLimit()
    if target > limit then target = limit end

    local guard = 0
    while fuelLevel() < target do
        guard = guard + 1
        if guard > 500 then break end
        local progressed = false
        for i = 1, slotCount() do
            if isFuelSlot(i) and fuelLevel() < target then
                local d = turtle.getItemDetail(i)
                local value = FUEL_ITEMS[d.name] or 0
                if value > 0 and d.count > 0 then
                    local room = target - fuelLevel()
                    local cnt = math.min(d.count, math.ceil(room / value))
                    if cnt < 1 then cnt = 1 end
                    turtle.select(i)
                    local before = fuelLevel()
                    turtle.refuel(cnt)
                    if fuelLevel() > before then progressed = true end
                end
            end
        end
        if not progressed then break end
    end
    turtle.select(1)
    return fuelLevel() >= target
end

-- Полный доступный запас топлива: уровень в баке + горючее, лежащее в слотах
local function availableFuel()
    if unlimitedFuel() then return math.huge end
    local total = fuelLevel()
    for i = 1, slotCount() do
        local d = turtle.getItemDetail(i)
        local v = d and FUEL_ITEMS[d.name]
        if v and v > 0 then total = total + v * d.count end
    end
    return total
end

-- Наименьшая ценность среди имеющегося на борту топлива (худший случай)
local function minPresentFuelValue()
    local best
    for i = 1, slotCount() do
        local d = turtle.getItemDetail(i)
        local v = d and FUEL_ITEMS[d.name]
        if v and v > 0 and (not best or v < best) then best = v end
    end
    if best then return best end
    for _, v in pairs(FUEL_ITEMS) do
        if not best or v < best then best = v end
    end
    return best or 1
end

--------------------------------------------
-- ДВИЖЕНИЕ И РАЗРАБОТКА
--------------------------------------------
-- Одна попытка действия с повтором по преходящим причинам
local function act(fn, retries)
    retries = retries or 4
    local last
    for _ = 1, retries do
        local ok, why = fn()
        if ok then return true end
        last = why
        if not TRANSIENT[why] then return false, why end
        os.sleep(0.4)
    end
    return false, last
end

local function digIfNeeded(detect, dig)
    if detect() then
        local ok, why = act(dig)
        if not ok and why ~= AIR then return false, why end
    end
    return true
end

local sideStep   -- боковой шаг, тело ниже (Lua видит только ранее объявленные local)

-- Шаг в забой по направлению работ
local function digStep()
    if dir == "up" then
        local ok, why = digIfNeeded(turtle.detectUp, turtle.digUp)
        if not ok then return false, why end
        return act(turtle.up)
    elseif dir == "down" then
        local ok, why = digIfNeeded(turtle.detectDown, turtle.digDown)
        if not ok then return false, why end
        return act(turtle.down)
    else
        return sideStep(SIDE[dir])
    end
end

sideStep = function(sign)   -- sign = -1 влево, +1 вправо; ориентация корпуса сохраняется
    if sign < 0 then turtle.turnLeft() else turtle.turnRight() end
    local ok, why = true
    if turtle.detect() then
        local d, w = act(turtle.dig)
        if not d and w ~= AIR then ok, why = false, w end
    end
    if ok then ok, why = act(turtle.forward) end
    if sign < 0 then turtle.turnRight() else turtle.turnLeft() end
    return ok, why
end

-- Шаг к контрольной точке (без разработки: там уже чисто)
local function retraceStep()
    if dir == "up" then
        return act(turtle.down)
    elseif dir == "down" then
        return act(turtle.up)
    else
        return sideStep(-SIDE[dir])
    end
end

-- Шаг от контрольной точки к забою (без разработки)
local function advanceStep()
    if dir == "up" then
        return act(turtle.up)
    elseif dir == "down" then
        return act(turtle.down)
    else
        return sideStep(SIDE[dir])
    end
end

--------------------------------------------
-- ВЫГРУЗКА НА КОНТРОЛЬНОЙ ТОЧКЕ
--------------------------------------------
-- план объявляется здесь, тело — ниже (Lua видит только ранее объявленные local)
local planDetails

-- Порядок направлений выгрузки. Важно: нельзя сыпать в саму шахту —
-- для шахты "down" вниз сыпать нельзя (порода упадёт обратно в ствол),
-- для шахты "up" вверх — аналогично.
local function unloadOrder()
    local forward = function() return turtle.drop() end
    local down    = function() return turtle.dropDown() end
    local up      = function() return turtle.dropUp() end

    local pref = SETTINGS.unloadMode == "forward" and forward or down
    local alt  = SETTINGS.unloadMode == "forward" and down or forward
    local banned                       -- направление, совпадающее со стволом шахты
    if dir == "down" then banned = down end
    if dir == "up" then banned = up end

    if pref == banned then pref, alt = alt, pref end   -- ствол заблокирован -> другой режим
    local order = { pref }
    if SETTINGS.unloadFallback then
        if alt ~= banned then order[#order + 1] = alt end
        if up ~= pref and up ~= banned then order[#order + 1] = up end
    end
    return order
end

local function dropFromSlot(i)
    turtle.select(i)
    local order = unloadOrder()
    local guard = 0
    while turtle.getItemCount(i) > 0 and guard < 400 do
        local ok = false
        for k = 1, #order do
            if order[k]() then ok = true break end
        end
        if not ok then return false end
        guard = guard + 1
    end
    return turtle.getItemCount(i) == 0
end

-- Целевой уровень топлива после дозаправки: остаток работ + рейсы + резерв
local function refuelTarget()
    local remaining = math.max(0, SETTINGS.distance - pos)
    local p = planDetails(remaining, cargoCapacity())
    return p.need
end

local function unloadAtBase()
    trips = trips + 1
    local before = cargoCount()
    log("Рейс #" .. trips .. ": выгрузка " .. before .. " предм. на контрольной точке")

    -- сначала дозаправка, чтобы топливо не улетело в хранилище
    if not unlimitedFuel() then
        refuelTo(math.min(refuelTarget(), fuelLimit()))
    end

    local stuck = {}
    for i = 1, slotCount() do
        if turtle.getItemCount(i) > 0 then
            local keep = SETTINGS.keepFuelInInventory and isFuelSlot(i)
            if not keep and not dropFromSlot(i) then
                stuck[#stuck + 1] = i
            end
        end
    end
    turtle.select(1)

    itemsUnloaded = itemsUnloaded + (before - cargoCount())
    if #stuck > 0 then
        warn("Не выгружены слоты: " .. table.concat(stuck, ", ") ..
             ". Проверьте хранилище под/перед черепахой.")
    end
    log("Свободно места: " .. freeCapacity() .. ", топливо: " .. fmtFuel(fuelLevel()))
end

--------------------------------------------
-- ПЕРЕМЕЩЕНИЯ МЕЖДУ БАЗОЙ И ЗАБОЕМ
--------------------------------------------
local function goToBase()
    while pos > 0 do
        local ok, why = retraceStep()
        if not ok then return false, why end
        pos = pos - 1
    end
    return true
end

local function goToFace(n)
    while pos < n do
        local ok, why = advanceStep()
        if not ok then return false, why end
        pos = pos + 1
    end
    return true
end

-- Топливо, нужное чтобы безопасно сделать следующий блок и вернуться на базу
local function needForLeg()
    return 2 + pos + SETTINGS.fuelReserve
end

-- Главный логистический контроль: место в инвентаре и топливо.
-- При нехватке — полный цикл: база -> выгрузка -> дозаправка -> забой.
local function ensureLogistics()
    local spaceOK = freeCapacity() >= SETTINGS.minFreeCapacity
    -- сравниваем с потребностью, ограниченной ёмкостью бака: иначе при очень
    -- длинной шахте черепаха летала бы на базу после каждого блока
    local need = math.min(needForLeg(), unlimitedFuel() and math.huge or fuelLimit())
    local fuelOK = unlimitedFuel() or fuelLevel() >= need
    if spaceOK and fuelOK then return true end

    if not spaceOK then
        log("Инвентарь почти полон (свободно " .. freeCapacity() .. ") — лечу на базу")
    else
        log("Топливо на исходе (" .. fmtFuel(fuelLevel()) .. " < " .. need .. ") — лечу на базу")
    end

    local resumeTo = pos
    local ok, why = goToBase()
    if not ok then return false, "не удалось вернуться на базу: " .. tostring(why) end

    unloadAtBase()

    ok, why = goToFace(resumeTo)
    if not ok then return false, "не удалось вернуться к забою: " .. tostring(why) end

    -- после дозаправки проверяем ещё раз
    if freeCapacity() < SETTINGS.minFreeCapacity then
        return false, "инвентарь не разгрузился, работать нечем"
    end
    if not unlimitedFuel() and fuelLevel() < math.min(needForLeg(), fuelLimit()) then
        return false, "не хватает топлива даже после дозаправки"
    end
    return true
end

--------------------------------------------
-- РАСЧЁТ ТОПЛИВА
--------------------------------------------
--  movesWork  — ходы по самой выработке (1 ход = 1 блок; копка и повороты бесплатны)
--  trips      — рейсы на базу = потолок(груз / вместимость)
--  movesTrips — ходы на рейсы: туда-обратно, средняя дальность = returnFactor * длина
planDetails = function(remaining, capacity)   -- присваивание форвард-объявлению
    local cargo    = remaining * SETTINGS.avgItemsPerBlock
    local perTrip  = math.max(1, capacity)
    local nTrips   = math.ceil(cargo / perTrip)
    local movesWork = remaining
    local movesTrips = nTrips * 2 * remaining * SETTINGS.returnFactor
    local movesTail  = SETTINGS.returnHomeWhenDone and remaining or 0
    local raw  = movesWork + movesTrips + movesTail
    local need = math.ceil(raw * SETTINGS.safetyMargin) + SETTINGS.fuelReserve
    return {
        cargo = cargo, perTrip = perTrip, trips = nTrips,
        moves = math.ceil(raw), need = need,
    }
end

local function printPlan(p)
    print("----------- ПЛАН РАБОТ -----------")
    print(string.format("Направление: %-5s   Длина: %d блок(ов)", dir, SETTINGS.distance))
    print(string.format("Ожидаемый груз: %.0f предм.  Вместимость под груз: %d предм.",
        p.cargo, p.perTrip))
    print(string.format("Рейсов на выгрузку (ожидание): %d", p.trips))
    print(string.format("Ходов: %d (выработка + рейсы), потребность в топливе: %d ед.",
        p.moves, p.need))
    print(string.format("На борту сейчас: %s ед. (лимит %s)",
        fmtFuel(fuelLevel()), fmtFuel(fuelLimit())))
    print("----------------------------------")
end

--------------------------------------------
-- СОХРАНЕНИЕ ПРОГРЕССА
--------------------------------------------
local function saveState()
    if not SETTINGS.saveStateFile then return end
    local f = fs.open(SETTINGS.saveStateFile, "w")
    if not f then return end
    f.write(textutils.serialize({
        direction = dir,
        distance  = SETTINGS.distance,
        progress  = pos,
    }))
    f.close()
end

local function clearState()
    if SETTINGS.saveStateFile and fs.exists(SETTINGS.saveStateFile) then
        fs.delete(SETTINGS.saveStateFile)
    end
end

local function loadState()
    if RESET then
        clearState()
        return
    end
    if not SETTINGS.saveStateFile or not fs.exists(SETTINGS.saveStateFile) then return end

    local h = fs.open(SETTINGS.saveStateFile, "r")
    if not h then return end
    local txt = h.readAll()
    h.close()
    local ok, st = pcall(function() return textutils.unserialize(txt) end)
    if not ok or type(st) ~= "table" then return end

    if st.direction == dir and st.distance == SETTINGS.distance
       and type(st.progress) == "number" and st.progress > 0 and st.progress < SETTINGS.distance then
        pos = st.progress
        log("Продолжаю с места останова: пройдено " .. pos .. " из " .. SETTINGS.distance ..
            " блоков (черепаха должна стоять у забоя!)")
    else
        log("Сохранённый прогресс не совпадает с задачей — начинаю заново")
        clearState()
    end
end

--------------------------------------------
-- АВАРИЙНАЯ ОСТАНОВКА
--------------------------------------------
local function abort(msg)
    print("")
    warn("АВАРИЙНАЯ ОСТАНОВКА: " .. tostring(msg))
    warn("Пройдено " .. pos .. " из " .. SETTINGS.distance .. " блоков, выгружено " ..
         itemsUnloaded .. " предм., рейсов: " .. trips)
    saveState()
    error("остановлено", 0)
end

--------------------------------------------
-- АРГУМЕНТЫ КОМАНДНОЙ СТРОКИ
--------------------------------------------
local function parseArgs(a1, a2, a3)
    if a1 then
        local d = string.lower(a1)
        if not (d == "up" or d == "down" or d == "left" or d == "right") then
            print("Использование: dig [up|down|left|right] [блоков] [reset]")
            error("неверное направление: " .. tostring(a1), 0)
        end
        SETTINGS.direction = d
    end
    if a2 then
        local n = tonumber(a2)
        if not n or n < 1 then
            error("количество блоков должно быть числом > 0", 0)
        end
        SETTINGS.distance = math.floor(n)
    end
    if a3 and string.lower(a3) == "reset" then RESET = true end
    dir = SETTINGS.direction
end

--------------------------------------------
-- ОСНОВНОЙ ЦИКЛ
--------------------------------------------
local function run(a1, a2, a3)
    parseArgs(a1, a2, a3)
    loadState()

    fuelAtStart = unlimitedFuel() and math.huge or availableFuel()

    local p = planDetails(SETTINGS.distance - pos, cargoCapacity())
    printPlan(p)

    -- Стартовая проверка топлива: доступный бюджет = бак + горючее в слотах.
    -- Иначе для длинной шахты отказ был бы ложным (ёмкость бака конечна).
    if not unlimitedFuel() then
        local have = availableFuel()
        if have < p.need then
            local v = minPresentFuelValue()
            abort(string.format(
                "нужно %d ед. топлива, доступно %d ед. (не хватает %d ед., это примерно"
                .. " %d шт. самого дешёвого горючего). Положите топливо в инвентарь и"
                .. " запустите снова — прогресс сохранён.",
                p.need, math.floor(have), math.floor(p.need - have),
                math.ceil((p.need - have) / v)))
        end
        log("Заправляюсь из инвентаря до расчётной потребности")
        refuelTo(math.min(p.need, fuelLimit()))
    end

    if pos == 0 then log("Старт: " .. dir .. ", " .. SETTINGS.distance .. " блоков") end

    while pos < SETTINGS.distance do
        local ok, why = ensureLogistics()
        if not ok then abort(why) end

        ok, why = digStep()
        if not ok then
            abort("блок №" .. (pos + 1) .. ": " .. tostring(why) ..
                  " (непроходимый блок, вода/лава или занята клетка)")
        end

        pos = pos + 1
        saveState()
        print(string.format("[%3d/%3d] %3d%%  топливо: %-8s  груз: %d",
            pos, SETTINGS.distance, math.floor(pos / SETTINGS.distance * 100),
            fmtFuel(fuelLevel()), cargoCount()))
    end

    -- Финиш
    if SETTINGS.returnHomeWhenDone then
        local ok, why = goToBase()
        if not ok then abort("возврат на базу: " .. tostring(why)) end
        unloadAtBase()
    end
    clearState()

    local spent = 0
    if not unlimitedFuel() then spent = fuelAtStart - availableFuel() end
    print("")
    print("=========== ГОТОВО ===========")
    print(string.format("Проходлено блоков: %d (%s)", SETTINGS.distance, dir))
    print(string.format("Израсходовано топлива: %s ед.", fmtFuel(spent)))
    print(string.format("Рейсов на выгрузку: %d, выгружено предметов: %d", trips, itemsUnloaded))
    print("==============================")
end

run(...)
