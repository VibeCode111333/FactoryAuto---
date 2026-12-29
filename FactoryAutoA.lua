script_name('Factory Auto Final')
script_author('assistant')
script_version('22.0')

local TARGET_ID = 2
local TARGET_NAME_UTF8 = 'Фабрика желаний'
local OPEN_KEY = 0x42
local CLICK_COOLDOWN = 0.35
local MENU_CHECK_MIN = 1.5
local MENU_CHECK_MAX = 4.5
local BUSY_RETRY_MIN = 5
local BUSY_RETRY_MAX = 11
local RESTART_DELAY = 10
local WATCHDOG_MIN = 7
local QUEUE_TIMEOUT = 60
local TAB_RETRY_MIN = 1.5
local TAB_RETRY_MAX = 3.0
local SKIP_CHANCE = 0.15

local MSG_JOINED = 'Вы приняли участие в мероприятии'
local MSG_LEFT   = 'Вы покинули битву'
local MSG_ENDED  = 'Мероприятие завершено'
local MSG_BUSY   = 'заняты, попробуйте позже'

local enabled = true
local cycle = false
local onEvent = false
local events = {}
local inQueue = false
local queueAt = nil
local roomsBusy = false
local nextTry = nil
local lastClick = 0
local nextMenuOpenAt = 0
local nextTabAt = 0
local lastMenuActivity = 0
local tabIndex = 4
local targetFound = false
local lastMsg = os.time()
local restartAt = nil
local sendQueue = {}
local cefIn = {}

local function rand(min, max)
    return min + math.random() * (max - min)
end

local CP_EXTRA = { [0x401]=0xA8, [0x451]=0xB8, [0x2014]=0x97, [0x2013]=0x96, [0x2026]=0x85,
                   [0x2116]=0xB9, [0xAB]=0xAB, [0xBB]=0xBB, [0x201C]=0x93, [0x201D]=0x94 }
local function cp(s)
    if type(s) ~= 'string' then return '?' end
    if not s:find('[\128-\255]') then return s end
    local out, i, n = {}, 1, #s
    while i <= n do
        local c = s:byte(i)
        local code, len
        if c < 0x80 then code, len = c, 1
        elseif c >= 0xC2 and c < 0xE0 then len = 2
        elseif c >= 0xE0 and c < 0xF0 then len = 3
        elseif c >= 0xF0 and c < 0xF5 then len = 4
        else return s end
        if len > 1 then
            if i + len - 1 > n then return s end
            code = c % (2 ^ (7 - len))
            for k = 1, len - 1 do
                local b = s:byte(i + k)
                if b < 0x80 or b > 0xBF then return s end
                code = code * 64 + (b - 0x80)
            end
        end
        if code < 0x80 then out[#out + 1] = string.char(code)
        elseif code >= 0x410 and code <= 0x44F then out[#out + 1] = string.char(code - 0x410 + 0xC0)
        elseif CP_EXTRA[code] then out[#out + 1] = string.char(CP_EXTRA[code])
        else out[#out + 1] = '?' end
        i = i + len
    end
    return table.concat(out)
end

local function chat(t)
    sampAddChatMessage(cp('[FactoryAuto] ' .. t), 0x00FFFF)
end

local function sendCef(str)
    if type(raknetNewBitStream) ~= 'function' then return end
    pcall(function()
        local bs = raknetNewBitStream()
        raknetBitStreamWriteInt8(bs, 220)
        raknetBitStreamWriteInt8(bs, 18)
        raknetBitStreamWriteInt16(bs, #str)
        raknetBitStreamWriteString(bs, str)
        raknetBitStreamWriteInt32(bs, 0)
        raknetSendBitStreamEx(bs, 1, 7, 1)
        raknetDeleteBitStream(bs)
    end)
end

local function click(str)
    sendQueue[#sendQueue + 1] = {
        str = str,
        at = os.clock() + rand(0.10, 0.40)
    }
end

local function parseEvents(json)
    local list, starts = {}, {}
    if type(json) ~= 'string' then return list end
    for pos in json:gmatch('()"event_id"%s*:') do starts[#starts + 1] = pos end
    for k, pos in ipairs(starts) do
        local chunk = json:sub(pos, (starts[k + 1] or #json + 1) - 1)
        local e = { event_id = tonumber(chunk:match('"event_id"%s*:%s*(%d+)')) }
        local itemsPos = chunk:find('"items"', 1, true)
        local namePos  = chunk:find('"name"', 1, true)
        if namePos and not (itemsPos and namePos > itemsPos) then
            e.name = chunk:match('"name"%s*:%s*"(.-)"')
        end
        e.button_type = chunk:match('"button_type"%s*:%s*"(.-)"')
        local pl = chunk:match('"players"%s*:%s*(%b{})')
        if pl then
            e.players = { max = tonumber(pl:match('"max"%s*:%s*(%d+)')),
                          current = tonumber(pl:match('"current"%s*:%s*(%d+)')) }
        end
        if e.event_id then list[#list + 1] = e end
    end
    return list
end

local function isTarget(e)
    if e.event_id == TARGET_ID then return true end
    if e.name and e.name:lower():find(TARGET_NAME_UTF8:lower(), 1, true) then return true end
    return false
end

local function tryJoin()
    if not enabled or inQueue or onEvent then return end
    local now = os.clock()
    if nextTry and now < nextTry then return end
    if now - lastClick < CLICK_COOLDOWN then return end

    for id, e in pairs(events) do
        if isTarget(e) and e.button_type == 'join' then
            local cur = e.players and e.players.current or 0
            local max = e.players and e.players.max or 12
            if cur < max then
                lastClick = now
                if roomsBusy then nextTry = now + rand(BUSY_RETRY_MIN, BUSY_RETRY_MAX) end
                click('eventPass.event.eventButton|' .. id)
                chat('Клик по ' .. (e.name or ('#' .. id)))
                return
            end
        end
    end
end

local function updateEvent(e)
    if type(e) ~= 'table' or e.event_id == nil then return end
    local cur = events[e.event_id] or {}
    cur.event_id = e.event_id
    cur.name = e.name or cur.name
    cur.button_type = e.button_type or cur.button_type
    if e.players then cur.players = e.players end
    events[e.event_id] = cur

    if isTarget(cur) then
        targetFound = true
        if e.button_type == 'cancel' then
            if not inQueue then
                inQueue = true
                queueAt = os.clock()
                roomsBusy = false
                nextTry = nil
                chat('Ты в очереди на ' .. (cur.name or 'Фабрике желаний'))
            end
        elseif e.button_type == 'join' and inQueue then
            inQueue = false
            queueAt = nil
            chat('Вышел из очереди')
        end
    end
end

local function restart(reason)
    inQueue, queueAt, roomsBusy, nextTry = false, nil, false, nil
    onEvent = false
    nextMenuOpenAt = os.clock() + rand(1.0, 3.0)
    nextTabAt = 0
    lastMenuActivity = 0
    tabIndex = 4
    targetFound = false
    lastMsg = os.time()
    restartAt = nil
    if reason then chat(reason) end
end

function onReceivePacket(id, bs)
    if id ~= 220 then return end
    local ok, str = pcall(function()
        raknetBitStreamIgnoreBits(bs, 8)
        if raknetBitStreamReadInt8(bs) ~= 17 then return nil end
        raknetBitStreamIgnoreBits(bs, 32)
        local len = raknetBitStreamReadInt16(bs)
        local enc = raknetBitStreamReadInt8(bs)
        if enc ~= 0 then return raknetBitStreamDecodeString(bs, len + enc) end
        return raknetBitStreamReadString(bs, len)
    end)
    raknetBitStreamResetReadPointer(bs)
    if ok and str then
        if #cefIn > 100 then cefIn = {} end
        cefIn[#cefIn + 1] = str
    end
end

local ok_ev, sampev = pcall(require, 'samp.events')
if ok_ev then
    function sampev.onServerMessage(color, text)
        if type(text) ~= 'string' then return end
        if not enabled then return end

        if text:find('[Участие]', 1, true) and text:find('За участие в мероприятии', 1, true) then
            if onEvent or cycle then
                onEvent = false
                lastMsg = os.time()
                restartAt = os.clock() + RESTART_DELAY
                chat('МП завершено (по участию) — новый заход через ' .. RESTART_DELAY .. ' сек.')
            end
            return
        end
        if text:find('[Награда]', 1, true) and text:find('Получили', 1, true) then
            if onEvent or cycle then
                onEvent = false
                lastMsg = os.time()
                restartAt = os.clock() + RESTART_DELAY
                chat('МП завершено (по награде) — новый заход через ' .. RESTART_DELAY .. ' сек.')
            end
            return
        end

        if text:find(MSG_JOINED, 1, true) or text:find(cp(MSG_JOINED), 1, true) then
            onEvent, inQueue, queueAt, roomsBusy = true, false, nil, false
            lastMsg = os.time()
            restartAt = nil
            chat('Ты на МП — ничего не жму.')
        elseif text:find(MSG_LEFT, 1, true) or text:find(cp(MSG_LEFT), 1, true)
            or text:find(MSG_ENDED, 1, true) or text:find(cp(MSG_ENDED), 1, true) then
            onEvent = false
            lastMsg = os.time()
            restartAt = os.clock() + RESTART_DELAY
            chat(string.format('%s — новый заход через %d сек.', text:find(MSG_ENDED, 1, true) and 'МП завершено' or 'Вылетел с МП', RESTART_DELAY))
        end
    end
end

local function pump()
    while #cefIn > 0 do
        local str = table.remove(cefIn, 1)
        local name, args = str:match("window%.executeEvent%(%s*'([^']*)'%s*,%s*[`'](.*)[`']%s*%)")
        if name then
            if name == 'event.eventPass.initializeEvents' or name == 'event.eventPass.updateEvent' then
                lastMenuActivity = os.clock()
                for _, e in ipairs(parseEvents(args)) do updateEvent(e) end
                if enabled then tryJoin() end
            elseif name == 'event.setActiveView' then
                lastMenuActivity = os.clock()
                if enabled then
                    local view = args:match('"([^"]+)"')
                    if view == 'BattlePassChose' then
                        click('battlePassChose.select|1')
                        chat('Выбираю Event Pass')
                    elseif view == 'EventPass' then
                        click('eventPass.changePage|' .. tabIndex)
                        nextTabAt = os.clock() + rand(TAB_RETRY_MIN, TAB_RETRY_MAX)
                        chat('Перехожу на вкладку ' .. tabIndex)
                    end
                end
            elseif name == 'event.notify.initialize' then
                if enabled and (args:find(MSG_BUSY, 1, true) or args:find(cp(MSG_BUSY), 1, true)) then
                    roomsBusy = true
                    nextTry = os.clock() + rand(BUSY_RETRY_MIN, BUSY_RETRY_MAX)
                    chat('Все комнаты заняты — жду...')
                end
            end
        end
    end
    local now = os.clock()
    for i = #sendQueue, 1, -1 do
        if now >= sendQueue[i].at then
            sendCef(table.remove(sendQueue, i).str)
        end
    end
end

local function pressB()
    setVirtualKeyDown(OPEN_KEY, true)
    wait(math.random(70, 160))
    setVirtualKeyDown(OPEN_KEY, false)
end

function main()
    while not isSampAvailable() do wait(100) end
    math.randomseed(os.time())
    chat('Загружен v22.0 (антипалево, выкл = ничего не делает). /fa — вкл/выкл, /fa go — цикл.')
    sampRegisterChatCommand('fa', function(arg)
        if arg == 'go' then
            cycle = true
            enabled = true
            restart('Цикл запущен.')
        else
            enabled = not enabled
            if not enabled then
                cycle = false
                onEvent = false
                inQueue = false
                sendQueue = {}
            end
            chat(enabled and 'ВКЛ' or 'ВЫКЛ')
        end
    end)
    while true do
        wait(20)
        pump()
        local now = os.clock()

        if not enabled then
            -- просто ждём, ничего не делаем
        else
            if cycle and restartAt and now >= restartAt and not onEvent then
                restart()
            end

            if cycle and onEvent and os.time() - lastMsg >= WATCHDOG_MIN * 60 then
                restart('7 мин на МП без вылета — захожу заново.')
            end

            if inQueue and queueAt and now - queueAt > QUEUE_TIMEOUT then
                inQueue = false
                queueAt = nil
                chat('Таймаут очереди — сбрасываю.')
            end

            if enabled and not inQueue and not onEvent then
                tryJoin()

                if now >= nextMenuOpenAt then
                    if math.random() < SKIP_CHANCE then
                        nextMenuOpenAt = now + rand(MENU_CHECK_MIN, MENU_CHECK_MAX)
                    else
                        if now - lastMenuActivity > rand(1.5, 3.0) then
                            if not sampIsChatInputActive() and not sampIsDialogActive() then
                                pressB()
                            end
                            nextMenuOpenAt = now + rand(MENU_CHECK_MIN, MENU_CHECK_MAX)
                        end
                    end
                end

                if not targetFound and now >= nextTabAt then
                    tabIndex = tabIndex + 1
                    if tabIndex > 5 then tabIndex = 1 end
                    click('eventPass.changePage|' .. tabIndex)
                    nextTabAt = now + rand(TAB_RETRY_MIN, TAB_RETRY_MAX)
                    chat('Пробую вкладку ' .. tabIndex)
                end
            end
        end
    end
end
